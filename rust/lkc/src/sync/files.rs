//! An app's files: reads, conditional writes, deletes and listings.

use std::fs::OpenOptions;

use tokio::task::spawn_blocking;

use super::*;

impl<S: Store> SyncClient<S> {
    /// [name]'s version, `None` when there is no such file.
    pub async fn head(&self, name: &str) -> Result<Option<String>, Error> {
        let response = self.send(Method::HEAD, &self.file_path(name)?, |r| r).await?;
        match response.status() {
            StatusCode::OK => match self.etag(&response) {
                Some(etag) => Ok(Some(etag)),
                None => Err(self.without_version_for(response.extensions().get::<SentUnder>().map(|s| s.0)).await),
            },
            StatusCode::NOT_FOUND => Ok(None),
            _ => Err(refusal(response).await),
        }
    }

    /// [name] written to [to], unless its version is [known].
    pub async fn download(&self, name: &str, to: &Path, known: Option<&str>) -> Result<Fetched, Error> {
        self.fetch_file(&self.file_path(name)?, name, to, known, None).await
    }

    /// [name]'s bytes, version and its writer's signature (when signed);
    /// `None` when there is no such file.
    pub async fn download_bytes(&self, name: &str) -> Result<Option<(Vec<u8>, String, Option<Signed>)>, Error> {
        self.download_bytes_inner(name, DownloadVerify::File).await.0
    }

    /// Write-once log blob variant of [`Self::download_bytes`]: verifies the
    /// signature without recording a per-file version watermark.
    pub async fn download_blob_bytes(&self, name: &str) -> Result<Option<(Vec<u8>, String, Option<Signed>)>, Error> {
        self.download_bytes_inner(name, DownloadVerify::BlobStrict).await.0
    }

    /// Like [`Self::download_blob_bytes`], also returning whether personal auth
    /// was attached and verified this download.
    pub async fn download_blob_bytes_checked(&self, name: &str) -> (Result<Option<(Vec<u8>, String, Option<Signed>)>, Error>, bool) {
        self.download_bytes_inner(name, DownloadVerify::BlobStrict).await
    }

    /// Like [`Self::download_blob_bytes_checked`] for a blob bound to a
    /// pre-signing reference retained by a batch or snapshot: allows an
    /// unsigned response only when [name] was never previously seen or written
    /// signed and its bytes hold [binding].
    pub async fn download_retained_blob_bytes_checked(&self, name: &str, binding: RetainedBinding<'_>) -> (Result<Option<(Vec<u8>, String, Option<Signed>)>, Error>, bool) {
        self.download_bytes_inner(name, DownloadVerify::BlobRetained(binding)).await
    }

    async fn download_bytes_inner(&self, name: &str, verify: DownloadVerify<'_>) -> (Result<Option<(Vec<u8>, String, Option<Signed>)>, Error>, bool) {
        let (session, start_gen, auth) = match self.capture_session_and_auth() {
            Ok(captured) => captured,
            Err(e) => return (Err(e), false),
        };
        let has_auth = auth.is_some();
        let res = async {
            let mut body = Vec::new();
            let mut signed = None;
            let fetched = self
                .under_session(
                    Some(session),
                    self.fetch_with(&self.file_path(name)?, Target::Memory(&mut body), None, |r| signed = Signed::of(r)),
                )
                .await?;
            match fetched {
                Fetched::Saved(etag) => {
                    if let Some(auth) = auth {
                        self.ensure_personal_gen(start_gen)?;
                        match verify {
                            DownloadVerify::File => auth.verify_file(&self.app, name, &body, signed.as_ref(), true).await?,
                            DownloadVerify::BlobStrict => auth.verify_blob(&self.app, name, &body, signed.as_ref()).await?,
                            DownloadVerify::BlobRetained(binding) => auth.verify_retained_blob(&self.app, name, &body, signed.as_ref(), binding).await?,
                        }
                        self.ensure_personal_gen(start_gen)?;
                        self.same_session(session)?;
                    } else {
                        self.ensure_unsigned_unchanged(session, start_gen)?;
                        if let DownloadVerify::BlobRetained(binding) = verify
                            && !binding.holds(&body)
                        {
                            // Unverified, so whatever it carries is unsigned.
                            return Err(Error::new(Kind::Untrusted, format!("{}/{name}: {RETAINED_MISMATCH}", self.app)));
                        }
                    }
                    Ok(Some((body, etag, signed)))
                }
                Fetched::Missing => {
                    if auth.is_some() {
                        self.ensure_personal_gen(start_gen)?;
                        self.same_session(session)?;
                    } else {
                        self.ensure_unsigned_unchanged(session, start_gen)?;
                    }
                    Ok(None)
                }
                Fetched::Unchanged => Err(Error::new(Kind::Invalid, "a file answered 304")),
            }
        }
        .await;
        (res, has_auth)
    }

