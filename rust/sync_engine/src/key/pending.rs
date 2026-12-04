//! Write intents and pending passwords: what a key-file write that may have
//! landed leaves behind, and when a read settles it.

use super::*;
use serde_json::Value;

#[derive(Clone, PartialEq, Eq)]
pub(super) struct WriteIntent {
    pub(super) epoch: i64,
    pub(super) pwd: String,
    /// Originating [`KeyFile::store`] identity; `None` only for legacy intents
    /// persisted before store scoping was added.
    // TODO(migration): require `store` once pre-store-scoped intents are gone.
    pub(super) store: Option<String>,
}

impl WriteIntent {
    fn json(&self) -> Value {
        match &self.store {
            Some(store) => serde_json::json!({ "epoch": self.epoch, "pwd": self.pwd, "store": store }),
            None => serde_json::json!({ "epoch": self.epoch, "pwd": self.pwd }),
        }
    }

    pub(super) fn of(v: &Value) -> Option<Self> {
        let epoch = v["epoch"].as_i64()?;
        let pwd = v["pwd"].as_str()?.to_string();
        let store = v.get("store").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_string);
        (!pwd.is_empty()).then_some(Self { epoch, pwd, store })
    }

    pub(super) fn is(&self, epoch: i64, pwd: &str) -> bool {
        self.epoch == epoch && self.pwd == pwd
    }

    /// Process-salted digest of `(epoch, pwd, store)`, which stands for it in memory.
    pub(super) fn tag(&self) -> [u8; 32] {
        let mut h = blake3::Hasher::new_keyed(process_salt());
        h.update(&self.epoch.to_be_bytes());
        h.update(&(self.pwd.len() as u64).to_be_bytes());
        h.update(self.pwd.as_bytes());
        if let Some(store) = &self.store {
            h.update(&[1]);
            h.update(store.as_bytes());
        } else {
            h.update(&[0]);
        }
        *h.finalize().as_bytes()
    }

    /// The unresolved attempts on [id], oldest first.
    pub(super) fn all_of(pending: &HashMap<String, String>, id: &str) -> Vec<Self> {
        pending
            .get(&write_intent_key(id))
            .and_then(|raw| serde_json::from_str::<Vec<Value>>(raw).ok())
            .map(|list| list.iter().filter_map(Self::of).collect())
            .unwrap_or_default()
    }

    /// Stores [intents] as [id]'s, answering whether `pending` changed.
    fn put_all(pending: &mut HashMap<String, String>, id: &str, intents: &[Self]) -> bool {
        let key = write_intent_key(id);
        let next = (!intents.is_empty()).then(|| Value::from(intents.iter().map(Self::json).collect::<Vec<_>>()).to_string());
        if pending.get(&key) == next.as_ref() {
            return false;
        }
        match next {
            Some(raw) => pending.insert(key, raw),
            None => pending.remove(&key),
        };
        true
    }
}

/// A write intent as staged by one attempt: [added] when that attempt put it
/// there (an equal one from an earlier attempt that may have committed stays
/// that one's). Attempts on one ring are serialized by `secret_key_init`.
pub(super) struct StagedIntent {
    pub(super) intent: WriteIntent,
    added: bool,
}

/// The secret key an external account-key intent protects, whatever its
/// provenance.
pub(super) fn external_intent_secret_key(raw: &str) -> Option<String> {
    let v: Value = serde_json::from_str(raw).ok()?;
    Some(SecretKey::parse(v["pwd"].as_str()?).ok()?.format().to_string())
}

/// An external account-key intent: records carrying explicit provenance
/// (`owners`/`unowned`) keep their owner set; legacy records omitting both
/// fields (`{"epoch":0,"pwd":"..."}`) decode as `unowned: true` so no
/// arbitrary account can clear or overwrite them.
pub(super) fn decode_external_intent(raw: &str) -> Option<RecoveredExternal> {
    let v: Value = serde_json::from_str(raw).ok()?;
    let _epoch = v["epoch"].as_i64()?;
    let key = SecretKey::parse(v["pwd"].as_str()?).ok()?.format().to_string();
    if v.get("owners").is_none() && v.get("unowned").is_none() {
        return Some(RecoveredExternal { key, owners: BTreeSet::new(), unowned: true });
    }
    let owners: BTreeSet<String> = v
        .get("owners")?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    let unowned = v.get("unowned").and_then(Value::as_bool).unwrap_or(false);
    let rec = RecoveredExternal { key, owners, unowned };
    (!rec.is_empty()).then_some(rec)
}

