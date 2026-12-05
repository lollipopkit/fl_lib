//! Watermarks of writes that committed while their local save failed:
//! flushed without writing again.

use super::*;

impl<S: Store> SyncClient<S> {
    /// Persists the local signing watermark for a file write that already
    /// committed remotely at [version] under [expected_user], without resending
    /// a conditional PUT even if [`Self::set_personal`] has since replaced the
    /// [`PersonalAuth`] instance for the same account.
    pub async fn flush_committed_file(&self, expected_user: &str, name: &str, version: i64) -> Result<(), Error> {
        const MAX_AUTH_REBIND_RETRIES: usize = 4;
        if version <= 0 {
            return Err(Error::new(Kind::Invalid, format!("invalid committed file version {version}")));
        }
        let session = self.call_session()?;
        for _ in 0..MAX_AUTH_REBIND_RETRIES {
            let (cur_session, auth_gen, auth) = self.capture_session_and_auth()?;
            if cur_session != session {
                return Err(Error::new(Kind::SignedOut, "session changed during write"));
            }
            let Some(auth) = auth else {
                return Err(Error::new(Kind::SignedOut, "personal signing auth detached before watermark flush"));
            };
            if auth.user_id().await != expected_user {
                return Err(Error::new(Kind::SignedOut, "personal signing auth belongs to a different user"));
            }
            self.same_session(session)?;
            self.receipts_for(auth_gen, session);
            match auth
                .record_file_version_checked(&self.app, name, version, || {
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)
                })
                .await
            {
                Ok(()) => {}
                Err(e) => {
                    self.same_session(session)?;
                    if self.ensure_personal_gen(auth_gen).is_err() {
                        continue;
                    }
                    return Err(e);
                }
            }
            let lock = self.file_lock(name);
            let _file_guard = lock.lock().await;
            let settled = {
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                self.session
                    .with_identity(session, || {
                        if slot.generation == auth_gen && slot.auth.is_some() {
                            if guard.generation == auth_gen && guard.session == Some(session) {
                                guard.files.retain(|(file_name, _, _, mode), (_, _, entry_ver)| {
                                    !(file_name == name && *mode == UploadMode::File && *entry_ver <= version)
                                });
                            }
                            true
                        } else {
                            false
                        }
                    })
                    .ok_or_else(|| Error::new(Kind::SignedOut, "session changed during file watermark flush"))?
            };
            if settled {
                return Ok(());
            }
        }
        Err(Error::new(Kind::Invalid, "personal signing auth changed during file watermark flush"))
    }

    /// Persists the local signing watermark for a snapshot write that already
    /// committed remotely at [seq] under [expected_user] (on [log], when known,
    /// or resolved from [body]'s recovery entry / `/snapshot` when [log] is
    /// `None`), without resending `PUT /snapshot`. Returns `(compatible, resolved_log)`.
    pub async fn flush_committed_snapshot_bytes(
        &self,
        expected_user: &str,
        log: Option<&str>,
        seq: i64,
        body: &[u8],
    ) -> Result<(bool, Option<String>), Error> {
        const MAX_CACHE_FLUSH_RETRIES: usize = 4;
        if seq <= 0 {
            return Err(Error::new(Kind::Invalid, format!("invalid committed snapshot seq {seq}")));
        }
        let session = self.call_session()?;
        let digest = *blake3::hash(body).as_bytes();
        for _ in 0..MAX_CACHE_FLUSH_RETRIES {
            let (cur_session, auth_gen, auth) = self.capture_session_and_auth()?;
            if cur_session != session {
                return Err(Error::new(Kind::SignedOut, "session changed during write"));
            }
            let Some(auth) = auth else {
                return Err(Error::new(Kind::SignedOut, "personal signing auth detached before snapshot watermark flush"));
            };
            if auth.user_id().await != expected_user {
                return Err(Error::new(Kind::SignedOut, "personal signing auth belongs to a different user"));
            }
            self.same_session(session)?;
            self.receipts_for(auth_gen, session);
            let current_log = auth.signed_log_id(&self.app).await;
            enum FlushAction {
                Direct(String),
                /// The entry's key, id, ETag, and expected log (when known).
                Reconcile(SnapshotCommitKey, u64, String, Option<String>),
                Missing,
                Retry,
            }
            let action = {
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                self.session
                    .with_identity(session, || {
                        if slot.generation != auth_gen || slot.auth.is_none() || guard.generation != auth_gen {
                            return FlushAction::Retry;
                        }
                        if guard.session != Some(session) {
                            return FlushAction::Missing;
                        }
                        let matched = match log {
                            Some(target_log) => {
                                let key = (target_log.to_string(), seq, digest);
                                guard.snapshots.get(&key).map(|entry| (key, entry))
                            }
                            None => {
                                let mut iter = guard
                                    .snapshots
                                    .iter()
                                    .filter(|((_, s, d), _)| *s == seq && *d == digest)
                                    .map(|(k, v)| (k.clone(), v));
                                match (iter.next(), iter.next()) {
                                    (Some(one), None) => Some(one),
                                    _ => None,
                                }
                            }
                        };
                        match matched {
                            Some((_, (_, SnapshotLogBinding::Confirmed(k), _))) if log.is_none_or(|l| l == k) => {
                                FlushAction::Direct(k.clone())
                            }
                            Some((key, (id, SnapshotLogBinding::Assumed(k), etag))) if log.is_none_or(|l| l == k) => {
                                let expected = log.map(str::to_string).or_else(|| Some(k.clone()));
                                FlushAction::Reconcile(key, *id, etag.clone(), expected)
                            }
                            Some((key, (id, SnapshotLogBinding::Unknown, etag))) => {
                                let expected = log
                                    .map(str::to_string)
                                    .or_else(|| (!key.0.is_empty()).then(|| key.0.clone()));
                                FlushAction::Reconcile(key, *id, etag.clone(), expected)
                            }
                            _ => FlushAction::Missing,
                        }
                    })
                    .ok_or_else(|| Error::new(Kind::SignedOut, "session changed during snapshot watermark flush"))?
            };
            match action {
                FlushAction::Retry => continue,
                FlushAction::Direct(resolved_log) => {
                    let compatible = self
                        .record_committed_snapshot_for(
                            expected_user,
                            Some(&resolved_log),
                            seq,
                            Settle::Covered(Some(resolved_log.clone()), seq),
                            session,
                        )
                        .await?;
                    return Ok((compatible, compatible.then_some(resolved_log)));
                }
                FlushAction::Reconcile(commit_key, entry_id, expected_etag, expected_log) => {
                    match self
                        .reconcile_snapshot_commit(
                            &auth,
                            auth_gen,
                            session,
                            expected_log.as_deref(),
                            commit_key.clone(),
                            entry_id,
                            &expected_etag,
                        )
                        .await?
                    {
                        ReconciledSnapshot::Hit(_, resolved_log) => return Ok((true, Some(resolved_log))),
                        ReconciledSnapshot::Conflicted => return Ok((false, None)),
                        ReconciledSnapshot::Replaced(_) => continue,
                        ReconciledSnapshot::Gone => {
                            self.record_committed_snapshot_for(
                                expected_user,
                                log,
                                seq,
                                Settle::Entry(commit_key, entry_id),
                                session,
                            )
                            .await?;
                            return Ok((false, None));
                        }
                    }
                }
                FlushAction::Missing => {
                    let observed_conflicts = {
                        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                        let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                        self.session
                            .with_identity(session, || {
                                log.is_some_and(|target_log| {
                                    slot.generation == auth_gen
                                        && guard.generation == auth_gen
                                        && guard.observed_log.as_deref().is_some_and(|obs| obs != target_log)
                                })
                            })
                            .ok_or_else(|| Error::new(Kind::SignedOut, "session changed during snapshot watermark flush"))?
                    };
                    match log {
                        Some(target_log)
                            if !observed_conflicts
                                && (current_log.is_none() || current_log.as_deref() == Some(target_log)) =>
                        {
                            let compatible = self
                                .record_committed_snapshot_for(
                                    expected_user,
                                    Some(target_log),
                                    seq,
                                    Settle::Covered(Some(target_log.to_string()), seq),
                                    session,
                                )
                                .await?;
                            return Ok((compatible, compatible.then(|| target_log.to_string())));
                        }
                        _ => match self.reconcile_detached_snapshot(&auth, auth_gen, session, log, seq, &digest).await? {
                            DetachedReconcile::Recovered(resolved_log) => return Ok((true, Some(resolved_log))),
                            DetachedReconcile::Conflicted => return Ok((false, None)),
                            DetachedReconcile::Gone => {
                                self.record_committed_snapshot_for(expected_user, log, seq, Settle::Nothing, session).await?;
                                return Ok((false, None));
                            }
                        },
                    }
                }
            }
        }
        Err(Error::new(Kind::Invalid, "personal signing auth changed during snapshot watermark flush"))
    }

    pub(super) async fn reconcile_detached_snapshot(
        &self,
        auth: &PersonalAuth,
        auth_gen: u64,
        session: u64,
        log: Option<&str>,
        seq: i64,
        expected_digest: &[u8; 32],
    ) -> Result<DetachedReconcile, Error> {
        self.same_session(session)?;
        self.receipts_for(auth_gen, session);
        let mut digest = [0u8; 32];
        let mut found = None;
        let fetched = self
            .under_session(
                Some(session),
                self.fetch_with(&format!("{}/snapshot", self.app_path()?), Target::HashOnly(&mut digest), None, |response| {
                    found = answered_snapshot(response);
                }),
            )
            .await?;
        self.ensure_personal_gen(auth_gen)?;
        self.same_session(session)?;
        match fetched {
            Fetched::Missing => Ok(DetachedReconcile::Gone),
            Fetched::Saved(_) => {
                let Some(snap) = found else {
                    return Err(Error::new(Kind::Invalid, "a snapshot without Sync-Log or Sync-Seq"));
                };
                let same_snapshot = snap.seq == seq && &digest == expected_digest && log.is_none_or(|l| l == snap.log);
                if snap.signed.is_none() {
                    if same_snapshot {
                        return Err(Error::new(
                            Kind::Untrusted,
                            format!("{}/snapshot seq {}: server stripped signature", self.app, snap.seq),
                        ));
                    }
                    auth.verify_snapshot_digest(&self.app, &snap, &digest).await?;
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)?;
                    return Ok(DetachedReconcile::Gone);
                }
                // Any log observed under `auth_gen` or recorded on this
                // `PersonalAuth` takes precedence over a detached recovery
                // probe for a different log.
                let recorded = auth
                    .verify_snapshot_digest_for_detached(&self.app, &snap, &digest, &self.observer_for(auth_gen, session))
                    .await?;
                self.ensure_personal_gen(auth_gen)?;
                self.same_session(session)?;
                if !recorded {
                    return Ok(DetachedReconcile::Conflicted);
                }
                Ok(if same_snapshot {
                    DetachedReconcile::Recovered(snap.log)
                } else {
                    DetachedReconcile::Gone
                })
            }
            Fetched::Unchanged => Err(Error::new(Kind::Invalid, "a snapshot answered 304")),
        }
    }
    /// Persists the local signing watermark for a snapshot write that already
    /// committed remotely at [seq] under [expected_user] (on [log], when known),
    /// without resending `PUT /snapshot`. Returns `false` if another log
    /// superseded [log], including one observed while its binding was saved.
    /// On an unknown log only the signed-snapshot marker is kept: [seq] belongs
    /// to no known log's floor.
    pub async fn flush_committed_snapshot(&self, expected_user: &str, log: Option<&str>, seq: i64) -> Result<bool, Error> {
        let session = self.call_session()?;
        self.record_committed_snapshot_for(expected_user, log, seq, Settle::Covered(log.map(str::to_string), seq), session).await
    }

    /// [`Self::flush_committed_snapshot`], settling recovery entries by [settle]
    /// once the watermark is persisted under [session].
    async fn record_committed_snapshot_for(
        &self,
        expected_user: &str,
        log: Option<&str>,
        seq: i64,
        settle: Settle,
        session: u64,
    ) -> Result<bool, Error> {
        const MAX_AUTH_REBIND_RETRIES: usize = 4;
        if seq <= 0 {
            return Err(Error::new(Kind::Invalid, format!("invalid committed snapshot seq {seq}")));
        }
        for _ in 0..MAX_AUTH_REBIND_RETRIES {
            let (cur_session, auth_gen, auth) = self.capture_session_and_auth()?;
            if cur_session != session {
                return Err(Error::new(Kind::SignedOut, "session changed during write"));
            }
            let Some(auth) = auth else {
                return Err(Error::new(Kind::SignedOut, "personal signing auth detached before snapshot watermark flush"));
            };
            if auth.user_id().await != expected_user {
                return Err(Error::new(Kind::SignedOut, "personal signing auth belongs to a different user"));
            }
            self.same_session(session)?;
            self.receipts_for(auth_gen, session);
            let recorded = match log {
                Some(_) => auth.record_snapshot_if_log_compatible(&self.app, log, seq, &self.observer_for(auth_gen, session)).await,
                None => auth
                    .record_snapshot_seen_checked(&self.app, || {
                        self.ensure_personal_gen(auth_gen)?;
                        self.same_session(session)
                    })
                    .await
                    .map(|()| true),
            };
            let compatible = match recorded {
                Ok(compatible) => compatible,
                Err(e) => {
                    self.same_session(session)?;
                    if self.ensure_personal_gen(auth_gen).is_err() {
                        continue;
                    }
                    return Err(e);
                }
            };
            if self.settle_committed_snapshots_for(auth_gen, session, settle.clone())? {
                return Ok(compatible);
            }
        }
        Err(Error::new(Kind::Invalid, "personal signing auth changed during snapshot watermark flush"))
    }

    /// Drops the recovery entries [settle] names while [session] remains active;
    /// `Ok(false)` when the signing auth changed, `Err(SignedOut)` when [session] ended.
    pub(super) fn settle_committed_snapshots_for(&self, auth_gen: u64, session: u64, settle: Settle) -> Result<bool, Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
        self.session
            .with_identity(session, || {
                if slot.generation != auth_gen || slot.auth.is_none() {
                    return false;
                }
                if guard.generation != auth_gen || guard.session != Some(session) {
                    return true;
                }
                match settle {
                    Settle::Nothing => {}
                    Settle::Entry(key, id) => {
                        if guard.snapshots.get(&key).is_some_and(|(cur_id, _, _)| *cur_id == id) {
                            guard.snapshots.remove(&key);
                        }
                    }
                    Settle::Covered(log, seq) => guard.snapshots.retain(|(entry_log, entry_seq, _), (_, binding, _)| {
                        if *entry_seq > seq {
                            return true;
                        }
                        match (log.as_deref(), binding) {
                            (Some(l), SnapshotLogBinding::Confirmed(k) | SnapshotLogBinding::Assumed(k)) => k != l,
                            (Some(l), SnapshotLogBinding::Unknown) => entry_log != l,
                            (None, SnapshotLogBinding::Confirmed(_) | SnapshotLogBinding::Assumed(_)) => true,
                            (None, SnapshotLogBinding::Unknown) => !entry_log.is_empty(),
                        }
                    }),
                }
                true
            })
            .ok_or_else(|| Error::new(Kind::SignedOut, "session changed during snapshot watermark flush"))
    }

    /// Records what a request sent at [ticket] ([Self::observation_ticket])
    /// observed: [observed_log], or none (the log gone, its entries with it).
    /// False, changing nothing, when one sent later observed another log:
    /// that one is newer and keeps what is bound to it. Personal auth
    /// replaced since [auth_gen]: what it observed is not taken.
    #[cfg(test)]
    pub(super) fn retain_log_commits(&self, auth_gen: u64, observed_log: Option<&str>, ticket: u64) -> Result<bool, Error> {
        self.retain_log_commits_inner(auth_gen, None, observed_log, ticket)
    }

    pub(super) fn retain_log_commits_for(&self, auth_gen: u64, session: u64, observed_log: Option<&str>, ticket: u64) -> Result<bool, Error> {
        self.retain_log_commits_inner(auth_gen, Some(session), observed_log, ticket)
    }

    fn retain_log_commits_inner(&self, auth_gen: u64, session: Option<u64>, observed_log: Option<&str>, ticket: u64) -> Result<bool, Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
        let apply = |guard: &mut PendingCommits| {
            if slot.generation != auth_gen || guard.generation != auth_gen {
                return Err(Error::new(Kind::SignedOut, "personal signing auth changed during request"));
            }
            if let Some(expected) = session {
                match guard.session {
                    Some(bound) if bound != expected => {
                        return Err(Error::new(Kind::SignedOut, "personal signing auth changed during request"));
                    }
                    None => guard.bind_session(expected),
                    Some(_) => {}
                }
            }
            Ok(match observed_log {
                Some(log_id) => guard.observe_at(log_id, ticket),
                None => guard.observe_none(ticket),
            })
        };
        match session {
            Some(expected) => self
                .session
                .with_identity(expected, || apply(&mut guard))
                .unwrap_or_else(|| Err(Error::new(Kind::SignedOut, "session changed during request"))),
            None => apply(&mut guard),
        }
    }

    /// The place of a request about to be sent in the order observations are
    /// taken in ([Self::retain_log_commits]).
    pub(super) fn observation_ticket(&self, auth_gen: u64) -> u64 {
        let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
        if guard.generation == auth_gen { guard.ticket() } else { 0 }
    }
}
