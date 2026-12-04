//! The sync on a server-ordered log, LK Cloud's: sends this device's changes
//! as batches of ops, applies the ops other devices sent that win, and writes
//! a snapshot when the log asks for one.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use fl_sync::Hlc;
use serde_json::Map;
use tokio::sync::watch;

use crate::engine::{self, Core, Naming, Run};
use crate::{BlobStore, Error, Host, Result, Seal, now_ms};

/// Where the log is kept (LK Cloud's `/v2/sync/{app}/log`).
pub trait LogTransport: BlobStore {
    /// Appends [body] once per [key]. [Error::LogFull] while a snapshot is due
    /// before any more.
    fn append(&self, key: String, body: Vec<u8>) -> impl Future<Output = Result<Appended>> + Send;

    /// Appends [body] once per [key], declaring the blob names [blobs] that
    /// [body] references. See [`Self::delete_blob_if_log_unchanged`] for the
    /// blob-reference safety contract: transports returning
    /// [`AtomicBlobDelete::Deleted`] must either prevent deletion of blobs that
    /// uncommitted batches may name or atomically verify every blob in [blobs]
    /// still exists here (returning [`Error::BlobMissing`] if any was deleted).
    fn append_with_blobs(&self, key: String, body: Vec<u8>, _blobs: Vec<String>) -> impl Future<Output = Result<Appended>> + Send {
        self.append(key, body)
    }

    /// The batches after [after] of [log].
    fn read(&self, after: i64, log: Option<String>) -> impl Future<Output = Result<Page>> + Send;

    /// Recovery-mode read after [after] of [log]: separates valid batches from
    /// per-batch authentication/integrity failures so recovery can skip
    /// rejected batches and still apply subsequent valid batches in the same
    /// page. Normal [`Self::read`] stays strictly fail-closed.
    fn read_recovering(&self, after: i64, log: Option<String>) -> impl Future<Output = Result<RecoveryPage>> + Send {
        async move {
            Ok(match self.read(after, log).await? {
                Page::Compacted { log } => RecoveryPage::Compacted { log },
                Page::Batches { log, batches, more } => RecoveryPage::Batches {
                    log,
                    batches: batches
                        .into_iter()
                        .map(|(seq, body, signed)| RecoveryBatch::Valid { seq, body, signed })
                        .collect(),
                    more,
                },
            })
        }
    }

    /// [body] as [log]'s snapshot up to [seq]; false, nothing written, when
    /// one at or past it is there already or [log] is no longer the log:
    /// final either way, the snapshot no longer pending.
    fn put_snapshot(&self, log: String, seq: i64, body: Vec<u8>) -> impl Future<Output = Result<bool>> + Send;

    /// Persists the local watermark for a snapshot that already committed
    /// remotely at [seq] (on [log], when known), without resending [body] when
    /// the transport supports direct watermark flushing. Returns `(written, resolved_log)`
    /// once the outcome is settled: `written` false when another log was
    /// observed meanwhile (final, nothing to retry); an error leaves the
    /// snapshot pending.
    fn flush_committed_snapshot(&self, log: Option<String>, seq: i64, body: Vec<u8>) -> impl Future<Output = Result<(bool, Option<String>)>> + Send {
        async move {
            let expected_log = match log {
                Some(log) => match self.put_snapshot(log.clone(), seq, body.clone()).await {
                    Ok(true) => return Ok((true, Some(log))),
                    Ok(false) => Some(log),
                    Err(Error::SnapshotPersistFailed { detail, .. }) => return Err(Error::Host(detail)),
                    Err(e) => return Err(e),
                },
                None => None,
            };
            match self.snapshot().await? {
                Some(snap) if snap.seq == seq && snap.body == body && expected_log.as_deref().is_none_or(|l| l == snap.log) => {
                    if self.signs_blobs() && !snap.signed {
                        return Err(Error::Untrusted(format!("snapshot seq {seq}: server stripped signature")));
                    }
                    Ok((true, Some(snap.log)))
                }
                _ => Ok((false, None)),
            }
        }
    }

    /// The snapshot, `None` before there is one.
    fn snapshot(&self) -> impl Future<Output = Result<Option<SnapshotBody>>> + Send;

    /// Recovery-mode snapshot fetch: distinguishes a missing snapshot, a
    /// verified snapshot, and an authentication-rejected snapshot while
    /// keeping network/session errors as `Err`.
    fn snapshot_recovering(&self) -> impl Future<Output = Result<SnapshotRecovery>> + Send {
        async move {
            match self.snapshot().await {
                Ok(None) => Ok(SnapshotRecovery::Missing),
                Ok(Some(snap)) => Ok(SnapshotRecovery::Verified(snap)),
                Err(e) => Err(e),
            }
        }
    }

    /// Atomically verifies that the remote log is still [log] with no batches
    /// committed after [seq] and deletes blob [name].
    ///
    /// A transport may return [`AtomicBlobDelete::Deleted`] **only** when it
    /// also guarantees blob-reference safety against concurrent/pending
    /// appends — specifically by atomically checking in [`Self::append_with_blobs`]
    /// that every referenced blob still exists (rejecting with
    /// [`Error::BlobMissing`] if any was deleted) or by preventing deletion of
    /// any blob that an uncommitted batch may name. Transports that cannot
    /// enforce both conditions atomically MUST return
    /// [`AtomicBlobDelete::Unsupported`] so cleanup skips deletion instead of
    /// permitting a committed batch to reference a missing blob.
    fn delete_blob_if_log_unchanged(&self, _name: String, _log: String, _seq: i64) -> impl Future<Output = Result<AtomicBlobDelete>> + Send {
        async { Ok(AtomicBlobDelete::Unsupported) }
    }
}

/// Result of [`LogTransport::delete_blob_if_log_unchanged`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AtomicBlobDelete {
    /// The transport atomically verified the log was unchanged and deleted the blob.
    Deleted,
    /// The remote log changed or advanced past `seq`; the blob was not deleted.
    LogChanged,
    /// The transport cannot enforce the precondition atomically; deletion is skipped.
    Unsupported,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Appended {
    pub log: String,
    pub seq: i64,
    /// A snapshot is due.
    pub compact: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Page {
    Batches { log: Option<String>, batches: Vec<(i64, Vec<u8>, bool)>, more: bool },
    /// The batches after the cursor are gone, or it was of another log: the
    /// snapshot is read, then the log after it.
    Compacted { log: Option<String> },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotBody {
    pub log: String,
    pub seq: i64,
    pub body: Vec<u8>,
    pub signed: bool,
}

/// One batch returned by [`LogTransport::read_recovering`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecoveryBatch {
    Valid { seq: i64, body: Vec<u8>, signed: bool },
    Rejected { seq: i64, reason: String },
}

/// Page returned by [`LogTransport::read_recovering`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecoveryPage {
    Batches { log: Option<String>, batches: Vec<RecoveryBatch>, more: bool },
    Compacted { log: Option<String> },
}

/// Result of [`LogTransport::snapshot_recovering`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SnapshotRecovery {
    Missing,
    Verified(SnapshotBody),
    Rejected { log: String, seq: i64, reason: String },
}

const PREFIX: &str = "log.";
const LOG: &str = "log";
const CURSOR: &str = "cursor";
const SENT: &str = "sent";
const JOINED: &str = "joined";
const JOIN_LOG: &str = "join_log";
const JOIN_SENT: &str = "join_sent";
const ACCOUNT: &str = "account";
const SIGNED_BLOBS: &str = "signed_blobs";
const LEGACY_BLOBS: &str = "legacy_blobs";
/// Set by builds that dropped what they did not carry.
/// TODO: remove once no install has the row.
const PARTIAL: &str = "partial";

/// An unanswered batch older than this is built again rather than sent: a
/// blob it names may have been swept meanwhile.
const UNANSWERED_MAX_MS: i64 = 12 * 3600 * 1000;
/// Domain input hashed with `Seal::name_of` to detect whether `rotate`'s
/// `rekey` actually installed a new key or is retrying the same rotation.
const ROTATION_KEY_DOMAIN: &[u8] = b"fl_sync_engine.rotation_key_fp";
/// Bound on repeated `Page::Compacted` resets during a single log scan so a
/// pathological server cannot loop forever without making progress.
const MAX_SCAN_COMPACTIONS: usize = 8;

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct JoinCursor {
    h: Hlc,
    c: String,
    id: String,
}

impl JoinCursor {
    fn encode(&self) -> String {
        serde_json::json!([self.h.to_string(), self.c, self.id]).to_string()
    }

