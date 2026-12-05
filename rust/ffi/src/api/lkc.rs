//! LK Cloud for Dart (`fl_lkc`): the signed-in session, the one place its
//! tokens are refreshed, and homebase's sync. Dart keeps the browser sign-in
//! (AppAuth, or a loopback redirect) and hands its tokens to the session; the
//! session keeps them through [save], which Dart writes to the keychain.

use std::sync::Arc;

use flutter_rust_bridge::{BaseAsyncRuntime, DartFnFuture, frb};
use fl_lkc::personal::{PersonalAuth, PersonalVersions};
use fl_lkc::sync::{Condition, Error as SyncFailure, Fetched, Kind, LogRead, SyncClient};
use fl_lkc::{Client, Session, Store, Stored, Tokens};
use fl_sync_engine::Error as SyncEngineFailure;
use tokio::sync::watch;

use crate::api::team::LkcAccountKey;
use crate::frb_generated::{FLUTTER_RUST_BRIDGE_HANDLER, StreamSink};
use crate::lkc_bridge::{DartKeySource, DartStore, DartVersionKeeper};

/// Why a session request failed (`fl_lkc::Failure`).
pub enum LkcFailure {
    Unreachable,
    Unknown,
    InvalidResponse,
    Denied,
    Expired,
    TooEarly,
    /// Signed out, or signed out now: the IdP or homebase took the session back.
    Rejected,
    Refused,
}

#[derive(Debug)]
pub struct LkcError {
    pub failure: LkcFailure,
    pub detail: String,
}

impl From<fl_lkc::Error> for LkcError {
    fn from(e: fl_lkc::Error) -> Self {
        use fl_lkc::Failure as F;
        let failure = match e.failure {
            F::Unreachable => LkcFailure::Unreachable,
            F::Unknown => LkcFailure::Unknown,
            F::InvalidResponse => LkcFailure::InvalidResponse,
            F::Denied => LkcFailure::Denied,
            F::Expired => LkcFailure::Expired,
            F::TooEarly => LkcFailure::TooEarly,
            F::Rejected => LkcFailure::Rejected,
            F::Refused => LkcFailure::Refused,
        };
        Self { failure, detail: e.detail }
    }
}

impl std::fmt::Debug for LkcFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Unreachable => "Unreachable",
            Self::Unknown => "Unknown",
            Self::InvalidResponse => "InvalidResponse",
            Self::Denied => "Denied",
            Self::Expired => "Expired",
            Self::TooEarly => "TooEarly",
            Self::Rejected => "Rejected",
            Self::Refused => "Refused",
        })
    }
}

/// A signed-in (or signed-out) session of one app.
#[frb(opaque)]
pub struct LkcSession(pub(crate) Arc<Session<DartStore>>);

impl LkcSession {
    /// The session [stored] (the JSON [save] last wrote) describes. One saved
    /// in the middle of a refresh is over, and [save] is told so. Each time
    /// the session ends, [signed_out] is told why.
    pub async fn restore(
        issuer: String,
        client_id: String,
        api: String,
        stored: Option<String>,
        save: impl Fn(Option<String>) -> DartFnFuture<bool> + Send + Sync + 'static,
        signed_out: impl Fn(String) -> DartFnFuture<()> + Send + Sync + 'static,
    ) -> Result<LkcSession, LkcError> {
        let client = Arc::new(Client::with(&issuer, &client_id, &api)?);
        let store = DartStore { save: Arc::new(save), signed_out: Arc::new(signed_out) };
        // A session Dart cannot read back is one it never wrote whole.
        let stored = match stored.map(|s| serde_json::from_str::<Stored>(&s)) {
            Some(Ok(s)) => Some(s),
            Some(Err(e)) => {
                // Its category and place only: serde's message can quote the
                // value, a token.
                let why = format!("the saved session could not be read ({:?} at {}:{})", e.classify(), e.line(), e.column());
                store.signed_out(why).await;
                None
            }
            None => None,
        };
        Ok(Self(Arc::new(Session::restore(client, store, stored).await)))
    }

    #[frb(sync)]
    pub fn signed_in(&self) -> bool {
        self.0.signed_in()
    }

