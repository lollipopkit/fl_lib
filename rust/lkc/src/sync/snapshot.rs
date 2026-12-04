//! The log's snapshot: put, reconciled after a lost answer, and read.

use super::*;

impl<S: Store> SyncClient<S> {
    /// [from] as [log]'s snapshot up to [seq]: further than the last, up to
    /// the head. Answers its version.
    pub async fn put_snapshot(&self, log: &str, seq: i64, from: &Path) -> Result<String, Error> {
        let session = self.call_session()?;
        let bytes = read_file(from).await?;
        self.under_session(Some(session), self.put_snapshot_bytes(log, seq, bytes)).await
    }

    /// [body] as [log]'s snapshot up to [seq]; signed for that log, so one
    /// made anew meanwhile refuses it.
    pub async fn put_snapshot_bytes(&self, log: &str, seq: i64, body: Vec<u8>) -> Result<String, Error> {
        if !valid_log_id(log) {
            return Err(Error::new(Kind::Invalid, "not a log id"));
        }
        const MAX_CACHE_FLUSH_RETRIES: usize = 4;
        let (session, auth_gen, auth) = self.capture_session_and_auth()?;
        let Some(auth) = auth else {
            let bound = Some((session, auth_gen, false));
            let (etag, answered_log) = self
                .put_snapshot_signed_bytes_for_log(bound, Some(log), seq, bytes::Bytes::from(body), None)
                .await?;
            self.ensure_unsigned_unchanged(session, auth_gen)?;
            if answered_log.as_deref().is_some_and(|l| l != log) {
                return Err(Error::new(Kind::Changed, "snapshot written against a different log"));
            }
            return Ok(etag);
        };
        // Every request of the write, an upload's too, goes under the session
        // and auth it began with.
        self.receipts_for(auth_gen, session);
        let bound = Some((session, auth_gen, true));
        let body = bytes::Bytes::from(body);
        let commit_key = (log.to_string(), seq, *blake3::hash(&body).as_bytes());
        let mut expected_id = {
            let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
            (guard.generation == auth_gen)
                .then(|| guard.snapshots.get(&commit_key).map(|(id, _, _)| *id))
                .flatten()
        };
        let mut gone_entry = None;
        if expected_id.is_some() {
            for _ in 0..MAX_CACHE_FLUSH_RETRIES {
                let Some(entry_id) = expected_id else { break };
                let flushed = auth.flush_pending_versions(&self.app, &self.observer_for(auth_gen, session)).await;
                let current_log = auth.signed_log_id(&self.app).await;
                match flushed {
                    Ok(()) => {
                        // A result kept for another session is not this one's.
                        self.same_session(session)?;
                        enum CacheCheck {
                            Hit(String),
                            HitAndRecordLog(String, String),
                            NeedReconcile(String),
                            Replaced(u64),
                            Gone,
                        }
                        let check = {
                            let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                            if slot.generation == auth_gen {
                                let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                if guard.generation == auth_gen && guard.session == Some(session) {
                                    match guard.snapshots.get(&commit_key) {
                                        Some((cur_id, _, _)) if *cur_id != entry_id => CacheCheck::Replaced(*cur_id),
                                        // Committed as another log's than this write asks
                                        // for: not this one's, which is sent.
                                        Some((_, SnapshotLogBinding::Confirmed(k) | SnapshotLogBinding::Assumed(k), _)) if k != log => {
                                            guard.snapshots.remove(&commit_key);
                                            CacheCheck::Gone
                                        }
                                        // Its log replaced since: gone. Else its binding and
                                        // marker are recorded again before its receipt is
                                        // taken, nothing sent again.
                                        Some((_, SnapshotLogBinding::Confirmed(k), etag)) => {
                                            if guard.observed_log.as_deref().is_some_and(|o| o != k) {
                                                guard.snapshots.remove(&commit_key);
                                                CacheCheck::Gone
                                            } else {
                                                CacheCheck::HitAndRecordLog(k.clone(), etag.clone())
                                            }
                                        }
                                        Some((_, SnapshotLogBinding::Assumed(k), _)) => {
                                            if guard.observed_log.as_deref().is_some_and(|o| o != k) {
                                                guard.snapshots.remove(&commit_key);
                                                CacheCheck::Gone
                                            } else if current_log.as_deref() == Some(k.as_str()) {
                                                let etag = guard.snapshots.get(&commit_key).expect("entry present").2.clone();
                                                guard.recovered_snapshot(commit_key.clone(), entry_id, &etag);
                                                CacheCheck::Hit(etag)
                                            } else {
                                                let etag = guard.snapshots.get(&commit_key).expect("entry present").2.clone();
                                                CacheCheck::NeedReconcile(etag)
                                            }
                                        }
                                        Some((_, SnapshotLogBinding::Unknown, etag)) => {
                                            CacheCheck::NeedReconcile(etag.clone())
                                        }
                                        // Recovered by another retry meanwhile: its ETag.
                                        None => guard.recovered_etag(&commit_key, entry_id).map_or(CacheCheck::Gone, CacheCheck::Hit),
                                    }
                                } else {
                                    CacheCheck::Gone
                                }
                            } else {
                                CacheCheck::Gone
                            }
                        };
                        match check {
                            CacheCheck::Hit(etag) => return Ok(etag),
                            CacheCheck::HitAndRecordLog(log_id, etag) => {
                                let compatible = match auth
                                    .record_snapshot_if_log_compatible(&self.app, Some(&log_id), seq, &self.observer_for(auth_gen, session))
                                    .await
                                {
                                    Ok(compatible) => compatible,
                                    Err(e) => {
                                        self.same_session(session)?;
                                        if e.kind == Kind::Invalid {
                                            let still_valid = {
                                                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                                                if slot.generation == auth_gen {
                                                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                                    if guard.generation == auth_gen && guard.session == Some(session) {
                                                        match guard.snapshots.get(&commit_key) {
                                                            Some((cur_id, _, _))
                                                                if *cur_id == entry_id
                                                                    && guard.observed_log.as_deref().is_none_or(|o| o == log_id) =>
                                                            {
                                                                Some(etag)
                                                            }
                                                            Some((cur_id, _, _)) if *cur_id == entry_id => {
                                                                guard.snapshots.remove(&commit_key);
                                                                None
                                                            }
                                                            _ => None,
                                                        }
                                                    } else {
                                                        None
                                                    }
                                                } else {
                                                    None
                                                }
                                            };
                                            if let Some(valid_etag) = still_valid {
                                                return Err(e.with_committed(Committed::Snapshot {
                                                    etag: valid_etag,
                                                    seq,
                                                    log: Some(log_id),
                                                }));
                                            }
                                        }
                                        return Err(e);
                                    }
                                };
                                self.same_session(session)?;
                                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                                if slot.generation == auth_gen {
                                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                    if guard.generation == auth_gen && guard.session == Some(session) {
                                        match guard.snapshots.get(&commit_key) {
                                            Some((cur_id, _, _)) if *cur_id == entry_id => {
                                                if compatible {
                                                    guard.recovered_snapshot(commit_key.clone(), entry_id, &etag);
                                                    return Ok(etag);
                                                }
                                                guard.snapshots.remove(&commit_key);
                                                break;
                                            }
                                            Some((cur_id, _, _)) => {
                                                expected_id = Some(*cur_id);
                                                continue;
                                            }
                                            None => {
                                                if let Some(recovered) = guard.recovered_etag(&commit_key, entry_id) {
                                                    return Ok(recovered);
                                                }
                                                break;
                                            }
                                        }
                                    }
                                }
                                break;
                            }
                            CacheCheck::NeedReconcile(expected_etag) => {
                                self.ensure_personal_gen(auth_gen)?;
                                match self
                                    .reconcile_snapshot_commit(&auth, auth_gen, session, Some(log), commit_key.clone(), entry_id, &expected_etag)
                                    .await?
                                {
                                    ReconciledSnapshot::Hit(etag, _) => return Ok(etag),
                                    // Kept for the log observed; this PUT is judged by the server.
                                    ReconciledSnapshot::Conflicted => break,
                                    ReconciledSnapshot::Replaced(next_id) => {
                                        expected_id = Some(next_id);
                                        continue;
                                    }
                                    ReconciledSnapshot::Gone => {
                                        // Superseded by the PUT sent next; settled after the barrier below.
                                        gone_entry = Some(entry_id);
                                        break;
                                    }
                                }
                            }
                            CacheCheck::Replaced(next_id) => {
                                expected_id = Some(next_id);
                                continue;
                            }
                            CacheCheck::Gone => break,
                        }
                    }
                    Err(e) => {
                        self.same_session(session)?;
                        if e.kind == Kind::Invalid {
                            let still_valid = {
                                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                                if slot.generation == auth_gen {
                                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                    if guard.generation == auth_gen && guard.session == Some(session) {
                                        match guard.snapshots.get(&commit_key) {
                                            Some((cur_id, SnapshotLogBinding::Confirmed(k) | SnapshotLogBinding::Assumed(k), _))
                                                if *cur_id == entry_id && k != log =>
                                            {
                                                guard.snapshots.remove(&commit_key);
                                                None
                                            }
                                            Some((cur_id, SnapshotLogBinding::Confirmed(k) | SnapshotLogBinding::Assumed(k), _))
                                                if *cur_id == entry_id && guard.observed_log.as_deref().is_some_and(|o| o != k) =>
                                            {
                                                guard.snapshots.remove(&commit_key);
                                                None
                                            }
                                            Some((cur_id, binding, etag)) if *cur_id == entry_id => {
                                                let confirmed_log = match binding {
                                                    SnapshotLogBinding::Confirmed(k) => Some(k.clone()),
                                                    SnapshotLogBinding::Assumed(_) | SnapshotLogBinding::Unknown => None,
                                                };
                                                Some((etag.clone(), confirmed_log))
                                            }
                                            _ => None,
                                        }
                                    } else {
                                        None
                                    }
                                } else {
                                    None
                                }
                            };
                            if let Some((etag, log)) = still_valid {
                                return Err(e.with_committed(Committed::Snapshot { etag, seq, log }));
                            }
                        }
                        return Err(e);
                    }
                }
            }
            self.ensure_personal_gen(auth_gen)?;
        }
        auth.flush_pending_versions(&self.app, &self.observer_for(auth_gen, session)).await?;
        self.ensure_personal_gen(auth_gen)?;
        if let Some(entry_id) = gone_entry
            && !self.settle_committed_snapshots_for(auth_gen, session, Settle::Entry(commit_key.clone(), entry_id))?
        {
            return Err(Error::new(Kind::SignedOut, "personal signing auth changed during write"));
        }
        self.same_session(session)?;
        auth.ensure_published(&self.session, session, false).await?;
        self.ensure_personal_gen(auth_gen)?;
        let sig = auth.sign_snapshot(&self.app, log, seq, &body).await;
        let mut ticket = self.observation_ticket(auth_gen);
        let (etag, resp_log) = match self.put_snapshot_signed_bytes(bound, seq, body.clone(), Some(&sig)).await {
            Err(e) if matches!(&e.kind, Kind::Refused(r) if r == "sync_signing_key") => {
                self.ensure_personal_gen(auth_gen)?;
                self.same_session(session)?;
                auth.ensure_published(&self.session, session, true).await?;
                self.ensure_personal_gen(auth_gen)?;
                let sig = auth.sign_snapshot(&self.app, log, seq, &body).await;
                // Sent again: its place is now.
                ticket = self.observation_ticket(auth_gen);
                self.put_snapshot_signed_bytes(bound, seq, body, Some(&sig)).await?
            }
            other => other?,
        };
        // Reject a conflicting `Sync-Log` acknowledgement instead of recording
        // a confirmed receipt or polluting `observed_log` with the unverified
        // header; store an `Unknown` recovery entry (unless a newer observation
        // already replaced `log`) so retry reconciles `/snapshot`.
        if let Some(log_id) = resp_log.as_deref()
            && log_id != log
        {
            let mismatch = Error::new(Kind::Invalid, format!("{}: snapshot answered Sync-Log {log_id} for {log}", self.app));
            let retain = {
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                self.session
                    .with_identity(session, || {
                        if slot.generation == auth_gen
                            && slot.auth.is_some()
                            && guard.generation == auth_gen
                            && guard.session == Some(session)
                        {
                            let superseded = guard.observed_ticket > ticket && guard.observed_log.as_deref() != Some(log);
                            if !superseded {
                                if !guard.snapshots.contains_key(&commit_key) {
                                    let id = guard.next_id();
                                    guard.snapshots.insert(commit_key, (id, SnapshotLogBinding::Unknown, etag.clone()));
                                }
                                return true;
                            }
                        }
                        false
                    })
                    .unwrap_or(false)
            };
            if retain {
                return Err(mismatch.with_committed(Committed::Snapshot { etag, seq, log: None }));
            }
            return Err(mismatch);
        }
        // On a log another observation replaced meanwhile, only its marker is
        // kept: the newer log's binding stays.
        if self.session.identity() != Some(session) {
            return Err(Error::new(Kind::SignedOut, "session changed during snapshot write")
                .with_committed(Committed::Snapshot { etag, seq, log: resp_log }));
        }
        let recorded = match resp_log.as_deref() {
            Some(log_id) => auth.record_snapshot_if_log_compatible(&self.app, Some(log_id), seq, &self.observer_at_for(auth_gen, ticket, session)).await.map(drop),
            None => auth
                .record_snapshot_written_headerless(&self.app, log, seq, &self.observer_at_for(auth_gen, ticket, session))
                .await,
        };
        if let Err(e) = recorded {
            if e.kind == Kind::Invalid {
                // Answered on its log whatever is saved: observed in its
                // request's place, so a retry finds it still current. A log a
                // later request observed replaced keeps no receipt.
                if let Some(log_id) = resp_log.as_deref() {
                    match auth
                        .ordered_observation(|| self.retain_log_commits_for(auth_gen, session, Some(log_id), ticket))
                        .await
                    {
                        Ok(true) => {}
                        Ok(false) => return Err(e),
                        Err(retain_err) if retain_err.kind == Kind::SignedOut => {
                            return Err(retain_err.with_committed(Committed::Snapshot { etag, seq, log: resp_log }));
                        }
                        Err(retain_err) => return Err(retain_err),
                    }
                }
                let committed_log = resp_log.clone();
                // Unanswered, it is of the log it was signed for, which a
                // retry checks before taking it.
                let binding = match resp_log {
                    Some(log_id) => SnapshotLogBinding::Confirmed(log_id),
                    None => SnapshotLogBinding::Assumed(log.to_string()),
                };
                enum RetainOutcome {
                    Retained,
                    Superseded,
                    Changed,
                }
                let retained = {
                    let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                    self.session
                        .with_identity(session, || {
                            if slot.generation != auth_gen || guard.generation != auth_gen || guard.session != Some(session) {
                                return RetainOutcome::Changed;
                            }
                            let superseded = matches!(&binding, SnapshotLogBinding::Assumed(k)
                                if (guard.observed_ticket > ticket && guard.observed_log.as_deref() != Some(k.as_str()))
                                    || guard.observed_log.as_deref().is_some_and(|o| o != k.as_str()));
                            if superseded {
                                return RetainOutcome::Superseded;
                            }
                            // One recorded meanwhile by another write of the same
                            // snapshot stays: a retry holding it still finds it.
                            if !guard.snapshots.contains_key(&commit_key) {
                                let id = guard.next_id();
                                guard.snapshots.insert(commit_key, (id, binding, etag.clone()));
                            }
                            RetainOutcome::Retained
                        })
                        .unwrap_or(RetainOutcome::Changed)
                };
                match retained {
                    RetainOutcome::Changed => {
                        return Err(Error::new(Kind::SignedOut, "session or auth changed during snapshot write")
                            .with_committed(Committed::Snapshot { etag, seq, log: committed_log }));
                    }
                    RetainOutcome::Superseded => return Err(e),
                    RetainOutcome::Retained => return Err(e.with_committed(Committed::Snapshot { etag, seq, log: committed_log })),
                }
            }
            if e.kind == Kind::SignedOut {
                return Err(e.with_committed(Committed::Snapshot { etag, seq, log: resp_log }));
            }
            return Err(e);
        }
        if self.session.identity() != Some(session) {
            return Err(Error::new(Kind::SignedOut, "session changed during snapshot write")
                .with_committed(Committed::Snapshot { etag, seq, log: resp_log }));
        }
        Ok(etag)
    }