    fn decode(raw: &str) -> Option<Self> {
        let arr = serde_json::from_str::<serde_json::Value>(raw).ok()?;
        let items = arr.as_array()?;
        if items.len() != 3 {
            return None;
        }
        let h: Hlc = items[0].as_str()?.parse().ok()?;
        let c = items[1].as_str()?.to_string();
        let id = items[2].as_str()?.to_string();
        Some(Self { h, c, id })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct WrittenSnapshot {
    key_fp: String,
    snapshot_fp: Option<[u8; 32]>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum SnapWritten {
    /// This device's snapshot was accepted by the server.
    Written(WrittenSnapshot),
    /// Another snapshot at or past `cursor` was already there (`sync_snapshot_stale`).
    AlreadyCovered,
    /// No snapshot could be written (`cursor == 0` or an unread local record).
    Skipped,
}

struct PushOutcome {
    snapshot: Option<SnapWritten>,
    last_appended: Option<(String, i64)>,
}

#[derive(Clone)]
struct Batch {
    key: String,
    body: Vec<u8>,
    /// Blob names referenced by ops in [body], passed to
    /// [`LogTransport::append_with_blobs`] so transports enforcing atomic blob
    /// cleanup reject appends referencing deleted blobs.
    blobs: Vec<String>,
    last: Option<Hlc>,
    join_last: Option<JoinCursor>,
    /// The log id prior join batches were committed to; `None` only when this
    /// batch begins a fresh join from the first record.
    join_for_log: Option<String>,
    mark_joined: bool,
}

#[derive(Clone)]
struct PendingAppend {
    batch: Batch,
    sent_at: i64,
    /// Retained once the remote accepted [batch], until `core.put(state)`
    /// commits the local checkpoint.
    accepted: Option<Appended>,
}

#[derive(Clone)]
struct PendingSnapshot {
    log: Option<String>,
    seq: i64,
    body: Vec<u8>,
    named: HashSet<String>,
    /// Wall-clock timestamp when [named] was captured so a delayed sweep never
    /// deletes blobs uploaded by other devices after this snapshot.
    created_at: i64,
    /// Key fingerprint (`Seal::name_of(ROTATION_KEY_DOMAIN)`) used to seal [body].
    key_fp: String,
    /// Local snapshot-state fingerprint captured when [body] was built, used to
    /// verify local records have not changed before taking a checkpoint-only
    /// completion shortcut.
    snapshot_fp: Option<[u8; 32]>,
}

/// A verified signed snapshot's log, seq and the blobs it names
/// ([engine::BlobBindings::covering]).
struct Covering {
    log: String,
    seq: i64,
    blobs: Arc<HashMap<String, Option<String>>>,
}

#[derive(Clone)]
struct PendingSupersedingAppend {
    batch: Batch,
    /// Key fingerprint (`Seal::name_of(ROTATION_KEY_DOMAIN)`) used to seal
    /// [batch] so a new rotation never resends a batch sealed under the old key.
    key_fp: String,
    /// `true` when [batch] carries real unsent local records rather than an
    /// empty head-advancing batch.
    carries_records: bool,
}

enum SupersedingPush {
    Appended(Appended),
    LogFull { had_unsent_records: bool },
}

#[derive(Clone, PartialEq, Eq)]
struct SupersedingTarget {
    log: String,
    seq: i64,
    /// Key fingerprint (`Seal::name_of(ROTATION_KEY_DOMAIN)`) active when this
    /// target or its confirmed snapshot was established; targets from an older
    /// key are discarded even if a failed `rekey` already swapped the in-memory
    /// key on an earlier attempt.
    key_fp: String,
    /// `true` once our superseding snapshot at `(log, seq)` is confirmed
    /// committed and watermark-persisted on the remote, leaving only local
    /// `(LOG, CURSOR)` checkpoint persistence to finish.
    snapshot_confirmed: bool,
    /// Local snapshot-state fingerprint covered by the confirmed snapshot.
    snapshot_fp: Option<[u8; 32]>,
    /// `true` when this target was established after hitting `Error::LogFull`
    /// while unsent local records still needed batch publication so existing
    /// readers do not miss them before `drop_covered()`.
    needs_post_unlock_push: bool,
}

pub struct LogSync<H, T, S> {
    core: Core<H, T, S>,
    transport: Arc<T>,
    /// A batch sealed and not yet checkpointed durably into local state: resent
    /// with its original key while unaccepted, or checkpointed directly without
    /// resending once accepted.
    unanswered: Mutex<Option<PendingAppend>>,
    /// An empty superseding-compaction append that has not yet been confirmed
    /// accepted (e.g. ambiguous `Error::Remote` or `AppendPersistFailed`):
    /// retried with the exact same key and bytes so retries never post another
    /// empty batch.
    pending_superseding_append: Mutex<Option<PendingSupersedingAppend>>,
    /// Accepted `(log, seq)` target from a superseding-compaction append (or
    /// full-log head discovery), reused across retries if recovery scanning,
    /// snapshot PUT, or local cursor persistence fails without appending again.
    accepted_superseding_target: Mutex<Option<SupersedingTarget>>,
    /// A snapshot committed remotely whose local watermark save failed: retried
    /// with the exact same bytes so transport flushes local state without
    /// resending, then sweeps covered blobs.
    pending_snapshot: Mutex<Option<PendingSnapshot>>,
    /// A snapshot committed and flushed whose sweep waits for a read that
    /// goes through: until then what it covers is not known to be current.
    pending_sweep: Mutex<Option<PendingSnapshot>>,
    /// An accepted append asked for a snapshot none has written since: kept
    /// past a failed checkpoint, so a retry with nothing to send still writes
    /// one.
    compact_due: AtomicBool,
}

fn hlc_text(h: Option<Hlc>) -> String {
    h.map(|h| h.to_string()).unwrap_or_default()
}

impl<H: Host, T: LogTransport, S: Seal> LogSync<H, T, S> {
    pub fn new(host: Arc<H>, transport: Arc<T>, seal: Arc<S>) -> Self {
        Self {
            core: Core::new(host, transport.clone(), seal, PREFIX, Naming::Keyed),
            transport,
            unanswered: Mutex::new(None),
            pending_superseding_append: Mutex::new(None),
            accepted_superseding_target: Mutex::new(None),
            pending_snapshot: Mutex::new(None),
            pending_sweep: Mutex::new(None),
            compact_due: AtomicBool::new(false),
        }
    }

    /// Whether the last read stopped at a newer build's batch: this device
    /// reads no further until updated.
    pub fn too_new(&self) -> watch::Receiver<bool> {
        self.core.too_new.subscribe()
    }

    /// Reads what other devices sent, then sends what this one has: sent even
    /// when the log cannot be read on (a batch of a newer build).
    pub async fn sync(&self) -> Result<()> {
        let run = self.core.run().await?;
        self.flush_pending_snapshot().await?;
        let read = Box::pin(self.pull_in(&run)).await;
        let pending = if read.is_ok() { self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()).clone() } else { None };
        let defer_sweep = match pending {
            Some(pending)
                if pending.log.is_some() && self.core.get(LOG).await? == pending.log && self.core.get_int(CURSOR).await? <= pending.seq =>
            {
                let log_id = pending.log.as_deref().expect("checked is_some");
                if Box::pin(self.sweep_deferred_if_unchanged(log_id, &pending)).await {
                    let mut held = self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner());
                    if held.as_ref().is_some_and(|h| h.log == pending.log && h.seq == pending.seq) {
                        *held = None;
                    }
                    false
                } else {
                    true
                }
            }
            // Batches followed `pending.seq` or the log was recreated: the
            // sweep waits for a fresh snapshot covering them, and stays
            // until one is written and flushed ([Self::write_snapshot],
            // [Self::flush_pending_snapshot]), a failure meanwhile included.
            Some(_) => true,
            None => false,
        };
        let pushed = Box::pin(self.push(&run)).await?;
        let wrote_snapshot = matches!(pushed.snapshot, Some(SnapWritten::Written(_) | SnapWritten::AlreadyCovered));
        if defer_sweep && !wrote_snapshot {
            Box::pin(self.pull_in(&run)).await?;
            Box::pin(self.write_snapshot(&run)).await?;
        }
        if read.is_ok() {
            *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
            *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        read
    }

    /// Reads what other devices sent.
    pub async fn pull(&self) -> Result<()> {
        let run = self.core.run().await?;
        self.pull_in(&run).await
    }

    /// Whether the log at [seq] has batches not read here.
    pub async fn behind(&self, seq: i64) -> Result<bool> {
        Ok(seq > self.core.get_int(CURSOR).await?)
    }

    /// [forget], after the run going on.
    pub async fn reset(&self) -> Result<()> {
        let _run = self.core.run().await?;
        Self::forget(&*self.core.host).await?;
        // Sealed under what was carried before: its records are read again.
        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.pending_snapshot.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()) = None;
        self.compact_due.store(false, Ordering::SeqCst);
        self.core.too_new.send_replace(false);
        Ok(())
    }

    /// Runs a deferred blob sweep using the transport's atomic
    /// log-unchanged conditional delete. Returns `true` when the sweep
    /// completed (or when the transport does not support atomic conditional
    /// deletion and skips cleanup safely), and `false` when the remote log
    /// advanced past `pending.seq` so the sweep is deferred to a fresh snapshot.
    async fn sweep_deferred_if_unchanged(&self, log: &str, pending: &PendingSnapshot) -> bool {
        let candidates = match self.core.sweep_candidates(&pending.named, pending.created_at).await {
            Ok(c) => c,
            Err(e) => {
                self.core.host.warn(format!("Sync blob sweep: {e}"));
                return true;
            }
        };
        for name in candidates {
            match self.transport.delete_blob_if_log_unchanged(name, log.to_string(), pending.seq).await {
                Ok(AtomicBlobDelete::Deleted) => {}
                Ok(AtomicBlobDelete::LogChanged) => return false,
                Ok(AtomicBlobDelete::Unsupported) => return true,
                Err(e) => self.core.host.warn(format!("Sync blob sweep: {e}")),
            }
        }
        true
    }

    /// Returns the retained confirmed superseding target
    /// `(log, seq, snapshot_fp, needs_post_unlock_push)` when it was confirmed
    /// under [key_fp], discarding any stale target from a different key.
    fn confirmed_superseding_target(&self, key_fp: &str) -> Option<(String, i64, Option<[u8; 32]>, bool)> {
        let mut held = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner());
        let target = held.as_ref()?;
        if target.key_fp != key_fp {
            *held = None;
            return None;
        }
        target
            .snapshot_confirmed
            .then(|| (target.log.clone(), target.seq, target.snapshot_fp, target.needs_post_unlock_push))
    }