    /// The tokens a browser sign-in was granted: [expires_at_ms] is when the
    /// access token runs out, Unix milliseconds.
    pub async fn sign_in(&self, access: String, refresh: Option<String>, expires_at_ms: i64) -> Result<(), LkcError> {
        Ok(self.0.sign_in(Tokens::received(access, refresh, expires_at_ms)).await?)
    }

    /// The access token when it needs no refresh, without waiting; `None`
    /// asks [LkcSession::access_token].
    #[frb(sync)]
    pub fn fresh_access_token(&self) -> Option<String> {
        self.0.fresh_access_token()
    }

    /// The access token to send, refreshed first when due.
    pub async fn access_token(&self) -> Result<String, LkcError> {
        Ok(self.0.access_token().await?)
    }

    /// Signed out here only: homebase refused the token. [why] goes to
    /// `signed_out`.
    pub async fn forget(&self, why: String) {
        self.0.forget(why).await;
    }

    /// Signed out, the refresh token revoked at the IdP. [why] goes to
    /// `signed_out`.
    pub async fn sign_out(&self, why: String) {
        self.0.sign_out(why).await;
    }
}

pub enum LkcSyncErrorKind {
    /// Another version is there now: read, merge, write again.
    Changed,
    Missing,
    TooLarge,
    NotAge,
    /// Homebase's `reason` in [LkcSyncError::reason].
    Refused,
    Busy,
    /// A team's write under a replaced key: the current in [LkcSyncError::epoch].
    StaleEpoch,
    SignedOut,
    Unreachable,
    Invalid,
    /// Server response failed Ed25519 signature or rollback verification.
    Untrusted,
}

#[derive(Debug)]
pub struct LkcSyncError {
    pub kind: LkcSyncErrorKind,
    /// `sync_unavailable`, `sync_quota`, `sync_daily_limit`, `sync_log_full`,
    /// `sync_snapshot_stale` or `sync_key_reused` when [kind] is
    /// [LkcSyncErrorKind::Refused].
    pub reason: Option<String>,
    /// The team's current epoch, when [kind] is [LkcSyncErrorKind::StaleEpoch].
    pub epoch: Option<i64>,
    pub detail: String,
}

impl std::fmt::Debug for LkcSyncErrorKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Changed => "Changed",
            Self::Missing => "Missing",
            Self::TooLarge => "TooLarge",
            Self::NotAge => "NotAge",
            Self::Refused => "Refused",
            Self::Busy => "Busy",
            Self::StaleEpoch => "StaleEpoch",
            Self::SignedOut => "SignedOut",
            Self::Unreachable => "Unreachable",
            Self::Invalid => "Invalid",
            Self::Untrusted => "Untrusted",
        })
    }
}

impl From<SyncFailure> for LkcSyncError {
    fn from(e: SyncFailure) -> Self {
        let epoch = match e.kind {
            Kind::StaleEpoch(epoch) => Some(epoch),
            _ => None,
        };
        let (kind, reason) = match e.kind {
            Kind::Changed => (LkcSyncErrorKind::Changed, None),
            Kind::Missing => (LkcSyncErrorKind::Missing, None),
            Kind::TooLarge => (LkcSyncErrorKind::TooLarge, None),
            Kind::NotAge => (LkcSyncErrorKind::NotAge, None),
            Kind::Refused(r) => (LkcSyncErrorKind::Refused, Some(r).filter(|r| !r.is_empty())),
            Kind::Version(_) => (LkcSyncErrorKind::Refused, Some("sync_version".into())),
            Kind::Busy => (LkcSyncErrorKind::Busy, None),
            Kind::StaleEpoch(_) => (LkcSyncErrorKind::StaleEpoch, None),
            Kind::SignedOut => (LkcSyncErrorKind::SignedOut, None),
            Kind::Unreachable => (LkcSyncErrorKind::Unreachable, None),
            Kind::Invalid => (LkcSyncErrorKind::Invalid, None),
            Kind::Untrusted => (LkcSyncErrorKind::Untrusted, None),
        };
        Self { kind, reason, epoch, detail: e.detail }
    }
}

/// What a download did: [etag] is the version saved, or the one the caller
/// named when unchanged; [missing] when there is no such file.
pub struct LkcFetched {
    pub missing: bool,
    pub saved: bool,
    pub etag: Option<String>,
}

pub struct LkcSyncFile {
    pub name: String,
    pub etag: String,
    pub size: u64,
    pub updated_at: String,
    /// A team's: the key epoch it was written under.
    pub epoch: Option<i64>,
}

