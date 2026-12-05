//! The app's log: appending batches and reading from a cursor.

use super::*;

impl<S: Store> SyncClient<S> {
    /// Appends [body] (an age file, up to [`BATCH_MAX`]) to the log, once per
    /// [key] (16 to 64 of `[A-Za-z0-9_-]`): a retry is answered the seq given.
    pub async fn append(&self, key: &str, body: Vec<u8>) -> Result<Appended, Error> {
        const MAX_CACHE_FLUSH_RETRIES: usize = 4;
        // Refused before anything is flushed, published or signed for it.
        appendable(key, body.len())?;
        let (session, auth_gen, auth) = self.capture_session_and_auth()?;
        let Some(auth) = auth else {
            let bound = Some((session, auth_gen, false));
            return self.append_signed_bytes(bound, key, bytes::Bytes::from(body), None).await;
        };
        // Each attempt, retries too, goes under the session and auth it began with.
        self.receipts_for(auth_gen, session);
        let bound = Some((session, auth_gen, true));
        let body = bytes::Bytes::from(body);
        let commit_key = (key.to_string(), *blake3::hash(&body).as_bytes());
        let mut expected_id = {
            let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
            (guard.generation == auth_gen)
                .then(|| guard.batches.get(&commit_key).map(|(id, _)| *id))
                .flatten()
        };
        if expected_id.is_some() {
            for _ in 0..MAX_CACHE_FLUSH_RETRIES {
                let Some(entry_id) = expected_id else { break };
                let flushed = auth.flush_pending_versions(&self.app, &self.observer_for(auth_gen, session)).await;
                match flushed {
                    Ok(()) => {
                        // A result kept for another session is not this one's.
                        self.same_session(session)?;
                        enum CacheCheck {
                            Hit(Appended),
                            Replaced(u64),
                            Gone,
                        }
                        let check = {
                            let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                            if slot.generation == auth_gen {
                                let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                if guard.generation == auth_gen && guard.session == Some(session) {
                                    match guard.batches.get(&commit_key) {
                                        Some((cur_id, appended))
                                            if *cur_id == entry_id && guard.observed_log.as_deref() == Some(appended.log.as_str()) =>
                                        {
                                            let (_, appended) = guard.batches.remove(&commit_key).expect("entry present");
                                            guard.recovered_batches.insert(commit_key.clone(), (entry_id, appended.clone()));
                                            CacheCheck::Hit(appended)
                                        }
                                        Some((cur_id, appended))
                                            if guard.observed_log.as_deref() == Some(appended.log.as_str()) =>
                                        {
                                            CacheCheck::Replaced(*cur_id)
                                        }
                                        Some((cur_id, _)) if *cur_id == entry_id => {
                                            guard.batches.remove(&commit_key);
                                            CacheCheck::Gone
                                        }
                                        None => match guard.recovered_batches.get(&commit_key) {
                                            Some((id, appended))
                                                if *id == entry_id && guard.observed_log.as_deref() == Some(appended.log.as_str()) =>
                                            {
                                                CacheCheck::Hit(appended.clone())
                                            }
                                            _ => CacheCheck::Gone,
                                        },
                                        _ => CacheCheck::Gone,
                                    }
                                } else {
                                    CacheCheck::Gone
                                }
                            } else {
                                CacheCheck::Gone
                            }
                        };
                        match check {
                            CacheCheck::Hit(appended) => return Ok(appended),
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
                                        match guard.batches.get(&commit_key) {
                                            Some((cur_id, appended))
                                                if *cur_id == entry_id && guard.observed_log.as_deref() == Some(appended.log.as_str()) =>
                                            {
                                                Some(appended.clone())
                                            }
                                            Some((cur_id, _)) if *cur_id == entry_id => {
                                                guard.batches.remove(&commit_key);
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
                            if let Some(appended) = still_valid {
                                return Err(e.with_committed(Committed::Batch(appended)));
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
        self.same_session(session)?;
        auth.ensure_published(&self.session, session, false).await?;
        self.ensure_personal_gen(auth_gen)?;
        let sig = auth.sign_batch(&self.app, key, &body).await;
        let mut ticket = self.observation_ticket(auth_gen);
        let res = match self.append_signed_bytes(bound, key, body.clone(), Some(&sig)).await {
            Err(e) if matches!(&e.kind, Kind::Refused(r) if r == "sync_signing_key") => {
                self.ensure_personal_gen(auth_gen)?;
                self.same_session(session)?;
                auth.ensure_published(&self.session, session, true).await?;
                self.ensure_personal_gen(auth_gen)?;
                let sig = auth.sign_batch(&self.app, key, &body).await;
                // Sent again: its place is now.
                ticket = self.observation_ticket(auth_gen);
                self.append_signed_bytes(bound, key, body, Some(&sig)).await?
            }
            other => other?,
        };
        // Answered on a log another observation replaced meanwhile: it stays
        // that one's, its state and binding untouched. Check the sending
        // session before recording and through the observer so an ended
        // session never updates the replacement session's state while still
        // surfacing the committed receipt to the caller.
        if self.session.identity() != Some(session) {
            return Err(Error::new(Kind::SignedOut, "session changed during append").with_committed(Committed::Batch(res)));
        }
        if let Err(e) = auth.record_batch_written(&self.app, &res.log, res.seq, &self.observer_at_for(auth_gen, ticket, session)).await {
            if e.kind == Kind::Invalid {
                let still_current = {
                    let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                    self.session
                        .with_identity(session, || {
                            if slot.generation == auth_gen && guard.generation == auth_gen && guard.session == Some(session) {
                                let id = guard.next_id();
                                guard.batches.insert(commit_key, (id, res.clone()));
                                true
                            } else {
                                false
                            }
                        })
                        .unwrap_or(false)
                };
                if !still_current {
                    return Err(Error::new(Kind::SignedOut, "session or auth changed during append").with_committed(Committed::Batch(res)));
                }
                return Err(e.with_committed(Committed::Batch(res)));
            }
            if e.kind == Kind::SignedOut {
                return Err(e.with_committed(Committed::Batch(res)));
            }
            return Err(e);
        }
        if self.session.identity() != Some(session) {
            return Err(Error::new(Kind::SignedOut, "session changed during append").with_committed(Committed::Batch(res)));
        }
        Ok(res)
    }

    /// [append], signed by its writer ([sig], no version).
    pub async fn append_signed(&self, key: &str, body: Vec<u8>, sig: Option<&WriteSig>) -> Result<Appended, Error> {
        let (session, auth_gen, _) = self.capture_session_and_auth()?;
        let bound = Some((session, auth_gen, false));
        self.append_signed_bytes(bound, key, bytes::Bytes::from(body), sig).await
    }

    async fn append_signed_bytes(
        &self,
        bound: Option<(u64, u64, bool)>,
        key: &str,
        body: bytes::Bytes,
        sig: Option<&WriteSig>,
    ) -> Result<Appended, Error> {
        appendable(key, body.len())?;
        let path = format!("{}/log", self.app_path()?);
        let response = self
            .send_for(bound, Method::POST, &path, |r| {
                signed_by(r, sig)
                    .header("idempotency-key", key)
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .header(header::CONTENT_LENGTH, body.len())
                    .body(body.clone())
            })
            .await?;
        let appended: Appended = self.json_for(bound.map(|(s, _, _)| s), response, MAX_JSON).await?;
        if !valid_log_id(&appended.log) {
            return Err(Error::new(Kind::Invalid, "a malformed log id"));
        }
        Ok(appended)
    }

    /// The log's batches after [after] of [log] (needed past 0), up to
    /// [limit] (homebase's default when `None`).
    pub async fn read_log(&self, after: i64, log: Option<&str>, limit: Option<u32>) -> Result<LogRead, Error> {
        self.read_log_checked(after, log, limit).await.map(|(read, _)| read)
    }

    /// Like [`Self::read_log`], also answering whether personal auth was
    /// attached and checked this page (not that every batch signature was
    /// verified: the flag is also `true` for pages containing accepted unsigned
    /// legacy batches below the signing floor, and `false` for 410 compaction
    /// hints; callers must inspect each [`Batch::signed`], as `LkcLog::read`
    /// does).
    pub async fn read_log_checked(&self, after: i64, log: Option<&str>, limit: Option<u32>) -> Result<(LogRead, bool), Error> {
        let mut query = format!("after={after}");
        if let Some(log) = log {
            if !valid_log_id(log) {
                return Err(Error::new(Kind::Invalid, "not a log id"));
            }
            query.push_str(&format!("&log={log}"));
        }
        if let Some(limit) = limit {
            query.push_str(&format!("&limit={limit}"));
        }
        // Sent, and answered, under the session and auth it began with.
        let (session, generation, auth) = self.capture_session_and_auth()?;
        if auth.is_some() {
            self.receipts_for(generation, session);
        }
        let ticket = auth.as_ref().map_or(0, |_| self.observation_ticket(generation));
        let bound = Some((session, generation, auth.is_some()));
        let response = self.send_for(bound, Method::GET, &format!("{}/log?{query}", self.app_path()?), |r| r).await?;
        if response.status() == StatusCode::GONE {
            // A 410 header is only an unauthenticated compaction hint; never
            // mutate log observations or drop pending recovery receipts until
            // the follow-up snapshot/page is verified, and never claim
            // `verified = true` for it.
            let compacted_log = header_non_empty(&response, "sync-log");
            if compacted_log.as_deref().is_some_and(|l| !valid_log_id(l)) {
                return Err(Error::new(Kind::Invalid, "a 410 with a malformed Sync-Log"));
            }
            let snapshot_seq = header_non_empty(&response, "sync-snapshot-seq")
                .and_then(|v| v.parse::<i64>().ok())
                .filter(|seq| *seq >= 0)
                .ok_or_else(|| Error::new(Kind::Invalid, "a 410 without a valid Sync-Snapshot-Seq"))?;
            if auth.is_some() {
                self.ensure_personal_gen(generation)?;
                self.same_session(session)?;
            } else {
                self.ensure_unsigned_unchanged(session, generation)?;
            }
            return Ok((LogRead::Compacted { log: compacted_log, snapshot_seq }, false));
        }
        let mut page: WirePage = self.json_within(response, MAX_LOG_PAGE).await?;
        page.log = answered_log(page.log)?;
        let mut batches = Vec::with_capacity(page.batches.len());
        for b in page.batches {
            let body = BASE64.decode(&b.body).map_err(|e| Error::new(Kind::Invalid, format!("batch {}: {e}", b.seq)))?;
            if blake3::hash(&body).to_hex().as_str() != b.digest {
                return Err(Error::new(Kind::Invalid, format!("batch {}: digest mismatch", b.seq)));
            }
            // Each the one after the last: none left out of what is applied.
            let expected = i64::try_from(batches.len())
                .ok()
                .and_then(|n| after.checked_add(1)?.checked_add(n))
                .ok_or_else(|| Error::new(Kind::Invalid, "batch sequence overflow"))?;
            if b.seq != expected {
                return Err(Error::new(Kind::Invalid, format!("batch {} where {expected} was due", b.seq)));
            }
            batches.push(Batch { seq: b.seq, body, epoch: b.epoch, idempotency_key: b.idempotency_key, signed: b.signed });
        }
        if let Some(auth) = &auth {
            self.ensure_personal_gen(generation)?;
            self.same_session(session)?;
            // A page sent before one that observed another log binds nothing
            // and is not taken: the log is read again from there.
            let bound_ok = auth
                .verify_batches_observed(&self.app, page.log.as_deref(), &batches, &self.observer_at_for(generation, ticket, session))
                .await?;
            self.ensure_personal_gen(generation)?;
            self.same_session(session)?;
            if !bound_ok || !auth.ordered_observation(|| self.retain_log_commits_for(generation, session, page.log.as_deref(), ticket)).await? {
                return Err(superseded_log());
            }
            // Its log read on: a batch binding not saved yet is saved now, or
            // kept for a later try; the page stands either way, unless
            // another log was observed meanwhile.
            let _ = auth.flush_pending_versions(&self.app, &self.observer_for(generation, session)).await;
            self.ensure_personal_gen(generation)?;
            self.same_session(session)?;
            if !auth.ordered_observation(|| self.retain_log_commits_for(generation, session, page.log.as_deref(), ticket)).await? {
                return Err(superseded_log());
            }
        } else {
            self.ensure_unsigned_unchanged(session, generation)?;
        }
        Ok((LogRead::Page { log: page.log, batches, head: page.head, snapshot_seq: page.snapshot_seq, more: page.more }, auth.is_some()))
    }

    /// Recovery-mode variant of [`Self::read_log_checked`]: keeps wire sequence
    /// continuity strict (`seq == expected`), classifies per-batch decoding,
    /// digest, or signature failures as [`RecoveryBatch::Rejected`], and
    /// updates personal signing watermarks only from verified signed batches.
    pub async fn read_log_recovering(&self, after: i64, log: Option<&str>, limit: Option<u32>) -> Result<(RecoveryLogRead, bool), Error> {
        let mut query = format!("after={after}");
        if let Some(log) = log {
            if !valid_log_id(log) {
                return Err(Error::new(Kind::Invalid, "not a log id"));
            }
            query.push_str(&format!("&log={log}"));
        }
        if let Some(limit) = limit {
            query.push_str(&format!("&limit={limit}"));
        }
        let (session, generation, auth) = self.capture_session_and_auth()?;
        if auth.is_some() {
            self.receipts_for(generation, session);
        }
        let ticket = auth.as_ref().map_or(0, |_| self.observation_ticket(generation));
        let bound = Some((session, generation, auth.is_some()));
        let response = self.send_for(bound, Method::GET, &format!("{}/log?{query}", self.app_path()?), |r| r).await?;
        if response.status() == StatusCode::GONE {
            let compacted_log = header_non_empty(&response, "sync-log");
            if compacted_log.as_deref().is_some_and(|l| !valid_log_id(l)) {
                return Err(Error::new(Kind::Invalid, "a 410 with a malformed Sync-Log"));
            }
            let snapshot_seq = header_non_empty(&response, "sync-snapshot-seq")
                .and_then(|v| v.parse::<i64>().ok())
                .filter(|seq| *seq >= 0)
                .ok_or_else(|| Error::new(Kind::Invalid, "a 410 without a valid Sync-Snapshot-Seq"))?;
            if auth.is_some() {
                self.ensure_personal_gen(generation)?;
                self.same_session(session)?;
            } else {
                self.ensure_unsigned_unchanged(session, generation)?;
            }
            return Ok((RecoveryLogRead::Compacted { log: compacted_log, snapshot_seq }, false));
        }
        let mut page: WirePage = self.json_within(response, MAX_LOG_PAGE).await?;
        page.log = answered_log(page.log)?;
        let mut batches = Vec::with_capacity(page.batches.len());
        for b in page.batches {
            let expected = i64::try_from(batches.len())
                .ok()
                .and_then(|n| after.checked_add(1)?.checked_add(n))
                .ok_or_else(|| Error::new(Kind::Invalid, "batch sequence overflow"))?;
            if b.seq != expected {
                return Err(Error::new(Kind::Invalid, format!("batch {} where {expected} was due", b.seq)));
            }
            let body = match BASE64.decode(&b.body) {
                Ok(body) => body,
                Err(e) => {
                    batches.push(RecoveryBatch::Rejected { seq: b.seq, reason: format!("batch {}: {e}", b.seq) });
                    continue;
                }
            };
            if blake3::hash(&body).to_hex().as_str() != b.digest {
                batches.push(RecoveryBatch::Rejected { seq: b.seq, reason: format!("batch {}: digest mismatch", b.seq) });
                continue;
            }
            batches.push(RecoveryBatch::Valid(Batch {
                seq: b.seq,
                body,
                epoch: b.epoch,
                idempotency_key: b.idempotency_key,
                signed: b.signed,
            }));
        }
        let batches = if let Some(auth) = &auth {
            self.ensure_personal_gen(generation)?;
            self.same_session(session)?;
            let (classified, bound_ok) = auth
                .verify_batches_recovering_observed(&self.app, page.log.as_deref(), batches, &self.observer_at_for(generation, ticket, session))
                .await?;
            self.ensure_personal_gen(generation)?;
            self.same_session(session)?;
            let has_accepted = classified.is_empty() || classified.iter().any(|b| matches!(b, RecoveryBatch::Valid(_)));
            if has_accepted {
                if !bound_ok || !auth.ordered_observation(|| self.retain_log_commits_for(generation, session, page.log.as_deref(), ticket)).await? {
                    return Err(superseded_log());
                }
                let _ = auth.flush_pending_versions(&self.app, &self.observer_for(generation, session)).await;
                self.ensure_personal_gen(generation)?;
                self.same_session(session)?;
                if !auth.ordered_observation(|| self.retain_log_commits_for(generation, session, page.log.as_deref(), ticket)).await? {
                    return Err(superseded_log());
                }
            } else if !bound_ok {
                return Err(superseded_log());
            }
            classified
        } else {
            self.ensure_unsigned_unchanged(session, generation)?;
            batches
        };
        Ok((
            RecoveryLogRead::Page {
                log: page.log,
                batches,
                head: page.head,
                snapshot_seq: page.snapshot_seq,
                more: page.more,
            },
            auth.is_some(),
        ))
    }
}

/// [key] an idempotency key (16 to 64 of `[A-Za-z0-9_-]`) and [len] bytes
/// up to [`BATCH_MAX`]: else a batch is not sent.
fn appendable(key: &str, len: usize) -> Result<(), Error> {
    if !(16..=64).contains(&key.len()) || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
        return Err(Error::new(Kind::Invalid, "not an idempotency key"));
    }
    if len > BATCH_MAX {
        return Err(Error::new(Kind::TooLarge, format!("{len} bytes")));
    }
    Ok(())
}