    async fn snapshot_matches_confirmed(&self, run: &Run<'_>, confirmed_fp: Option<[u8; 32]>) -> Result<bool> {
        let Some(expected) = confirmed_fp else {
            return Ok(false);
        };
        Ok(self.core.snapshot_state_fingerprint(run).await? == Some(expected))
    }

    /// Replaces the key ([rekey] makes the new one current and findable),
    /// then writes a snapshot under it at once, so a device that has only the
    /// new key has the state whole. Batches before it stay readable with the
    /// old key until the server drops them.
    pub async fn rotate<F: Future<Output = Result<()>> + Send>(&self, rekey: F) -> Result<()> {
        let run = self.core.run().await?;
        self.flush_pending_snapshot().await?;
        self.flush_accepted_append(&run).await?;
        let superseded = match Box::pin(self.pull_in(&run)).await {
            Ok(()) => None,
            Err(Error::Untrusted(_) | Error::Unreadable(_)) => {
                // Recover independently verifiable valid batches beyond the
                // rejected batch before rekeying and superseding history.
                Some(Box::pin(self.recover_valid_batches(&run, None, None)).await?)
            }
            Err(e) => return Err(e),
        };
        let key_before = self.core.seal.name_of(ROTATION_KEY_DOMAIN);
        rekey.await?;
        let key_after = self.core.seal.name_of(ROTATION_KEY_DOMAIN);
        let new_rotation = key_after != key_before;
        if new_rotation {
            // A fresh key was installed: drop any prior superseding batch
            // (sealed under the old key), any prior accepted target, and any
            // unaccepted batch sealed under the old key.
            *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
            *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
            let mut held = self.unanswered.lock().unwrap_or_else(|e| e.into_inner());
            if held.as_ref().is_some_and(|p| p.accepted.is_none()) {
                *held = None;
            }
        }
        if let Some(scanned_head) = superseded {
            return Box::pin(self.append_and_snapshot_superseding(&run, scanned_head)).await;
        }
        if !new_rotation
            && let Some((c_log, c_seq, c_fp, needs_push)) = self.confirmed_superseding_target(&key_after)
            && self.core.get(LOG).await?.as_deref() == Some(c_log.as_str())
        {
            let cursor = self.core.get_int(CURSOR).await?;
            if cursor >= c_seq {
                *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
                let matches = cursor == c_seq && self.snapshot_matches_confirmed(&run, c_fp).await?;
                let needs_push = needs_push || self.has_unsent_local_records(&run, Some(&c_log)).await?;
                Box::pin(self.finish_after_confirmed_target(&run, &c_log, c_seq, matches, needs_push)).await?;
                *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                return Ok(());
            }
        }
        *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        Box::pin(self.append_and_snapshot(&run)).await
    }

    /// Syncs local records and writes a fresh snapshot at the new head under
    /// the current key, superseding any older unreadable or unbound legacy log
    /// history while recovering independently valid batches that follow it.
    pub async fn compact(&self) -> Result<()> {
        let run = self.core.run().await?;
        self.flush_pending_snapshot().await?;
        self.flush_accepted_append(&run).await?;
        let superseded = match Box::pin(self.pull_in(&run)).await {
            Ok(()) => None,
            Err(Error::Untrusted(_) | Error::Unreadable(_)) => {
                Some(Box::pin(self.recover_valid_batches(&run, None, None)).await?)
            }
            Err(e) => return Err(e),
        };
        if let Some(scanned_head) = superseded {
            return Box::pin(self.append_and_snapshot_superseding(&run, scanned_head)).await;
        }
        // If `pull_in` loaded our already-confirmed superseding snapshot (for
        // example after covered history was compacted away), saw no newer
        // batches past it, and local records still match that snapshot, finish
        // without appending or putting another snapshot.
        let key_fp = self.core.seal.name_of(ROTATION_KEY_DOMAIN);
        if let Some((c_log, c_seq, c_fp, needs_push)) = self.confirmed_superseding_target(&key_fp)
            && self.core.get(LOG).await?.as_deref() == Some(c_log.as_str())
        {
            let cursor = self.core.get_int(CURSOR).await?;
            if cursor >= c_seq {
                *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
                let matches = cursor == c_seq && self.snapshot_matches_confirmed(&run, c_fp).await?;
                let needs_push = needs_push || self.has_unsent_local_records(&run, Some(&c_log)).await?;
                Box::pin(self.finish_after_confirmed_target(&run, &c_log, c_seq, matches, needs_push)).await?;
                *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                return Ok(());
            }
        }
        *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let _ = Box::pin(self.push(&run)).await?;
        Box::pin(self.append_and_snapshot(&run)).await
    }

    /// Advances the log past any previous snapshot and lands a snapshot sealed
    /// with this device's current key, retrying briefly if another device
    /// compacted concurrently.
    async fn append_and_snapshot(&self, run: &Run<'_>) -> Result<()> {
        for _ in 0..3 {
            // A snapshot goes past the last one: an empty batch advances head
            // even when this device had no local records to push.
            let body = self.core.seal.seal(&engine::encode(&[], Map::new())?)?;
            let last = self.core.get_hlc(SENT).await?;
            self.append(
                run,
                Batch { key: engine::new_key(), body, blobs: Vec::new(), last, join_last: None, join_for_log: None, mark_joined: false },
            )
            .await?;
            self.pull_in(run).await?;
            match self.write_snapshot(run).await? {
                SnapWritten::Written(_) => return Ok(()),
                SnapWritten::AlreadyCovered => continue,
                SnapWritten::Skipped => return Err(Error::Host("no snapshot written".into())),
            }
        }
        Err(Error::Host("snapshot stayed stale after retries".into()))
    }

