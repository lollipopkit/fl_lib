//! The sync where nothing orders writes (WebDAV, iCloud): each device writes
//! only its own files, so no write races another device's.
//!
//! - `seg-<device>-<n>.age`: a batch of ops, n from 1 up, never written again.
//! - `snap-<device>.age`: the device's state, and how far it had read each
//!   device's segments (`covers`).
//! - `op-<device>-<stamp>-<key>.age`: the record of a large op the device
//!   stamped, tagged with the active sealing key.
//!
//! A device reads each other device's segments after the last it read; one
//! gone (removed once covered), or not there yet while later ones are, is read
//! from a snapshot covering it. It removes its own segments once every
//! snapshot covers them, or once one does and they are [SEGMENT_MAX_MS] old.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::future::Future;
use std::sync::{Arc, Mutex};

use serde_json::{Map, Value, json};
use tokio::sync::watch;

use crate::engine::{self, Core, Naming, Run, SnapshotOps};
use crate::{BlobStore, Error, Host, Listed, Result, Seal, now_ms};

/// A folder only this app writes to, on WebDAV or iCloud. Its [put_blob]
/// writes over one there.
pub trait Files: BlobStore {
    /// [body] as [name], in place of one there.
    fn write(&self, name: String, body: Vec<u8>) -> impl Future<Output = Result<()>> + Send;
}

const PREFIX: &str = "seg.";
const STORE: &str = "store";
const CURSOR: &str = "cur.";
const N: &str = "n";
const SENT: &str = "sent";
const JOINED: &str = "joined";
const SINCE: &str = "since";
const SNAPPED: &str = "snapped";
const ROTATE_KEY: &str = "rot_key";
const COLLECTED: &str = "collected";

/// Segments read or written after which this device writes its snapshot
/// again; and how many of its own it keeps before looking which to remove.
pub const COMPACT_EVERY: i64 = 32;

const DAY_MS: i64 = 24 * 3600 * 1000;

/// How long a segment no key here opens stops the read of its device: one
/// sealed to another device's key, made at the same time as this one's before
/// either reached the other, opens once the keys are merged. Past it, the
/// segment is passed over.
const UNREADABLE_MAX_MS: i64 = 7 * DAY_MS;

/// Past this, a segment one snapshot covers is removed though another does
/// not: a device gone for good holds none back for ever.
const SEGMENT_MAX_MS: i64 = 30 * DAY_MS;

/// How often this device's segments are looked at for removal: each look
/// reads the other devices' snapshots.
const COLLECT_EVERY_MS: i64 = 6 * 3600 * 1000;

fn segment_name(device: &str, n: i64) -> String {
    format!("seg-{device}-{n}.age")
}

fn snapshot_name(device: &str) -> String {
    format!("snap-{device}.age")
}

