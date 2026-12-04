//! Signed personal LK Cloud sync: reuses the user's [`AccountKey`] Ed25519
//! signing key so a compromised homebase cannot forge writes, strip
//! signatures or roll a file back to an older version.
//!
//! Log batches and snapshots need no replay or rollback watermark: every op
//! in them carries its HLC inside the signed body and is applied only where
//! it wins, so a batch or snapshot sent again (or an older one) changes
//! nothing a newer op set. Homebase may make a log anew from seq 1 (a lapsed
//! plan's sync removed); nothing here depends on its seqs going on.

use std::collections::{BTreeMap, BTreeSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex as AsyncMutex, RwLock};

use crate::session::{Session, Store};
use crate::sync::{Batch, Error, Kind, RecoveryBatch, Signed, Snapshot, WriteSig};
use crate::team::crypto::{self, KEY_LEN};
use crate::team::identity::AccountKey;
use crate::team::{TeamClient, TeamError};

mod verify;
mod versions;

const VERSIONS_FORMAT: u32 = 2;
/// The sync key file, signed though not an app file.
const KEY_FILE: &str = "identity.age";
/// Legacy v1 log-blob prefix, used ONLY when migrating v1 persisted JSON.
// TODO(migration): remove once v1 personal versions JSON is no longer present.
const LEGACY_BLOB_PREFIX: &str = "op-";
/// How long after reading the account key file it is not read again for a
/// signature this key does not know.
const KEY_REFRESH_EVERY: Duration = Duration::from_secs(30);

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Persists [`PersonalVersions`] JSON locally before any accepted write or
/// verified read advances what it records.
pub trait VersionKeeper: Send + Sync + 'static {
    fn save(&self, json: String) -> BoxFuture<'_, Result<(), String>>;
}

/// The account key as its file holds it now, read again when another device
/// may have rotated it; `None` when it cannot be read.
pub trait KeySource: Send + Sync + 'static {
    fn fetch(&self) -> BoxFuture<'_, Option<AccountKey>>;
}

/// Live log observations a snapshot's log binding is ordered against, called
/// synchronously while the versions lock is held.
pub trait LogObserver {
    /// Records [log] as the one observed; `false` when a different log already is.
    fn commit(&self, log: &str) -> Result<bool, Error>;
    /// Whether [log] is still the one observed.
    fn confirm(&self, log: &str) -> Result<bool, Error>;
    /// Whether [log] has not been superseded by another log observation (nor
    /// by a newer observation when ordered by ticket), without recording [log]
    /// as observed.
    fn allows(&self, log: &str) -> Result<bool, Error> {
        self.confirm(log)
    }
    /// Verifies that the observer's auth/session context is still active
    /// without recording any observation.
    fn check(&self) -> Result<(), Error> {
        Ok(())
    }
    /// Whether [Self::commit] places [log] by when its request was sent, so
    /// an observation made before it supersedes nothing by itself.
    fn ordered(&self) -> bool {
        false
    }
}

/// What this device has seen signed in one personal LK Cloud account, kept
/// on-device: what an unsigned answer is refused for, and each file's
/// highest version.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PersonalVersions {
    v: u32,
    /// Highest verified or written version per `"{app}/{name}"`, of app files
    /// and the sync key file; 0 for one seen signed only in its history.
    files: BTreeMap<String, i64>,
    /// Apps an app file (not the sync key file, not a log blob) was seen or
    /// written signed in: an unsigned answer for any of their files is
    /// refused.
    signed_apps: BTreeSet<String>,
    /// Apps a log blob was seen or written signed in.
    signed_blobs: BTreeSet<String>,
    /// Lowest log seq a signed batch or snapshot was seen or written at, per
    /// app: unsigned ones at or past it are refused, legacy ones before it
    /// stay readable during migration, in that log only.
    signed_log_from: BTreeMap<String, i64>,
    /// The log [signed_log_from] counts in, per app: a log made anew after
    /// signing began holds no unsigned batch.
    signed_log_ids: BTreeMap<String, String>,
    /// Apps a signed snapshot was seen or written in.
    signed_snapshots: BTreeSet<String>,
}

/// [`PersonalVersions`] as stored, also as earlier builds wrote it.
#[derive(Deserialize)]
struct Stored {
    v: u32,
    #[serde(default)]
    files: BTreeMap<String, i64>,
    #[serde(default)]
    signed_apps: BTreeSet<String>,
    #[serde(default)]
    signed_blobs: BTreeSet<String>,
    #[serde(default)]
    signed_log_from: BTreeMap<String, i64>,
    #[serde(default)]
    signed_snapshots: BTreeSet<String>,
    #[serde(default)]
    signed_log_ids: BTreeMap<String, String>,
    /// Log bindings saved before their log was confirmed observed: each the
    /// one it replaced, taken back on load.
    #[serde(default)]
    staged: BTreeMap<String, StagedBinding>,
    // TODO(migration): remove the fields below once devices have saved their
    // versions again (each save drops them).
    #[serde(default)]
    signed_files: BTreeSet<String>,
    #[serde(default)]
    signed_logs: BTreeSet<String>,
    #[serde(default)]
    snapshots: BTreeMap<String, i64>,
}