pub(super) fn encode_external_intent(rec: &RecoveredExternal) -> String {
    serde_json::json!({ "epoch": 0, "pwd": rec.key, "owners": rec.owners, "unowned": rec.unowned }).to_string()
}

/// What one open verified there: the file's version and the epoch it holds,
/// by the [read] it came from.
pub(super) struct Seen {
    pub(super) epoch: i64,
    pub(super) version: String,
    pub(super) read: Read,
}

/// How a verified file settles the write attempts on its store.
#[derive(Clone, Copy)]
pub(super) struct Settles {
    /// [KeyFile::orders_writes].
    pub(super) ordered: bool,
    /// [KeyFile::settle_window].
    pub(super) window: Duration,
}

impl Settles {
    pub(super) fn of(file: &dyn KeyFile) -> Self {
        Self { ordered: file.orders_writes(), window: file.settle_window() }
    }

    /// What settles under both: ordered only where both are, the longer window.
    pub(super) fn and(self, other: Self) -> Self {
        Self { ordered: self.ordered && other.ordered, window: self.window.max(other.window) }
    }
}

/// One read of a key file: when it began, which store it read from, and how
/// the file read settles attempts (taken with it, so a file bound since
/// changes none of them).
#[derive(Clone)]
pub(super) struct Read {
    pub(super) began: MonoInstant,
    pub(super) store: String,
    pub(super) settles: Settles,
}

impl Read {
    pub(super) fn of(file: &dyn KeyFile) -> Self {
        Self { began: MonoInstant::now(), store: file.store(), settles: Settles::of(file) }
    }

    pub(super) fn seen(self, epoch: i64, version: String) -> Seen {
        Seen { epoch, version, read: self }
    }
}

/// A write verified on the remote: at [epoch] under [pwd], on [store] that
/// [settles] attempts so; by a read that began at [read], or (None) by that
/// write's own acknowledgement, which settles no other attempt by its window.
#[derive(Clone, Copy)]
struct Settled<'a> {
    epoch: i64,
    pwd: &'a str,
    store: &'a str,
    read: Option<MonoInstant>,
    settles: Settles,
}

#[derive(Default)]
pub(super) struct PendingState {
    /// Previous passwords announced via [`KeyRing::password_changed`] per
    /// remote that have not yet been superseded by a newer password opening or
    /// committing the remote, preventing reconciliation from dropping an
    /// outstanding notification sent before the stored password updates.
    pub(super) notified: HashMap<String, Vec<String>>,
    /// When each write intent's latest attempt was dispatched by this
    /// process, or, for one left by an earlier process, when this one first
    /// met it. Keyed by remote and [WriteIntent::tag], no password kept. Only
    /// a process that runs a window past meeting one settles it so; one never
    /// held still goes once a verified epoch floor passes it, and an attempt
    /// staged again adds none.
    pub(super) since: HashMap<(String, [u8; 32]), MonoInstant>,
}

impl PendingState {
    fn since_key(id: &str, intent: &WriteIntent) -> (String, [u8; 32]) {
        (id.to_string(), intent.tag())
    }

    /// Whether [intent]'s attempt was over before a read that began at
    /// [began] and does not hold it.
    fn over_by(&mut self, id: &str, intent: &WriteIntent, began: MonoInstant, window: Duration) -> bool {
        let since = *self.since.entry(Self::since_key(id, intent)).or_insert_with(MonoInstant::now);
        since.checked_add(window).is_some_and(|end| end <= began)
    }

    /// Keeps the dispatch times of [id]'s [intents] only.
    fn keep_since(&mut self, id: &str, intents: &[WriteIntent]) {
        let tags: Vec<_> = intents.iter().map(WriteIntent::tag).collect();
        self.since.retain(|(of, tag), _| of != id || tags.contains(tag));
    }
}

impl RingInner {
    pub(super) fn ensure_not_forgotten(&self, id: &str, expected_forget_gen: u64) -> Result<()> {
        let table = self.keys.lock().unwrap_or_else(|e| e.into_inner());
        if table.forget_gen_of(id) != expected_forget_gen {
            return Err(Error::SignedOut);
        }
        Ok(())
    }