fn is_device(s: &str) -> bool {
    s.len() == 16 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

enum SnapshotRead {
    Applied,
    Pending,
    Unavailable,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum SnapWritten {
    Written,
    Skipped(String),
}

/// A folder's files, by kind.
#[derive(Default)]
struct Listing {
    /// Each device's segments, by number, and when each was written.
    segments: BTreeMap<String, BTreeMap<i64, Option<i64>>>,
    snapshots: BTreeMap<String, Option<i64>>,
}

impl Listing {
    fn of(files: Vec<Listed>) -> Self {
        let mut listing = Listing::default();
        for f in files {
            let Some(stem) = f.name.strip_suffix(".age") else { continue };
            if let Some(rest) = stem.strip_prefix("seg-")
                && let Some((device, n)) = rest.split_once('-')
                && is_device(device)
                && !n.is_empty()
                && n.bytes().all(|b| b.is_ascii_digit())
                && let Ok(n) = n.parse::<i64>()
            {
                listing.segments.entry(device.to_string()).or_default().insert(n, f.at);
            } else if let Some(device) = stem.strip_prefix("snap-")
                && is_device(device)
            {
                listing.snapshots.insert(device.to_string(), f.at);
            }
        }
        listing
    }
}

pub struct SegmentSync<H, F, S> {
    core: Core<H, F, S>,
    files: Arc<F>,
    /// The snapshots read to close a gap, and when each was written: one not
    /// written again since is not read again while the gap stays.
    snapshots_read: Mutex<HashMap<String, Option<i64>>>,
}

impl<H: Host, F: Files, S: Seal> SegmentSync<H, F, S> {
    pub fn new(host: Arc<H>, files: Arc<F>, seal: Arc<S>) -> Self {
        Self { core: Core::new(host, files.clone(), seal, PREFIX, Naming::ByDevice), files, snapshots_read: Mutex::new(HashMap::new()) }
    }

    pub fn too_new(&self) -> watch::Receiver<bool> {
        self.core.too_new.subscribe()
    }

    pub fn seal(&self) -> &Arc<S> {
        &self.core.seal
    }

    async fn mine(&self) -> Result<String> {
        Ok(format!("{:016x}", self.core.device().await?))
    }

    async fn cursor(&self, device: &str) -> Result<i64> {
        self.core.get_int(&format!("{CURSOR}{device}")).await
    }

    /// Reads what other devices wrote, then writes what this one has: written
    /// even when a device's segments cannot be read on (a newer build's).
    pub async fn sync(&self) -> Result<()> {
        let run = self.core.run().await?;
        self.core.begin_read();
        let listed = Listing::of(self.files.blobs(String::new()).await?);
        let read = self.read(&run, &listed).await.map(|_| ());
        let read = self.core.reading(&run, read).await;
        self.push(&run, &listed).await?;
        read?;
        if self.core.get_int(SINCE).await? >= COMPACT_EVERY {
            self.write_snapshot(&run).await?;
        }
        self.collect(&listed).await;
        Ok(())
    }

    /// Syncs and writes this device's snapshot immediately, closing any
    /// segment numbering gap after a remote reset where `seg.n` stays monotonic.
    pub async fn compact(&self) -> Result<()> {
        let run = self.core.run().await?;
        self.core.begin_read();
        let listed = Listing::of(self.files.blobs(String::new()).await?);
        let read = self.read(&run, &listed).await.map(|_| ());
        let read = self.core.reading(&run, read).await;
        self.push(&run, &listed).await?;
        read?;
        if let SnapWritten::Skipped(reason) = self.write_snapshot(&run).await? {
            return Err(Error::Host(format!("no snapshot written: {reason}")));
        }
        Ok(())
    }

    /// Replaces the sync key via [rekey] after reading remote segments, then
    /// pushes pending local changes and writes a fresh snapshot under the new key.
    /// Persists the committed post-rotation key tag after [rekey] succeeds so
    /// retries after a failed push or snapshot write never repeat a committed key
    /// change, while a failed [rekey] (even after a peer rotation) still retries.
    pub async fn rotate<R: Future<Output = Result<()>> + Send>(&self, rekey: R) -> Result<()> {
        let run = self.core.run().await?;
        self.core.begin_read();
        let listed = Listing::of(self.files.blobs(String::new()).await?);
        let (read, complete) = match self.read(&run, &listed).await {
            Ok(complete) => (Ok(()), complete),
            Err(e) => (Err(e), false),
        };
        self.core.reading(&run, read).await?;
        if !complete {
            return Err(Error::Pending("remote segments pending before key rotation".into()));
        }
        self.core.seal.refresh().await?;
        let current = self.core.seal.name_of(b"snap-key");
        let already_rekeyed = self.core.get(ROTATE_KEY).await?.as_deref() == Some(current.as_str());
        if !already_rekeyed {
            rekey.await?;
            let after = self.core.seal.name_of(b"snap-key");
            self.core.put(vec![(ROTATE_KEY, Some(after))]).await?;
        }
        let fresh = Listing::of(self.files.blobs(String::new()).await?);
        self.push(&run, &fresh).await?;
        if let SnapWritten::Skipped(reason) = self.write_snapshot(&run).await? {
            return Err(Error::Host(format!("no snapshot written: {reason}")));
        }
        Ok(())
    }

    /// [forget], after the run going on.
    pub async fn reset(&self) -> Result<()> {
        let _run = self.core.run().await?;
        Self::forget(&*self.core.host).await?;
        // Every device is read anew: its snapshots too.
        self.snapshots_read.lock().unwrap_or_else(|e| e.into_inner()).clear();
        self.core.too_new.send_replace(false);
        Ok(())
    }

    async fn read(&self, run: &Run<'_>, listed: &Listing) -> Result<bool> {
        let mine = self.mine().await?;
        let mut read: HashSet<String> = {
            let done = self.snapshots_read.lock().unwrap_or_else(|e| e.into_inner());
            // Unchanged only by a time the store says: without one, read again.
            listed.snapshots.iter().filter(|(d, at)| at.is_some() && done.get(*d) == Some(at)).map(|(d, _)| d.clone()).collect()
        };
        loop {
            let mut gaps = Vec::new();
            for (device, ns) in &listed.segments {
                let cursor = self.cursor(device).await?;
                if *device != mine && !ns.contains_key(&(cursor + 1)) && ns.keys().any(|&n| n > cursor + 1) {
                    gaps.push(device.clone());
                }
            }
            if gaps.is_empty() {
                break;
            }
            // The device's own covers what it wrote; another's may cover it too.
            let next = gaps
                .iter()
                .find(|d| listed.snapshots.contains_key(*d) && !read.contains(*d))
                .cloned()
                .or_else(|| listed.snapshots.keys().find(|d| **d != mine && !read.contains(*d)).cloned());
            let Some(next) = next else { break };
            read.insert(next.clone());
            // One no key here opens is read again next time.
            if self.read_snapshot(run, &next, &mine).await? {
                self.snapshots_read.lock().unwrap_or_else(|e| e.into_inner()).insert(next.clone(), listed.snapshots[&next]);
            }
        }
        let mut unusable_snapshots: HashSet<(String, String)> = HashSet::new();
        for (device, ns) in &listed.segments {
            if *device == mine {
                continue;
            }
            let mut n = self.cursor(device).await? + 1;
            while let Some(at) = ns.get(&n) {
                if !self.read_segment(run, listed, device, &mine, n, *at, &mut unusable_snapshots).await? {
                    break;
                }
                // Re-read cursor so a snapshot fallback advances past covered segments.
                n = self.cursor(device).await?.max(n) + 1;
            }
        }
        for (device, ns) in &listed.segments {
            if *device == mine {
                continue;
            }
            let cursor = self.cursor(device).await?;
            if ns.keys().any(|&n| n > cursor) {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Whether [device]'s snapshot was applied (or is absent / unparseable).
    /// Returns `false` if unreadable or waiting on a pending blob.
    async fn read_snapshot(&self, run: &Run<'_>, device: &str, mine: &str) -> Result<bool> {
        Ok(matches!(self.read_snapshot_inner(run, device, mine, None).await?, SnapshotRead::Applied))
    }

    /// Tries [target]'s own snapshot first, then other devices' snapshots, to
    /// recover past segment [min_cover] of [target]. Skips snapshots already
    /// found unusable for [target] during this read pass.
    async fn read_covering_snapshot(
        &self,
        run: &Run<'_>,
        listed: &Listing,
        target: &str,
        mine: &str,
        min_cover: i64,
        unusable: &mut HashSet<(String, String)>,
    ) -> Result<SnapshotRead> {
        let mut candidates: Vec<&str> = Vec::with_capacity(listed.snapshots.len());
        if listed.snapshots.contains_key(target) {
            candidates.push(target);
        }
        for d in listed.snapshots.keys() {
            if d != mine && d != target {
                candidates.push(d);
            }
        }
        let mut saw_pending = false;
        for snap_dev in candidates {
            let key = (snap_dev.to_string(), target.to_string());
            if unusable.contains(&key) {
                continue;
            }
            match self.read_snapshot_inner(run, snap_dev, mine, Some((target, min_cover))).await? {
                SnapshotRead::Applied => return Ok(SnapshotRead::Applied),
                SnapshotRead::Pending => saw_pending = true,
                SnapshotRead::Unavailable => {
                    unusable.insert(key);
                }
            }
        }
        Ok(if saw_pending { SnapshotRead::Pending } else { SnapshotRead::Unavailable })
    }

    async fn read_snapshot_inner(
        &self,
        run: &Run<'_>,
        device: &str,
        mine: &str,
        cover_req: Option<(&str, i64)>,
    ) -> Result<SnapshotRead> {
        let absent_status = if cover_req.is_none() { SnapshotRead::Applied } else { SnapshotRead::Unavailable };
        let name = snapshot_name(device);
        let Some(sealed) = self.files.get_blob(name.clone()).await? else { return Ok(absent_status) };
        let plain = match self.core.open(&sealed).await {
            Ok(plain) => plain,
            Err(Error::Unreadable(e)) => {
                // Retry next sync while the gap or segment it would cover remains.
                self.core.host.warn(format!("Sync could not open {name}: {e}"));
                return Ok(SnapshotRead::Unavailable);
            }
            Err(e) => return Err(e),
        };
        let Some((ops, doc)) = self.core.parse(&plain, &name)? else { return Ok(absent_status) };
        let covers = covers_of(&doc);
        if let Some((target, min)) = cover_req
            && covers.get(target).copied().unwrap_or(0) < min
        {
            return Ok(SnapshotRead::Unavailable);
        }
        let mut state = Vec::new();
        for (d, n) in covers {
            if d != mine && n > self.cursor(&d).await? {
                state.push((format!("{PREFIX}{CURSOR}{d}"), Some(n.to_string())));
            }
        }
        match self.core.apply(run, Some(ops), state, true).await {
            Ok(()) => Ok(SnapshotRead::Applied),
            Err(Error::Pending(what)) => {
                self.core.host.warn(format!("Sync waits for {what} of {name}"));
                Ok(SnapshotRead::Pending)
            }
            Err(e) => Err(e),
        }
    }

    /// Whether the read goes on past segment [n] of [device], written [at].
    #[allow(clippy::too_many_arguments)]
    async fn read_segment(
        &self,
        run: &Run<'_>,
        listed: &Listing,
        device: &str,
        mine: &str,
        n: i64,
        at: Option<i64>,
        unusable: &mut HashSet<(String, String)>,
    ) -> Result<bool> {
        let name = segment_name(device, n);
        // Removed meanwhile: the next sync reads a snapshot covering it.
        let Some(sealed) = self.files.get_blob(name.clone()).await? else { return Ok(false) };
        let ops = match self.core.open(&sealed).await {
            Ok(plain) => self.core.parse(&plain, &name)?.map(|(ops, _)| ops),
            // Sealed to no key here; anything else (the network, the
            // password) stops the read, to be tried again.
            Err(Error::Unreadable(e)) => {
                match self.read_covering_snapshot(run, listed, device, mine, n, unusable).await? {
                    SnapshotRead::Applied => {
                        self.core.host.warn(format!("Sync read covering snapshot past unreadable {name}: {e}"));
                        return Ok(true);
                    }
                    SnapshotRead::Pending => return Ok(false),
                    SnapshotRead::Unavailable => {}
                }
                if at.is_none_or(|at| now_ms() - at < UNREADABLE_MAX_MS) {
                    self.core.host.warn(format!("Sync waits for a key that opens {name}: {e}"));
                    return Ok(false);
                }
                self.core.host.warn(format!("Sync skipped unreadable {name}: {e}"));
                None
            }
            Err(e) => return Err(e),
        };
        let since = self.core.get_int(SINCE).await? + 1;
        let state = vec![(format!("{PREFIX}{CURSOR}{device}"), Some(n.to_string())), (format!("{PREFIX}{SINCE}"), Some(since.to_string()))];
        // A recent segment's blob may only not have arrived (iCloud brings
        // files apart), and an older segment's blob may have been swept after
        // key rotation while a covering snapshot still holds the resealed copy.
        let recent = at.is_none_or(|at| now_ms() - at < UNREADABLE_MAX_MS);
        let fallback = if recent { None } else { Some((ops.clone(), state.clone())) };
        match self.core.apply(run, ops, state, true).await {
            Err(Error::Pending(what)) => {
                match self.read_covering_snapshot(run, listed, device, mine, n, unusable).await? {
                    SnapshotRead::Applied => {
                        self.core.host.warn(format!("Sync passed over {what} of {name}: covered, removed"));
                        return Ok(true);
                    }
                    SnapshotRead::Pending => return Ok(false),
                    SnapshotRead::Unavailable => {}
                }
                if let Some((ops, state)) = fallback {
                    self.core.apply(run, ops, state, false).await?;
                    return Ok(true);
                }
                self.core.host.warn(format!("Sync waits for {what} of {name}"));
                Ok(false)
            }
            other => other.map(|_| true),
        }
    }

    async fn push(&self, run: &Run<'_>, listed: &Listing) -> Result<()> {
        let core = &self.core;
        let store = core.get(STORE).await?;
        // Joining a store (the first time, or another one): every record goes,
        // whoever stamped it, so what this device holds reaches the others.
        let joining = core.get(JOINED).await? != store;
        core.host.stamp().await?;
        let sent = core.get_hlc(SENT).await?;
        let all = if joining { core.host.all().await? } else { core.host.pending(sent).await? };
        let carried: Vec<_> = all.iter().filter(|r| run.carries(&r.c)).cloned().collect();
        let (ops, unread) = core.ops_of(&carried).await?;
        let complete = unread.is_none();
        // A record that could not be read stops the send just before it.
        let stopped = ops.last().map(|op| op.h);
        let stamped: Vec<_> = if complete { all } else { all.into_iter().filter(|r| stopped.is_some_and(|h| r.h <= h)).collect() };
        let device = core.device().await?;
        let mine = format!("{device:016x}");
        let mut last = sent;
        let mut n = listed.segments.get(&mine).and_then(|ns| ns.keys().max().copied()).unwrap_or(0).max(core.get_int(N).await?);
        for (chunk, body) in core.batches(ops)? {
            for op in &chunk {
                if op.h.device == device && Some(op.h) > last {
                    last = Some(op.h);
                }
            }
            // Kept once written: a write that failed is listed next time if it
            // landed (this device's own files list as written), and its number
            // is passed; else written again under it, leaving no gap.
            n += 1;
            self.files.write(segment_name(&mine, n), body).await?;
            let since = core.get_int(SINCE).await? + 1;
            core.put(vec![(N, Some(n.to_string())), (SENT, Some(last.map(|h| h.to_string()).unwrap_or_default())), (SINCE, Some(since.to_string()))]).await?;
        }
        // Past what was left out too, so it is not looked at again.
        let newest = stamped.iter().map(|r| r.h).filter(|h| h.device == device).fold(last, |a, h| if Some(h) > a { Some(h) } else { a });
        if newest != last {
            core.put(vec![(SENT, Some(newest.map(|h| h.to_string()).unwrap_or_default()))]).await?;
        }
        if joining && complete {
            core.put(vec![(JOINED, store)]).await?;
        }
        Ok(())
    }

    /// Writes this device's snapshot: what it holds, and how far it read.
    async fn write_snapshot(&self, run: &Run<'_>) -> Result<SnapWritten> {
        let core = &self.core;
        let ops = match core.snapshot_ops(run).await? {
            SnapshotOps::Ready(ops) => ops,
            SnapshotOps::Unread { c, id } => {
                core.host.warn(format!("Sync snapshot left: {c}/{id} could not be read"));
                // Keep raw record ids out of returned errors so telemetry/UI only
                // sees the collection name.
                return Ok(SnapWritten::Skipped(format!("{c} record could not be read")));
            }
        };
        let mine = self.mine().await?;
        let mut covers = Map::new();
        let at = format!("{PREFIX}{CURSOR}");
        for (k, v) in core.host.state_prefixed(at.clone()).await? {
            if let Ok(n) = v.parse::<i64>() {
                covers.insert(k[at.len()..].to_string(), json!(n));
            }
        }
        let own = core.get_int(N).await?;
        covers.insert(mine.clone(), json!(own));
        let mut extra = Map::new();
        extra.insert("covers".into(), Value::Object(covers));
        self.files.write(snapshot_name(&mine), core.seal.seal(&engine::encode(&ops, extra)?)?).await?;
        core.put(vec![
            (SINCE, None),
            (SNAPPED, Some(own.to_string())),
            (ROTATE_KEY, None),
        ])
        .await?;
        let named: HashSet<String> = ops.iter().filter_map(|op| Core::<H, F, S>::blob_of(&op.d).map(str::to_string)).collect();
        // Keep older blobs for the segment retention window so older segments
        // written before a key rotation stay readable.
        core.sweep_blobs(named, SEGMENT_MAX_MS).await;
        Ok(SnapWritten::Written)
    }

    /// Removes this device's segments the snapshots cover, all but the last
    /// (what tells a device that read up to it that nothing is missing). Best
    /// effort.
    async fn collect(&self, listed: &Listing) {
        if let Err(e) = self.collect_in(listed).await {
            self.core.host.warn(format!("Sync segments removal: {e}"));
        }
    }

    async fn collect_in(&self, listed: &Listing) -> Result<()> {
        let core = &self.core;
        let mine = self.mine().await?;
        let Some(own) = listed.segments.get(&mine) else { return Ok(()) };
        if (own.len() as i64) < COMPACT_EVERY {
            return Ok(());
        }
        let now = now_ms();
        if now - core.get_int(COLLECTED).await? < COLLECT_EVERY_MS {
            return Ok(());
        }
        core.put(vec![(COLLECTED, Some(now.to_string()))]).await?;
        let snapped = core.get(SNAPPED).await?.and_then(|v| v.parse::<i64>().ok());
        let mut covered: Vec<i64> = snapped.into_iter().collect();
        for device in listed.snapshots.keys() {
            if *device != mine || snapped.is_none() {
                covered.push(self.cover_of(device, &mine).await);
            }
        }
        let (Some(&all), Some(&any)) = (covered.iter().min(), covered.iter().max()) else { return Ok(()) };
        let last = own.keys().max().copied().unwrap_or(0);
        let old = now - SEGMENT_MAX_MS;
        for (&n, &at) in own {
            if n >= last || n > any {
                continue;
            }
            if n <= all || at.is_some_and(|at| at < old) {
                self.files.delete_blob(segment_name(&mine, n)).await?;
            }
        }
        Ok(())
    }

    /// How far [device]'s snapshot covers [of]'s segments; 0 when it cannot
    /// be read.
    async fn cover_of(&self, device: &str, of: &str) -> i64 {
        let name = snapshot_name(device);
        let read = async {
            let Some(sealed) = self.files.get_blob(name.clone()).await? else { return Ok(0) };
            let plain = self.core.open(&sealed).await?;
            Ok::<_, Error>(engine::parse(&plain).map(|(_, doc)| covers_of(&doc).get(of).copied().unwrap_or(0)).unwrap_or(0))
        };
        match read.await {
            Ok(n) => n,
            Err(e) => {
                self.core.host.warn(format!("Sync could not read {name}: {e}"));
                0
            }
        }
    }

    /// Forgets what was read and sent: the next sync reads every device anew
    /// and joins again. For another store, or what is carried changing.
    pub async fn forget(host: &H) -> Result<()> {
        // This device's own numbering stays: a segment written again under a
        // number the others read past would never be read.
        host.clear_state(PREFIX.to_string(), vec![format!("{PREFIX}{STORE}"), format!("{PREFIX}{N}")]).await?;
        host.forget_passed(PREFIX.to_string()).await
    }

    /// The files of [store] from now on: another store's are forgotten.
    pub async fn bind(host: &H, store: &str) -> Result<()> {
        let key = format!("{PREFIX}{STORE}");
        if host.state(vec![key.clone()]).await?.pop().flatten().as_deref() == Some(store) {
            return Ok(());
        }
        Self::forget(host).await?;
        host.set_state(vec![(key, Some(store.to_string()))]).await
    }
}

fn covers_of(doc: &Map<String, Value>) -> BTreeMap<String, i64> {
    match doc.get("covers") {
        Some(Value::Object(m)) => m.iter().filter_map(|(k, v)| Some((k.clone(), v.as_i64()?))).collect(),
        _ => BTreeMap::new(),
    }
}