pub struct LkcSyncVersion {
    pub etag: String,
    pub size: u64,
    pub written_at: String,
    pub replaced_at: String,
}

/// What another device did: [name] now at [etag], or removed (`None`).
/// [connected]: listening (again), so anything written meanwhile was missed.
#[derive(Default)]
pub struct LkcSyncEvent {
    pub connected: bool,
    pub name: Option<String>,
    pub etag: Option<String>,
    /// The log reached this seq (this device's appends too): read on.
    pub log_seq: Option<i64>,
    /// Not listening, why: tried again after a wait.
    pub lost: Option<String>,
    /// A team's members or key changed (`key`, `members`, `rotation_needed`,
    /// …): its keys are read again.
    pub team_change: Option<String>,
}

/// A batch appended to the log: [seq] of [log]; [compact]: a snapshot is due.
pub struct LkcAppended {
    pub log: String,
    pub seq: i64,
    pub live_batches: i64,
    pub live_bytes: i64,
    pub compact: bool,
}

pub struct LkcBatch {
    pub seq: i64,
    pub body: Vec<u8>,
    /// A team's: the key epoch it was sealed under.
    pub epoch: Option<i64>,
}

/// A read of the log. [compacted]: the batches after the cursor are gone, or
/// it is of another log: load the snapshot, then read on from [snapshot_seq]
/// of [log].
pub struct LkcLogRead {
    pub compacted: bool,
    /// `None` before the log's first batch.
    pub log: Option<String>,
    pub batches: Vec<LkcBatch>,
    pub head: i64,
    pub snapshot_seq: i64,
    /// More batches follow the last: read again after it.
    pub more: bool,
}

/// The log's snapshot, up to [seq] of [log].
pub struct LkcSnapshot {
    pub log: String,
    pub seq: i64,
}

/// Personal-space Ed25519 signer/verifier and monotonic version tracker.
#[frb(opaque)]
pub struct LkcPersonalAuth(Arc<PersonalAuth>);

impl LkcPersonalAuth {
    /// Opens personal signing for [key] starting from the persisted
    /// [versions] JSON. [fetch_key] reads the account key file again (its
    /// text, null when it cannot), when another device may have rotated it.
    #[frb(sync)]
    pub fn open(
        key: &LkcAccountKey,
        versions: String,
        save: impl Fn(String) -> DartFnFuture<bool> + Send + Sync + 'static,
        fetch_key: impl Fn() -> DartFnFuture<Option<String>> + Send + Sync + 'static,
    ) -> Result<LkcPersonalAuth, LkcSyncError> {
        let parsed = PersonalVersions::from_json(&versions)?;
        let keeper = Arc::new(DartVersionKeeper { save: Arc::new(save) });
        let source = Arc::new(DartKeySource { fetch: Arc::new(fetch_key) });
        Ok(Self(Arc::new(PersonalAuth::new(key.inner().clone(), parsed, keeper).with_key_source(source))))
    }

    /// Updates the account key (e.g. after rotation here).
    pub async fn update_key(&self, key: &LkcAccountKey) -> Result<(), LkcSyncError> {
        Ok(self.0.update_key(key.inner().clone()).await?)
    }

    /// Whether an unsigned answer for [name] of [app] is refused here; with
    /// no [name], for the app's files in general.
    pub async fn requires_signature(&self, app: String, name: Option<String>) -> bool {
        self.0.requires_signature(&app, name.as_deref()).await
    }

    /// [requires_signature] as the persisted [versions] JSON says.
    #[frb(sync)]
    pub fn versions_require_signature(versions: String, app: String, name: Option<String>) -> Result<bool, LkcSyncError> {
        Ok(PersonalVersions::from_json(&versions)?.requires_signature(&app, name.as_deref()))
    }
}

/// One app's files on homebase, on a session.
#[frb(opaque)]
pub struct LkcSync {
    client: Arc<SyncClient<DartStore>>,
    /// The listening going on, stopped when replaced: one connection at most,
    /// shared with its [LkcSync::pinned] copies.
    listening: Arc<std::sync::Mutex<Option<watch::Sender<bool>>>>,
    /// The session each call through this one goes under ([LkcSync::pinned]).
    pinned: Option<u64>,
}