    /// Scans remote batches from local `(CURSOR, LOG)` (or starting at
    /// [start_after] on [target_log]), applying every independently verifiable
    /// valid batch into local host state while skipping only batches/snapshots
    /// that fail with `Untrusted` or `Unreadable` — without advancing persisted
    /// `CURSOR`. Returns the confirmed `(log, head)` when the end of the log is
    /// reached.
    async fn recover_valid_batches(
        &self,
        run: &Run<'_>,
        start_after: Option<(String, i64)>,
        stop_at_seq: Option<i64>,
    ) -> Result<Option<(String, i64)>> {
        let scan = async {
            self.core.begin_read();
            let mut covering: Option<Option<Covering>> = None;
            let (mut log, mut cursor) = match start_after {
                Some((l, c)) => (Some(l), c),
                None => {
                    let c = self.core.get_int(CURSOR).await?;
                    let l = if c == 0 { None } else { self.core.get(LOG).await? };
                    (l, c)
                }
            };
            let mut head = cursor;
            let mut head_confirmed = cursor > 0;
            let mut compactions = 0usize;
            loop {
                match self.transport.read_recovering(cursor, log.clone()).await? {
                    RecoveryPage::Compacted { log: compacted_log } => {
                        compactions += 1;
                        if compactions > MAX_SCAN_COMPACTIONS {
                            return Err(Error::Remote("log kept compacting during recovery scan".into()));
                        }
                        match self.transport.snapshot_recovering().await? {
                            SnapshotRecovery::Missing => {
                                log = compacted_log;
                                if cursor == 0 {
                                    break;
                                }
                                cursor = 0;
                                head = 0;
                                head_confirmed = false;
                                continue;
                            }
                            SnapshotRecovery::Verified(snapshot) => {
                                match self.core.decode_bound(&snapshot.body, &format!("snapshot {}", snapshot.seq)).await {
                                    Ok(ops) => {
                                        self.core.apply_bound_recovering(run, ops, snapshot.signed).await?;
                                    }
                                    Err(Error::Untrusted(msg) | Error::Unreadable(msg)) => {
                                        self.core.host.warn(format!("Sync recovery skipped snapshot {}: {msg}", snapshot.seq));
                                    }
                                    Err(other) => return Err(other),
                                }
                                log = Some(snapshot.log);
                                cursor = snapshot.seq;
                                head = snapshot.seq;
                                head_confirmed = snapshot.seq > 0;
                                if stop_at_seq.is_some_and(|limit| head_confirmed && head >= limit) {
                                    break;
                                }
                            }
                            SnapshotRecovery::Rejected { log: snap_log, seq: snap_seq, reason } => {
                                self.core.host.warn(format!("Sync recovery skipped snapshot {snap_seq}: {reason}"));
                                let advances = snap_seq > 0 && (log.as_deref() != Some(snap_log.as_str()) || snap_seq > cursor);
                                if !advances {
                                    return Err(Error::Untrusted(format!(
                                        "rejected snapshot {snap_log}@{snap_seq} did not advance recovery cursor"
                                    )));
                                }
                                // Never treat an unverified rejected snapshot's seq as a confirmed
                                // coverage head on its own: advance only the scanning cursor and
                                // require subsequent `read_recovering` confirmation.
                                log = Some(snap_log);
                                cursor = snap_seq;
                                head = 0;
                                head_confirmed = false;
                            }
                        }
                    }
                    RecoveryPage::Batches { log: page_log, batches, more } => {
                        let switched_log = page_log.as_ref().is_some_and(|l| log.as_deref() != Some(l.as_str()));
                        if switched_log && (log.is_some() || cursor > 0) {
                            compactions += 1;
                            if compactions > MAX_SCAN_COMPACTIONS {
                                return Err(Error::Remote("log kept switching during recovery scan".into()));
                            }
                        }
                        let prev_cursor = if switched_log { 0 } else { cursor };
                        if let Some(l) = page_log.as_ref()
                            && switched_log
                        {
                            head = 0;
                            head_confirmed = false;
                            log = Some(l.clone());
                        }
                        let mut page_max = None;
                        let mut stopped = false;
                        for item in batches {
                            let (seq, body, signed) = match item {
                                RecoveryBatch::Rejected { seq, reason } => {
                                    if stop_at_seq.is_some_and(|limit| seq > limit) {
                                        stopped = true;
                                        break;
                                    }
                                    page_max = Some(page_max.map_or(seq, |m: i64| m.max(seq)));
                                    self.core.host.warn(format!("Sync recovery skipped batch {seq}: {reason}"));
                                    continue;
                                }
                                RecoveryBatch::Valid { seq, body, signed } => (seq, body, signed),
                            };
                            if stop_at_seq.is_some_and(|limit| seq > limit) {
                                stopped = true;
                                break;
                            }
                            page_max = Some(page_max.map_or(seq, |m: i64| m.max(seq)));
                            let mut ops = match self.core.decode_bound(&body, &format!("batch {seq}")).await {
                                Ok(ops) => ops,
                                Err(Error::Untrusted(msg) | Error::Unreadable(msg)) => {
                                    self.core.host.warn(format!("Sync recovery skipped batch {seq}: {msg}"));
                                    continue;
                                }
                                Err(other) => return Err(other),
                            };
                            if !signed
                                && let Some((batch_ops, bindings)) = ops.as_mut()
                                && batch_ops.iter().any(|op| engine::blob_of(&op.d).is_some())
                            {
                                if covering.is_none() {
                                    covering = Some(if self.transport.signs_blobs() {
                                        match self.signed_snapshot_covering().await {
                                            Ok(c) => c,
                                            Err(Error::Untrusted(_) | Error::Unreadable(_)) => None,
                                            Err(other) => return Err(other),
                                        }
                                    } else {
                                        None
                                    });
                                }
                                if let Some(Some(c)) = &covering
                                    && log.as_ref() == Some(&c.log)
                                    && c.seq >= seq
                                {
                                    bindings.covering = Some(Arc::clone(&c.blobs));
                                }
                            }
                            self.core.apply_bound_recovering(run, ops, signed).await?;
                        }
                        if let Some(m) = page_max {
                            head = head.max(m);
                            cursor = head;
                            head_confirmed = true;
                        }
                        if stopped || !more || stop_at_seq.is_some_and(|limit| head_confirmed && head >= limit) {
                            break;
                        }
                        if page_max.is_none_or(|m| m <= prev_cursor) {
                            return Err(Error::Remote("log scan reported more batches without advancing cursor".into()));
                        }
                    }
                }
            }
            Ok(log.filter(|_| head_confirmed && head > 0).map(|l| (l, head)))
        }
        .await;
        match scan {
            Ok(found) => {
                self.core.reading(run, Ok(())).await?;
                Ok(found)
            }
            Err(e) => {
                // Propagate the real error through `core.reading` so
                // `Error::TooNew` still updates the `too_new` watch channel.
                self.core.reading(run, Err(e)).await?;
                Ok(None)
            }
        }
    }

    /// Discovers the remote `(log, head)` without decoding historical batches,
    /// paginating across all available pages (and handling compaction) when the
    /// remote log is full. Requires strict cursor progress on every page so
    /// logs of any length succeed while stalled pagination fails immediately.
    async fn discover_remote_head(&self, start_after: Option<(String, i64)>) -> Result<(String, i64)> {
        let (mut log, mut cursor) = match start_after {
            Some((l, c)) => (Some(l), c),
            None => {
                let c = self.core.get_int(CURSOR).await?;
                let l = if c == 0 { None } else { self.core.get(LOG).await? };
                (l, c)
            }
        };
        let mut head = cursor;
        let mut head_confirmed = cursor > 0;
        let mut compactions = 0usize;
        loop {
            match self.transport.read_recovering(cursor, log.clone()).await? {
                RecoveryPage::Batches { log: Some(l), batches, more } => {
                    let switched_log = log.as_deref() != Some(l.as_str());
                    if switched_log && (log.is_some() || cursor > 0) {
                        compactions += 1;
                        if compactions > MAX_SCAN_COMPACTIONS {
                            return Err(Error::Remote("log kept switching during head discovery".into()));
                        }
                    }
                    let prev_cursor = if switched_log { 0 } else { cursor };
                    if switched_log {
                        // Switched to a different log; reset head to this log's batches.
                        head = 0;
                        head_confirmed = false;
                    }
                    log = Some(l);
                    let page_max = batches
                        .iter()
                        .map(|b| match b {
                            RecoveryBatch::Valid { seq, .. } | RecoveryBatch::Rejected { seq, .. } => *seq,
                        })
                        .max();
                    if let Some(m) = page_max {
                        head = head.max(m);
                        cursor = head;
                        head_confirmed = true;
                    }
                    if !more {
                        break;
                    }
                    if page_max.is_none_or(|m| m <= prev_cursor) {
                        return Err(Error::Remote("log head scan reported more batches without advancing cursor".into()));
                    }
                }
                RecoveryPage::Batches { log: None, .. } => return Err(Error::LogFull),
                RecoveryPage::Compacted { .. } => {
                    compactions += 1;
                    if compactions > MAX_SCAN_COMPACTIONS {
                        return Err(Error::Remote("log kept compacting during head discovery".into()));
                    }
                    match self.transport.snapshot_recovering().await? {
                        SnapshotRecovery::Verified(snap) => {
                            log = Some(snap.log);
                            cursor = snap.seq;
                            head = snap.seq;
                            head_confirmed = snap.seq > 0;
                        }
                        SnapshotRecovery::Rejected { log: snap_log, seq: snap_seq, reason } => {
                            self.core.host.warn(format!("Sync head discovery skipped snapshot {snap_seq}: {reason}"));
                            let advances = snap_seq > 0 && (log.as_deref() != Some(snap_log.as_str()) || snap_seq > cursor);
                            if !advances {
                                return Err(Error::Untrusted(format!(
                                    "rejected snapshot {snap_log}@{snap_seq} did not advance head discovery cursor"
                                )));
                            }
                            log = Some(snap_log);
                            cursor = snap_seq;
                            head = 0;
                            head_confirmed = false;
                        }
                        SnapshotRecovery::Missing => {
                            if cursor == 0 {
                                return Err(Error::LogFull);
                            }
                            log = None;
                            cursor = 0;
                            head = 0;
                            head_confirmed = false;
                        }
                    }
                }
            }
        }
        match log {
            Some(l) if head_confirmed && head > 0 => Ok((l, head)),
            _ => Err(Error::LogFull),
        }
    }

    async fn checkpoint_superseding_batch(&self, batch: &Batch, appended: &Appended) -> Result<()> {
        let mut state = Vec::new();
        let current_sent = self.core.get_hlc(SENT).await?;
        if batch.last > current_sent {
            state.push((SENT, Some(hlc_text(batch.last))));
        }
        if batch.join_for_log.as_deref().is_none_or(|exp| exp == appended.log) {
            if batch.mark_joined {
                state.push((JOINED, Some(appended.log.clone())));
                state.push((JOIN_LOG, None));
                state.push((JOIN_SENT, None));
            } else if let Some(j) = &batch.join_last {
                state.push((JOIN_LOG, Some(appended.log.clone())));
                state.push((JOIN_SENT, Some(j.encode())));
            }
        }
        if !state.is_empty() {
            self.core.put(state).await?;
        }
        Ok(())
    }