    pub(super) async fn set_epoch_2fa(&self, id: &str, expected_forget_gen: u64, epoch: i64) -> Result<()> {
        validate_remote_id(id)?;
        let _guard = self.epochs_lock.lock().await;
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        let mut all = self.secrets.epochs().await?;
        if let Some(floor) = all.get(id).copied()
            && epoch < floor
        {
            return Err(Error::Untrusted(format!("{id}: key file epoch rollback ({epoch} < {floor})")));
        }
        let prev_floor = all.get(id).copied();
        let marker = two_fa_key(id);
        if prev_floor == Some(epoch) && all.get(&marker).copied() == Some(1) {
            return Ok(());
        }
        all.insert(id.to_string(), epoch);
        all.insert(marker, 1);
        self.secrets.set_epochs(all).await?;
        // Invalidate cached open/recheck shortcuts whenever the verified floor
        // advances past what the registered handle cached.
        if prev_floor.is_none_or(|f| epoch > f) {
            let handle = self.keys.lock().unwrap_or_else(|e| e.into_inner()).keys.get(id).cloned();
            if let Some(h) = handle {
                let mut s = h.lock();
                if s.epoch < epoch {
                    s.opened = None;
                    s.checked_at = None;
                }
            }
        }
        Ok(())
    }

    pub(super) async fn clear_epoch(&self, id: &str) -> Result<()> {
        validate_remote_id(id)?;
        let _guard = self.epochs_lock.lock().await;
        let mut all = self.secrets.epochs().await?;
        let removed_epoch = all.remove(id).is_some();
        let removed_marker = all.remove(&two_fa_key(id)).is_some();
        if !removed_epoch && !removed_marker {
            return Ok(());
        }
        self.secrets.set_epochs(all).await
    }

    pub(super) async fn clear_all_pending(&self, id: &str) -> Result<()> {
        let mut st = self.pending_lock.lock().await;
        let mut all = self.secrets.pending().await?;
        let removed_pwd = all.remove(id).is_some();
        let removed_intent = all.remove(&write_intent_key(id)).is_some();
        if removed_pwd || removed_intent {
            self.secrets.set_pending(all).await?;
        }
        st.notified.remove(id);
        st.keep_since(id, &[]);
        Ok(())
    }

    /// Once [read] found a file that neither this password nor any write
    /// intent's opens: drops `pending[id]`, and the intents dispatched longer than the settle
    /// window before it began, which never took effect there. A more recent
    /// one stays: it may still land.
    /// [tested] is the pending password the read was tried with: one set
    /// since (`password_changed`) stays, and its notice.
    pub(super) async fn refused_password_for(
        &self,
        id: &str,
        expected_forget_gen: u64,
        tested: Option<&str>,
        read: Read,
        current: impl Fn() -> Option<Settles>,
    ) -> Result<()> {
        self.settle_unheld(id, expected_forget_gen, read, Some(tested), current).await
    }

    /// Once [read] found no file on a store that orders its writes, so none
    /// may only not have arrived: the intents dispatched longer than the settle window before it
    /// began never landed. `pending[id]` stays: a device may still put a file
    /// there sealed under it.
    pub(super) async fn absent_for(
        &self,
        id: &str,
        expected_forget_gen: u64,
        read: Read,
        current: impl Fn() -> Option<Settles>,
    ) -> Result<()> {
        self.settle_unheld(id, expected_forget_gen, read, None, current).await
    }

    /// Settles nothing unless [current] says, under the pending lock, that
    /// the handle that read and the store it read from still stand: one
    /// replaced meanwhile leaves its replacement's pending state alone.
    /// [refused]: `Some` with the pending password a refusal tested.
    async fn settle_unheld(
        &self,
        id: &str,
        expected_forget_gen: u64,
        read: Read,
        refused: Option<Option<&str>>,
        current: impl Fn() -> Option<Settles>,
    ) -> Result<()> {
        let mut st = self.pending_lock.lock().await;
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        let Some(cur_settles) = current() else {
            return Ok(());
        };
        let settles = read.settles.and(cur_settles);
        if refused.is_none() && !settles.ordered {
            return Ok(());
        }
        let mut all = self.secrets.pending().await?;
        let tested = refused.flatten();
        let removed_pwd = tested.is_some() && all.get(id).map(String::as_str) == tested && all.remove(id).is_some();
        let mut intents = WriteIntent::all_of(&all, id);
        intents.retain(|i| {
            let same_store = i.store.as_deref().is_none_or(|s| s == read.store);
            !(same_store && st.over_by(id, i, read.began, settles.window))
        });
        if WriteIntent::put_all(&mut all, id, &intents) || removed_pwd {
            self.secrets.set_pending(all).await?;
        }
        st.keep_since(id, &intents);
        if let Some(tested) = tested
            && let Some(list) = st.notified.get_mut(id)
        {
            list.retain(|p| p != tested);
            if list.is_empty() {
                st.notified.remove(id);
            }
        }
        Ok(())
    }