    /// A kept version of [name] ([`SyncClient::versions`]) written to [to].
    pub async fn download_version(&self, name: &str, etag: &str, to: &Path) -> Result<Fetched, Error> {
        if etag.is_empty() || !etag.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Error::new(Kind::Invalid, "not a version"));
        }
        self.fetch_file(&format!("{}/versions/{etag}", self.file_path(name)?), name, to, None, Some(etag)).await
    }

    /// [from] as [name]'s new version, if [condition] still holds. Answers the
    /// new version.
    pub async fn upload(&self, name: &str, from: &Path, condition: Condition) -> Result<String, Error> {
        let session = self.call_session()?;
        let bytes = read_file(from).await?;
        self.under_session(Some(session), self.upload_bytes(name, bytes, condition)).await
    }

    /// [body] as [name]'s new version, if [condition] still holds.
    /// When personal signing is attached, signs the write and advances the
    /// monotonic file version automatically.
    pub async fn upload_bytes(&self, name: &str, body: Vec<u8>, condition: Condition) -> Result<String, Error> {
        self.upload_bytes_inner(name, body, condition, false).await.0
    }

    /// Write-once log blob upload (`Condition::Absent`): signs the write when
    /// personal signing is attached, and records blob signing without adding a
    /// per-file version watermark.
    pub async fn upload_blob_bytes(&self, name: &str, body: Vec<u8>) -> Result<String, Error> {
        self.upload_bytes_inner(name, body, Condition::Absent, true).await.0
    }

    /// Like [`Self::upload_blob_bytes`], also returning whether personal
    /// signing was attached for this upload attempt.
    pub async fn upload_blob_bytes_checked(&self, name: &str, body: Vec<u8>) -> (Result<String, Error>, bool) {
        self.upload_bytes_inner(name, body, Condition::Absent, true).await
    }

    async fn upload_bytes_inner(&self, name: &str, body: Vec<u8>, condition: Condition, write_once_blob: bool) -> (Result<String, Error>, bool) {
        const MAX_CACHE_FLUSH_RETRIES: usize = 4;
        let (session, auth_gen, auth) = match self.capture_session_and_auth() {
            Ok(captured) => captured,
            Err(e) => return (Err(e), false),
        };
        let Some(auth) = auth else {
            let res = self
                .upload_signed_bytes(
                    Origin { session, personal: PersonalOrigin::Unsigned(auth_gen) },
                    name,
                    bytes::Bytes::from(body),
                    condition,
                    None,
                )
                .await
                .map(|(etag, _)| etag);
            return (res, false);
        };
        let res = async {
            // Every attempt, recovery and publication included, goes under the
            // session the write began with.
            self.receipts_for(auth_gen, session);
            let body = bytes::Bytes::from(body);
            let mode = if write_once_blob { UploadMode::Blob } else { UploadMode::File };
            let commit_key = (name.to_string(), condition.clone(), *blake3::hash(&body).as_bytes(), mode);
            let mut expected_id = {
                let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                (guard.generation == auth_gen)
                    .then(|| guard.files.get(&commit_key).map(|(id, _, _)| *id))
                    .flatten()
            };
            if expected_id.is_some() {
                for _ in 0..MAX_CACHE_FLUSH_RETRIES {
                    let Some(entry_id) = expected_id else { break };
                    let flushed = auth.flush_pending_versions(&self.app, &self.observer_for(auth_gen, session)).await;
                    let lock = self.file_lock(name);
                    let _file_guard = lock.lock().await;
                    match flushed {
                        Ok(()) => {
                            // A result kept for another session is not this one's.
                            self.same_session(session)?;
                            enum CacheCheck {
                                Hit(String),
                                Replaced(u64),
                                Gone,
                            }
                            let check = {
                                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                                if slot.generation == auth_gen {
                                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                    if guard.generation == auth_gen && guard.session == Some(session) {
                                        match guard.files.get(&commit_key) {
                                            Some((cur_id, _, _)) if *cur_id == entry_id => {
                                                let (_, etag, _) = guard.files.remove(&commit_key).expect("entry present");
                                                guard.recovered_files.insert(commit_key.clone(), (entry_id, etag.clone()));
                                                CacheCheck::Hit(etag)
                                            }
                                            Some((cur_id, _, _)) => CacheCheck::Replaced(*cur_id),
                                            // Another retry holding it recovered it first.
                                            None => match guard.recovered_files.get(&commit_key) {
                                                Some((id, etag)) if *id == entry_id => CacheCheck::Hit(etag.clone()),
                                                _ => CacheCheck::Gone,
                                            },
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
                                        let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                        (guard.generation == auth_gen && guard.session == Some(session))
                                            .then(|| {
                                                guard.files.get(&commit_key).and_then(|(cur_id, etag, version)| {
                                                    (*cur_id == entry_id).then(|| (etag.clone(), *version))
                                                })
                                            })
                                            .flatten()
                                    } else {
                                        None
                                    }
                                };
                                if let Some((etag, version)) = still_valid {
                                    return Err(e.with_committed(Committed::File { etag, version }));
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
            let mut version = if write_once_blob { 1 } else { auth.next_file_version(&self.app, name).await? };
            let mut republished = false;
            let mut version_retried = false;
            loop {
                self.ensure_personal_gen(auth_gen)?;
                let sig = auth.sign_file(&self.app, name, version, &body).await;
                match self
                    .upload_signed_bytes(Origin { session, personal: PersonalOrigin::Signed(auth_gen) }, name, body.clone(), condition.clone(), Some(&sig))
                    .await
                {
                    Ok((etag, recovery)) => {
                        if self.session.identity() != Some(session) {
                            return Err(Error::new(Kind::SignedOut, "session changed during file write")
                                .with_committed(Committed::File { etag, version }));
                        }
                        let check = || self.same_session(session);
                        let recorded = if write_once_blob {
                            auth.record_named_blob_written_checked(&self.app, name, check).await
                        } else {
                            auth.record_file_version_checked(&self.app, name, version, check).await
                        };
                        if let Err(e) = recorded {
                            if e.kind == Kind::Invalid {
                                let still_active = {
                                    let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                                    let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                                    self.session
                                        .with_identity(session, || {
                                            if let Some(ref token) = recovery
                                                && slot.generation == auth_gen
                                                && guard.generation == auth_gen
                                                && guard.session == Some(session)
                                                && guard.file_mutations.get(name).map(|m| m.seq) == Some(token.seq)
                                            {
                                                let id = guard.next_id();
                                                guard.files.insert(commit_key, (id, etag.clone(), version));
                                            }
                                        })
                                        .is_some()
                                };
                                if !still_active {
                                    return Err(Error::new(Kind::SignedOut, "session changed during file write")
                                        .with_committed(Committed::File { etag, version }));
                                }
                                return Err(e.with_committed(Committed::File { etag, version }));
                            }
                            if e.kind == Kind::SignedOut {
                                return Err(e.with_committed(Committed::File { etag, version }));
                            }
                            return Err(e);
                        }
                        if self.session.identity() != Some(session) {
                            return Err(Error::new(Kind::SignedOut, "session changed during file write")
                                .with_committed(Committed::File { etag, version }));
                        }
                        if !write_once_blob {
                            self.note_verified(auth_gen, name, &etag, version);
                        }
                        return Ok(etag);
                    }
                    Err(e) if !version_retried && matches!(e.kind, Kind::Version(_)) => {
                        let Kind::Version(highest) = e.kind else { unreachable!() };
                        if highest < version {
                            return Err(Error::new(Kind::Untrusted, format!("server sync_version {highest} is below attempted {version}")));
                        }
                        version = highest.checked_add(1).ok_or_else(|| Error::new(Kind::Untrusted, "server sync_version overflow"))?;
                        version_retried = true;
                    }
                    Err(e) if !republished && matches!(&e.kind, Kind::Refused(r) if r == "sync_signing_key") => {
                        self.ensure_personal_gen(auth_gen)?;
                        self.same_session(session)?;
                        auth.ensure_published(&self.session, session, true).await?;
                        republished = true;
                    }
                    Err(e) => return Err(e),
                }
            }
        }
        .await;
        (res, true)
    }

    /// [upload_bytes], signed by its writer ([sig]): a team's every write is.
    pub async fn upload_signed(&self, name: &str, body: Vec<u8>, condition: Condition, sig: Option<&WriteSig>) -> Result<String, Error> {
        let (session, _, _) = self.capture_session_and_auth()?;
        self.upload_signed_bytes(Origin { session, personal: PersonalOrigin::Any }, name, bytes::Bytes::from(body), condition, sig)
            .await
            .map(|(etag, _)| etag)
    }

    pub(super) async fn upload_signed_bytes(
        &self,
        origin: Origin,
        name: &str,
        bytes: bytes::Bytes,
        condition: Condition,
        sig: Option<&WriteSig>,
    ) -> Result<(String, Option<FileRecoveryToken<'_>>), Error> {
        let Origin { session: start_session, personal } = origin;
        let track_recovery = matches!(personal, PersonalOrigin::Signed(_));
        let path = self.file_path(name)?;
        let size = bytes.len() as u64;
        if size > MAX_BYTES {
            return Err(Error::new(Kind::TooLarge, format!("{size} bytes")));
        }
        let (start_gen, start_personal_attached) = match personal {
            PersonalOrigin::Signed(expected_gen) => (expected_gen, true),
            PersonalOrigin::Unsigned(expected_gen) => (expected_gen, false),
            PersonalOrigin::Any => {
                let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                (slot.generation, self.team.is_none() && slot.auth.is_some())
            }
        };
        #[cfg(test)]
        if let Some(notify) = self.before_file_lock.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            notify.notify_one();
        }
        let lock = self.file_lock(name);
        let _file_guard = lock.lock().await;
        if self.session.identity() != Some(start_session) {
            return Err(Error::new(Kind::SignedOut, "session changed before upload"));
        }
        let (active_gen, active_personal_attached) = self.admit_personal(start_gen, start_personal_attached, "upload")?;
        let bound = Some((start_session, active_gen, active_personal_attached));
        let etag = if size <= DIRECT_MAX {
            let response = self
                .send_for(bound, Method::PUT, &path, |r| {
                    signed_by(condition_on(r, &condition), sig)
                        .header(header::CONTENT_TYPE, "application/octet-stream")
                        .header(header::CONTENT_LENGTH, size)
                        .body(bytes.clone())
                })
                .await?;
            self.written_version_for(Some(start_session), response).await?
        } else {
            let response = self
                .send_for(bound, Method::POST, &format!("{path}/uploads"), |r| {
                    signed_by(condition_on(r, &condition), sig).json(&serde_json::json!({ "size": size }))
                })
                .await?;
            let begun: Begun = self.json_for(Some(start_session), response, MAX_JSON).await?;
            if self.session.identity() != Some(start_session)
                || (active_personal_attached && self.personal_generation() != active_gen)
            {
                return Err(Error::new(Kind::SignedOut, "session changed during multipart upload"));
            }
            self.store_upload(&begun.url, bytes).await?;
            self.complete_for(bound, &path, &begun.id).await?
        };
        let recovery = if self.session.identity() == Some(start_session) {
            let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
            if slot.generation == active_gen {
                let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                let token = if guard.generation == active_gen {
                    guard.drop_file(name);
                    if track_recovery {
                        guard.next_mutation_seq = guard.next_mutation_seq.wrapping_add(1);
                        let seq = guard.next_mutation_seq;
                        let entry = guard.file_mutations.entry(name.to_string()).or_insert(FileMutationTracker { seq: 0, active: 0 });
                        entry.seq = seq;
                        entry.active += 1;
                        Some(FileRecoveryToken { pending: &self.pending_commits, name: name.to_string(), auth_gen: active_gen, seq })
                    } else {
                        guard.bump_if_tracked(name);
                        None
                    }
                } else {
                    None
                };
                drop(guard);
                self.written.lock().unwrap_or_else(|e| e.into_inner()).insert(name.to_string(), etag.clone());
                token
            } else {
                None
            }
        } else {
            None
        };
        Ok((etag, recovery))
    }

    /// [bytes] to an upload's presigned [url]: the store's own address, so no
    /// token goes there.
    pub(super) async fn store_upload(&self, url: &str, bytes: bytes::Bytes) -> Result<(), Error> {
        let put = self
            .session
            .client()
            .transfer()
            .put(url)
            .header(header::CONTENT_LENGTH, bytes.len())
            .body(bytes)
            .send()
            .await
            .map_err(|e| Error::new(Kind::Unreachable, unreachable("the store", e).detail))?;
        if !put.status().is_success() {
            return Err(Error::new(Kind::Unreachable, format!("the store: HTTP {}", put.status())));
        }
        Ok(())
    }

    /// Records an upload, asked again while the store has not seen it.
    /// Completing twice is answered alike, so a completion whose answer was
    /// lost is simply asked again.
    async fn complete_for(&self, bound: Option<(u64, u64, bool)>, path: &str, id: &str) -> Result<String, Error> {
        self.complete_with_log_for(bound, path, id).await.map(|(etag, _)| etag)
    }

    /// A write's version and the log it answers on. Written by then: a
    /// malformed log leaves the log unknown, never the write failed.
    pub(super) async fn written_with_log(&self, session: Option<u64>, response: reqwest::Response) -> Result<(String, Option<String>), Error> {
        let sync_log = header_non_empty(&response, "sync-log").filter(|l| valid_log_id(l));
        self.written_version_for(session, response).await.map(|etag| (etag, sync_log))
    }

    pub(super) async fn complete_with_log_for(&self, bound: Option<(u64, u64, bool)>, path: &str, id: &str) -> Result<(String, Option<String>), Error> {
        let mut wait = Duration::from_millis(500);
        for attempt in 0..COMPLETE_TRIES {
            let response = match self.send_for(bound, Method::POST, &format!("{path}/uploads/{id}/complete"), |r| r).await {
                Ok(r) => r,
                Err(e) if e.kind == Kind::Unreachable && attempt + 1 < COMPLETE_TRIES => {
                    tokio::time::sleep(wait).await;
                    wait = (wait * 2).min(Duration::from_secs(8));
                    continue;
                }
                Err(e) => return Err(e),
            };
            // A bare `409` is the store not showing the upload yet; one with a
            // reason (a snapshot gone stale) is a refusal.
            if response.status() == StatusCode::CONFLICT {
                if let Some(current) = stale_epoch(&response, self.epoch()) {
                    return Err(Error::new(Kind::StaleEpoch(current), "HTTP 409 team_epoch_stale"));
                }
                let highest_version = response.headers().get("x-sync-version").and_then(|v| v.to_str().ok()).and_then(|s| s.parse::<i64>().ok());
                let body = match read_limited(response, MAX_JSON).await {
                    Ok(b) => b,
                    Err(e) if e.kind == Kind::Unreachable && attempt + 1 < COMPLETE_TRIES => {
                        tokio::time::sleep(wait).await;
                        wait = (wait * 2).min(Duration::from_secs(8));
                        continue;
                    }
                    Err(e) => return Err(e),
                };
                if let Some(reason) = serde_json::from_slice::<Value>(&body).ok().and_then(|v| v["reason"].as_str().map(str::to_string)) {
                    if reason == "sync_version"
                        && let Some(highest) = highest_version
                    {
                        return Err(Error::new(Kind::Version(highest), format!("HTTP 409 sync_version {highest}")));
                    }
                    return Err(Error::new(Kind::Refused(reason.clone()), format!("HTTP 409 {reason}")));
                }
                tokio::time::sleep(wait).await;
                wait = (wait * 2).min(Duration::from_secs(8));
                continue;
            }
            match self.written_with_log(bound.map(|(s, _, _)| s), response).await {
                Ok(done) => return Ok(done),
                Err(e) if e.kind == Kind::Unreachable && attempt + 1 < COMPLETE_TRIES => {
                    tokio::time::sleep(wait).await;
                    wait = (wait * 2).min(Duration::from_secs(8));
                    continue;
                }
                Err(e) => return Err(e),
            }
        }
        Err(Error::new(Kind::Unreachable, "the store never showed the upload"))
    }

    /// The personal auth a write that began under [start_gen] goes under,
    /// once its file lock is held: refused when it was attached, detached or
    /// replaced meanwhile, so none begun unsigned is sent after signing
    /// starts and none begun signed is sent under another auth.
    fn admit_personal(&self, start_gen: u64, start_attached: bool, what: &str) -> Result<(u64, bool), Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        let now_attached = self.team.is_none() && slot.auth.is_some();
        if slot.generation != start_gen || now_attached != start_attached {
            return Err(Error::new(Kind::SignedOut, format!("personal signing auth changed before {what}")));
        }
        Ok((slot.generation, start_attached))
    }

    /// Removes [name], if [if_match] (when given) is its version. `false`
    /// when there was no such file.
    pub async fn delete(&self, name: &str, if_match: Option<&str>) -> Result<bool, Error> {
        let path = self.file_path(name)?;
        let (start_session, start_gen, auth) = self.capture_session_and_auth()?;
        let start_personal_attached = auth.is_some();
        #[cfg(test)]
        if let Some(notify) = self.before_file_lock.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            notify.notify_one();
        }
        let lock = self.file_lock(name);
        let _file_guard = lock.lock().await;
        if self.session.identity() != Some(start_session) {
            return Err(Error::new(Kind::SignedOut, "session changed before delete"));
        }
        let (active_gen, active_personal_attached) = self.admit_personal(start_gen, start_personal_attached, "delete")?;
        let response = self
            .send_for(
                Some((start_session, active_gen, active_personal_attached)),
                Method::DELETE,
                &path,
                |r| match if_match {
                    Some(etag) => r.header(header::IF_MATCH, quote(etag)),
                    None => r,
                },
            )
            .await?;
        match response.status() {
            StatusCode::NO_CONTENT | StatusCode::NOT_FOUND => {
                if self.session.identity() == Some(start_session) {
                    let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
                    if slot.generation == active_gen {
                        let mut pending = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
                        if pending.generation == active_gen {
                            pending.drop_file(name);
                            pending.verified_files.remove(name);
                            pending.bump_if_tracked(name);
                        }
                        drop(pending);
                        self.written.lock().unwrap_or_else(|e| e.into_inner()).remove(name);
                    }
                }
                Ok(response.status() == StatusCode::NO_CONTENT)
            }
            StatusCode::OK => Err(self.json_for::<Value>(Some(start_session), response, MAX_JSON).await.err().unwrap_or_else(|| Error::new(Kind::Invalid, "a delete answered 200"))),
            _ => Err(refusal(response).await),
        }
    }

    pub async fn list(&self) -> Result<Vec<File>, Error> {
        let response = self.send(Method::GET, &self.app_path()?, |r| r).await?;
        self.json(response).await
    }

    /// [name]'s kept versions, the newest first.
    pub async fn versions(&self, name: &str) -> Result<Vec<Version>, Error> {
        let response = self.send(Method::GET, &format!("{}/versions", self.file_path(name)?), |r| r).await?;
        self.json(response).await
    }

    /// [version]: the kept version asked for; `None` for the latest, held to
    /// the file's watermark. An answer of another version is refused before
    /// anything is put in [to]'s place.
    async fn fetch_file(&self, path: &str, name: &str, to: &Path, known: Option<&str>, version: Option<&str>) -> Result<Fetched, Error> {
        let enforce_monotonic = version.is_none();
        let not_asked = |fetched: &Fetched| match (fetched, version) {
            (Fetched::Saved(got), Some(want)) if got != want => {
                Err(Error::new(Kind::Untrusted, format!("{name}: version {got} answered for {want}")))
            }
            _ => Ok(()),
        };
        let (start_session, start_gen, auth) = self.capture_session_and_auth()?;
        let Some(auth) = auth else {
            // Unsigned as it began: put in place only while the same session
            // holds and no signing came since, so it never replaces what a
            // later session or verified read put there.
            let (lock, to) = self.dest_lock(to);
            let _guard = lock.lock().await;
            let mut part = None;
            let mut digest = [0u8; 32];
            let fetched = self
                .under_session(Some(start_session), self.fetch_with(path, Target::FileHashed(&to, &mut part, &mut digest), known, |_| {}))
                .await?;
            not_asked(&fetched)?;
            if let Fetched::Saved(_) = &fetched {
                let staged = part.ok_or_else(|| Error::new(Kind::Invalid, "missing staged file"))?;
                self.publish_unsigned(start_session, start_gen, staged, &to)?;
            } else {
                self.ensure_unsigned_unchanged(start_session, start_gen)?;
            }
            return Ok(fetched);
        };
        let auth_gen = start_gen;
        let (lock, to) = self.dest_lock(to);
        let to = to.as_path();
        let _guard = lock.lock().await;
        // Where a signed answer is required, a version held there stands only
        // when verified here at or above the file's watermark; otherwise the
        // file is read and verified again.
        let stands = async |etag: &str| {
            let (floor, signed_only) = auth.file_watermark(&self.app, name).await;
            !signed_only || self.verified_version(auth_gen, name, etag).is_some_and(|v| v >= floor)
        };
        let mut known = match known {
            Some(etag) if enforce_monotonic => stands(etag).await.then_some(etag),
            other => other,
        };
        let mut part = None;
        let mut signed = None;
        let mut digest = [0u8; 32];
        let fetched = loop {
            let fetched = self
                .under_session(Some(start_session), self.fetch_with(path, Target::FileHashed(to, &mut part, &mut digest), known, |r| signed = Signed::of(r)))
                .await?;
            self.ensure_personal_gen(auth_gen)?;
            // A watermark raised while it was asked (a read not under this
            // lock) leaves what is held below it: read anew.
            match (&fetched, known) {
                (Fetched::Unchanged, Some(etag)) if enforce_monotonic && !stands(etag).await => known = None,
                _ => break fetched,
            }
        };
        not_asked(&fetched)?;
        if let Fetched::Saved(etag) = &fetched {
            auth.verify_file_digest(&self.app, name, &digest, signed.as_ref(), enforce_monotonic).await?;
            self.ensure_personal_gen(auth_gen)?;
            if enforce_monotonic && let Some(version) = signed.as_ref().and_then(|s| s.version) {
                self.note_verified(auth_gen, name, etag, version);
            }
            #[cfg(test)]
            {
                let hook = self.after_verify_before_rename.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if let Some(h) = hook {
                    h().await;
                }
            }
            let staged = part.ok_or_else(|| Error::new(Kind::Invalid, "missing staged file"))?;
            if enforce_monotonic {
                // A newer version recorded since it was verified (written
                // here, or read): this one is not put in its place.
                let version = signed.as_ref().and_then(|s| s.version);
                auth.under_file_watermark(&self.app, name, |floor, signed_only| {
                    if signed_only && version.is_none_or(|v| v < floor) {
                        return Err(Error::new(Kind::Changed, format!("{name}: a newer version than the one read")));
                    }
                    self.publish_verified(start_session, auth_gen, staged, to)
                })
                .await?;
            } else {
                self.publish_verified(start_session, auth_gen, staged, to)?;
            }
        } else {
            self.ensure_personal_gen(auth_gen)?;
            self.same_session(start_session)?;
        }
        Ok(fetched)
    }

    /// Puts [staged], verified under [auth_gen], in [to]'s place. Checked and
    /// renamed under the personal slot's lock, the one `set_personal` takes
    /// (after the destination's, taken by the caller): no auth replaced
    /// meanwhile sees it published. `set_personal` is synchronous, so the
    /// slot is a std mutex and the rename (one metadata write beside the
    /// file) is made synchronously under it: neither an await nor
    /// `block_in_place` (which a current-thread runtime refuses) fits there.
    /// [staged], read with no personal auth under [start_gen], in [to]'s
    /// place while that is still so (as [Self::publish_verified]).
    pub(super) fn publish_unsigned(&self, start_session: u64, start_gen: u64, mut staged: PartGuard, to: &Path) -> Result<(), Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        let res = self
            .session
            .with_identity(start_session, || {
                if slot.generation != start_gen || (self.team.is_none() && slot.auth.is_some()) {
                    return Err(Error::new(Kind::SignedOut, "personal signing auth changed during download"));
                }
                std::fs::rename(staged.path(), to).map_err(|e| Error::new(Kind::Invalid, format!("{}: {e}", to.display())))
            })
            .unwrap_or_else(|| Err(Error::new(Kind::SignedOut, "session changed during download")));
        drop(slot);
        res?;
        staged.disarm();
        Ok(())
    }

    pub(super) fn publish_verified(&self, start_session: u64, auth_gen: u64, mut staged: PartGuard, to: &Path) -> Result<(), Error> {
        let slot = self.personal.lock().unwrap_or_else(|e| e.into_inner());
        let res = self
            .session
            .with_identity(start_session, || {
                if slot.generation != auth_gen || slot.auth.is_none() || slot.session != Some(start_session) {
                    return Err(Error::new(Kind::SignedOut, "personal signing auth changed during download"));
                }
                std::fs::rename(staged.path(), to).map_err(|e| Error::new(Kind::Invalid, format!("{}: {e}", to.display())))
            })
            .unwrap_or_else(|| Err(Error::new(Kind::SignedOut, "session changed during download")));
        drop(slot);
        res?;
        staged.disarm();
        Ok(())
    }

    /// Refuses going on under a session other than [session], the one a
    /// write began with.
    pub(super) fn same_session(&self, session: u64) -> Result<(), Error> {
        match self.session.identity() == Some(session) {
            true => Ok(()),
            false => Err(Error::new(Kind::SignedOut, "session changed during write")),
        }
    }

    /// Records [etag] as [name]'s version verified signed at [version].
    fn note_verified(&self, auth_gen: u64, name: &str, etag: &str, version: i64) {
        let mut guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
        if guard.generation == auth_gen {
            guard.verified_files.insert(name.to_string(), (etag.to_string(), version));
        }
    }

    /// The signed version [etag] was verified at as [name]'s, if it was.
    fn verified_version(&self, auth_gen: u64, name: &str, etag: &str) -> Option<i64> {
        let guard = self.pending_commits.lock().unwrap_or_else(|e| e.into_inner());
        (guard.generation == auth_gen)
            .then(|| guard.verified_files.get(name).filter(|(e, _)| e == etag).map(|(_, v)| *v))
            .flatten()
    }

    /// [fetch_file], [answered] shown homebase's answer before its body is read.
    pub(super) async fn fetch_with(&self, path: &str, into: Target<'_>, known: Option<&str>, answered: impl FnOnce(&reqwest::Response)) -> Result<Fetched, Error> {
        let response = self
            .send(Method::GET, path, |r| match known {
                Some(etag) => r.header(header::IF_NONE_MATCH, quote(etag)),
                None => r,
            })
            .await?;
        let status = response.status();
        if status == StatusCode::NOT_MODIFIED {
            // Only a version named can be unchanged.
            return match known {
                Some(_) => Ok(Fetched::Unchanged),
                None => Err(Error::new(Kind::Invalid, "a 304 to an unconditional read")),
            };
        }
        if status == StatusCode::NOT_FOUND {
            return Ok(Fetched::Missing);
        }
        if status != StatusCode::OK && status != StatusCode::FOUND {
            return Err(refusal(response).await);
        }
        let Some(etag) = self.etag(&response) else {
            return Err(self.json::<Value>(response).await.err().unwrap_or_else(|| Error::new(Kind::Invalid, "a file without its version")));
        };
        answered(&response);
        let body = if status == StatusCode::FOUND {
            let location = response
                .headers()
                .get(header::LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| Error::new(Kind::Invalid, "a redirect without Location"))?
                .to_string();
            // The store's own address: no token goes there.
            let stored = self
                .session
                .client()
                .transfer()
                .get(&location)
                .send()
                .await
                .map_err(|e| Error::new(Kind::Unreachable, unreachable("the store", e).detail))?;
            if !stored.status().is_success() {
                return Err(Error::new(Kind::Unreachable, format!("the store: HTTP {}", stored.status())));
            }
            stored
        } else {
            response
        };
        match into {
            Target::FileHashed(to, part, digest) => {
                let (file, guard) = create_part(to).await?;
                let part_path = guard.path().to_path_buf();
                *part = Some(guard);
                *digest = save_hashed(body, file, &part_path).await?;
            }
            Target::HashOnly(digest) => *digest = hash_stream(body).await?,
            Target::Memory(buffer) => *buffer = read_limited(body, MAX_READ as usize).await?,
        }
        Ok(Fetched::Saved(etag))
    }
}

/// Exclusively creates a unique temporary file in [to]'s directory and arms a
/// [`PartGuard`] only after creation succeeds.
async fn create_part(to: &Path) -> Result<(tokio::fs::File, PartGuard), Error> {
    let dir = to.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| Path::new("."));
    for _ in 0..16 {
        let mut rnd = [0u8; 8];
        getrandom::fill(&mut rnd).map_err(|e| Error::new(Kind::Invalid, format!("random temp name: {e}")))?;
        let mut suffix = String::with_capacity(16);
        for b in rnd {
            use std::fmt::Write as _;
            let _ = write!(suffix, "{b:02x}");
        }
        let path = dir.join(format!(".lkc-{suffix}.part"));
        // Its guard is made where the file is: one created after the caller
        // went (cancelled) goes with the answer nobody takes.
        let created = spawn_blocking({
            let path = path.clone();
            move || OpenOptions::new().write(true).create_new(true).open(&path).map(|file| (file, PartGuard::new(path)))
        })
        .await
        .map_err(|e| Error::new(Kind::Invalid, format!("{}: {e}", path.display())))?;
        match created {
            Ok((file, guard)) => return Ok((file.into(), guard)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(Error::new(Kind::Invalid, format!("{}: {e}", path.display()))),
        }
    }
    Err(Error::new(Kind::Invalid, format!("{}: could not allocate unique temp file", to.display())))
}

pub(super) async fn read_file(from: &Path) -> Result<Vec<u8>, Error> {
    read_file_limited(from, MAX_BYTES).await
}

pub(super) async fn read_file_limited(from: &Path, max: u64) -> Result<Vec<u8>, Error> {
    use tokio::io::AsyncReadExt as _;
    let io = |e: std::io::Error| Error::new(Kind::Invalid, format!("{}: {e}", from.display()));
    let file = tokio::fs::File::open(from).await.map_err(io)?;
    if let Ok(meta) = file.metadata().await
        && meta.is_file()
        && meta.len() > max
    {
        return Err(Error::new(Kind::TooLarge, format!("{} bytes", meta.len())));
    }
    let mut buf = Vec::new();
    file.take(max.saturating_add(1)).read_to_end(&mut buf).await.map_err(io)?;
    if buf.len() as u64 > max {
        return Err(Error::new(Kind::TooLarge, format!(">{max} bytes")));
    }
    Ok(buf)
}

pub(super) async fn read_limited(mut response: reqwest::Response, max: usize) -> Result<Vec<u8>, Error> {
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| Error::new(Kind::Unreachable, e.to_string()))? {
        body.extend_from_slice(&chunk);
        if body.len() > max {
            return Err(Error::new(Kind::Invalid, "answer too large"));
        }
    }
    Ok(body)
}

/// Removes an exclusively created temporary file on drop (error or
/// cancellation) unless disarmed after its atomic rename succeeds.
pub(super) struct PartGuard(Option<PathBuf>);

impl PartGuard {
    pub(super) fn new(path: PathBuf) -> Self {
        Self(Some(path))
    }

    pub(super) fn path(&self) -> &Path {
        self.0.as_deref().expect("part guard armed")
    }

    pub(super) fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for PartGuard {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// Streams [response]'s body into an already-created [file] at [part] and
/// returns its blake3 digest.
async fn save_hashed(response: reqwest::Response, mut file: tokio::fs::File, part: &Path) -> Result<[u8; 32], Error> {
    let io = |e: std::io::Error| Error::new(Kind::Invalid, format!("{}: {e}", part.display()));
    let mut stream = response.bytes_stream();
    let mut hasher = blake3::Hasher::new();
    let mut written = 0u64;
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| Error::new(Kind::Unreachable, e.to_string()))?;
        written += chunk.len() as u64;
        if written > MAX_READ {
            return Err(Error::new(Kind::TooLarge, "the file outgrew homebase's limit"));
        }
        hasher.update(&chunk);
        file.write_all(&chunk).await.map_err(io)?;
    }
    file.flush().await.map_err(io)?;
    Ok(*hasher.finalize().as_bytes())
}

async fn hash_stream(response: reqwest::Response) -> Result<[u8; 32], Error> {
    let mut stream = response.bytes_stream();
    let mut hasher = blake3::Hasher::new();
    let mut read_bytes = 0u64;
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| Error::new(Kind::Unreachable, e.to_string()))?;
        read_bytes += chunk.len() as u64;
        if read_bytes > MAX_READ {
            return Err(Error::new(Kind::TooLarge, "the file outgrew homebase's limit"));
        }
        hasher.update(&chunk);
    }
    Ok(*hasher.finalize().as_bytes())
}
