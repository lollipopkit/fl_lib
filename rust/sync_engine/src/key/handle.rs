//! A [SyncKey]'s checks, its key-file writes, and sealing with it.

use super::*;

impl SyncKey {
    pub(super) fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(crate) fn file(&self) -> Arc<dyn KeyFile> {
        self.file.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The settling policy of the file bound now if this handle is still its
    /// remote's, reading from [file]'s store.
    pub(super) fn settles_for(&self, file: &Arc<dyn KeyFile>) -> Option<Settles> {
        if !self.registered() {
            return None;
        }
        let cur = self.file();
        (cur.store() == file.store()).then(|| Settles::of(&*cur))
    }

    /// Whether a lookup is checking it before any returned it.
    pub(super) fn in_first_lookup(&self) -> bool {
        self.lookups.load(Ordering::SeqCst) > 0 && !self.handed_out.load(Ordering::SeqCst)
    }

    /// Whether this is the handle registered for its remote.
    fn registered(&self) -> bool {
        self.ring.keys.lock().unwrap_or_else(|e| e.into_inner()).is_current(&self.id(), self)
    }

    /// [read]'s settling, held to the file bound now too: one bound since the
    /// read (another store, signed in again) settles nothing either does not.
    /// A released handle never settles other same-epoch intents as ordered,
    /// since a replacement handle on the same store may not order writes.
    pub(super) fn settles_now(&self, read: Settles) -> Settles {
        let mut settles = read.and(Settles::of(&*self.file()));
        if !self.registered() {
            settles.ordered = false;
        }
        settles
    }

    pub fn id(&self) -> String {
        self.file().id()
    }

    /// Opened with the backup password here, read again past a minute, or now
    /// with [force]. [Error::PasswordMismatch] while the password does not
    /// open the file.
    pub async fn check(&self, force: bool, create: bool) -> Result<()> {
        if force {
            self.lock().checked_at = None;
        }
        let _checking = self.checking.lock().await;
        self.check_locked(force, create).await.map(|_| ())
    }

    async fn check_locked(&self, force: bool, create: bool) -> Result<Option<(Zeroizing<String>, SecretKey)>> {
        if force {
            self.lock().checked_at = None;
        }
        let id = self.id();
        let started_gen = self.ring.recheck_gen();
        let has_pending_write = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner()).pending_writes.contains_key(&id);
        let recent = self.lock().checked_at.is_some_and(|(at, g)| at.elapsed() < RECHECK_AFTER && g == started_gen) && !has_pending_write;
        let awaiting = self.lock().awaiting_secret_key;
        let was_missing = self.ring.secret_key_missing.borrow().contains(&id);
        let was_mismatch = self.ring.mismatch.borrow().contains(&id);
        // Flush any committed remote key-file PUT whose local signing watermark
        // save previously failed, without resending the PUT, even if the
        // backup password was cleared meanwhile.
        if has_pending_write {
            self.flush_pending_write().await?;
        }
        // Once more when the password changed meanwhile: what was opened with
        // the one before is to be sealed with it.
        let mut pwd = match self.ring.password().await {
            Ok(p) => p,
            Err(Error::PasswordMissing) => {
                {
                    let mut s = self.lock();
                    s.opened = None;
                    s.checked_at = None;
                    s.refused = None;
                    s.awaiting_secret_key = false;
                }
                let table = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner());
                if table.is_current(&id, self) {
                    self.ring.said_ok(&id);
                }
                return Err(Error::PasswordMissing);
            }
            Err(e) => return Err(e),
        };
        if recent {
            if awaiting && self.ring.secret_key().await?.is_none() {
                return Err(Error::SecretKeyMissing);
            }
            if !awaiting {
                if was_missing {
                    let sk = self.ring.secret_key().await?;
                    if sk.is_none() && self.lock().refused.is_none_or(|(t, m)| m && t == cred_tag(&pwd, None)) {
                        return Err(Error::SecretKeyMissing);
                    }
                } else if was_mismatch {
                    let sk = self.ring.secret_key().await?;
                    let tag = cred_tag(&pwd, sk.as_ref());
                    if self.lock().refused == Some((tag, false)) {
                        return Err(Error::PasswordMismatch(id));
                    }
                } else if self.lock().opened.is_some() {
                    let sk = self.ring.secret_key().await?;
                    let tag = cred_tag(&pwd, sk.as_ref());
                    let cached = {
                        let s = self.lock();
                        s.opened.as_ref().is_some_and(|(_, t)| *t == tag).then_some(s.epoch)
                    };
                    if let Some(epoch) = cached {
                        let epochs = self.ring.secrets.epochs().await?;
                        self.ring.ensure_not_forgotten(&id, self.forget_gen)?;
                        let still_opened = {
                            let s = self.lock();
                            s.epoch == epoch && s.opened.as_ref().is_some_and(|(_, t)| *t == tag)
                        };
                        if still_opened
                            && self.ring.recheck_gen() == started_gen
                            && epochs.get(&id).copied().is_none_or(|floor| epoch >= floor)
                        {
                            return Ok(None);
                        }
                    }
                    let mut s = self.lock();
                    s.opened = None;
                    s.checked_at = None;
                }
            }
        }
        if self.lock().identities.is_empty() {
            let kept = self.ring.secrets.kept(id.clone()).await?;
            self.use_identities(lines(kept.as_deref(), false), false).await?;
        }
        self.lock().awaiting_secret_key = false;
        let opened_sk = loop {
            let (sk, seen) = match self.open(&pwd, create).await {
                Ok(opened) => opened,
                Err(e) => {
                    if matches!(e, Error::PasswordMismatch(_))
                        || (matches!(e, Error::SecretKeyMissing)
                            && (self.lock().awaiting_secret_key || self.ring.secret_key_missing.borrow().contains(&self.id())))
                    {
                        self.lock().checked_at = Some((Instant::now(), started_gen));
                    }
                    return Err(e);
                }
            };
            // Reconcile pending immediately for the password that just opened
            // the remote so a concurrent password change before the next loop
            // iteration never sees a stale older pending entry.
            // Only the handle registered for the remote settles, and only what
            // it still holds: one released meanwhile settles nothing and stops
            // there, its replacement's settlement standing.
            let current = || {
                if !self.registered()
                    || !self.lock().opened.as_ref().is_some_and(|(v, _)| *v == seen.version)
                {
                    return None;
                }
                let cur = self.file();
                (cur.store() == seen.read.store).then(|| Settles::of(&*cur))
            };
            if !self.ring.clear_pending_if_settled(&self.id(), self.forget_gen, &seen, &pwd, current).await? {
                if !self.registered() {
                    break sk;
                }
                continue;
            }
            let now = self.ring.password().await?;
            if *now == *pwd {
                break sk;
            }
            pwd = now;
        };
        self.lock().checked_at = Some((Instant::now(), started_gen));
        Ok(Some((pwd, opened_sk)))
    }

    /// Each committed write's watermark saved through the store it committed
    /// to; the watermark only rises, so their order does not matter.
    async fn flush_pending_write(&self) -> Result<()> {
        let id = self.id();
        let all = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner()).pending_writes.get(&id).cloned().unwrap_or_default();
        for pw in all {
            pw.file.flush_committed_write(pw.version, pw.sync_version).await?;
            self.ring.keys.lock().unwrap_or_else(|e| e.into_inner()).drop_pending_writes(&id, |cur| cur.seq == pw.seq);
        }
        Ok(())
    }

    /// Whether a new key-file write may start through this handle: its remote
    /// is not forgotten and, for an LK Cloud account, still the selected one.
    /// Recovery of an already committed write checks only the forget
    /// generation.
    fn writable_in(&self, table: &KeyTable, id: &str) -> Result<()> {
        if table.forget_gen_of(id) != self.forget_gen || self.lkc_tokens.is_some_and(|t| !table.lkc_tokens_live(id, t)) {
            return Err(Error::SignedOut);
        }
        Ok(())
    }

    pub(super) fn ensure_writable(&self, id: &str) -> Result<()> {
        self.writable_in(&self.ring.keys.lock().unwrap_or_else(|e| e.into_inner()), id)
    }

    /// Performs a conditional key-file write, separating a committed remote PUT
    /// whose local signing watermark save failed (`Ok(Some((version, Some(detail))))`)
    /// from a CAS miss (`Ok(None)` -> HTTP 412) and uncommitted transport errors.
    /// To [file], the store [if_version] was read from; `Ok(None)`, as a lost
    /// CAS, when the handle is bound to another meanwhile.
    pub(super) async fn commit_key_file(&self, file: &Arc<dyn KeyFile>, body: Vec<u8>, if_version: Option<String>) -> Result<Option<(String, Option<String>)>> {
        let id = self.id();
        let Some(admitted) = self.admit_write(&id, file)? else { return Ok(None) };
        self.put_key_file(id, admitted, body, if_version).await
    }

    /// [Self::commit_key_file] behind a pre-CAS write intent for `(epoch,
    /// pwd)`: rolled back when the write is refused before dispatch or loses
    /// its CAS, kept whenever the PUT may have reached the backend.
    pub(super) async fn commit_key_file_with_intent(
        &self,
        file: &Arc<dyn KeyFile>,
        body: Vec<u8>,
        if_version: Option<String>,
        epoch: i64,
        pwd: &str,
    ) -> Result<Option<(String, Option<String>)>> {
        let id = self.id();
        let store = file.store();
        let Some((staged, admitted)) = self
            .ring
            .stage_and_admit_write(&id, self.forget_gen, epoch, pwd, &store, || self.admit_write(&id, file))
            .await?
        else {
            return Ok(None);
        };
        let res = self.put_key_file(id.clone(), admitted, body, if_version).await;
        if matches!(res, Ok(None)) {
            let _ = self.ring.rollback_write_intent(&id, self.forget_gen, &staged).await;
        }
        res
    }

    /// Whether a write may be dispatched now to [file], the store its
    /// version was read from, with the pending writes it would supersede,
    /// those committed already to that store, so a CAS that wins there lands
    /// after them. `None` when the handle is bound to another store since;
    /// another file of the same store (a lookup meanwhile) is no change.
    fn admit_write(&self, id: &str, file: &Arc<dyn KeyFile>) -> Result<Option<Admitted>> {
        let table = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner());
        self.writable_in(&table, id)?;
        let store = file.store();
        if self.file().store() != store {
            return Ok(None);
        }
        let superseded = table.pending_writes.get(id).into_iter().flatten().filter(|pw| pw.file.store() == store).map(|pw| pw.seq).collect();
        Ok(Some(Admitted { file: file.clone(), superseded }))
    }

    /// Sent to the store [admitted] names, even when the handle is bound to
    /// another meanwhile: its pending writes are what it supersedes.
    async fn put_key_file(
        &self,
        id: String,
        admitted: Admitted,
        body: Vec<u8>,
        if_version: Option<String>,
    ) -> Result<Option<(String, Option<String>)>> {
        let Admitted { file, superseded } = admitted;
        match file.write(body.clone(), if_version.clone()).await {
            Ok(Some(version)) => {
                let forgotten = {
                    let mut table = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner());
                    if table.forget_gen_of(&id) != self.forget_gen {
                        true
                    } else {
                        // Only those admitted before are known to land before
                        // this: a later one may have landed after.
                        table.drop_pending_writes(&id, |cur| superseded.contains(&cur.seq));
                        false
                    }
                };
                if forgotten {
                    return Err(Error::SignedOut);
                }
                Ok(Some((version, None)))
            }
            Ok(None) => {
                self.ring.ensure_not_forgotten(&id, self.forget_gen)?;
                Ok(None)
            }
            Err(Error::KeyFilePersistFailed { version, sync_version, detail }) => {
                let forgotten = {
                    let mut table = self.ring.keys.lock().unwrap_or_else(|e| e.into_inner());
                    if table.forget_gen_of(&id) != self.forget_gen {
                        true
                    } else {
                        // The store's order decides: the watermark only rises,
                        // so a higher version committed to the same store
                        // covers a lower one. Others are kept beside it.
                        let same_store_covers = |cur: &PendingKeyWrite, by: Option<i64>, of: Option<i64>| {
                            cur.file.store() == file.store() && matches!((by, of), (Some(b), Some(o)) if b >= o)
                        };
                        let covered = table.pending_writes.get(&id).into_iter().flatten().any(|cur| same_store_covers(cur, cur.sync_version, sync_version));
                        if !covered {
                            table.drop_pending_writes(&id, |cur| superseded.contains(&cur.seq) || same_store_covers(cur, sync_version, cur.sync_version));
                            table.next_pending_write_seq = table.next_pending_write_seq.wrapping_add(1);
                            let seq = table.next_pending_write_seq;
                            table.pending_writes.entry(id).or_default().push(PendingKeyWrite {
                                seq,
                                file: file.clone(),
                                version: version.clone(),
                                sync_version,
                            });
                        }
                        false
                    }
                };
                let mut s = self.lock();
                s.opened = None;
                s.checked_at = None;
                drop(s);
                if forgotten {
                    return Err(Error::SignedOut);
                }
                Ok(Some((version, Some(detail))))
            }
            Err(e) => Err(e),
        }
    }

    /// Serializes candidate secret-key acquisition, durable staging, remote
    /// conditional write, and final secret-key commit across all remotes
    /// sharing `self.ring`. Returns `Ok(None)` when the remote CAS write lost
    /// so the caller should re-read and retry.
    pub(super) async fn write_with_secret_key(
        &self,
        file: &Arc<dyn KeyFile>,
        identities: &[String],
        epoch: i64,
        pwd: &str,
        if_version: Option<String>,
        settles: Settles,
    ) -> Result<Option<(String, SecretKey, Option<String>)>> {
        let mut init = self.ring.secret_key_init.lock().await;
        let id = self.id();
        self.ensure_writable(&id)?;
        let (sk, generated) = match self.ring.candidate_locked().await {
            Err(Error::SecretKeyMissing) => {
                // None may be made here: one is to be made or imported by
                // the person, and checks wait for it ([RECHECK_AFTER], or a
                // recheck) instead of opening the file again each time.
                self.lock().awaiting_secret_key = true;
                return Err(Error::SecretKeyMissing);
            }
            other => other?,
        };
        let body = self.sealed(identities, epoch, pwd, &sk)?;
        let Some((version, persist_err)) = self.commit_key_file_with_intent(file, body, if_version, epoch, pwd).await? else {
            return Ok(None);
        };
        if generated {
            init.committed_staged = Some(sk.format().to_string());
        }
        // The remote file is now committed under `(pwd, sk)` at `epoch`:
        // persist the epoch, reconcile `pending`, and clear the write intent
        // BEFORE `set_secret_key` or `set_kept`, so a later or concurrent
        // `password_changed` matches `pwd` instead of keeping a stale entry.
        if let Err(e) = self.ring.record_committed_write(&id, self.forget_gen, epoch, pwd, &file.store(), || self.settles_now(settles)).await {
            init.committed_staged = None;
            return Err(e);
        }
        if generated {
            self.ring.commit_locked(&mut init, &sk, None).await?;
        }
        Ok(Some((version, sk, persist_err)))
    }

    /// A new key in place of this one, put in the file first, so a device that
    /// meets what it seals finds it there ([refresh]). Fails, changing nothing
    /// here, when another device changed the file meanwhile.
    pub async fn rotate(&self) -> Result<()> {
        self.rotate_with_hook(|| Box::pin(async { Ok(()) })).await
    }

    #[cfg(test)]
    pub(crate) fn set_before_take_merge<F>(&self, hook: F)
    where
        F: Fn() -> BoxFuture<'static, ()> + Send + Sync + 'static,
    {
        *self.before_take_merge.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(hook));
    }

    #[cfg(test)]
    pub(crate) async fn rotate_after_check<F>(&self, hook: F) -> Result<()>
    where
        F: FnOnce() -> BoxFuture<'static, Result<()>>,
    {
        self.rotate_with_hook(hook).await
    }

    async fn rotate_with_hook<F>(&self, after_check: F) -> Result<()>
    where
        F: FnOnce() -> BoxFuture<'static, Result<()>>,
    {
        let _checking = self.checking.lock().await;
        if self.lock().rotation_unsettled {
            // The key made last time is the file's: once its watermark is
            // saved (the check saves a committed write's), it is the rotation.
            self.check_locked(true, true).await?;
            // Its identities kept too, a save of them that failed made again.
            let identities = self.lock().identities.clone();
            self.use_identities(identities, true).await?;
            self.lock().rotation_unsettled = false;
            return Ok(());
        }
        // The store the version checked is read from: a write goes there only.
        let file = self.file();
        // Seal with the exact `(pwd, sk)` that opened the version validated by
        // `check_locked`, keeping `epoch` and `pending` consistent even if a
        // concurrent password change occurs before sealing and PUT commit.
        let (pwd, sk) = self
            .check_locked(true, true)
            .await?
            .ok_or_else(|| Error::Host("rotate did not verify key credentials".into()))?;
        after_check().await?;
        let (identities, epoch, opened) = {
            let s = self.lock();
            let mut identities = vec![generate()];
            identities.extend(s.identities.iter().cloned());
            identities.truncate(HISTORY + 1);
            (identities, s.epoch, s.opened.as_ref().map(|(v, _)| v.clone()))
        };
        let (version, persist_err) = {
            let _init = self.ring.secret_key_init.lock().await;
            self.ensure_writable(&self.id())?;
            let cur_sk = self.ring.secret_key().await?;
            if cur_sk.as_ref().map(|k| k.format()) != Some(sk.format()) {
                return Err(Error::Host("the secret key changed during rotation".into()));
            }
            // The epoch floor checked and held through the PUT: no floor
            // raised meanwhile sees a rotation below it land.
            let _floor = self.ring.epochs_lock.lock().await;
            let id = self.id();
            if let Some(floor) = self.ring.secrets.epochs().await?.get(&id).copied()
                && epoch < floor
            {
                return Err(Error::Untrusted(format!("{id}: rotation below the key file epoch floor ({epoch} < {floor})")));
            }
            let Some(res) = self.commit_key_file(&file, self.sealed(&identities, epoch, &pwd, &sk)?, opened).await? else {
                return Err(Error::Host("identity.age changed meanwhile".into()));
            };
            res
        };
        {
            let mut s = self.lock();
            s.opened = None;
            s.checked_at = None;
            // Marked after every committed rotation so any local finalization
            // failure (`use_identities`, `persist_err`, or `opened_at`) leaves
            // the next `rotate()` to finalize this rotation without issuing
            // another remote PUT.
            s.rotation_unsettled = true;
        }
        self.use_identities(identities, true).await?;
        if let Some(detail) = persist_err {
            return Err(Error::Host(detail));
        }
        self.opened_at(epoch, &version, &pwd, &sk).await?;
        self.lock().rotation_unsettled = false;
        Ok(())
    }

    /// [other] first, then those kept here, at most [HISTORY] besides the
    /// newest.
    pub(super) fn merged(&self, other: Vec<String>) -> Vec<String> {
        let mut seen = std::collections::HashSet::new();
        let mine = self.lock().identities.clone();
        other.into_iter().chain(mine).filter(|i| seen.insert(i.clone())).take(HISTORY + 1).collect()
    }

    pub(super) async fn use_identities(&self, identities: Vec<String>, save: bool) -> Result<()> {
        if identities.is_empty() {
            return Ok(());
        }
        let parsed = parse_identities(&identities)?;
        let unsaved = {
            let mut s = self.lock();
            let changed = s.identities != identities;
            if changed || s.recipient.is_none() {
                s.recipient = Some(parsed[0].to_public());
            }
            s.identities = identities.clone();
            s.parsed = parsed;
            // Read from the keychain: what is held there already.
            s.unsaved = if save { s.unsaved || changed } else { s.unsaved && !changed };
            save && s.unsaved
        };
        if unsaved {
            let id = self.id();
            let _kept = self.ring.kept_lock.lock().await;
            self.ring.ensure_not_forgotten(&id, self.forget_gen)?;
            self.ring.secrets.set_kept(id, identities.join("\n")).await?;
            let mut s = self.lock();
            if s.identities == identities {
                s.unsaved = false;
            }
        }
        Ok(())
    }

    pub(super) fn sealed(&self, identities: &[String], epoch: i64, pwd: &str, sk: &SecretKey) -> Result<Vec<u8>> {
        let mut text = Zeroizing::new(format!("# {}, epoch {epoch}", self.ring.label));
        for i in identities {
            text.push('\n');
            text.push_str(i);
        }
        let derived = sk.combine_passphrase(pwd);
        seal_with_password(text.as_bytes(), &derived)
    }

    /// [Seal::open], once more after looking for a newer key when none kept
    /// here opens it (it was replaced elsewhere).
    pub async fn open_fresh(&self, sealed: &[u8]) -> Result<Vec<u8>> {
        match self.open_sealed(sealed) {
            Err(Error::Unreadable(e)) => {
                if !self.refresh().await? {
                    return Err(Error::Unreadable(e));
                }
                self.open_sealed(sealed)
            }
            other => other,
        }
    }

    fn open_sealed(&self, sealed: &[u8]) -> Result<Vec<u8>> {
        let parsed = self.lock().parsed.clone();
        open_with(sealed, &parsed)
    }
}