/// An app's log binding as it was before a staged save replaced it.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct StagedBinding {
    log: Option<String>,
    from: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Refresh {
    Rotated,
    Unchanged,
    /// Read too recently, or could not be.
    NotRead,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LegacyOpKind {
    Blob,
    Mutable,
}

/// Classifies a v1 `op-*` entry where v1 did not distinguish write-once log
/// blobs from ordinary mutable files.
///
/// Write-once log blobs are written once (`version <= 1`) and named
/// `op-<hex>.age` (keyed blake3 digest) or `op-<hex>-<hex>.age` (device/HLC
/// hex). Entries with `version > 1` or a non-hex stem (e.g. `op-notes.age`)
/// are classified as ordinary mutable files so their version watermarks are
/// preserved.
// TODO(migration): remove once v1 personal versions JSON is no longer present.
fn classify_legacy_op_file(name: &str, version: i64) -> LegacyOpKind {
    if version > 1 {
        return LegacyOpKind::Mutable;
    }
    let Some(stem) = name.strip_prefix(LEGACY_BLOB_PREFIX).and_then(|s| s.strip_suffix(".age")) else {
        return LegacyOpKind::Mutable;
    };
    let is_hex = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_hexdigit());
    let is_blob_stem = match stem.split_once('-') {
        Some((a, b)) => is_hex(a) && is_hex(b),
        None => is_hex(stem),
    };
    if is_blob_stem { LegacyOpKind::Blob } else { LegacyOpKind::Mutable }
}

fn file_key(app: &str, name: &str) -> String {
    format!("{app}/{name}")
}

fn digest(body: &[u8]) -> [u8; KEY_LEN] {
    *blake3::hash(body).as_bytes()
}

/// Said when an unsigned retained blob's bytes do not hold its binding.
pub const RETAINED_MISMATCH: &str = "retained pre-signing blob content mismatch";

/// What an unsigned pre-signing blob's bytes must hold before they are used:
/// a retained answer without one is never accepted.
#[derive(Clone, Copy)]
pub enum RetainedBinding<'a> {
    /// The bytes' blake3, from a verified batch or snapshot.
    Digest([u8; KEY_LEN]),
    /// Whether the bytes hold the caller's locally known content.
    Content(&'a (dyn Fn(&[u8]) -> bool + Send + Sync)),
}

impl RetainedBinding<'_> {
    pub fn holds(&self, body: &[u8]) -> bool {
        self.holds_digested(body, &digest(body))
    }

    /// [Self::holds], [body_digest] being [body]'s, hashed already.
    pub fn holds_digested(&self, body: &[u8], body_digest: &[u8; KEY_LEN]) -> bool {
        match self {
            Self::Digest(d) => body_digest == d,
            Self::Content(matches) => matches(body),
        }
    }
}

fn untrusted(what: impl Into<String>) -> Error {
    Error::new(Kind::Untrusted, what)
}

fn not_saved(e: String) -> Error {
    Error::new(Kind::Invalid, format!("personal versions not saved: {e}"))
}

struct VersionState {
    data: PersonalVersions,
    /// True when a committed remote write advanced `data` in memory but
    /// `VersionKeeper::save` has not yet succeeded for it.
    dirty: bool,
    /// Write-once log blobs observed or written with a signature on this auth
    /// instance (`"{app}/{name}"`), kept in memory so `PersonalVersions` JSON
    /// stays bounded while blocking unsigned replacements of signed blobs.
    seen_signed_blobs: BTreeSet<String>,
    /// Log identifiers actively recorded or verified under this auth instance,
    /// per app, so a detached snapshot recovery probe cannot rewind a log
    /// binding already recorded under the same auth generation.
    recorded_log_ids: BTreeMap<String, String>,
    /// Per app, a batch's log binding `(log, seq)` its save failed for, kept
    /// apart from [data] (what was accepted) until it is saved while its log
    /// is still the one observed ([PersonalAuth::flush_pending_versions]).
    unsaved_bindings: BTreeMap<String, (String, i64)>,
    /// Apps where signing has already begun on some log before
    /// `data.signed_log_ids` durably persisted any log id. Stores `Some(first)`
    /// while only one log has been seen (so retrying that same first log keeps
    /// its real floor) and `None` once multiple logs were seen. Kept even if
    /// `unsaved_bindings` is later discarded as obsolete, and removed only
    /// once `data.signed_log_ids` durably holds an entry for the app.
    signing_started: BTreeMap<String, Option<String>>,
}