impl LkcSync {
    /// [app]: `serverbox`, `gptbox`, …
    #[frb(sync)]
    pub fn new(session: &LkcSession, app: String) -> LkcSync {
        Self { client: Arc::new(SyncClient::new(session.0.clone(), &app)), listening: Arc::default(), pinned: None }
    }

    /// The session signed in now, `None` signed out: what [LkcSync::pinned]
    /// takes.
    #[frb(sync)]
    pub fn session_identity(&self) -> Option<u64> {
        self.client.session().identity()
    }

    /// This sync, its calls made under session [identity] only: one signed in
    /// since is refused before anything is sent.
    #[frb(sync)]
    pub fn pinned(&self, identity: u64) -> LkcSync {
        Self { client: self.client.clone(), listening: self.listening.clone(), pinned: Some(identity) }
    }

    /// Whether this is unpinned, or pinned to the session signed in now.
    fn current(&self) -> bool {
        self.pinned.is_none_or(|identity| self.client.session().identity() == Some(identity))
    }

    async fn run<T>(&self, call: impl Future<Output = Result<T, SyncFailure>>) -> Result<T, SyncFailure> {
        self.client.under_session(self.pinned, call).await
    }

    /// The session an engine on this sync goes under: the one it is pinned
    /// to ([LkcSync::pinned]), else the one signed in now.
    #[frb(ignore)]
    pub(crate) fn opening_session(&self) -> Result<u64, SyncEngineFailure> {
        self.pinned.or_else(|| self.client.session().identity()).ok_or(SyncEngineFailure::SignedOut)
    }

    /// Attaches personal-space signing and rollback protection.
    #[frb(sync)]
    pub fn set_personal_auth(&self, auth: &LkcPersonalAuth) {
        self.client.set_personal_for(self.pinned, Some(auth.0.clone()));
    }

    /// Detaches personal-space signing and rollback protection.
    #[frb(sync)]
    pub fn clear_personal_auth(&self) {
        self.client.set_personal_for(self.pinned, None);
    }

    /// The client, for the sync engine on it.
    #[frb(ignore)]
    pub(crate) fn client(&self) -> Arc<SyncClient<DartStore>> {
        self.client.clone()
    }

    /// Homebase's clock minus this one's, in milliseconds; 0 before an answer.
    #[frb(sync)]
    pub fn offset_ms(&self) -> i64 {
        self.client.offset_ms()
    }

    pub async fn head(&self, name: String) -> Result<Option<String>, LkcSyncError> {
        Ok(self.run(self.client.head(&name)).await?)
    }

    pub async fn download(&self, name: String, to: String, known: Option<String>) -> Result<LkcFetched, LkcSyncError> {
        let fetched = self.run(self.client.download(&name, std::path::Path::new(&to), known.as_deref())).await?;
        Ok(fetched_of(fetched, known))
    }

    pub async fn download_version(&self, name: String, etag: String, to: String) -> Result<LkcFetched, LkcSyncError> {
        Ok(fetched_of(self.run(self.client.download_version(&name, &etag, std::path::Path::new(&to))).await?, None))
    }

    /// [from] as [name]'s new version: if it is at [if_match], or, `None`, if
    /// there is none. Answers the new version.
    pub async fn upload(&self, name: String, from: String, if_match: Option<String>) -> Result<String, LkcSyncError> {
        let condition = if_match.map_or(Condition::Absent, Condition::Match);
        Ok(self.run(self.client.upload(&name, std::path::Path::new(&from), condition)).await?)
    }

    pub async fn delete(&self, name: String, if_match: Option<String>) -> Result<bool, LkcSyncError> {
        Ok(self.run(self.client.delete(&name, if_match.as_deref())).await?)
    }

    pub async fn list(&self) -> Result<Vec<LkcSyncFile>, LkcSyncError> {
        Ok(self
            .run(self.client.list())
            .await?
            .into_iter()
            .map(|f| LkcSyncFile { name: f.name, etag: f.etag, size: f.size, updated_at: f.updated_at, epoch: f.epoch })
            .collect())
    }

    pub async fn versions(&self, name: String) -> Result<Vec<LkcSyncVersion>, LkcSyncError> {
        Ok(self
            .run(self.client.versions(&name))
            .await?
            .into_iter()
            .map(|v| LkcSyncVersion { etag: v.etag, size: v.size, written_at: v.written_at, replaced_at: v.replaced_at })
            .collect())
    }