    /// Atomically stages the pre-CAS write intent for one attempt on [id]
    /// targeting [store] and runs [admit] under a single `pending_lock` hold,
    /// so no concurrent settlement can drop the persisted intent before the
    /// write is admitted and dispatched.
    pub(super) async fn stage_and_admit_write<T>(
        &self,
        id: &str,
        expected_forget_gen: u64,
        epoch: i64,
        pwd: &str,
        store: &str,
        admit: impl Fn() -> Result<Option<T>>,
    ) -> Result<Option<(StagedIntent, T)>> {
        let mut st = self.pending_lock.lock().await;
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        if admit()?.is_none() {
            return Ok(None);
        }
        let mut all = self.secrets.pending().await?;
        let intent = WriteIntent { epoch, pwd: pwd.to_string(), store: Some(store.to_string()) };
        let mut intents = WriteIntent::all_of(&all, id);
        let added = !intents.contains(&intent);
        if added {
            intents.push(intent.clone());
            WriteIntent::put_all(&mut all, id, &intents);
            self.secrets.set_pending(all).await?;
        }
        // Final admission check while STILL holding `pending_lock` with zero
        // further `.await`s before returning to dispatch the PUT: no concurrent
        // settlement can drop the persisted intent in between.
        let admitted = match admit() {
            Ok(Some(admitted)) => admitted,
            Ok(None) => {
                if added {
                    let _ = self.rollback_write_intent_locked(&mut st, id, expected_forget_gen, &intent).await;
                }
                return Ok(None);
            }
            Err(e) => {
                if added {
                    let _ = self.rollback_write_intent_locked(&mut st, id, expected_forget_gen, &intent).await;
                }
                return Err(e);
            }
        };
        st.since.insert(PendingState::since_key(id, &intent), MonoInstant::now());
        Ok(Some((StagedIntent { intent, added }, admitted)))
    }

    async fn rollback_write_intent_locked(
        &self,
        st: &mut PendingState,
        id: &str,
        expected_forget_gen: u64,
        intent: &WriteIntent,
    ) -> Result<()> {
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        let mut all = self.secrets.pending().await?;
        let mut intents = WriteIntent::all_of(&all, id);
        let Some(at) = intents.iter().position(|i| i == intent) else {
            return Ok(());
        };
        intents.remove(at);
        WriteIntent::put_all(&mut all, id, &intents);
        self.secrets.set_pending(all).await?;
        st.keep_since(id, &intents);
        Ok(())
    }

    /// Removes [staged]'s intent when that attempt added it and its write is
    /// known not to have committed; every other attempt's stays.
    pub(super) async fn rollback_write_intent(&self, id: &str, expected_forget_gen: u64, staged: &StagedIntent) -> Result<()> {
        if !staged.added {
            return Ok(());
        }
        let mut st = self.pending_lock.lock().await;
        self.rollback_write_intent_locked(&mut st, id, expected_forget_gen, &staged.intent).await
    }

    /// Settles `pending[id]` for the remote [settled] verified at its epoch
    /// under its password, that epoch already durable. That write's
    /// own intent goes, and those below the verified epoch floor, which
    /// recovery never matches again (it takes an intent's epoch only at or
    /// above it). On a store that orders its writes, every other attempt at
    /// that epoch lost its condition and goes too. Any other attempt goes once
    /// dispatched longer than the store's settle window before the read that
    /// verified the file without it began; until then it may still land.
    async fn reconcile_pending_locked(
        &self,
        st: &mut PendingState,
        id: &str,
        settled: Settled<'_>,
        preserve_same_pending: bool,
    ) -> Result<()> {
        let Settled { epoch: settled_epoch, pwd: settled_pwd, store: settled_store, read, settles } = settled;
        let floor = self.secrets.epochs().await?.get(id).copied();
        let stale_epoch = floor.is_some_and(|f| settled_epoch < f);
        let mut all = self.secrets.pending().await?;
        let current = self.secrets.password().await?;
        let notified = st.notified.get(id).is_some_and(|v| v.iter().any(|p| p == settled_pwd));
        let next = if stale_epoch {
            // A higher epoch has already settled: never overwrite its pending
            // credential with an older epoch's password.
            all.get(id).cloned()
        } else {
            match current.as_deref().filter(|p| !p.is_empty()) {
                Some(cur) if cur != settled_pwd => Some(settled_pwd.to_string()),
                _ if notified || (preserve_same_pending && all.get(id).map(String::as_str) == Some(settled_pwd)) => {
                    Some(settled_pwd.to_string())
                }
                _ => None,
            }
        };
        let mut intents = WriteIntent::all_of(&all, id);
        intents.retain(|i| {
            // Ordered-store epoch settlement and read-window settlement apply
            // only to intents targeting the same store (or legacy intents with
            // no recorded store) so a read/write on one store never drops
            // another store's unresolved intents.
            let same_store = i.store.as_deref().is_none_or(|s| s == settled_store);
            !(same_store && i.is(settled_epoch, settled_pwd))
                && !(same_store && settles.ordered && i.epoch == settled_epoch)
                && floor.is_none_or(|f| i.epoch >= f)
                && (stale_epoch || read.is_none_or(|began| !(same_store && st.over_by(id, i, began, settles.window))))
        });
        let removed_intent = WriteIntent::put_all(&mut all, id, &intents);
        let pwd_changed = all.get(id) != next.as_ref();
        if removed_intent || pwd_changed {
            match &next {
                Some(p) => all.insert(id.to_string(), p.clone()),
                None => all.remove(id),
            };
            self.secrets.set_pending(all).await?;
        }
        st.keep_since(id, &intents);
        if !stale_epoch {
            match next {
                Some(_) => {
                    if let Some(list) = st.notified.get_mut(id) {
                        list.retain(|p| p == settled_pwd);
                        if list.is_empty() {
                            st.notified.remove(id);
                        }
                    }
                }
                None => {
                    st.notified.remove(id);
                }
            }
        }
        Ok(())
    }