    /// Sends one superseding batch idempotently (retaining it in
    /// `pending_superseding_append` across ambiguous failures), checkpointing
    /// `SENT`/`JOIN*` without advancing `(LOG, CURSOR)`.
    async fn send_superseding_batch(&self, pending: PendingSupersedingAppend) -> Result<Result<Appended, ()>> {
        *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = Some(pending.clone());
        match self
            .transport
            .append_with_blobs(pending.batch.key.clone(), pending.batch.body.clone(), pending.batch.blobs.clone())
            .await
        {
            Ok(appended) => {
                self.checkpoint_superseding_batch(&pending.batch, &appended).await?;
                *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
                Ok(Ok(appended))
            }
            Err(Error::AppendPersistFailed { detail, .. }) => {
                // Retain the committed batch so the next retry flushes the
                // transport's receipt cache without posting a duplicate batch.
                Err(Error::Host(detail))
            }
            Err(Error::LogFull) => {
                *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
                Ok(Err(()))
            }
            Err(e @ (Error::Refused(_) | Error::SignedOut | Error::BlobMissing(_))) => {
                *self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner()) = None;
                Err(e)
            }
            Err(e) => Err(e),
        }
    }

    /// Checks locally (zero network calls) whether this device has carried
    /// local records not yet sent to `target_log` (falling back to persisted
    /// `LOG` when `target_log` is `None`).
    async fn has_unsent_local_records(&self, run: &Run<'_>, target_log: Option<&str>) -> Result<bool> {
        let core = &self.core;
        core.host.stamp().await?;
        let effective_log = match target_log {
            Some(l) => Some(l.to_string()),
            None => core.get(LOG).await?,
        };
        let joining = effective_log.is_none() || core.get(JOINED).await? != effective_log;
        let join_sent = if joining && effective_log.is_some() && core.get(JOIN_LOG).await? == effective_log {
            core.get(JOIN_SENT).await?.and_then(|raw| JoinCursor::decode(&raw))
        } else {
            None
        };
        let sent = core.get_hlc(SENT).await?;
        let mut all = if joining { core.host.all().await? } else { core.host.pending(sent).await? };
        if joining && let Some(after) = &join_sent {
            all.retain(|r| (&r.h, &r.c, &r.id) > (&after.h, &after.c, &after.id));
        }
        Ok(all.iter().any(|r| run.carries(&r.c)))
    }

    /// Publishes unsent local records as real batches during superseding
    /// compaction (honoring `JOINED` / `pending(SENT)` and updating
    /// `SENT`/`JOIN_SENT` without advancing `CURSOR`), falling back to an empty
    /// head-advancing batch only when there are no unsent local records.
    async fn push_batches_for_superseding(
        &self,
        run: &Run<'_>,
        key_fp: &str,
        covered_through: Option<&(String, i64)>,
    ) -> Result<SupersedingPush> {
        let core = &self.core;
        let mut last_appended: Option<Appended> = None;

        // First replay any retained superseding batch sealed under the current key.
        let existing_pending = {
            let mut held = self.pending_superseding_append.lock().unwrap_or_else(|e| e.into_inner());
            match held.as_ref() {
                Some(p) if p.key_fp == key_fp => Some(p.clone()),
                _ => {
                    *held = None;
                    None
                }
            }
        };
        if let Some(pending) = existing_pending {
            let carries = pending.carries_records;
            match self.send_superseding_batch(pending).await {
                Ok(Ok(appended)) => {
                    last_appended = Some(appended);
                }
                Ok(Err(())) => {
                    let had_unsent_records = carries || self.has_unsent_local_records(run, covered_through.map(|(l, _)| l.as_str())).await?;
                    return Ok(SupersedingPush::LogFull { had_unsent_records });
                }
                Err(Error::BlobMissing(name)) => {
                    core.host.warn(format!("Sync rebuilding superseding batch after missing blob {name}"));
                }
                Err(e) => return Err(e),
            }
        }

        for attempt in 0..2 {
            core.host.stamp().await?;
            let persisted_log = core.get(LOG).await?;
            let effective_log = last_appended
                .as_ref()
                .map(|a| a.log.clone())
                .or_else(|| covered_through.map(|(l, _)| l.clone()))
                .or(persisted_log);
            let joining = effective_log.is_none() || core.get(JOINED).await? != effective_log;
            let join_sent = if joining && effective_log.is_some() && core.get(JOIN_LOG).await? == effective_log {
                core.get(JOIN_SENT).await?.and_then(|raw| JoinCursor::decode(&raw))
            } else {
                None
            };
            let sent = core.get_hlc(SENT).await?;
            let mut all = if joining { core.host.all().await? } else { core.host.pending(sent).await? };
            if joining {
                all.sort_by(|a, b| a.h.cmp(&b.h).then_with(|| a.c.cmp(&b.c)).then_with(|| a.id.cmp(&b.id)));
                if let Some(after) = &join_sent {
                    all.retain(|r| (&r.h, &r.c, &r.id) > (&after.h, &after.c, &after.id));
                }
            }
            let carried: Vec<_> = all.iter().filter(|r| run.carries(&r.c)).cloned().collect();
            let (ops, complete, bindings) = core.ops_of_prepared(&carried).await?;
            let stopped = ops.last().map(|p| p.snapshot_h);
            let stamped: Vec<_> = if complete { all } else { all.into_iter().filter(|r| stopped.is_some_and(|h| r.h <= h)).collect() };
            let mine = core.device().await?;
            let mut last = sent;
            let mut join_last = join_sent.clone();
            let mut join_log = if joining && join_sent.is_some() { effective_log.clone() } else { None };
            let batches = core.batches_prepared(ops, &bindings)?;
            let had_batches = !batches.is_empty();
            let last_idx = batches.len().saturating_sub(1);
            let mut rebuild_for_missing_blob = false;
            for (idx, (chunk, body)) in batches.into_iter().enumerate() {
                let mut blobs = Vec::new();
                for p in &chunk {
                    if let Some(name) = engine::blob_of(&p.op.d) {
                        blobs.push(name.to_string());
                    }
                    if p.snapshot_h.device == mine && Some(p.snapshot_h) > last {
                        last = Some(p.snapshot_h);
                    }
                    if joining {
                        let cur = JoinCursor { h: p.snapshot_h, c: p.op.c.clone(), id: p.op.id.clone() };
                        if join_last.as_ref().is_none_or(|prev| cur > *prev) {
                            join_last = Some(cur);
                        }
                    }
                }
                let mark_joined = joining && complete && idx == last_idx;
                let batch_join = if joining && !mark_joined { join_last.clone() } else { None };
                let join_for_log = if joining { join_log.clone() } else { None };
                let pending = PendingSupersedingAppend {
                    batch: Batch { key: engine::new_key(), body, blobs, last, join_last: batch_join, join_for_log, mark_joined },
                    key_fp: key_fp.to_string(),
                    carries_records: true,
                };
                match self.send_superseding_batch(pending).await {
                    Ok(Ok(appended)) => {
                        if joining && join_log.is_none() {
                            join_log = Some(appended.log.clone());
                        }
                        last_appended = Some(appended);
                    }
                    Ok(Err(())) => return Ok(SupersedingPush::LogFull { had_unsent_records: true }),
                    Err(Error::BlobMissing(name)) if attempt == 0 => {
                        core.host.warn(format!("Sync rebuilding superseding batch after concurrent blob deletion: {name}"));
                        rebuild_for_missing_blob = true;
                        break;
                    }
                    Err(e) => return Err(e),
                }
            }
            if rebuild_for_missing_blob {
                continue;
            }
            let newest = stamped
                .iter()
                .map(|r| r.h)
                .filter(|h| h.device == mine)
                .fold(last, |a, h| if Some(h) > a { Some(h) } else { a });
            if newest != last {
                core.put(vec![(SENT, Some(hlc_text(newest)))]).await?;
            }
            if let Some(appended) = last_appended {
                if !had_batches && joining && complete {
                    core.put(vec![(JOINED, Some(appended.log.clone())), (JOIN_LOG, None), (JOIN_SENT, None)]).await?;
                }
                return Ok(SupersedingPush::Appended(appended));
            }
            // No unsent local records to publish: append an empty batch to
            // advance head past any prior snapshot.
            let body = core.seal.seal(&engine::encode(&[], Map::new())?)?;
            let empty_pending = PendingSupersedingAppend {
                batch: Batch {
                    key: engine::new_key(),
                    body,
                    blobs: Vec::new(),
                    last: newest,
                    join_last: None,
                    join_for_log: if joining { join_log.clone() } else { None },
                    mark_joined: joining && complete,
                },
                key_fp: key_fp.to_string(),
                carries_records: false,
            };
            return match self.send_superseding_batch(empty_pending).await? {
                Ok(appended) => Ok(SupersedingPush::Appended(appended)),
                Err(()) => Ok(SupersedingPush::LogFull { had_unsent_records: false }),
            };
        }
        Err(Error::Host("superseding batch rebuild exhausted retries".into()))
    }

    async fn finish_after_confirmed_target(
        &self,
        run: &Run<'_>,
        target_log: &str,
        target_seq: i64,
        snapshot_matches: bool,
        needs_post_unlock_push: bool,
    ) -> Result<()> {
        if snapshot_matches && !needs_post_unlock_push {
            return Ok(());
        }
        let pushed = Box::pin(self.push(run)).await?;
        let log_after_push = self.core.get(LOG).await?;
        let cursor_after_push = self.core.get_int(CURSOR).await?;
        let cursor_moved = log_after_push.as_deref() != Some(target_log) || cursor_after_push > target_seq;
        let appended_past = pushed.last_appended.as_ref().is_some_and(|(l, seq)| l != target_log || *seq > target_seq);
        let moved_past_target = cursor_moved || appended_past;
        match pushed.snapshot {
            Some(SnapWritten::Written(_)) if cursor_moved => return Ok(()),
            Some(SnapWritten::Skipped) => return Err(Error::Host("no snapshot written".into())),
            Some(SnapWritten::AlreadyCovered) => {
                Box::pin(self.append_and_snapshot(run)).await?;
                return Ok(());
            }
            _ => {}
        }
        if moved_past_target {
            Box::pin(self.pull_in(run)).await?;
            match Box::pin(self.write_snapshot(run)).await? {
                SnapWritten::Written(_) => return Ok(()),
                SnapWritten::AlreadyCovered => {}
                SnapWritten::Skipped => return Err(Error::Host("no snapshot written".into())),
            }
        } else if snapshot_matches {
            return Ok(());
        }
        Box::pin(self.append_and_snapshot(run)).await
    }

    /// Writes a fresh snapshot covering this device's trusted local state (plus
    /// all independently verifiable valid batches recovered from the log) at
    /// the remote head, without accepting rejected untrusted/unreadable batches.
    async fn append_and_snapshot_superseding(
        &self,
        run: &Run<'_>,
        mut covered_through: Option<(String, i64)>,
    ) -> Result<()> {
        for _ in 0..3 {
            let key_fp = self.core.seal.name_of(ROTATION_KEY_DOMAIN);
            let existing_target = {
                let mut held = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner());
                if held.as_ref().is_some_and(|t| t.key_fp != key_fp) {
                    *held = None;
                }
                match (held.clone(), covered_through.as_ref()) {
                    (Some(mut target), Some((s_log, s_seq))) if s_log == &target.log => {
                        // Reuse the target when head has not moved; if recovery
                        // confirmed a newer head on the same log, extend the
                        // target through that head (requiring a fresh snapshot
                        // covering the new batches) without an extra append.
                        if *s_seq > target.seq {
                            target.seq = *s_seq;
                            target.snapshot_confirmed = false;
                            target.snapshot_fp = None;
                            *held = Some(target.clone());
                        }
                        Some(target)
                    }
                    (Some(target), Some((s_log, _))) if s_log != &target.log => {
                        *held = None;
                        None
                    }
                    (target, _) => target,
                }
            };
            // If our superseding snapshot at `target` is already confirmed
            // committed and watermark-persisted (either just flushed or saved
            // before a prior local cursor write failed), reconcile against the
            // current log and resume only the local cursor checkpoint without
            // repeating the append or snapshot PUT.
            if let Some(target) = existing_target.as_ref().filter(|t| t.snapshot_confirmed) {
                let current_head = match covered_through.as_ref() {
                    Some((s_log, s_seq)) => Some((s_log.clone(), *s_seq)),
                    None => Box::pin(self.recover_valid_batches(run, None, None)).await?,
                };
                covered_through = current_head.clone();
                // If recovery refreshed the sync key, the previously confirmed
                // snapshot is under an older key and must not be reused.
                if self.core.seal.name_of(ROTATION_KEY_DOMAIN) != target.key_fp {
                    *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    continue;
                }
                match current_head {
                    Some((ref h_log, h_seq)) if h_log == &target.log && h_seq == target.seq => {
                        self.core
                            .put(vec![(LOG, Some(target.log.clone())), (CURSOR, Some(target.seq.to_string()))])
                            .await?;
                        let matches = self.snapshot_matches_confirmed(run, target.snapshot_fp).await?;
                        let needs_push = target.needs_post_unlock_push || self.has_unsent_local_records(run, Some(&target.log)).await?;
                        Box::pin(self.finish_after_confirmed_target(run, &target.log, target.seq, matches, needs_push)).await?;
                        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                        return Ok(());
                    }
                    Some((ref h_log, h_seq)) if h_log == &target.log && h_seq > target.seq => {
                        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = Some(SupersedingTarget {
                            log: target.log.clone(),
                            seq: h_seq,
                            key_fp: target.key_fp.clone(),
                            snapshot_confirmed: false,
                            snapshot_fp: None,
                            needs_post_unlock_push: target.needs_post_unlock_push,
                        });
                        continue;
                    }
                    Some((ref h_log, _)) if h_log != &target.log => {
                        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                        continue;
                    }
                    Some(_) | None => {
                        return Err(Error::Untrusted(format!(
                            "log recovery could not confirm coverage through {}@{}",
                            target.log, target.seq
                        )));
                    }
                }
            }
            let (target_log, target_seq, mut needs_post_unlock_push) = match existing_target {
                Some(target) => {
                    let needs_push = target.needs_post_unlock_push || self.has_unsent_local_records(run, Some(&target.log)).await?;
                    if needs_push && !target.needs_post_unlock_push {
                        let mut held = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner());
                        if let Some(t) = held.as_mut()
                            && t.log == target.log
                            && t.seq == target.seq
                        {
                            t.needs_post_unlock_push = true;
                        }
                    }
                    (target.log, target.seq, needs_push)
                }
                None => {
                    let (target, needs_push) = match Box::pin(self.push_batches_for_superseding(run, &key_fp, covered_through.as_ref())).await? {
                        SupersedingPush::Appended(appended) => ((appended.log, appended.seq), false),
                        SupersedingPush::LogFull { had_unsent_records } => {
                            (self.discover_remote_head(covered_through.clone()).await?, had_unsent_records)
                        }
                    };
                    *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = Some(SupersedingTarget {
                        log: target.0.clone(),
                        seq: target.1,
                        key_fp: self.core.seal.name_of(ROTATION_KEY_DOMAIN),
                        snapshot_confirmed: false,
                        snapshot_fp: None,
                        needs_post_unlock_push: needs_push,
                    });
                    (target.0, target.1, needs_push)
                }
            };
            // Confirm coverage through `(target_log, target_seq)` incrementally
            // from `covered_through` when already on `target_log` (avoiding
            // rereading full history), while still scanning from `(CURSOR, LOG)`
            // whenever no prior scan covered `target_log`.
            let already_covered = matches!(
                covered_through.as_ref(),
                Some((l, seq)) if l == &target_log && *seq >= target_seq
            );
            if !already_covered {
                let start_after = covered_through
                    .as_ref()
                    .filter(|(l, seq)| l == &target_log && *seq < target_seq)
                    .cloned();
                let recovered = Box::pin(self.recover_valid_batches(run, start_after, Some(target_seq))).await?;
                if let Some(ref found) = recovered {
                    covered_through = Some(found.clone());
                }
                if !matches!(recovered, Some((ref l, seq)) if l == &target_log && seq >= target_seq) {
                    // Only drop the retained target when the remote log itself is
                    // confirmed to be a different log (definitively superseded).
                    if matches!(recovered, Some((ref l, _)) if l != &target_log) {
                        *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    }
                    return Err(Error::Untrusted(format!(
                        "log recovery could not confirm coverage through {target_log}@{target_seq}"
                    )));
                }
            }
            if !needs_post_unlock_push && self.has_unsent_local_records(run, Some(&target_log)).await? {
                needs_post_unlock_push = true;
                let mut held = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(t) = held.as_mut()
                    && t.log == target_log
                    && t.seq == target_seq
                {
                    t.needs_post_unlock_push = true;
                }
            }
            // Only advance local `(LOG, CURSOR)` AFTER the superseding snapshot
            // actually lands, and retain the confirmed target until
            // `finish_after_confirmed_target` succeeds so cursor-write or
            // post-unlock push failures resume without repeating append or
            // snapshot PUT.
            match Box::pin(self.write_snapshot_at(run, target_log.clone(), target_seq)).await? {
                SnapWritten::Written(written) => {
                    *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = Some(SupersedingTarget {
                        log: target_log.clone(),
                        seq: target_seq,
                        key_fp: written.key_fp.clone(),
                        snapshot_confirmed: true,
                        snapshot_fp: written.snapshot_fp,
                        needs_post_unlock_push,
                    });
                    let needs_push = needs_post_unlock_push || self.has_unsent_local_records(run, Some(&target_log)).await?;
                    if needs_push != needs_post_unlock_push
                        && let Some(t) = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
                        && t.log == target_log
                        && t.seq == target_seq
                    {
                        t.needs_post_unlock_push = true;
                    }
                    self.core
                        .put(vec![(LOG, Some(target_log.clone())), (CURSOR, Some(target_seq.to_string()))])
                        .await?;
                    Box::pin(self.finish_after_confirmed_target(run, &target_log, target_seq, true, needs_push)).await?;
                    *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    return Ok(());
                }
                SnapWritten::AlreadyCovered => {
                    *self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    continue;
                }
                SnapWritten::Skipped => return Err(Error::Host("no snapshot written".into())),
            }
        }
        Err(Error::Host("snapshot stayed stale after retries".into()))
    }

    /// Checkpoints any previously accepted append whose local `core.put(state)`
    /// had not yet succeeded, without resending the batch.
    async fn flush_accepted_append(&self, run: &Run<'_>) -> Result<()> {
        let pending = {
            let held = self.unanswered.lock().unwrap_or_else(|e| e.into_inner());
            held.as_ref().filter(|p| p.accepted.is_some()).cloned()
        };
        if let Some(pending) = pending {
            self.append_pending(run, pending).await?;
        }
        Ok(())
    }

    async fn pull_in(&self, run: &Run<'_>) -> Result<()> {
        let read = self.read(run).await;
        self.core.reading(run, read).await
    }

    async fn read(&self, run: &Run<'_>) -> Result<()> {
        self.core.begin_read();
        // What a verified signed snapshot covers, fetched once a read needs it.
        let mut covering: Option<Option<Covering>> = None;
        let mut compactions = 0usize;
        loop {
            let cursor = self.core.get_int(CURSOR).await?;
            let log = if cursor == 0 { None } else { self.core.get(LOG).await? };
            match self.transport.read(cursor, log.clone()).await? {
                Page::Compacted { log: compacted_log } => {
                    compactions += 1;
                    if compactions > MAX_SCAN_COMPACTIONS {
                        return Err(Error::Remote("log kept compacting during read".into()));
                    }
                    let Some(snapshot) = self.transport.snapshot().await? else {
                        // A log made anew, with nothing covering it: read it
                        // from its start.
                        self.core.put(vec![(LOG, compacted_log), (CURSOR, Some("0".into()))]).await?;
                        if cursor == 0 {
                            return Ok(());
                        }
                        continue;
                    };
                    let ops = self.core.decode_bound(&snapshot.body, &format!("snapshot {}", snapshot.seq)).await?;
                    self.core
                        .apply_bound(run, ops, snapshot.signed, self.state(vec![(LOG, Some(snapshot.log)), (CURSOR, Some(snapshot.seq.to_string()))]), false)
                        .await?;
                }
                Page::Batches { log: page_log, batches, more } => {
                    let switched_log = page_log.as_ref().is_some_and(|l| log.as_deref() != Some(l.as_str()));
                    if switched_log && (log.is_some() || cursor > 0) {
                        compactions += 1;
                        if compactions > MAX_SCAN_COMPACTIONS {
                            return Err(Error::Remote("log kept switching during read".into()));
                        }
                    }
                    let persisted_log = page_log.or(log);
                    let prev_cursor = if switched_log { 0 } else { cursor };
                    let mut current_cursor = prev_cursor;
                    for (seq, body, signed) in batches {
                        if seq <= current_cursor {
                            return Err(Error::Remote(format!(
                                "log read batch seq {seq} did not advance past cursor {current_cursor}"
                            )));
                        }
                        current_cursor = seq;
                        let mut ops = self.core.decode_bound(&body, &format!("batch {seq}")).await?;
                        // An unsigned batch accepted here predates signing: a
                        // blob it names is bound by a signed snapshot covering
                        // it, its own digest standing only where none does.
                        if !signed
                            && let Some((batch_ops, bindings)) = ops.as_mut()
                            && batch_ops.iter().any(|op| engine::blob_of(&op.d).is_some())
                        {
                            if covering.is_none() {
                                // Only a store that signs verifies a snapshot's
                                // signature: elsewhere none covers the batch,
                                // which goes on without one.
                                covering = Some(if self.transport.signs_blobs() { self.signed_snapshot_covering().await? } else { None });
                            }
                            if let Some(Some(c)) = &covering
                                && persisted_log.as_ref() == Some(&c.log)
                                && c.seq >= seq
                            {
                                bindings.covering = Some(Arc::clone(&c.blobs));
                            }
                        }
                        self.core
                            .apply_bound(run, ops, signed, self.state(vec![(LOG, persisted_log.clone()), (CURSOR, Some(seq.to_string()))]), false)
                            .await?;
                    }
                    if !more {
                        return Ok(());
                    }
                    if current_cursor <= prev_cursor {
                        return Err(Error::Remote("log read reported more batches without advancing cursor".into()));
                    }
                }
            }
        }
    }

    /// What the snapshot covers, when it is signed.
    async fn signed_snapshot_covering(&self) -> Result<Option<Covering>> {
        let Some(snapshot) = self.transport.snapshot().await?.filter(|s| s.signed) else {
            return Ok(None);
        };
        let decoded = self.core.decode_bound(&snapshot.body, &format!("snapshot {}", snapshot.seq)).await?;
        Ok(decoded.map(|(ops, bindings)| Covering { log: snapshot.log, seq: snapshot.seq, blobs: Arc::new(bindings.covering_of(&ops)) }))
    }

    fn state(&self, values: Vec<(&str, Option<String>)>) -> Vec<(String, Option<String>)> {
        values.into_iter().map(|(k, v)| (format!("{PREFIX}{k}"), v)).collect()
    }

    async fn push(&self, run: &Run<'_>) -> Result<PushOutcome> {
        let core = &self.core;
        let mut compact = false;
        let mut last_appended: Option<(String, i64)> = None;
        // Before what is pending is read: it moves what was sent.
        let unanswered = {
            let mut held = self.unanswered.lock().unwrap_or_else(|e| e.into_inner());
            // Not sent as far as this device knows: what was sent did not
            // move, so its records are read and sent again below. Never expire
            // an already-accepted batch awaiting local checkpoint persistence.
            if held.as_ref().is_some_and(|p| p.accepted.is_none() && now_ms() - p.sent_at > UNANSWERED_MAX_MS) {
                *held = None;
            }
            held.clone()
        };
        if let Some(pending) = unanswered {
            match self.append_pending(run, pending).await {
                Ok(appended) => {
                    compact |= appended.compact;
                    last_appended = Some((appended.log, appended.seq));
                }
                // A referenced blob was removed before this batch committed:
                // `append_pending` already dropped `unanswered`, so fall
                // through to rebuild and re-upload pending records below.
                Err(Error::BlobMissing(name)) => {
                    core.host.warn(format!("Sync rebuilding pending batch after missing blob {name}"));
                }
                Err(e) => return Err(e),
            }
        }
        for attempt in 0..2 {
            core.host.stamp().await?;
            let log = core.get(LOG).await?;
            // Joining a log (the first time, or one made anew): every record goes,
            // whoever stamped it, so what this device holds reaches the others.
            let joining = log.is_none() || core.get(JOINED).await? != log;
            let join_sent = if joining && log.is_some() && core.get(JOIN_LOG).await? == log {
                core.get(JOIN_SENT).await?.and_then(|raw| JoinCursor::decode(&raw))
            } else {
                None
            };
            let sent = core.get_hlc(SENT).await?;
            let mut all = if joining { core.host.all().await? } else { core.host.pending(sent).await? };
            if joining {
                all.sort_by(|a, b| a.h.cmp(&b.h).then_with(|| a.c.cmp(&b.c)).then_with(|| a.id.cmp(&b.id)));
                if let Some(after) = &join_sent {
                    all.retain(|r| (&r.h, &r.c, &r.id) > (&after.h, &after.c, &after.id));
                }
            }
            let carried: Vec<_> = all.iter().filter(|r| run.carries(&r.c)).cloned().collect();
            let (ops, complete, bindings) = core.ops_of_prepared(&carried).await?;
            // A record that could not be read stops the send just before it, so it
            // and what follows are read again next time.
            let stopped = ops.last().map(|p| p.snapshot_h);
            let stamped: Vec<_> = if complete { all } else { all.into_iter().filter(|r| stopped.is_some_and(|h| r.h <= h)).collect() };
            let mine = core.device().await?;
            let mut last = sent;
            let mut join_last = join_sent.clone();
            let mut join_log = if joining && join_sent.is_some() { log.clone() } else { None };
            let batches = core.batches_prepared(ops, &bindings)?;
            let had_batches = !batches.is_empty();
            let last_idx = batches.len().saturating_sub(1);
            let mut rebuild_for_missing_blob = false;
            for (idx, (chunk, body)) in batches.into_iter().enumerate() {
                let mut blobs = Vec::new();
                for p in &chunk {
                    if let Some(name) = engine::blob_of(&p.op.d) {
                        blobs.push(name.to_string());
                    }
                    if p.snapshot_h.device == mine && Some(p.snapshot_h) > last {
                        last = Some(p.snapshot_h);
                    }
                    if joining {
                        let cur = JoinCursor { h: p.snapshot_h, c: p.op.c.clone(), id: p.op.id.clone() };
                        if join_last.as_ref().is_none_or(|prev| cur > *prev) {
                            join_last = Some(cur);
                        }
                    }
                }
                let mark_joined = joining && complete && idx == last_idx;
                let batch_join = if joining && !mark_joined { join_last.clone() } else { None };
                let join_for_log = if joining { join_log.clone() } else { None };
                let appended = match self
                    .append(
                        run,
                        Batch { key: engine::new_key(), body, blobs, last, join_last: batch_join, join_for_log, mark_joined },
                    )
                    .await
                {
                    Ok(appended) => appended,
                    Err(Error::BlobMissing(name)) if attempt == 0 => {
                        core.host.warn(format!("Sync rebuilding batch after concurrent blob deletion: {name}"));
                        rebuild_for_missing_blob = true;
                        break;
                    }
                    Err(e) => return Err(e),
                };
                if joining && join_log.is_none() {
                    join_log = Some(appended.log.clone());
                }
                compact |= appended.compact;
                last_appended = Some((appended.log, appended.seq));
            }
            if rebuild_for_missing_blob {
                continue;
            }
            // Past what was left out too, so it is not looked at again.
            let newest = stamped.iter().map(|r| r.h).filter(|h| h.device == mine).fold(last, |a, h| if Some(h) > a { Some(h) } else { a });
            if newest != last {
                core.put(vec![(SENT, Some(hlc_text(newest)))]).await?;
            }
            // For joins with batches, only a generation-matched final append marks
            // JOINED; an empty join completes here bound strictly to the log used
            // to select records.
            if !had_batches && joining && complete && log.is_some() && core.get(LOG).await? == log {
                core.put(vec![(JOINED, log), (JOIN_LOG, None), (JOIN_SENT, None)]).await?;
            }
            break;
        }
        let snapshot = if compact || self.compact_due.load(Ordering::SeqCst) {
            self.pull_in(run).await?;
            Some(self.write_snapshot(run).await?)
        } else {
            None
        };
        Ok(PushOutcome { snapshot, last_appended })
    }

    /// Sends [batch]; answers the server's [Appended] result. A full log is
    /// compacted first, then sent again.
    async fn append(&self, run: &Run<'_>, batch: Batch) -> Result<Appended> {
        self.append_pending(run, PendingAppend { batch, sent_at: now_ms(), accepted: None }).await
    }

    async fn append_pending(&self, run: &Run<'_>, mut pending: PendingAppend) -> Result<Appended> {
        let core = &self.core;
        let (appended, persist_err) = if let Some(accepted) = pending.accepted.clone() {
            (accepted, None)
        } else {
            let mut compacted = false;
            loop {
                {
                    let mut held = self.unanswered.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(prev) = held.as_ref()
                        && prev.batch.key == pending.batch.key
                    {
                        pending.sent_at = prev.sent_at;
                    }
                    *held = Some(pending.clone());
                }
                match self
                    .transport
                    .append_with_blobs(pending.batch.key.clone(), pending.batch.body.clone(), pending.batch.blobs.clone())
                    .await
                {
                    Err(Error::LogFull) if !compacted => {
                        self.pull_in(run).await?;
                        if self.write_snapshot(run).await? == SnapWritten::Skipped {
                            return Err(Error::LogFull);
                        }
                        compacted = true;
                        continue;
                    }
                    Err(Error::BlobMissing(name)) => {
                        // Definitively rejected without committing: drop the
                        // stale batch so the caller rebuilds and re-uploads
                        // the missing blob(s) instead of retrying forever.
                        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = None;
                        return Err(Error::BlobMissing(name));
                    }
                    Err(Error::AppendPersistFailed { appended, detail }) => {
                        pending.accepted = Some(appended.clone());
                        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = Some(pending.clone());
                        break (appended, Some(detail));
                    }
                    Ok(appended) => {
                        pending.accepted = Some(appended.clone());
                        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = Some(pending.clone());
                        break (appended, None);
                    }
                    Err(e) => return Err(e),
                }
            }
        };
        let batch = &pending.batch;
        let log = core.get(LOG).await?;
        let cursor = core.get_int(CURSOR).await?;
        let current_sent = core.get_hlc(SENT).await?;
        let mut state = Vec::new();
        if batch.last > current_sent {
            state.push((SENT, Some(hlc_text(batch.last))));
        }
        if log.is_none() {
            state.push((LOG, Some(appended.log.clone())));
        }
        // Only advance join progress when the batch landed on the same log
        // its preceding join batches belonged to (never mark a recreated log
        // joined from a stale unanswered batch).
        if batch.join_for_log.as_deref().is_none_or(|exp| exp == appended.log) {
            if batch.mark_joined {
                state.push((JOINED, Some(appended.log.clone())));
                state.push((JOIN_LOG, None));
                state.push((JOIN_SENT, None));
            } else if let Some(j) = &batch.join_last {
                state.push((JOIN_LOG, Some(appended.log.clone())));
                state.push((JOIN_SENT, Some(j.encode())));
            }
        }
        // Right after the cursor: nothing between to read, and this batch
        // is what is here already.
        if (log.is_none() || log.as_deref() == Some(&appended.log)) && appended.seq == cursor + 1 {
            state.push((CURSOR, Some(appended.seq.to_string())));
        }
        if appended.compact {
            self.compact_due.store(true, Ordering::SeqCst);
        }
        if !state.is_empty() {
            core.put(state).await?;
        }
        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = None;
        if let Some(detail) = persist_err {
            return Err(Error::Host(detail));
        }
        Ok(appended)
    }

    async fn flush_pending_snapshot(&self) -> Result<()> {
        let Some(mut pending) = self.pending_snapshot.lock().unwrap_or_else(|e| e.into_inner()).clone() else {
            return Ok(());
        };
        let (written, resolved_log) = match self
            .transport
            .flush_committed_snapshot(pending.log.clone(), pending.seq, pending.body.clone())
            .await
        {
            Ok(res) => res,
            Err(Error::SnapshotPersistFailed { log: Some(discovered), detail, .. }) => {
                if let Some(held) = self.pending_snapshot.lock().unwrap_or_else(|e| e.into_inner()).as_mut()
                    && held.seq == pending.seq
                    && held.log.is_none()
                {
                    held.log = Some(discovered);
                }
                return Err(Error::Host(detail));
            }
            Err(Error::SnapshotPersistFailed { detail, .. }) => return Err(Error::Host(detail)),
            Err(e) => return Err(e),
        };
        // The transport's binding is authoritative: `sync` gates the sweep on
        // the local cursor still being on the log this snapshot committed to.
        pending.log = resolved_log.or(pending.log);
        if written
            && let Some(ref f_log) = pending.log
        {
            // Persist the confirmation onto `accepted_superseding_target`
            // before clearing `pending_snapshot` so an intervening `sync()` or
            // mid-cycle failure never loses the confirmation state.
            let current_key_fp = self.core.seal.name_of(ROTATION_KEY_DOMAIN);
            let mut held = self.accepted_superseding_target.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(target) = held.as_mut()
                && target.log == *f_log
                && pending.seq >= target.seq
                && (target.key_fp == pending.key_fp || pending.key_fp == current_key_fp)
            {
                target.seq = pending.seq;
                target.key_fp = pending.key_fp.clone();
                target.snapshot_confirmed = true;
                target.snapshot_fp = pending.snapshot_fp;
            }
        }
        *self.pending_snapshot.lock().unwrap_or_else(|e| e.into_inner()) = None;
        if written {
            *self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()) = Some(pending);
        }
        Ok(())
    }

    /// Writes a snapshot at the cursor.
    async fn write_snapshot(&self, run: &Run<'_>) -> Result<SnapWritten> {
        let core = &self.core;
        let cursor = core.get_int(CURSOR).await?;
        // Of the log read to the cursor, which it is signed for.
        let Some(log) = core.get(LOG).await?.filter(|_| cursor > 0) else {
            return Ok(SnapWritten::Skipped);
        };
        self.write_snapshot_at(run, log, cursor).await
    }

    async fn write_snapshot_at(&self, run: &Run<'_>, log: String, cursor: i64) -> Result<SnapWritten> {
        let core = &self.core;
        if cursor <= 0 {
            return Ok(SnapWritten::Skipped);
        }
        let created_at = now_ms();
        let snapshot_fp = core.snapshot_state_fingerprint(run).await?;
        let Some((ops, bindings)) = core.snapshot_ops_bound(run).await? else {
            core.host.warn("Sync snapshot left: a record could not be read".into());
            return Ok(SnapWritten::Skipped);
        };
        let extra = bindings.extra_for(&ops);
        let key_fp = core.seal.name_of(ROTATION_KEY_DOMAIN);
        let body = core.seal.seal(&engine::encode(&ops, extra)?)?;
        let named: HashSet<String> = ops.iter().filter_map(|op| engine::blob_of(&op.d).map(str::to_string)).collect();
        let put = self.transport.put_snapshot(log.clone(), cursor, body.clone()).await;
        // One is there now, written or committed: what was asked for is done.
        if matches!(put, Ok(_) | Err(Error::SnapshotPersistFailed { .. })) {
            self.compact_due.store(false, Ordering::SeqCst);
        }
        match put {
            Ok(false) => {
                core.host.warn(format!("Sync snapshot at {cursor}: another is there already"));
                // That one covers the log now: no sweep waits on this device's.
                *self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()) = None;
                return Ok(SnapWritten::AlreadyCovered);
            }
            Ok(true) => {}
            Err(Error::SnapshotPersistFailed { log, seq, detail }) => {
                // Keep only the server-confirmed `log` (None when PUT omitted
                // `Sync-Log`) so `flush_committed_snapshot` reconciles against
                // `/snapshot` and verifies signatures instead of blindly
                // binding an unconfirmed log.
                *self.pending_snapshot.lock().unwrap_or_else(|e| e.into_inner()) = Some(PendingSnapshot {
                    log,
                    seq,
                    body,
                    named,
                    created_at,
                    key_fp,
                    snapshot_fp,
                });
                return Err(Error::Host(detail));
            }
            Err(e) => return Err(e),
        }
        // Recheck that no batch landed after `cursor` before deleting each
        // candidate; if the remote log moved, defer the sweep to a later cycle
        // that covers the new batches.
        let snap = PendingSnapshot {
            log: Some(log.clone()),
            seq: cursor,
            body: Vec::new(),
            named,
            created_at,
            key_fp: key_fp.clone(),
            snapshot_fp,
        };
        if Box::pin(self.sweep_deferred_if_unchanged(&log, &snap)).await {
            *self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()) = None;
        } else {
            *self.pending_sweep.lock().unwrap_or_else(|e| e.into_inner()) = Some(snap);
        }
        Ok(SnapWritten::Written(WrittenSnapshot { key_fp, snapshot_fp }))
    }

    /// Forgets the log: the next sync reads it from its start and joins it
    /// again. For another account, or what is carried changing.
    pub async fn forget(host: &H) -> Result<()> {
        host.set_state(
            [LOG, CURSOR, SENT, JOINED, JOIN_LOG, JOIN_SENT, PARTIAL]
                .iter()
                .map(|k| (format!("{PREFIX}{k}"), None))
                .collect(),
        )
        .await?;
        host.forget_passed(PREFIX.to_string()).await
    }

    /// The log of [account] from now on: another account's is forgotten.
    pub async fn bind(host: &H, account: &str) -> Result<()> {
        let key = format!("{PREFIX}{ACCOUNT}");
        if host.state(vec![key.clone()]).await?.pop().flatten().as_deref() == Some(account) {
            return Ok(());
        }
        Self::forget(host).await?;
        host.clear_state(format!("{PREFIX}{}", engine::SIGNED_BLOB_STATE_PREFIX), vec![]).await?;
        host.set_state(vec![
            (format!("{PREFIX}{SIGNED_BLOBS}"), None),
            (format!("{PREFIX}{LEGACY_BLOBS}"), None),
            (key, Some(account.to_string())),
        ])
        .await
    }
}