impl VersionState {
    fn note_signing_started(&mut self, app: &str, log: &str) {
        if self.data.signed_log_ids.contains_key(app) {
            return;
        }
        match self.signing_started.get_mut(app) {
            None => {
                self.signing_started.insert(app.to_string(), Some(log.to_string()));
            }
            Some(Some(first)) if first.as_str() == log => {}
            Some(entry) => {
                *entry = None;
            }
        }
    }

    pub(super) fn signing_started_on_other_log(&self, app: &str, log: &str) -> bool {
        if self.data.signed_log_ids.contains_key(app) {
            return false;
        }
        self.unsaved_bindings.get(app).is_some_and(|(u, _)| u != log)
            || self.signing_started.get(app).is_some_and(|first| first.as_deref() != Some(log))
    }

    /// What an unsigned answer of [app] on [log] is checked against:
    /// [Self::data] with [app]'s batch binding not saved yet, which is not
    /// accepted by it. Left out once another log is bound, unless the answer
    /// is of its log: superseded, it holds nothing.
    fn checked(&self, app: &str, log: Option<&str>) -> PersonalVersions {
        let mut v = self.data.clone();
        if let Some((pending, seq)) = self.unsaved_bindings.get(app) {
            if log == Some(pending.as_str()) || self.data.signed_log_ids.get(app).is_none_or(|bound| bound == pending) {
                v.mark_log_signed_at(app, Some(pending), *seq);
            }
        } else if !self.data.signed_log_ids.contains_key(app)
            && self.signing_started.get(app).is_some_and(|first| first.as_deref() != log)
        {
            v.mark_log_signed_at(app, None, 1);
        }
        v
    }
}

/// Signs outgoing writes and verifies incoming reads for one user's personal
/// LK Cloud sync space (`epoch = 0`, `owner = account.user_id()`).
pub struct PersonalAuth {
    key: RwLock<AccountKey>,
    versions: AsyncMutex<VersionState>,
    keeper: Arc<dyn VersionKeeper>,
    published: AsyncMutex<bool>,
    source: Option<Arc<dyn KeySource>>,
    /// When [source] was last read; one read at a time.
    refreshed: AsyncMutex<Option<Instant>>,
}

impl PersonalAuth {
    pub fn new(key: AccountKey, versions: PersonalVersions, keeper: Arc<dyn VersionKeeper>) -> Self {
        Self {
            key: RwLock::new(key),
            versions: AsyncMutex::new(VersionState {
                data: versions,
                dirty: false,
                seen_signed_blobs: BTreeSet::new(),
                recorded_log_ids: BTreeMap::new(),
                unsaved_bindings: BTreeMap::new(),
                signing_started: BTreeMap::new(),
            }),
            keeper,
            published: AsyncMutex::new(false),
            source: None,
            refreshed: AsyncMutex::new(None),
        }
    }

    /// Where the account key is read again from when a signature or
    /// `/v2/keys` names a signing key this one does not know: another device
    /// rotated it.
    pub fn with_key_source(mut self, source: Arc<dyn KeySource>) -> Self {
        self.source = Some(source);
        self
    }

    /// Replaces the open account key (for example after another device rotated
    /// it), keeping what the versions record.
    ///
    /// Lock order matches [`Self::ensure_published`]: `published` before `key`.
    pub async fn update_key(&self, key: AccountKey) -> Result<(), Error> {
        let mut published = self.published.lock().await;
        let mut current = self.key.write().await;
        if key.user_id() != current.user_id() {
            return Err(untrusted("account key belongs to a different user"));
        }
        // A rotation of the key held, which signs on from it: one that does not
        // follow it (a reset) is a signer opened anew, not swapped in here.
        let held = current.signing_public();
        if !key.signing_history().any(|k| k == held) {
            return Err(untrusted("account key does not follow the one held"));
        }
        *current = key;
        *published = false;
        Ok(())
    }

    /// The account key read again from [`KeySource`], at most once per
    /// [`KEY_REFRESH_EVERY`]. Only a rotation of the key held is taken: an
    /// older key served again is not.
    async fn refresh_key(&self) -> Refresh {
        let Some(source) = &self.source else { return Refresh::Unchanged };
        let mut refreshed = self.refreshed.lock().await;
        if refreshed.is_some_and(|at| at.elapsed() < KEY_REFRESH_EVERY) {
            return Refresh::NotRead;
        }
        *refreshed = Some(Instant::now());
        let Some(fresh) = source.fetch().await else { return Refresh::NotRead };
        let mut published = self.published.lock().await;
        let mut current = self.key.write().await;
        let held = current.signing_public();
        if fresh.user_id() != current.user_id() || fresh.signing_public() == held || !fresh.signing_history().any(|k| k == held) {
            return Refresh::Unchanged;
        }
        *current = fresh;
        *published = false;
        Refresh::Rotated
    }