    /// Records that [id]'s remote key file committed at [epoch] sealed under
    /// `(committed_pwd, sk)`, persisting the 2FA epoch and reconciling
    /// `pending[id]` + clearing the pre-CAS write intent atomically under
    /// `pending_lock`, without losing a concurrent `password_changed`.
    pub(super) async fn record_committed_write(
        &self,
        id: &str,
        expected_forget_gen: u64,
        epoch: i64,
        committed_pwd: &str,
        store: &str,
        settles: impl Fn() -> Settles,
    ) -> Result<()> {
        let mut st = self.pending_lock.lock().await;
        self.set_epoch_2fa(id, expected_forget_gen, epoch).await?;
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        let settled = Settled { epoch, pwd: committed_pwd, store, read: None, settles: settles() };
        self.reconcile_pending_locked(&mut st, id, settled, true).await
    }

    /// Settles what [seen] resolved after [id] opened cleanly under
    /// [opened_pwd] (its epoch durable), unless a `password_changed`
    /// notification for [opened_pwd] or a newer stored password is already
    /// outstanding. Nothing goes, answering false, when [current] says [seen]
    /// was superseded meanwhile: the caller opens again.
    pub(super) async fn clear_pending_if_settled(
        &self,
        id: &str,
        expected_forget_gen: u64,
        seen: &Seen,
        opened_pwd: &str,
        current: impl Fn() -> Option<Settles>,
    ) -> Result<bool> {
        let mut st = self.pending_lock.lock().await;
        self.ensure_not_forgotten(id, expected_forget_gen)?;
        let Some(cur_settles) = current() else {
            return Ok(false);
        };
        if let Some(floor) = self.secrets.epochs().await?.get(id).copied()
            && seen.epoch < floor
        {
            return Ok(false);
        }
        let settled = Settled {
            epoch: seen.epoch,
            pwd: opened_pwd,
            store: &seen.read.store,
            read: Some(seen.read.began),
            settles: seen.read.settles.and(cur_settles),
        };
        self.reconcile_pending_locked(&mut st, id, settled, false).await?;
        Ok(true)
    }
}

impl KeyRing {
    /// When the attempt behind [id]'s write intent `(epoch, pwd)` starts its
    /// settle window.
    /// A refusal of [id]'s file, read now from an ordered store, that tried
    /// [tested].
    #[cfg(test)]
    pub(crate) async fn refused_for_test(&self, id: &str, tested: Option<&str>) -> Result<()> {
        let forget_gen = self.0.keys.lock().unwrap_or_else(|e| e.into_inner()).forget_gen_of(id);
        let settles = Settles { ordered: true, window: SETTLE_WINDOW };
        let read = Read { began: MonoInstant::now(), store: id.to_string(), settles };
        self.0.refused_password_for(id, forget_gen, tested, read, || Some(settles)).await
    }

    #[cfg(test)]
    pub(crate) async fn intent_since(&self, id: &str, epoch: i64, pwd: &str) -> Option<MonoInstant> {
        let intent = WriteIntent { epoch, pwd: pwd.to_string(), store: Some(id.to_string()) };
        self.0.pending_lock.lock().await.since.get(&PendingState::since_key(id, &intent)).copied()
    }

}