    /// Reconciles an uncommitted-log snapshot recovery entry against `/snapshot`
    /// before reusing it. A `Gone` entry stays for the caller to settle after
    /// its durability barrier; network or persistence errors retain it too, so
    /// the committed snapshot remains recoverable on retry. [log]: the log the
    /// write was signed for, when known: one on another log is not its.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn reconcile_snapshot_commit(
        &self,
        auth: &PersonalAuth,
        auth_gen: u64,
        session: u64,
        log: Option<&str>,
        commit_key: SnapshotCommitKey,
        entry_id: u64,
        expected_etag: &str,
    ) -> Result<ReconciledSnapshot, Error> {
        let seq = commit_key.1;
        let expected_digest = commit_key.2;
        let mut digest = [0u8; 32];
        let mut found = None;
        // Asked under the write's session, and answered while it still is:
        // another's answer (a 404 too) settles none of its receipts.
        let path = format!("{}/snapshot", self.app_path()?);
        let fetched = self
            .under_session(
                Some(session),
                self.fetch_with(&path, Target::HashOnly(&mut digest), None, |response| {
                    found = answered_snapshot(response);
                }),
            )
            .await?;
        self.same_session(session)?;
        self.ensure_personal_gen(auth_gen)?;
        match fetched {
            Fetched::Missing => {
                // Left for the caller to settle once the marker is persisted.
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                if slot.generation == auth_gen && slot.auth.is_some() {
                    let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.generation == auth_gen
                        && let Some((cur_id, _, _)) = guard.snapshots.get(&commit_key)
                        && *cur_id != entry_id
                    {
                        return Ok(ReconciledSnapshot::Replaced(*cur_id));
                    }
                } else {
                    drop(slot);
                    self.ensure_personal_gen(auth_gen)?;
                }
                Ok(ReconciledSnapshot::Gone)
            }
            Fetched::Saved(remote_etag) => {
                let Some(snap) = found else {
                    return Err(Error::new(Kind::Invalid, "a snapshot without Sync-Log or Sync-Seq"));
                };
                let same_snapshot = remote_etag == expected_etag
                    && snap.seq == seq
                    && digest == expected_digest
                    && log.is_none_or(|l| l == snap.log);
                if snap.signed.is_none() && same_snapshot {
                    return Err(Error::new(
                        Kind::Untrusted,
                        format!("{}/snapshot seq {}: server stripped signature", self.app, snap.seq),
                    ));
                }
                let verified = auth
                    .verify_snapshot_digest_observed(&self.app, &snap, &digest, &self.observer_for(auth_gen, session))
                    .await;
                if matches!(verified, Ok(false)) {
                    // Another log observed live: nothing was bound to this one.
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)?;
                    return Ok(ReconciledSnapshot::Conflicted);
                }
                if let Err(e) = verified {
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)?;
                    if e.kind == Kind::Invalid && same_snapshot {
                        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                        if slot.generation == auth_gen && slot.auth.is_some() {
                            let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                            if guard.generation == auth_gen
                                && guard.session == Some(session)
                                && let Some((cur_id, binding, _)) = guard.snapshots.get_mut(&commit_key)
                                && *cur_id == entry_id
                            {
                                // Keep the entry in `Unknown` until persisting the verified log ID
                                // succeeds so a mismatch with the still-unpersisted `PersonalAuth`
                                // log ID cannot discard the recovery entry on the next retry.
                                *binding = SnapshotLogBinding::Unknown;
                                return Err(e.with_committed(Committed::Snapshot {
                                    etag: expected_etag.to_string(),
                                    seq,
                                    log: Some(snap.log),
                                }));
                            }
                        } else {
                            drop(slot);
                            self.ensure_personal_gen(auth_gen)?;
                        }
                    }
                    return Err(e);
                }
                self.ensure_personal_gen(auth_gen)?;
                self.same_session(session)?;
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                if slot.generation == auth_gen && slot.auth.is_some() {
                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.generation == auth_gen && guard.session == Some(session) {
                        // A log observed live under `auth_gen` takes precedence:
                        // its observation and recovery entries stay. Only an
                        // unsigned snapshot gets here unordered by the verification.
                        if guard.observed_log.as_deref().is_some_and(|obs| obs != snap.log) {
                            return Ok(ReconciledSnapshot::Conflicted);
                        }
                        guard.observe(&snap.log);
                        return Ok(match guard.snapshots.get(&commit_key) {
                            Some((cur_id, _, _)) if *cur_id == entry_id && same_snapshot => {
                                guard.recovered_snapshot(commit_key, entry_id, expected_etag);
                                ReconciledSnapshot::Hit(expected_etag.to_string(), snap.log)
                            }
                            Some((cur_id, _, _)) if *cur_id == entry_id => ReconciledSnapshot::Gone,
                            Some((cur_id, _, _)) => ReconciledSnapshot::Replaced(*cur_id),
                            None => match guard.recovered_etag(&commit_key, entry_id) {
                                Some(etag) => ReconciledSnapshot::Hit(etag, snap.log),
                                None => ReconciledSnapshot::Gone,
                            },
                        });
                    }
                }
                drop(slot);
                self.ensure_personal_gen(auth_gen)?;
                self.same_session(session)?;
                Ok(ReconciledSnapshot::Gone)
            }
            Fetched::Unchanged => Err(Error::new(Kind::Invalid, "a snapshot answered 304")),
        }
    }

    /// [put_snapshot_bytes], signed by its writer ([sig], no version).
    pub async fn put_snapshot_signed(&self, seq: i64, body: Vec<u8>, sig: Option<&WriteSig>) -> Result<String, Error> {
        // Its requests, an upload's too, go under the session it began with.
        let (session, auth_gen, _) = self.capture_session_and_auth()?;
        let bound = Some((session, auth_gen, false));
        self.put_snapshot_signed_bytes(bound, seq, bytes::Bytes::from(body), sig).await.map(|(etag, _)| etag)
    }

    async fn put_snapshot_signed_bytes(
        &self,
        bound: Option<(u64, u64, bool)>,
        seq: i64,
        bytes: bytes::Bytes,
        sig: Option<&WriteSig>,
    ) -> Result<(String, Option<String>), Error> {
        self.put_snapshot_signed_bytes_for_log(bound, None, seq, bytes, sig).await
    }

    async fn put_snapshot_signed_bytes_for_log(
        &self,
        bound: Option<(u64, u64, bool)>,
        expected_log: Option<&str>,
        seq: i64,
        bytes: bytes::Bytes,
        sig: Option<&WriteSig>,
    ) -> Result<(String, Option<String>), Error> {
        let path = format!("{}/snapshot", self.app_path()?);
        let size = bytes.len() as u64;
        let session = bound.map(|(s, _, _)| s);
        if size <= DIRECT_MAX {
            let response = self
                .send_for(bound, Method::PUT, &format!("{path}?seq={seq}"), |r| {
                    let r = signed_by(r, sig).header(header::CONTENT_TYPE, "application/octet-stream").header(header::CONTENT_LENGTH, size);
                    let r = if let Some(log) = expected_log { r.header("sync-log", log) } else { r };
                    r.body(bytes.clone())
                })
                .await?;
            return self.written_with_log(session, response).await;
        }
        let response = self
            .send_for(bound, Method::POST, &format!("{path}/uploads?seq={seq}"), |r| {
                let r = signed_by(r, sig);
                let r = if let Some(log) = expected_log { r.header("sync-log", log) } else { r };
                r.json(&serde_json::json!({ "size": size }))
            })
            .await?;
        let begun: Begun = self.json_for(session, response, MAX_JSON).await?;
        self.store_upload(&begun.url, bytes).await?;
        self.complete_with_log_for(bound, &path, &begun.id).await
    }

    /// The log's snapshot written to [to]; `None` before there is one.
    pub async fn download_snapshot(&self, to: &Path) -> Result<Option<Snapshot>, Error> {
        // Staged beside [to] and put in its place only once its answer is
        // checked (and, with personal auth, verified): what is there stays
        // otherwise.
        let (start_session, start_gen, auth) = self.capture_session_and_auth()?;
        if auth.is_some() {
            self.receipts_for(start_gen, start_session);
        }
        let (lock, to) = self.dest_lock(to);
        let to = to.as_path();
        let _guard = lock.lock().await;
        let mut part = None;
        let mut found = None;
        let mut digest = [0u8; 32];
        let ticket = auth.as_ref().map_or(0, |_| self.observation_ticket(start_gen));
        let fetched = self
            .under_session(
                Some(start_session),
                self.fetch_with(&format!("{}/snapshot", self.app_path()?), Target::FileHashed(to, &mut part, &mut digest), None, |response| {
                    found = answered_snapshot(response);
                }),
            )
            .await?;
        if auth.is_some() {
            self.ensure_personal_gen(start_gen)?;
        }
        match fetched {
            Fetched::Missing => {
                if auth.is_none() {
                    self.ensure_unsigned_unchanged(start_session, start_gen)?;
                } else {
                    self.same_session(start_session)?;
                }
                Ok(None)
            }
            Fetched::Saved(_) => {
                let Some(snap) = found else {
                    return Err(Error::new(Kind::Invalid, "a snapshot without Sync-Log or Sync-Seq"));
                };
                let staged = part.ok_or_else(|| Error::new(Kind::Invalid, "missing staged snapshot file"))?;
                let Some(auth) = auth else {
                    self.publish_unsigned(start_session, start_gen, staged, to)?;
                    return Ok(Some(snap));
                };
                let auth_gen = start_gen;
                // One on a log a later request observed replaced is not taken.
                if !auth
                    .verify_snapshot_digest_observed(&self.app, &snap, &digest, &self.observer_at_for(auth_gen, ticket, start_session))
                    .await?
                    || !auth.ordered_observation(|| self.retain_log_commits_for(auth_gen, start_session, Some(&snap.log), ticket)).await?
                {
                    return Err(superseded_log());
                }
                self.ensure_personal_gen(auth_gen)?;
                self.publish_verified(start_session, auth_gen, staged, to)?;
                Ok(Some(snap))
            }
            Fetched::Unchanged => Err(Error::new(Kind::Invalid, "a snapshot answered 304")),
        }
    }

    pub(super) fn ensure_unsigned_unchanged(&self, start_session: u64, start_gen: u64) -> Result<(), Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        if self.session.identity() != Some(start_session) {
            return Err(Error::new(Kind::SignedOut, "session changed during download"));
        }
        if slot.generation != start_gen || (self.team.is_none() && slot.auth.is_some()) {
            return Err(Error::new(Kind::SignedOut, "personal signing auth changed during download"));
        }
        Ok(())
    }

    /// The log's snapshot and its bytes; `None` before there is one.
    pub async fn download_snapshot_bytes(&self) -> Result<Option<(Snapshot, Vec<u8>)>, Error> {
        self.download_snapshot_bytes_checked().await.map(|(found, _)| found)
    }

    /// Like [`Self::download_snapshot_bytes`], also answering whether personal
    /// auth was attached for this read (not that a signature was verified: the
    /// flag is also `true` for accepted unsigned legacy snapshots and 404
    /// responses; callers should check `snap.signed`, as `LkcLog::snapshot`
    /// does).
    pub async fn download_snapshot_bytes_checked(&self) -> Result<(Option<(Snapshot, Vec<u8>)>, bool), Error> {
        let mut body = Vec::new();
        let (session, start_gen, auth) = self.capture_session_and_auth()?;
        if auth.is_some() {
            self.receipts_for(start_gen, session);
        }
        let ticket = auth.as_ref().map_or(0, |_| self.observation_ticket(start_gen));
        let verified = auth.is_some();
        let Some(snap) = self.under_session(Some(session), self.snapshot_into(Target::Memory(&mut body))).await? else {
            if auth.is_some() {
                self.ensure_personal_gen(start_gen)?;
                self.same_session(session)?;
            } else {
                self.ensure_unsigned_unchanged(session, start_gen)?;
            }
            return Ok((None, verified));
        };
        if let Some(auth) = auth {
            let auth_gen = start_gen;
            self.ensure_personal_gen(auth_gen)?;
            let digest = *blake3::hash(&body).as_bytes();
            if !auth
                .verify_snapshot_digest_observed(&self.app, &snap, &digest, &self.observer_at_for(auth_gen, ticket, session))
                .await?
                || !auth.ordered_observation(|| self.retain_log_commits_for(auth_gen, session, Some(&snap.log), ticket)).await?
            {
                return Err(superseded_log());
            }
            self.ensure_personal_gen(auth_gen)?;
            self.same_session(session)?;
        } else {
            self.ensure_unsigned_unchanged(session, start_gen)?;
        }
        Ok((Some((snap, body)), verified))
    }

    /// Recovery-mode variant of [`Self::download_snapshot_bytes_checked`]:
    /// classifies authentication failures (`Kind::Untrusted`) as
    /// [`RecoverySnapshot::Rejected`] without mutating log observations or
    /// watermarks, while propagating network, session, and persistence errors
    /// as `Err`.
    pub async fn download_snapshot_bytes_recovering(&self) -> Result<RecoverySnapshot, Error> {
        let mut body = Vec::new();
        let (session, start_gen, auth) = self.capture_session_and_auth()?;
        if auth.is_some() {
            self.receipts_for(start_gen, session);
        }
        let ticket = auth.as_ref().map_or(0, |_| self.observation_ticket(start_gen));
        let Some(snap) = self.under_session(Some(session), self.snapshot_into(Target::Memory(&mut body))).await? else {
            if auth.is_some() {
                self.ensure_personal_gen(start_gen)?;
                self.same_session(session)?;
            } else {
                self.ensure_unsigned_unchanged(session, start_gen)?;
            }
            return Ok(RecoverySnapshot::Missing);
        };
        if let Some(auth) = auth {
            let auth_gen = start_gen;
            self.ensure_personal_gen(auth_gen)?;
            let digest = *blake3::hash(&body).as_bytes();
            match auth
                .verify_snapshot_digest_observed(&self.app, &snap, &digest, &self.observer_at_for(auth_gen, ticket, session))
                .await
            {
                Ok(true) => {
                    if !auth.ordered_observation(|| self.retain_log_commits_for(auth_gen, session, Some(&snap.log), ticket)).await? {
                        return Err(superseded_log());
                    }
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)?;
                    Ok(RecoverySnapshot::Verified { snapshot: snap, body, checked: true })
                }
                Ok(false) => Err(superseded_log()),
                Err(e) if e.kind == Kind::Untrusted => {
                    self.ensure_personal_gen(auth_gen)?;
                    self.same_session(session)?;
                    Ok(RecoverySnapshot::Rejected { log: snap.log, seq: snap.seq, reason: e.detail })
                }
                Err(e) => Err(e),
            }
        } else {
            self.ensure_unsigned_unchanged(session, start_gen)?;
            Ok(RecoverySnapshot::Verified { snapshot: snap, body, checked: false })
        }
    }

    async fn snapshot_into(&self, into: Target<'_>) -> Result<Option<Snapshot>, Error> {
        let mut found = None;
        let fetched = self
            .fetch_with(&format!("{}/snapshot", self.app_path()?), into, None, |response| {
                found = answered_snapshot(response);
            })
            .await?;
        match fetched {
            Fetched::Missing => Ok(None),
            Fetched::Saved(_) => found.map(Some).ok_or_else(|| Error::new(Kind::Invalid, "a snapshot without Sync-Log or Sync-Seq")),
            Fetched::Unchanged => Err(Error::new(Kind::Invalid, "a snapshot answered 304")),
        }
    }
}