/// A key-file write let through [SyncKey::admit_write].
pub(super) struct Admitted {
    file: Arc<dyn KeyFile>,
    superseded: Vec<u64>,
}

impl Seal for SyncKey {
    fn seal(&self, plain: &[u8]) -> Result<Vec<u8>> {
        let recipient = self.lock().recipient.clone().ok_or_else(|| Error::Host("the sync key is not opened".into()))?;
        let encryptor = age::Encryptor::with_recipients(std::iter::once(&recipient as &dyn age::Recipient)).map_err(|e| Error::Host(e.to_string()))?;
        let mut out = Vec::with_capacity(plain.len() + 256);
        let mut w = encryptor.wrap_output(&mut out).map_err(|e| Error::Host(e.to_string()))?;
        w.write_all(plain).and_then(|_| w.finish()).map_err(|e| Error::Host(e.to_string()))?;
        Ok(out)
    }

    fn open(&self, sealed: &[u8]) -> Result<Vec<u8>> {
        self.open_sealed(sealed)
    }

    fn name_of(&self, data: &[u8]) -> String {
        let first = self.lock().identities.first().cloned().unwrap_or_default();
        fl_sync::blob_name(&first, data)
    }

    fn matches_name_of(&self, name: &str, data: &[u8]) -> bool {
        self.lock()
            .identities
            .iter()
            .any(|id| name == fl_sync::blob_name(id, data))
    }

    /// Reads the file again: whether it held keys not here.
    async fn refresh(&self) -> Result<bool> {
        let before: std::collections::HashSet<String> = self.lock().identities.iter().cloned().collect();
        self.check(true, true).await?;
        Ok(!self.lock().identities.iter().all(|i| before.contains(i)))
    }
}