    pub async fn user_id(&self) -> String {
        self.key.read().await.user_id().to_string()
    }

    /// See [`PersonalVersions::requires_signature`].
    pub async fn requires_signature(&self, app: &str, name: Option<&str>) -> bool {
        self.versions.lock().await.data.requires_signature(app, name)
    }

    /// The last observed log identifier for [app], if any.
    pub async fn signed_log_id(&self, app: &str) -> Option<String> {
        self.versions.lock().await.data.signed_log_ids.get(app).cloned()
    }

    /// Retries persisting any committed write whose previous
    /// [`VersionKeeper::save`] failed, without re-sending remote writes; and
    /// [app]'s batch log binding, saved only while [observer] (that app's)
    /// still takes its log, and dropped once another is observed. Other apps'
    /// bindings wait for their own observers.
    pub async fn flush_pending_versions(&self, app: &str, observer: &impl LogObserver) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        Self::flush(&self.keeper, &mut held).await?;
        let Some((log, seq)) = held.unsaved_bindings.get(app).cloned() else { return Ok(()) };
        held.note_signing_started(app, &log);
        if !observer.confirm(&log)? {
            held.unsaved_bindings.remove(app);
            return Ok(());
        }
        let mut bound = held.data.clone();
        bound.mark_log_signed_at(app, Some(&log), seq);
        Self::save_binding_ordered(&self.keeper, &mut held, app, &log, bound, observer, Some(seq)).await.map(drop)
    }

    /// Runs [observe], an observation of the live log made outside a
    /// verification, in order with the binding saves: none moves the log
    /// observed while one is confirmed and saved.
    pub async fn ordered_observation<T>(&self, observe: impl FnOnce() -> T) -> T {
        let _held = self.versions.lock().await;
        observe()
    }

    async fn flush(keeper: &Arc<dyn VersionKeeper>, held: &mut VersionState) -> Result<(), Error> {
        if held.dirty {
            keeper.save(held.data.to_json()).await.map_err(not_saved)?;
            held.dirty = false;
        }
        held.signing_started.retain(|app, _| !held.data.signed_log_ids.contains_key(app));
        Ok(())
    }

    /// Ensures the current signing public key is published on `/v2/keys` so
    /// homebase accepts `X-Signature` headers. Never performs an unchained
    /// reset when `/v2/keys` already holds a different signing key: the
    /// account key is read again first, as another device may have rotated
    /// it.
    ///
    /// Made under session [identity], the write's: a refusal answered late
    /// ends that session only.
    pub async fn ensure_published<S: Store>(&self, session: &Arc<Session<S>>, identity: u64, force: bool) -> Result<(), Error> {
        match self.publish(session, identity, force).await {
            Ok(()) => Ok(()),
            Err(err) if err.0.kind == Kind::Untrusted => {
                let (e, attempted) = *err;
                let _ = self.refresh_key().await;
                let current = self.key.read().await.signing_public();
                if current != attempted {
                    self.publish(session, identity, true).await.map_err(|err| err.0)
                } else {
                    Err(e)
                }
            }
            Err(err) => Err(err.0),
        }
    }

    async fn publish<S: Store>(&self, session: &Arc<Session<S>>, identity: u64, force: bool) -> Result<(), Box<(Error, String)>> {
        let mut done = self.published.lock().await;
        if *done && !force {
            return Ok(());
        }
        let key = self.key.read().await.clone();
        let attempted = key.signing_public();
        TeamClient::under(session.clone(), identity)
            .publish_no_reset(&key)
            .await
            .map_err(|e| {
                let err = match e {
                    TeamError::SignedOut => Error::new(Kind::SignedOut, e.to_string()),
                    TeamError::Unreachable(d) => Error::new(Kind::Unreachable, d),
                    TeamError::Refused(r) => Error::new(Kind::Refused(r), "publish signing key refused"),
                    TeamError::Untrusted(d) => Error::new(Kind::Untrusted, d),
                    other => Error::new(Kind::Invalid, format!("publish signing key: {other}")),
                };
                Box::new((err, attempted))
            })?;
        *done = true;
        Ok(())
    }

    pub async fn next_file_version(&self, app: &str, name: &str) -> Result<i64, Error> {
        self.versions
            .lock()
            .await
            .data
            .file_version(app, name)
            .checked_add(1)
            .ok_or_else(|| untrusted(format!("{app}/{name}: sync_version overflow")))
    }

    pub async fn sign_file(&self, app: &str, name: &str, version: i64, body: &[u8]) -> WriteSig {
        let key = self.key.read().await;
        let msg = crypto::sync_file_message(key.user_id(), app, name, 0, version, &digest(body));
        WriteSig { signature: BASE64.encode(crypto::sign(key.signing(), &msg)), version: Some(version) }
    }

    pub async fn sign_batch(&self, app: &str, idempotency_key: &str, body: &[u8]) -> WriteSig {
        let key = self.key.read().await;
        let msg = crypto::sync_batch_message(key.user_id(), app, 0, &digest(body), idempotency_key);
        WriteSig { signature: BASE64.encode(crypto::sign(key.signing(), &msg)), version: None }
    }

    /// [body] as [log]'s snapshot up to [seq].
    pub async fn sign_snapshot(&self, app: &str, log: &str, seq: i64, body: &[u8]) -> WriteSig {
        let key = self.key.read().await;
        let msg = crypto::sync_snapshot_message(key.user_id(), app, 0, log, seq, &digest(body));
        WriteSig { signature: BASE64.encode(crypto::sign(key.signing(), &msg)), version: None }
    }

    /// [name]'s highest version seen signed here, and whether an unsigned
    /// answer for it is refused.
    pub async fn file_watermark(&self, app: &str, name: &str) -> (i64, bool) {
        let held = self.versions.lock().await;
        (held.data.file_version(app, name), held.data.requires_signature(app, Some(name)))
    }

    /// [then] with [name]'s watermark and whether it is signed only, no
    /// watermark moved meanwhile: what it puts in place is checked against
    /// the one it stands under.
    pub async fn under_file_watermark<T>(&self, app: &str, name: &str, then: impl FnOnce(i64, bool) -> T) -> T {
        let held = self.versions.lock().await;
        then(held.data.file_version(app, name), held.data.requires_signature(app, Some(name)))
    }

    pub async fn record_file_version(&self, app: &str, name: &str, version: i64) -> Result<(), Error> {
        self.record_committed(|v| v.saw_file(app, name, version)).await
    }

    /// Like [`Self::record_file_version`], running [check] under `self.versions`
    /// before mutating or saving state.
    pub async fn record_file_version_checked(
        &self,
        app: &str,
        name: &str,
        version: i64,
        check: impl FnOnce() -> Result<(), Error>,
    ) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        check()?;
        Self::record_committed_held(&self.keeper, &mut held, |v| v.saw_file(app, name, version)).await
    }

    /// Records a committed signed write-once log blob without adding a per-file
    /// version watermark.
    pub async fn record_blob_written(&self, app: &str) -> Result<(), Error> {
        self.record_committed(|v| v.saw_blob(app)).await
    }

    /// Records a committed signed write-once log blob named [name], remembering
    /// [name] as signed on this auth instance without adding it to persisted
    /// per-file watermarks.
    pub async fn record_named_blob_written(&self, app: &str, name: &str) -> Result<(), Error> {
        self.record_named_blob_written_checked(app, name, || Ok(())).await
    }

    /// Like [`Self::record_named_blob_written`], running [check] under
    /// `self.versions` before mutating or saving state.
    pub async fn record_named_blob_written_checked(
        &self,
        app: &str,
        name: &str,
        check: impl FnOnce() -> Result<(), Error>,
    ) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        check()?;
        held.seen_signed_blobs.insert(file_key(app, name));
        let mut next = held.data.clone();
        next.saw_blob(app);
        if next != held.data {
            held.data = next;
            held.dirty = true;
        }
        Self::flush(&self.keeper, &mut held).await
    }

    /// Records a batch written at [seq] of [log], in order with [observer]:
    /// its log's binding moves only once [observer] takes [log], and stays
    /// where it was when another is observed while it is saved; false then,
    /// the batch still written.
    pub async fn record_batch_written(&self, app: &str, log: &str, seq: i64, observer: &impl LogObserver) -> Result<bool, Error> {
        let mut held = self.versions.lock().await;
        if !observer.commit(log)? {
            if !held.data.signed_log_ids.contains_key(app) {
                held.note_signing_started(app, log);
            }
            return Ok(false);
        }
        let mut bound = held.data.clone();
        bound.mark_log_signed_at(app, Some(log), seq);
        Self::save_binding_ordered(&self.keeper, &mut held, app, log, bound, observer, Some(seq)).await
    }

    pub async fn record_snapshot_written(&self, app: &str, seq: i64) -> Result<(), Error> {
        self.record_snapshot_written_on(app, None, seq).await
    }

    pub async fn record_snapshot_written_on(&self, app: &str, log: Option<&str>, seq: i64) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        if let Some(l) = log {
            held.recorded_log_ids.insert(app.to_string(), l.to_string());
        }
        let clamp_replacement_floor = log.is_some_and(|l| held.signing_started_on_other_log(app, l));
        Self::record_committed_held(&self.keeper, &mut held, |v| {
            v.saw_snapshot(app, log, seq);
            if clamp_replacement_floor {
                v.mark_log_signed_at(app, log, 1);
            }
        })
        .await?;
        if held.data.signed_log_ids.contains_key(app) {
            held.unsaved_bindings.remove(app);
            held.signing_started.remove(app);
        }
        Ok(())
    }

    /// Records a headerless snapshot acknowledgement (`Sync-Log` absent) for a
    /// snapshot signed for [target_log] at [seq]. Always records the
    /// `signed_snapshots` marker; updates `signed_log_from` (or merges into a
    /// pending unsaved binding for [target_log], preserving the lower floor on
    /// save failure) only when [target_log] is the bound or confirmed pending
    /// log and [observer] confirms no newer observation superseded it.
    pub async fn record_snapshot_written_headerless(
        &self,
        app: &str,
        target_log: &str,
        seq: i64,
        observer: &impl LogObserver,
    ) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        let allowed = observer.allows(target_log)?;
        let bound_log = held.data.signed_log_ids.get(app).map(String::as_str);
        let matches_bound = bound_log == Some(target_log);
        let matches_pending = bound_log.is_none_or(|b| b == target_log)
            && held.unsaved_bindings.get(app).is_some_and(|(pending, _)| pending == target_log)
            && observer.confirm(target_log)?;
        if allowed && matches_pending {
            if let Some((_, pending_seq)) = held.unsaved_bindings.get_mut(app) {
                *pending_seq = (*pending_seq).min(seq);
            }
            Self::record_committed_held(&self.keeper, &mut held, |v| {
                v.signed_snapshots.insert(app.to_string());
            })
            .await?;
            let Some((pending_log, merged_seq)) = held.unsaved_bindings.get(app).cloned() else {
                return Ok(());
            };
            if pending_log == target_log && observer.confirm(target_log)? {
                let mut bound = held.data.clone();
                bound.saw_snapshot(app, Some(target_log), merged_seq);
                Self::save_binding_ordered(&self.keeper, &mut held, app, target_log, bound, observer, Some(merged_seq))
                    .await
                    .map(drop)?;
            }
            return Ok(());
        }
        Self::record_committed_held(&self.keeper, &mut held, |v| {
            if allowed && matches_bound {
                v.saw_snapshot(app, None, seq);
            } else {
                v.signed_snapshots.insert(app.to_string());
            }
        })
        .await
    }

    /// Marks [app] as having seen a signed snapshot without altering its
    /// recorded log identifier or log signing floor.
    pub async fn record_snapshot_seen(&self, app: &str) -> Result<(), Error> {
        self.record_committed(|v| {
            v.signed_snapshots.insert(app.to_string());
        })
        .await
    }

    /// Like [`Self::record_snapshot_seen`], running [check] under `self.versions`
    /// before mutating or saving state.
    pub async fn record_snapshot_seen_checked(&self, app: &str, check: impl FnOnce() -> Result<(), Error>) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        check()?;
        Self::record_committed_held(&self.keeper, &mut held, |v| {
            v.signed_snapshots.insert(app.to_string());
        })
        .await
    }

    /// Records a previously committed signed snapshot without rewinding
    /// `signed_log_ids[app]` to [log] once a different log was recorded or
    /// [observer] saw one. Returns `false` (recording only
    /// `signed_snapshots[app]`) when [log] is superseded, also by an
    /// observation arriving while its binding is saved.
    pub async fn record_snapshot_if_log_compatible(&self, app: &str, log: Option<&str>, seq: i64, observer: &impl LogObserver) -> Result<bool, Error> {
        let mut held = self.versions.lock().await;
        if let Some(l) = log {
            held.note_signing_started(app, l);
        }
        // A log observed live since takes the place of the one bound, as in
        // [Self::verify_snapshot_digest_observed].
        // (An observer that orders by the request's place decides by that alone.)
        let superseded = match log {
            Some(target) => !observer.ordered() && held.data.signed_log_ids.get(app).is_some_and(|known| known != target) && !observer.confirm(target)?,
            None => false,
        };
        Self::record_snapshot_ordered(&self.keeper, &mut held, app, log, seq, superseded, observer).await
    }

    /// The account's id when [s] is signed by a signing key it has had; the
    /// account key is read again once for one it does not know.
    async fn verify_own_key(&self, s: &Signed, what: &str) -> Result<String, Error> {
        let mut refreshed_conclusively = false;
        self.verify_own_key_reusing_refresh(s, what, &mut refreshed_conclusively).await
    }

    /// Like [`Self::verify_own_key`], reusing a conclusive key refresh already
    /// performed within the same recovery page so subsequent unknown-key
    /// batches are rejected as [`Kind::Untrusted`] instead of tripping the
    /// refresh throttle into [`Kind::Unreachable`].
    async fn verify_own_key_reusing_refresh(&self, s: &Signed, what: &str, refreshed_conclusively: &mut bool) -> Result<String, Error> {
        if let Some(owner) = self.own_signer(s, what).await? {
            return Ok(owner);
        }
        if *refreshed_conclusively {
            return Err(untrusted(format!("{what}: signing key not in account key history")));
        }
        let refresh = self.refresh_key().await;
        if matches!(refresh, Refresh::Rotated | Refresh::Unchanged) {
            *refreshed_conclusively = true;
        }
        if let Some(owner) = self.own_signer(s, what).await? {
            return Ok(owner);
        }
        Err(match refresh {
            // Not read now: a rotation elsewhere may be what it is signed by.
            Refresh::NotRead => Error::new(Kind::Unreachable, format!("{what}: signing key not known yet; the account key is read again later")),
            Refresh::Rotated | Refresh::Unchanged => untrusted(format!("{what}: signing key not in account key history")),
        })
    }

    async fn own_signer(&self, s: &Signed, what: &str) -> Result<Option<String>, Error> {
        let key = self.key.read().await;
        if s.signer != key.user_id() {
            return Err(untrusted(format!("{what}: signed by {}, not {}", s.signer, key.user_id())));
        }
        Ok(key.signing_history().any(|k| k == s.signing_key).then(|| key.user_id().to_string()))
    }

    /// Read-path persistence: only advances in-memory state once `keeper.save`
    /// succeeds so an unpersisted read does not silently advance it.
    async fn persist_checked(&self, f: impl FnOnce(&mut PersonalVersions) -> Result<(), Error>) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        let mut next = held.data.clone();
        f(&mut next)?;
        if next != held.data || held.dirty {
            self.keeper.save(next.to_json()).await.map_err(not_saved)?;
            held.data = next;
            held.dirty = false;
        }
        Ok(())
    }

    /// Write-path persistence: updates in-memory state immediately after the
    /// remote write has already committed, marking state dirty if `keeper.save`
    /// fails so persistence can be retried without resending the remote write.
    async fn record_committed(&self, f: impl FnOnce(&mut PersonalVersions)) -> Result<(), Error> {
        let mut held = self.versions.lock().await;
        Self::record_committed_held(&self.keeper, &mut held, f).await
    }

    async fn record_committed_held(
        keeper: &Arc<dyn VersionKeeper>,
        held: &mut VersionState,
        f: impl FnOnce(&mut PersonalVersions),
    ) -> Result<(), Error> {
        let mut next = held.data.clone();
        f(&mut next);
        if next != held.data {
            held.data = next;
            held.dirty = true;
        }
        Self::flush(keeper, held).await
    }

    /// Records a signed snapshot at [seq] of [log] in order with [observer].
    /// Only `signed_snapshots[app]` is persisted before [observer] accepts
    /// [log], so a log observed meanwhile never finds a binding to [log]
    /// persisted, even across a restart; once accepted, the binding is
    /// persisted before `true` is returned for a [log] still observed, and
    /// reverted when another log was observed meanwhile. The marker and the
    /// revert are marked dirty, so [`Self::flush_pending_versions`] retries
    /// them; the binding never is: a failed binding save leaves it out of
    /// memory, and the caller keeps its recovery entry and retries here, where
    /// [observer] is consulted again.
    async fn record_snapshot_ordered(
        keeper: &Arc<dyn VersionKeeper>,
        held: &mut VersionState,
        app: &str,
        log: Option<&str>,
        seq: i64,
        superseded: bool,
        observer: &impl LogObserver,
    ) -> Result<bool, Error> {
        observer.check()?;
        Self::record_committed_held(keeper, held, |v| {
            v.signed_snapshots.insert(app.to_string());
        })
        .await?;
        if superseded {
            return Ok(false);
        }
        Self::bind_snapshot_ordered(keeper, held, app, log, seq, observer).await
    }

    /// Binds [app]'s signing floor to [log] at [seq] once [observer] takes
    /// [log] as the one observed, and keeps it only while it still is once
    /// saved; `false` (nothing bound) otherwise.
    async fn bind_snapshot_ordered(
        keeper: &Arc<dyn VersionKeeper>,
        held: &mut VersionState,
        app: &str,
        log: Option<&str>,
        seq: i64,
        observer: &impl LogObserver,
    ) -> Result<bool, Error> {
        if !log.map_or(Ok(true), |l| observer.commit(l))? {
            return Ok(false);
        }
        let mut bound = held.data.clone();
        bound.saw_snapshot(app, log, seq);
        match log {
            Some(l) => Self::save_binding_ordered(keeper, held, app, l, bound, observer, None).await,
            None => Self::save_bound(keeper, held, bound).await.map(|_| true),
        }
    }

    /// Saves [bound] and holds it; nothing held changes when the save fails.
    async fn save_bound(keeper: &Arc<dyn VersionKeeper>, held: &mut VersionState, bound: PersonalVersions) -> Result<(), Error> {
        if bound != held.data || held.dirty {
            keeper.save(bound.to_json()).await.map_err(not_saved)?;
            held.dirty = false;
        }
        held.data = bound;
        Ok(())
    }

    /// Saves [bound], [held] with [app]'s binding moved to [log], in order
    /// with [observer]: staged until [observer] is seen still taking [log],
    /// then saved as it is and kept. Superseded meanwhile (or the auth
    /// changed), [held] stays as it was, saved so again, and `false`; a
    /// restart before that save finds the stage and takes it back too.
    ///
    /// Called with the versions lock held, which every observation that can
    /// move the log takes too ([Self::ordered_observation]): the log
    /// confirmed is still the one observed when the binding is saved.
    ///
    /// A save that fails leaves [held] as it was; for a batch ([unsaved_seq])
    /// whose [log] is still observed, the binding is kept apart for
    /// [Self::flush_pending_versions], never as [held]'s own.
    async fn save_binding_ordered(
        keeper: &Arc<dyn VersionKeeper>,
        held: &mut VersionState,
        app: &str,
        log: &str,
        mut bound: PersonalVersions,
        observer: &impl LogObserver,
        mut unsaved_seq: Option<i64>,
    ) -> Result<bool, Error> {
        // One kept unsaved on this log goes with it; on another, it is
        // superseded once this one is confirmed — if no prior log id was
        // persisted yet, signing already began on that earlier unsaved log, so
        // the replacement log starts signed from seq 1.
        let unsaved = held.unsaved_bindings.get(app).cloned();
        match &unsaved {
            Some((l, seq)) if l == log => {
                bound.mark_log_signed_at(app, Some(log), *seq);
            }
            Some(_) => {
                if !held.data.signed_log_ids.contains_key(app) {
                    bound.mark_log_signed_at(app, Some(log), 1);
                    if unsaved_seq.is_some() {
                        unsaved_seq = Some(1);
                    }
                }
            }
            None => {
                if held.signing_started_on_other_log(app, log) {
                    bound.mark_log_signed_at(app, Some(log), 1);
                    if unsaved_seq.is_some() {
                        unsaved_seq = Some(1);
                    }
                }
            }
        }
        let keep_unsaved = |held: &mut VersionState| {
            if let Some(seq) = unsaved_seq {
                held.note_signing_started(app, log);
                if matches!(observer.confirm(log), Ok(true)) {
                    let seq = match held.unsaved_bindings.get(app) {
                        Some((l, s)) if l == log => seq.min(*s),
                        _ => seq,
                    };
                    held.unsaved_bindings.insert(app.to_string(), (log.to_string(), seq));
                }
            }
        };
        if bound != held.data || held.dirty {
            if let Err(e) = keeper.save(bound.to_json_staged(app, &held.data)).await {
                let _ = observer.confirm(log)?;
                keep_unsaved(held);
                return Err(not_saved(e));
            }
            // What is saved now is the stage: [held] is to be saved again.
            held.dirty = true;
            match observer.confirm(log) {
                Ok(true) => {}
                Ok(false) => {
                    if unsaved_seq.is_some() {
                        held.note_signing_started(app, log);
                    }
                    Self::flush(keeper, held).await?;
                    return Ok(false);
                }
                Err(e) => {
                    if unsaved_seq.is_some() {
                        held.note_signing_started(app, log);
                    }
                    let _ = Self::flush(keeper, held).await;
                    return Err(e);
                }
            }
            if let Err(e) = keeper.save(bound.to_json()).await {
                let _ = observer.confirm(log)?;
                keep_unsaved(held);
                return Err(not_saved(e));
            }
            match observer.confirm(log) {
                Ok(true) => {
                    held.data = bound;
                    held.dirty = false;
                }
                Ok(false) => {
                    if unsaved_seq.is_some() {
                        held.note_signing_started(app, log);
                    }
                    Self::flush(keeper, held).await?;
                    return Ok(false);
                }
                Err(e) => {
                    if unsaved_seq.is_some() {
                        held.note_signing_started(app, log);
                    }
                    let _ = Self::flush(keeper, held).await;
                    return Err(e);
                }
            }
        } else if !observer.confirm(log)? {
            if unsaved_seq.is_some() {
                held.note_signing_started(app, log);
            }
            return Ok(false);
        }
        held.unsaved_bindings.remove(app);
        if held.data.signed_log_ids.contains_key(app) {
            held.signing_started.remove(app);
        }
        held.recorded_log_ids.insert(app.to_string(), log.to_string());
        Ok(true)
    }
}

#[cfg(test)]
mod tests;