    /// Appends [body] (an age file, up to 256 KiB) to the log once per [key]
    /// (16 to 64 of `[A-Za-z0-9_-]`).
    pub async fn append(&self, key: String, body: Vec<u8>) -> Result<LkcAppended, LkcSyncError> {
        let a = self.run(self.client.append(&key, body)).await?;
        Ok(LkcAppended { log: a.log, seq: a.seq, live_batches: a.live.batches, live_bytes: a.live.bytes, compact: a.compact })
    }

    /// The log's batches after [after] of [log] (needed past 0), up to
    /// [limit] (homebase's default when `None`).
    pub async fn read_log(&self, after: i64, log: Option<String>, limit: Option<u32>) -> Result<LkcLogRead, LkcSyncError> {
        Ok(match self.run(self.client.read_log(after, log.as_deref(), limit)).await? {
            LogRead::Page { log, batches, head, snapshot_seq, more } => LkcLogRead {
                compacted: false,
                log,
                batches: batches.into_iter().map(|b| LkcBatch { seq: b.seq, body: b.body, epoch: b.epoch }).collect(),
                head,
                snapshot_seq,
                more,
            },
            LogRead::Compacted { log, snapshot_seq } => {
                LkcLogRead { compacted: true, log, batches: vec![], head: snapshot_seq, snapshot_seq, more: false }
            }
        })
    }

    /// [from] as [log]'s snapshot up to [seq]. Answers its version.
    pub async fn put_snapshot(&self, log: String, seq: i64, from: String) -> Result<String, LkcSyncError> {
        Ok(self.run(self.client.put_snapshot(&log, seq, std::path::Path::new(&from))).await?)
    }

    /// The log's snapshot written to [to]; `None` before there is one.
    pub async fn download_snapshot(&self, to: String) -> Result<Option<LkcSnapshot>, LkcSyncError> {
        Ok(self.run(self.client.download_snapshot(std::path::Path::new(&to))).await?.map(|s| LkcSnapshot { log: s.log, seq: s.seq }))
    }

    /// Other devices' writes, until [LkcSync::stop_listening] or another
    /// [LkcSync::listen], which takes the place of this one.
    #[frb(sync)]
    pub fn listen(&self, sink: StreamSink<LkcSyncEvent>) {
        // A copy pinned to a session over leaves the listening of the one
        // signed in alone; its stream ends at once.
        if !self.current() {
            return;
        }
        let (stop, stopped) = watch::channel(false);
        if let Some(previous) = self.listening.lock().unwrap_or_else(|e| e.into_inner()).replace(stop) {
            let _ = previous.send(true);
        }
        // On the bridge's runtime by name: a sync call runs on Dart's thread,
        // where no runtime is current for `tokio::spawn`.
        // Pinned, every connection is made under that session, and the stream
        // ends once it is over, idle or not, instead of listening as another.
        let client = self.client.clone();
        let pinned = self.pinned;
        FLUTTER_RUST_BRIDGE_HANDLER.async_runtime().spawn(async move {
            let forward = client.under_session(pinned, crate::lkc_bridge::forward(client.clone(), sink, stopped));
            match pinned {
                Some(identity) => {
                    let session = client.session().clone();
                    tokio::select! {
                        () = forward => {}
                        () = session.ended(identity) => {}
                    }
                }
                None => forward.await,
            }
        });
    }

    /// Closes the connection [LkcSync::listen] holds.
    #[frb(sync)]
    pub fn stop_listening(&self) {
        if !self.current() {
            return;
        }
        if let Some(stop) = self.listening.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = stop.send(true);
        }
    }
}

impl Drop for LkcSync {
    fn drop(&mut self) {
        // The last of it and its pinned copies.
        if Arc::strong_count(&self.listening) == 1
            && let Some(stop) = self.listening.lock().unwrap_or_else(|e| e.into_inner()).take()
        {
            let _ = stop.send(true);
        }
    }
}

fn fetched_of(fetched: Fetched, known: Option<String>) -> LkcFetched {
    match fetched {
        Fetched::Missing => LkcFetched { missing: true, saved: false, etag: None },
        Fetched::Unchanged => LkcFetched { missing: false, saved: false, etag: known },
        Fetched::Saved(etag) => LkcFetched { missing: false, saved: true, etag: Some(etag) },
    }
}
