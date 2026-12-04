use super::*;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

struct MemKeeper {
    saved: Mutex<String>,
    fail: AtomicBool,
}

impl MemKeeper {
    fn new() -> Arc<Self> {
        Arc::new(Self { saved: Mutex::new(String::new()), fail: AtomicBool::new(false) })
    }
}

impl VersionKeeper for MemKeeper {
    fn save(&self, json: String) -> BoxFuture<'_, Result<(), String>> {
        if self.fail.load(Ordering::SeqCst) {
            return Box::pin(async { Err("disk full".into()) });
        }
        *self.saved.lock().unwrap() = json;
        Box::pin(async { Ok(()) })
    }
}

struct MemSource {
    key: Mutex<Option<AccountKey>>,
    reads: AtomicUsize,
}

impl KeySource for MemSource {
    fn fetch(&self) -> BoxFuture<'_, Option<AccountKey>> {
        self.reads.fetch_add(1, Ordering::SeqCst);
        let key = self.key.lock().unwrap().clone();
        Box::pin(async move { key })
    }
}

fn auth_for(key: AccountKey) -> (PersonalAuth, Arc<MemKeeper>) {
    let keeper = MemKeeper::new();
    let auth = PersonalAuth::new(key, PersonalVersions::from_json("").unwrap(), keeper.clone());
    (auth, keeper)
}

fn signed(key: &AccountKey, signature: String, version: Option<i64>) -> Signed {
    Signed { signer: key.user_id().into(), signing_key: key.signing_public(), signature, version }
}

async fn signed_batch(auth: &PersonalAuth, key: &AccountKey, seq: i64, idem: &str, body: &[u8]) -> Batch {
    let sig = auth.sign_batch("serverbox", idem, body).await;
    Batch { seq, body: body.to_vec(), epoch: None, idempotency_key: Some(idem.into()), signed: Some(signed(key, sig.signature, None)) }
}

async fn signed_snapshot(auth: &PersonalAuth, key: &AccountKey, log: &str, seq: i64, body: &[u8]) -> Snapshot {
    let sig = auth.sign_snapshot("serverbox", log, seq, body).await;
    Snapshot { log: log.into(), seq, signed: Some(signed(key, sig.signature, None)) }
}

/// Accepts or refuses every log, remembering what was persisted when asked.
struct TestObserver {
    accept: bool,
    keeper: Arc<MemKeeper>,
    observed: Mutex<Option<String>>,
    saved_at_commit: Mutex<Option<String>>,
}

impl TestObserver {
    fn new(accept: bool, keeper: &Arc<MemKeeper>) -> Self {
        Self { accept, keeper: keeper.clone(), observed: Mutex::new(None), saved_at_commit: Mutex::new(None) }
    }
}

impl LogObserver for TestObserver {
    fn commit(&self, log: &str) -> Result<bool, Error> {
        *self.saved_at_commit.lock().unwrap() = Some(self.keeper.saved.lock().unwrap().clone());
        if self.accept {
            *self.observed.lock().unwrap() = Some(log.into());
        }
        Ok(self.accept)
    }

    fn confirm(&self, log: &str) -> Result<bool, Error> {
        Ok(self.observed.lock().unwrap().as_deref() == Some(log))
    }
}

#[tokio::test]
async fn detached_snapshot_binding_is_persisted_only_once_accepted() {
    let key = AccountKey::generate("u1");
    let saved = |keeper: &MemKeeper| PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();

    // Refused: only the marker is persisted, never the binding.
    let (auth, keeper) = auth_for(key.clone());
    let snap = signed_snapshot(&auth, &key, "log-a", 5, b"snap").await;
    let observer = TestObserver::new(false, &keeper);
    assert!(!auth.verify_snapshot_digest_for_detached("serverbox", &snap, &digest(b"snap"), &observer).await.unwrap());
    let v = saved(&keeper);
    assert!(v.signed_snapshots.contains("serverbox"));
    assert!(v.signed_log_ids.is_empty() && v.signed_log_from.is_empty(), "{v:?}");
    assert_eq!(auth.signed_log_id("serverbox").await, None);

    // A failed marker save stays dirty and is retried by `flush_pending_versions`.
    let (auth, keeper) = auth_for(key.clone());
    let observer = TestObserver::new(true, &keeper);
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.verify_snapshot_digest_for_detached("serverbox", &snap, &digest(b"snap"), &observer).await.unwrap_err().kind, Kind::Invalid);
    assert!(observer.saved_at_commit.lock().unwrap().is_none(), "observer asked before the marker was saved");
    keeper.fail.store(false, Ordering::SeqCst);
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert!(saved(&keeper).signed_snapshots.contains("serverbox"));

    // Accepted: nothing bound to the log is on disk when the observer
    // decides; a failed binding save neither succeeds nor leaves the
    // binding for a generic flush.
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.verify_snapshot_digest_for_detached("serverbox", &snap, &digest(b"snap"), &observer).await.unwrap_err().kind, Kind::Invalid);
    let at_commit = observer.saved_at_commit.lock().unwrap().clone().unwrap();
    assert!(!at_commit.contains("log-a"), "{at_commit}");
    assert_eq!(auth.signed_log_id("serverbox").await, None);
    keeper.fail.store(false, Ordering::SeqCst);
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert!(!keeper.saved.lock().unwrap().contains("log-a"));

    // Retried while still observed: the binding is persisted.
    assert!(auth.verify_snapshot_digest_for_detached("serverbox", &snap, &digest(b"snap"), &observer).await.unwrap());
    let v = saved(&keeper);
    assert_eq!(v.signed_log_ids.get("serverbox").map(String::as_str), Some("log-a"));
    assert_eq!(v.log_signed_from("serverbox"), Some(5));

    // When the staged binding save succeeds and only the final (unstaged) save
    // fails, memory must not accept the new binding and reloading from the
    // persisted JSON must restore the prior boundary from `staged`.
    struct FailSecondSave {
        saved: Mutex<String>,
        calls: AtomicUsize,
    }
    impl VersionKeeper for FailSecondSave {
        fn save(&self, json: String) -> BoxFuture<'_, Result<(), String>> {
            let n = self.calls.fetch_add(1, Ordering::SeqCst);
            if n == 1 {
                return Box::pin(async { Err("final save failed".into()) });
            }
            *self.saved.lock().unwrap() = json;
            Box::pin(async { Ok(()) })
        }
    }
    struct AlwaysConfirm;
    impl LogObserver for AlwaysConfirm {
        fn commit(&self, _log: &str) -> Result<bool, Error> {
            Ok(true)
        }
        fn confirm(&self, _log: &str) -> Result<bool, Error> {
            Ok(true)
        }
    }
    let prior_json = saved(&keeper).to_json();
    let keeper2 = Arc::new(FailSecondSave { saved: Mutex::new(prior_json.clone()), calls: AtomicUsize::new(0) });
    let auth2 = PersonalAuth::new(key.clone(), PersonalVersions::from_json(&prior_json).unwrap(), keeper2.clone());
    let snap_b = signed_snapshot(&auth2, &key, "log-b", 9, b"snap-b").await;
    assert_eq!(
        auth2.verify_snapshot_digest_for_detached("serverbox", &snap_b, &digest(b"snap-b"), &AlwaysConfirm).await.unwrap_err().kind,
        Kind::Invalid
    );
    assert_eq!(auth2.signed_log_id("serverbox").await.as_deref(), Some("log-a"));
    let raw_saved = keeper2.saved.lock().unwrap().clone();
    let raw_json: serde_json::Value = serde_json::from_str(&raw_saved).unwrap();
    assert_eq!(raw_json["signed_log_ids"]["serverbox"], "log-b");
    assert_eq!(raw_json["staged"]["serverbox"]["log"], "log-a");
    assert_eq!(raw_json["staged"]["serverbox"]["from"], 5);
    let restored = PersonalVersions::from_json(&raw_saved).unwrap();
    assert_eq!(restored.signed_log_ids.get("serverbox").map(String::as_str), Some("log-a"));
    assert_eq!(restored.log_signed_from("serverbox"), Some(5));
}

#[tokio::test]
async fn an_observed_snapshot_on_another_log_than_the_recorded_one_binds_nothing() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let on_a = signed_snapshot(&auth, &key, "log-a", 5, b"a").await;
    auth.verify_snapshot_digest("serverbox", &on_a, &digest(b"a")).await.unwrap();
    let on_b = signed_snapshot(&auth, &key, "log-b", 9, b"b").await;
    let observer = TestObserver::new(true, &keeper);
    assert!(!auth.verify_snapshot_digest_observed("serverbox", &on_b, &digest(b"b"), &observer).await.unwrap());
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-a"));
    assert!(observer.observed.lock().unwrap().is_none(), "the observation is untouched");
    assert!(PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap().signed_snapshots.contains("serverbox"), "its marker is kept");

    // Once log B is observed live, it takes the recorded one's place.
    *observer.observed.lock().unwrap() = Some("log-b".into());
    assert!(auth.verify_snapshot_digest_observed("serverbox", &on_b, &digest(b"b"), &observer).await.unwrap());
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-b"));
}

#[tokio::test]
async fn failed_binding_save_is_retried_against_the_observed_log() {
    /// One observation, as a sync client keeps it: a log is taken only while
    /// no other is observed.
    struct Observed(Mutex<Option<String>>);
    impl LogObserver for Observed {
        fn commit(&self, log: &str) -> Result<bool, Error> {
            let mut held = self.0.lock().unwrap();
            if held.as_deref().is_some_and(|o| o != log) {
                return Ok(false);
            }
            *held = Some(log.into());
            Ok(true)
        }
        fn confirm(&self, log: &str) -> Result<bool, Error> {
            Ok(self.0.lock().unwrap().as_deref() == Some(log))
        }
    }

    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key);
    auth.record_snapshot_seen("serverbox").await.unwrap();
    let observer = Observed(Mutex::new(None));
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &observer).await.unwrap_err().kind, Kind::Invalid);
    keeper.fail.store(false, Ordering::SeqCst);
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await, None);

    // Log B observed before the retry: A is refused, B left in its place,
    // the marker kept and A never persisted.
    *observer.0.lock().unwrap() = Some("log-b".into());
    assert!(!auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &observer).await.unwrap());
    assert_eq!(observer.0.lock().unwrap().as_deref(), Some("log-b"));
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert!(v.signed_snapshots.contains("serverbox"));
    assert!(v.signed_log_ids.is_empty() && v.signed_log_from.is_empty(), "{v:?}");

    // A observed again: the retry persists its binding.
    *observer.0.lock().unwrap() = Some("log-a".into());
    assert!(auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &observer).await.unwrap());
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(v.signed_log_ids.get("serverbox").map(String::as_str), Some("log-a"));
    assert_eq!(v.log_signed_from("serverbox"), Some(5));
}

#[tokio::test]
async fn snapshot_binding_yields_to_a_log_observed_while_saved() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key);
    // Observed something else by the time the binding is saved.
    struct Moved;
    impl LogObserver for Moved {
        fn commit(&self, _: &str) -> Result<bool, Error> {
            Ok(true)
        }
        fn confirm(&self, _: &str) -> Result<bool, Error> {
            Ok(false)
        }
    }
    assert!(!auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &Moved).await.unwrap());
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert!(v.signed_snapshots.contains("serverbox"));
    assert_eq!(v.signed_log_ids.get("serverbox"), None, "nothing stays bound to a log superseded while saved");
    assert!(auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &TestObserver::new(true, &keeper)).await.unwrap());
    // A known different log records only the marker, leaving its floor.
    assert!(!auth.record_snapshot_if_log_compatible("serverbox", Some("log-b"), 1, &TestObserver::new(true, &keeper)).await.unwrap());
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(v.signed_log_ids.get("serverbox").map(String::as_str), Some("log-a"));
    assert_eq!(v.log_signed_from("serverbox"), Some(5));
}

#[tokio::test]
async fn file_sign_verify_and_rollback_detection() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());

    let body1 = b"age-cipher-1";
    let signed1 = signed(&key, auth.sign_file("serverbox", "bak", 1, body1).await.signature, Some(1));
    auth.verify_file("serverbox", "bak", body1, Some(&signed1), true).await.unwrap();
    assert_eq!(auth.next_file_version("serverbox", "bak").await.unwrap(), 2);

    // Tampered body fails signature check.
    assert_eq!(auth.verify_file("serverbox", "bak", b"tampered", Some(&signed1), true).await.unwrap_err().kind, Kind::Untrusted);

    // Advance to version 2, then server attempts rollback to version 1.
    let body2 = b"age-cipher-2";
    let signed2 = signed(&key, auth.sign_file("serverbox", "bak", 2, body2).await.signature, Some(2));
    auth.verify_file("serverbox", "bak", body2, Some(&signed2), true).await.unwrap();
    assert_eq!(auth.verify_file("serverbox", "bak", body1, Some(&signed1), true).await.unwrap_err().kind, Kind::Untrusted);

    // Explicit historical version fetch verifies signature without rollback error.
    auth.verify_file("serverbox", "bak", body1, Some(&signed1), false).await.unwrap();

    // Stripping signature after seeing signed version is rejected — even for a new blob name!
    assert_eq!(auth.verify_file("serverbox", "bak", body2, None, true).await.unwrap_err().kind, Kind::Untrusted);
    assert_eq!(auth.verify_file("serverbox", "blob-new.age", b"evil", None, true).await.unwrap_err().kind, Kind::Untrusted);

    // Persisted JSON restores the highest version.
    let reloaded = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(reloaded.file_version("serverbox", "bak"), 2);
}

#[tokio::test]
async fn forged_key_and_stripped_batches_are_rejected() {
    let key = AccountKey::generate("u1");
    let attacker = AccountKey::generate("u1");
    let (auth, _) = auth_for(key.clone());

    // Attacker signs with a key not in u1's AccountKey history.
    let body = b"evil-batch";
    let msg = crypto::sync_batch_message("u1", "serverbox", 0, &digest(body), "idem-123456789012");
    let forged = Batch {
        seq: 1,
        body: body.to_vec(),
        epoch: None,
        idempotency_key: Some("idem-123456789012".into()),
        signed: Some(signed(&attacker, BASE64.encode(crypto::sign(attacker.signing(), &msg)), None)),
    };
    assert_eq!(auth.verify_batches_observed("serverbox", Some("log1"), &[forged], &Live).await.unwrap_err().kind, Kind::Untrusted);

    let good = signed_batch(&auth, &key, 1, "idem-123456789012", body).await;
    auth.verify_batches_observed("serverbox", Some("log1"), std::slice::from_ref(&good), &Live).await.unwrap();

    // Stripped signature on a later batch rejected.
    let unsigned = Batch { seq: 3, signed: None, ..good };
    assert_eq!(auth.verify_batches_observed("serverbox", Some("log1"), &[unsigned], &Live).await.unwrap_err().kind, Kind::Untrusted);
}

#[tokio::test]
async fn log_made_anew_reads_on() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());

    let batch = signed_batch(&auth, &key, 500, "idem-123456789012", b"op").await;
    auth.verify_batches_observed("serverbox", Some("log-1"), std::slice::from_ref(&batch), &Live).await.unwrap();
    auth.verify_snapshot_digest("serverbox", &signed_snapshot(&auth, &key, "log-1", 500, b"snap-500").await, &digest(b"snap-500")).await.unwrap();

    // Homebase made the log anew: seqs start at 1 again, a batch sent
    // again under its key lands at another seq, after a restart too.
    let restarted = PersonalAuth::new(key.clone(), PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap(), MemKeeper::new());
    restarted.verify_snapshot_digest("serverbox", &signed_snapshot(&auth, &key, "log-2", 20, b"snap-20").await, &digest(b"snap-20")).await.unwrap();
    restarted.verify_batches_observed("serverbox", Some("log-2"), &[Batch { seq: 21, ..batch }], &Live).await.unwrap();

    // Stripping a snapshot's signature stays refused at any seq, and the
    // new log holds no legacy batch below the old log's first signed one.
    let stripped = Snapshot { log: "log-2".into(), seq: 1, signed: None };
    assert_eq!(restarted.verify_snapshot_digest("serverbox", &stripped, &digest(b"evil")).await.unwrap_err().kind, Kind::Untrusted);
    let unsigned = Batch { seq: 3, body: b"forged".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert_eq!(restarted.verify_batches_observed("serverbox", Some("log-2"), &[unsigned], &Live).await.unwrap_err().kind, Kind::Untrusted);
}

#[tokio::test]
async fn versions_stay_small() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    for i in 0..50 {
        let name = format!("op-{i:04}.age");
        let s = signed(&key, auth.sign_file("serverbox", &name, 1, b"blob").await.signature, Some(1));
        auth.verify_blob("serverbox", &name, b"blob", Some(&s)).await.unwrap();
        auth.record_blob_written("serverbox").await.unwrap();
        let batch = signed_batch(&auth, &key, i + 1, &format!("idem-{i:012}"), b"op").await;
        auth.verify_batches_observed("serverbox", Some("log1"), &[batch], &Live).await.unwrap();
        auth.record_batch_written("serverbox", "log1", i + 100, &Live).await.unwrap();
    }
    let saved = keeper.saved.lock().unwrap().clone();
    assert!(saved.len() < 200, "{saved}");
    // An unsigned log blob is still refused.
    assert_eq!(auth.verify_blob("serverbox", "op-evil.age", b"evil", None).await.unwrap_err().kind, Kind::Untrusted);
}

#[tokio::test]
async fn mutable_file_named_with_op_prefix_keeps_version_watermark() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());

    let v1 = signed(&key, auth.sign_file("serverbox", "op-notes.age", 1, b"v1").await.signature, Some(1));
    auth.verify_file("serverbox", "op-notes.age", b"v1", Some(&v1), true).await.unwrap();
    assert_eq!(auth.next_file_version("serverbox", "op-notes.age").await.unwrap(), 2);

    // Persisting and reloading keeps the op-notes.age watermark intact.
    let reloaded = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(reloaded.file_version("serverbox", "op-notes.age"), 1);
    assert!(reloaded.requires_signature("serverbox", Some("op-notes.age")));

    let v2 = signed(&key, auth.sign_file("serverbox", "op-notes.age", 2, b"v2").await.signature, Some(2));
    auth.verify_file("serverbox", "op-notes.age", b"v2", Some(&v2), true).await.unwrap();
    assert_eq!(auth.next_file_version("serverbox", "op-notes.age").await.unwrap(), 3);

    // Rolling op-notes.age back to v1 is rejected.
    assert_eq!(auth.verify_file("serverbox", "op-notes.age", b"v1", Some(&v1), true).await.unwrap_err().kind, Kind::Untrusted);
}

#[test]
fn earlier_versions_are_read() {
    let json = r#"{"v":1,"files":{"serverbox/bak":3,"serverbox/op-1.age":1},"signed_files":["serverbox/identity.age","gptbox/op-2.age"],
        "signed_apps":["serverbox"],"signed_logs":["serverbox"],"signed_log_from":{"gptbox":7},"snapshots":{"gptbox":9},
        "taken":{"serverbox":{"idem-123456789012":4}}}"#;
    let v = PersonalVersions::from_json(json).unwrap();
    assert_eq!(v.file_version("serverbox", "bak"), 3);
    assert!(v.requires_signature("serverbox", Some("identity.age")));
    assert!(v.blob_requires_signature("serverbox"));
    assert!(v.blob_requires_signature("gptbox"));
    assert_eq!(v.file_version("serverbox", "op-1.age"), 1);
    assert!(v.requires_signature("gptbox", Some("op-2.age")));
    assert!(!v.requires_signature("gptbox", Some("bak")));
    assert_eq!(v.log_signed_from("serverbox"), Some(1));
    assert!(v.snapshot_requires_signature("gptbox", "log1", 1));
    let json = v.to_json();
    assert!(!json.contains("taken"), "{json}");
    assert_eq!(PersonalVersions::from_json(&json).unwrap(), v);
}

#[test]
fn v1_migration_preserves_mutable_op_prefixed_watermarks_and_migrates_blobs() {
    let json = r#"{
        "v": 1,
        "files": {
            "serverbox/op-notes.age": 1,
            "serverbox/op-deadbeef.age": 3,
            "serverbox/op-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.age": 1,
            "gptbox/op-0123456789abcdef-fedcba9876543210.age": 1,
            "notes/op-deadbeef.age": 3
        },
        "signed_files": ["serverbox/op-deadbeef.age", "notes/op-deadbeef.age"]
    }"#;
    let v = PersonalVersions::from_json(json).unwrap();
    assert_eq!(v.file_version("serverbox", "op-notes.age"), 1);
    assert_eq!(v.file_version("serverbox", "op-deadbeef.age"), 3);
    assert_eq!(v.file_version("notes", "op-deadbeef.age"), 3);
    assert_eq!(v.file_version("serverbox", "op-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.age"), 1);
    assert!(v.requires_signature("serverbox", Some("op-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.age")));
    assert!(v.blob_requires_signature("serverbox"));
    assert!(v.blob_requires_signature("gptbox"));
    assert!(
        !v.blob_requires_signature("notes"),
        "mutable op-<hex>.age with version > 1 listed in both files and signed_files must not activate signed_blobs"
    );
    // Round-tripping v2 preserves all mutable op-* entries.
    let reloaded = PersonalVersions::from_json(&v.to_json()).unwrap();
    assert_eq!(reloaded.file_version("serverbox", "op-notes.age"), 1);
    assert_eq!(reloaded.file_version("serverbox", "op-deadbeef.age"), 3);
}

#[tokio::test]
async fn update_key_rejects_other_user_and_keeper_failure_does_not_advance() {
    let key = AccountKey::generate("u1");
    let other = AccountKey::generate("u2");
    let (auth, keeper) = auth_for(key.clone());

    assert_eq!(auth.update_key(other).await.unwrap_err().kind, Kind::Untrusted);

    // When keeper fails to persist, the version must not advance in memory.
    keeper.fail.store(true, Ordering::SeqCst);
    let body = b"cipher";
    let s = signed(&key, auth.sign_file("serverbox", "bak", 1, body).await.signature, Some(1));
    assert_eq!(auth.verify_file("serverbox", "bak", body, Some(&s), true).await.unwrap_err().kind, Kind::Invalid);
    assert_eq!(auth.next_file_version("serverbox", "bak").await.unwrap(), 1);
}

#[tokio::test]
async fn rotated_account_key_still_verifies_previous_signatures() {
    let old = AccountKey::generate("u1");
    let rotated = old.rotated();
    let (auth, _) = auth_for(rotated);
    let body = b"older-cipher";
    let msg = crypto::sync_file_message("u1", "serverbox", "bak", 0, 1, &digest(body));
    let s = signed(&old, BASE64.encode(crypto::sign(old.signing(), &msg)), Some(1));
    auth.verify_file("serverbox", "bak", body, Some(&s), true).await.unwrap();
}

#[tokio::test]
async fn key_rotated_elsewhere_is_read_again() {
    let old = AccountKey::generate("u1");
    let rotated = old.rotated();
    let source = Arc::new(MemSource { key: Mutex::new(Some(rotated.clone())), reads: AtomicUsize::new(0) });
    let auth = PersonalAuth::new(old.clone(), PersonalVersions::default(), MemKeeper::new()).with_key_source(source.clone());

    // Another device signed with the rotated key: read once, then known.
    let (writer, _) = auth_for(rotated.clone());
    let body = b"newer-cipher";
    let s = signed(&rotated, writer.sign_file("serverbox", "bak", 1, body).await.signature, Some(1));
    auth.verify_file("serverbox", "bak", body, Some(&s), true).await.unwrap();
    assert_eq!(source.reads.load(Ordering::SeqCst), 1);
    assert_eq!(auth.sign_file("serverbox", "bak", 2, body).await.signature, writer.sign_file("serverbox", "bak", 2, body).await.signature);

    // A key nobody of the account has: the file is read at most once per
    // interval, and meanwhile the write waits instead of being refused.
    let stranger = AccountKey::generate("u1");
    let (forger, _) = auth_for(stranger.clone());
    let f = signed(&stranger, forger.sign_file("serverbox", "bak", 3, body).await.signature, Some(3));
    for _ in 0..3 {
        assert_eq!(auth.verify_file("serverbox", "bak", body, Some(&f), true).await.unwrap_err().kind, Kind::Unreachable);
    }
    assert_eq!(source.reads.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn an_older_account_key_is_not_taken_back() {
    let old = AccountKey::generate("u1");
    let rotated = old.rotated();
    let source = Arc::new(MemSource { key: Mutex::new(Some(old)), reads: AtomicUsize::new(0) });
    let auth = PersonalAuth::new(rotated.clone(), PersonalVersions::default(), MemKeeper::new()).with_key_source(source.clone());

    let stranger = AccountKey::generate("u1");
    let (forger, _) = auth_for(stranger.clone());
    let f = signed(&stranger, forger.sign_file("serverbox", "bak", 1, b"x").await.signature, Some(1));
    assert_eq!(auth.verify_file("serverbox", "bak", b"x", Some(&f), true).await.unwrap_err().kind, Kind::Untrusted);
    assert_eq!(source.reads.load(Ordering::SeqCst), 1);
    let (holder, _) = auth_for(rotated);
    assert_eq!(auth.sign_file("serverbox", "bak", 1, b"x").await.signature, holder.sign_file("serverbox", "bak", 1, b"x").await.signature);
}

#[test]
fn default_personal_versions_round_trips_json() {
    let def = PersonalVersions::default();
    assert_eq!(PersonalVersions::from_json(&def.to_json()).unwrap(), def);
    assert_eq!(PersonalVersions::from_json("").unwrap(), def);
}

#[tokio::test]
async fn historical_file_marks_app_signed_without_advancing() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());

    let body = b"historical-v3";
    let s = signed(&key, auth.sign_file("serverbox", "bak", 3, body).await.signature, Some(3));
    auth.verify_file("serverbox", "bak", body, Some(&s), false).await.unwrap();

    assert_eq!(auth.next_file_version("serverbox", "bak").await.unwrap(), 1);
    assert!(auth.requires_signature("serverbox", None).await);

    // Subsequent unsigned response for the app is rejected (even after restart).
    let reloaded = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    let restarted = PersonalAuth::new(key, reloaded, MemKeeper::new());
    assert_eq!(restarted.verify_file("serverbox", "bak", b"evil", None, true).await.unwrap_err().kind, Kind::Untrusted);
    assert_eq!(restarted.verify_file("serverbox", "other.age", b"evil", None, true).await.unwrap_err().kind, Kind::Untrusted);
}

#[tokio::test]
async fn first_signed_log_write_preserves_legacy_backups_and_earlier_batches() {
    let key = AccountKey::generate("u1");
    let (auth, _) = auth_for(key.clone());

    // First signed log batch lands at seq 10.
    auth.record_batch_written("serverbox", "log1", 10, &Live).await.unwrap();
    // Pre-existing unsigned backup file remains readable until files migrate.
    auth.verify_file("serverbox", "srvbox_bak_v4.age", b"legacy-backup", None, true).await.unwrap();
    // Unconsumed legacy unsigned batch from before seq 10 remains readable.
    let legacy_batch = Batch { seq: 9, body: b"legacy-op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    auth.verify_batches_observed("serverbox", Some("log1"), &[legacy_batch], &Live).await.unwrap();
    // Unsigned batch at or past seq 10 is rejected.
    for seq in [10, 11] {
        let stripped = Batch { seq, body: b"forged".to_vec(), epoch: None, idempotency_key: None, signed: None };
        assert_eq!(auth.verify_batches_observed("serverbox", Some("log1"), &[stripped], &Live).await.unwrap_err().kind, Kind::Untrusted);
    }

    // Signing the sync key file and log blobs keeps the legacy backup
    // readable, here and for what asks whether it needs a signature,
    // while their own stripping is refused.
    auth.record_file_version("serverbox", "identity.age", 1).await.unwrap();
    auth.record_blob_written("serverbox").await.unwrap();
    assert!(!auth.requires_signature("serverbox", Some("srvbox_bak_v4.age")).await);
    assert!(!auth.requires_signature("serverbox", None).await);
    auth.verify_file("serverbox", "srvbox_bak_v4.age", b"legacy-backup", None, true).await.unwrap();
    assert_eq!(auth.verify_file("serverbox", "identity.age", b"stripped", None, true).await.unwrap_err().kind, Kind::Untrusted);
    assert_eq!(auth.verify_blob("serverbox", "op-def.age", b"stripped", None).await.unwrap_err().kind, Kind::Untrusted);

    // Upgrading from the legacy `signed_logs` marker keeps the threshold
    // at 1 even after observing a higher signed seq.
    let legacy_versions = PersonalVersions::from_json(r#"{"v":1,"signed_logs":["serverbox"]}"#).unwrap();
    let legacy_auth = PersonalAuth::new(key, legacy_versions, MemKeeper::new());
    legacy_auth.record_batch_written("serverbox", "log1", 50, &Live).await.unwrap();
    let low_unsigned = Batch { seq: 2, body: b"forged".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert_eq!(legacy_auth.verify_batches_observed("serverbox", Some("log1"), &[low_unsigned], &Live).await.unwrap_err().kind, Kind::Untrusted);
}

#[tokio::test]
async fn retained_blob_needs_its_binding_and_survives_signed_apps_but_not_a_name_seen_signed() {
    let key = AccountKey::generate("u1");
    let digest_of = |b: &[u8]| RetainedBinding::Digest(digest(b));
    let is_legacy = |b: &[u8]| b == b"legacy";
    let mismatch = |e: Error| e.kind == Kind::Untrusted && e.detail.ends_with(RETAINED_MISMATCH);

    // When only `signed_blobs` is set (ordinary files not locked to signed-only),
    // a retained pre-signing blob bound by digest or content remains readable while
    // strict blob reads reject unsigned.
    let blobs_only = PersonalVersions::from_json(r#"{"v":2,"signed_blobs":["serverbox"]}"#).unwrap();
    let auth_blobs = PersonalAuth::new(key.clone(), blobs_only, MemKeeper::new());
    auth_blobs.verify_retained_blob("serverbox", "op-legacy.age", b"legacy", None, digest_of(b"legacy")).await.unwrap();
    auth_blobs.verify_retained_blob("serverbox", "op-legacy.age", b"legacy", None, RetainedBinding::Content(&is_legacy)).await.unwrap();
    assert_eq!(
        auth_blobs.verify_blob("serverbox", "op-legacy.age", b"legacy", None).await.unwrap_err().kind,
        Kind::Untrusted
    );

    // Bytes that do not hold their binding are never accepted.
    assert!(mismatch(auth_blobs.verify_retained_blob("serverbox", "op-legacy.age", b"swapped", None, digest_of(b"legacy")).await.unwrap_err()));
    assert!(mismatch(
        auth_blobs.verify_retained_blob("serverbox", "op-legacy.age", b"swapped", None, RetainedBinding::Content(&is_legacy)).await.unwrap_err()
    ));

    // `signed_apps` locks ordinary files and strict blob reads, but a bound retained
    // pre-signing blob stays readable so it can still be migrated.
    let apps_locked = PersonalVersions::from_json(r#"{"v":2,"signed_apps":["serverbox"],"signed_blobs":["serverbox"]}"#).unwrap();
    let auth_locked = PersonalAuth::new(key, apps_locked, MemKeeper::new());
    auth_locked.verify_retained_blob("serverbox", "op-legacy.age", b"legacy", None, digest_of(b"legacy")).await.unwrap();
    assert_eq!(
        auth_locked.verify_blob("serverbox", "op-legacy.age", b"legacy", None).await.unwrap_err().kind,
        Kind::Untrusted
    );

    // A name seen signed refuses an unsigned answer on the retained path, even one
    // holding its binding, and says so before the binding is looked at.
    auth_locked.record_named_blob_written("serverbox", "op-signed.age").await.unwrap();
    let err = auth_locked.verify_retained_blob("serverbox", "op-signed.age", b"stripped", None, digest_of(b"stripped")).await.unwrap_err();
    assert!(err.kind == Kind::Untrusted && err.detail.ends_with("server stripped signature"));
}

#[tokio::test]
async fn a_committed_snapshot_on_the_log_observed_live_takes_the_bound_one_s_place() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key);
    assert!(auth.record_snapshot_if_log_compatible("serverbox", Some("log-a"), 5, &TestObserver::new(true, &keeper)).await.unwrap());
    let live = TestObserver::new(true, &keeper);
    *live.observed.lock().unwrap() = Some("log-b".into());
    assert!(auth.record_snapshot_if_log_compatible("serverbox", Some("log-b"), 1, &live).await.unwrap());
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(v.signed_log_ids.get("serverbox").map(String::as_str), Some("log-b"));
}

#[test]
fn a_legacy_unsigned_batch_is_taken_only_on_the_log_it_was_recorded_for() {
    let mut v = PersonalVersions::default();
    v.mark_log_signed_at("serverbox", Some("log-a"), 10);
    assert!(!v.log_requires_signature("serverbox", Some("log-a"), 9));
    assert!(v.log_requires_signature("serverbox", None, 9), "an answer naming no log is not log A's");
    assert!(v.log_requires_signature("serverbox", Some("log-b"), 9));
    assert!(v.log_requires_signature("serverbox", Some("log-a"), 10));
}

/// An observer every log is taken by: no other request competes.
struct Live;

impl LogObserver for Live {
    fn commit(&self, _: &str) -> Result<bool, Error> {
        Ok(true)
    }

    fn confirm(&self, _: &str) -> Result<bool, Error> {
        Ok(true)
    }
}

#[tokio::test]
async fn a_page_with_a_stripped_batch_observes_nothing() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let signed = signed_batch(&auth, &key, 5, "idem-123456789012", b"op").await;
    let stripped = Batch { seq: 6, body: b"forged".to_vec(), epoch: None, idempotency_key: None, signed: None };
    let observer = TestObserver::new(true, &keeper);
    let err = auth.verify_batches_observed("serverbox", Some("log-a"), &[signed, stripped], &observer).await.unwrap_err();
    assert_eq!(err.kind, Kind::Untrusted);
    assert!(observer.observed.lock().unwrap().is_none(), "a refused page moves no observation");
}

#[tokio::test]
async fn a_page_binding_saved_after_another_log_was_observed_is_taken_back() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let batch = signed_batch(&auth, &key, 5, "idem-123456789012", b"op").await;
    // Another log observed while the binding is saved.
    struct Moved;
    impl LogObserver for Moved {
        fn commit(&self, _: &str) -> Result<bool, Error> {
            Ok(true)
        }
        fn confirm(&self, _: &str) -> Result<bool, Error> {
            Ok(false)
        }
    }
    assert!(!auth.verify_batches_observed("serverbox", Some("log-a"), &[batch], &Moved).await.unwrap());
    assert_eq!(auth.signed_log_id("serverbox").await, None);
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert!(v.signed_log_ids.is_empty(), "nothing stays bound: {v:?}");
}

#[tokio::test]
async fn a_snapshot_a_request_sent_later_read_takes_the_recorded_log_s_place() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let on_k = signed_snapshot(&auth, &key, "log-k", 3, b"k").await;
    let k_seen = TestObserver::new(true, &keeper);
    assert!(auth.verify_snapshot_digest_observed("serverbox", &on_k, &digest(b"k"), &k_seen).await.unwrap());
    let on_l = signed_snapshot(&auth, &key, "log-l", 1, b"l").await;
    // Not ordered: the recorded log, still observed, supersedes it.
    assert!(!auth.verify_snapshot_digest_observed("serverbox", &on_l, &digest(b"l"), &k_seen).await.unwrap());
    // Ordered: placed by its request, sent after the observation of log-k.
    struct Ordered(TestObserver);
    impl LogObserver for Ordered {
        fn commit(&self, log: &str) -> Result<bool, Error> {
            self.0.commit(log)
        }
        fn confirm(&self, log: &str) -> Result<bool, Error> {
            self.0.confirm(log)
        }
        fn ordered(&self) -> bool {
            true
        }
    }
    let later = Ordered(TestObserver::new(true, &keeper));
    assert!(auth.verify_snapshot_digest_observed("serverbox", &on_l, &digest(b"l"), &later).await.unwrap());
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-l"));
}

#[tokio::test]
async fn a_signed_blob_still_holds_the_digest_its_container_names() {
    let key = AccountKey::generate("u1");
    let (auth, _keeper) = auth_for(key.clone());
    let sig = auth.sign_file("serverbox", "op-1.age", 1, b"swapped").await;
    let signed_swap = signed(&key, sig.signature, Some(1));
    let err = auth
        .verify_retained_blob("serverbox", "op-1.age", b"swapped", Some(&signed_swap), RetainedBinding::Digest(digest(b"named")))
        .await
        .unwrap_err();
    assert!(err.kind == Kind::Untrusted && err.detail.ends_with(RETAINED_MISMATCH), "{err:?}");
    auth.verify_retained_blob("serverbox", "op-1.age", b"swapped", Some(&signed_swap), RetainedBinding::Digest(digest(b"swapped"))).await.unwrap();
}

#[tokio::test]
async fn a_binding_saved_for_a_log_superseded_meanwhile_is_not_loaded_back() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    // Bound to log Z from seq 2 before log A is staged.
    let on_z = signed_snapshot(&auth, &key, "log-z", 2, b"z").await;
    auth.verify_snapshot_digest("serverbox", &on_z, &digest(b"z")).await.unwrap();
    // Another log is observed while the binding is saved, and the save that
    // puts back the one before fails.
    struct MovedWhileSaved(Arc<MemKeeper>);
    impl LogObserver for MovedWhileSaved {
        fn commit(&self, _: &str) -> Result<bool, Error> {
            Ok(true)
        }
        fn confirm(&self, _: &str) -> Result<bool, Error> {
            self.0.fail.store(true, Ordering::SeqCst);
            Ok(false)
        }
        fn ordered(&self) -> bool {
            true
        }
    }
    let on_a = signed_snapshot(&auth, &key, "log-a", 3, b"a").await;
    assert!(auth.verify_snapshot_digest_observed("serverbox", &on_a, &digest(b"a"), &MovedWhileSaved(keeper.clone())).await.is_err());
    let saved = keeper.saved.lock().unwrap().clone();
    assert!(saved.contains("log-a"), "the stage is what was saved: {saved}");
    let v = PersonalVersions::from_json(&saved).unwrap();
    assert_eq!(v.signed_log_ids.get("serverbox").map(String::as_str), Some("log-z"), "a restart takes the stage back: {v:?}");
    assert_eq!(v.log_signed_from("serverbox"), Some(2), "{v:?}");
    // Saved again, the stage goes.
    keeper.fail.store(false, Ordering::SeqCst);
    auth.flush_pending_versions("serverbox", &TestObserver::new(true, &keeper)).await.unwrap();
    assert!(!keeper.saved.lock().unwrap().contains("staged"));
}

#[tokio::test]
async fn an_unsaved_batch_binding_is_kept_apart_until_saved_on_its_log() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key);
    let observer = TestObserver::new(true, &keeper);
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.record_batch_written("serverbox", "log-a", 5, &observer).await.unwrap_err().kind, Kind::Invalid);
    assert_eq!(auth.signed_log_id("serverbox").await, None, "not accepted before it is saved");
    keeper.fail.store(false, Ordering::SeqCst);
    // An unrelated save does not carry it.
    auth.record_snapshot_seen("serverbox").await.unwrap();
    assert!(!keeper.saved.lock().unwrap().contains("log-a"));
    // Saved while log A is still the one observed.
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-a"));
    let v = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(v.log_signed_from("serverbox"), Some(5));

    // Another log observed before the retry: the binding goes, never saved.
    let (auth, keeper) = auth_for(AccountKey::generate("u1"));
    let observer = TestObserver::new(true, &keeper);
    keeper.fail.store(true, Ordering::SeqCst);
    assert!(auth.record_batch_written("serverbox", "log-a", 5, &observer).await.is_err());
    keeper.fail.store(false, Ordering::SeqCst);
    *observer.observed.lock().unwrap() = Some("log-b".into());
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    *observer.observed.lock().unwrap() = Some("log-a".into());
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await, None);
    assert!(!keeper.saved.lock().unwrap().contains("log-a"));
}

#[tokio::test]
async fn an_unsaved_batch_binding_holds_unsigned_answers_without_being_accepted() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key);
    let observer = TestObserver::new(true, &keeper);
    keeper.fail.store(true, Ordering::SeqCst);
    assert!(auth.record_batch_written("serverbox", "log-a", 5, &observer).await.is_err());
    keeper.fail.store(false, Ordering::SeqCst);
    let unsigned = |seq| Batch { seq, body: b"op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    // Its log's history below it stays readable.
    assert!(auth.verify_batches_observed("serverbox", Some("log-a"), &[unsigned(3)], &observer).await.unwrap());
    // Past it, or on another log, unsigned is refused.
    assert_eq!(auth.verify_batches_observed("serverbox", Some("log-a"), &[unsigned(6)], &observer).await.unwrap_err().kind, Kind::Untrusted);
    assert_eq!(auth.verify_batches_observed("serverbox", Some("log-b"), &[unsigned(1)], &observer).await.unwrap_err().kind, Kind::Untrusted);
    let snapshot = Snapshot { log: "log-b".into(), seq: 1, signed: None };
    assert_eq!(auth.verify_snapshot_digest("serverbox", &snapshot, &digest(b"s")).await.unwrap_err().kind, Kind::Untrusted);
    // None of it accepted as the binding.
    assert_eq!(auth.signed_log_id("serverbox").await, None);
    assert!(!keeper.saved.lock().unwrap().contains("log-a"));

    // Another app's flush leaves it to its own observer.
    let elsewhere = TestObserver::new(true, &keeper);
    *elsewhere.observed.lock().unwrap() = Some("log-other".into());
    auth.flush_pending_versions("gptbox", &elsewhere).await.unwrap();
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-a"));
}

#[tokio::test]
async fn an_unsaved_batch_binding_holds_nothing_once_another_log_is_bound() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let observer = TestObserver::new(true, &keeper);
    keeper.fail.store(true, Ordering::SeqCst);
    assert!(auth.record_batch_written("serverbox", "log-a", 5, &observer).await.is_err());
    keeper.fail.store(false, Ordering::SeqCst);
    // The log is made anew: B replaces log-a where signing already began, so B
    // is bound with floor 1 (rejecting unsigned batches) and A's unsaved binding
    // is dropped so flushing A never rewinds B.
    let on_b = signed_snapshot(&auth, &key, "log-b", 4, b"b").await;
    auth.verify_snapshot_digest("serverbox", &on_b, &digest(b"b")).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-b"));
    let unsigned = Batch { seq: 2, body: b"op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert_eq!(
        auth.verify_batches_observed("serverbox", Some("log-b"), &[unsigned], &observer).await.unwrap_err().kind,
        Kind::Untrusted,
        "replacement log B made anew after signing began on A must require signatures from seq 1"
    );
    let signed_b = signed_batch(&auth, &key, 2, "log-b", b"op").await;
    assert!(auth.verify_batches_observed("serverbox", Some("log-b"), &[signed_b], &observer).await.unwrap());
    *observer.observed.lock().unwrap() = Some("log-a".into());
    auth.flush_pending_versions("serverbox", &observer).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("log-b"));
}

#[tokio::test]
async fn a_snapshot_signed_for_one_log_is_refused_as_another_s() {
    let key = AccountKey::generate("u1");
    let (auth, _keeper) = auth_for(key.clone());
    let on_a = signed_snapshot(&auth, &key, "log-a", 5, b"snap").await;
    let relabeled = Snapshot { log: "log-b".into(), ..on_a };
    let err = auth.verify_snapshot_digest("serverbox", &relabeled, &digest(b"snap")).await.unwrap_err();
    assert_eq!(err.kind, Kind::Untrusted);
    assert_eq!(auth.signed_log_id("serverbox").await, None, "nothing bound to the log it was relabeled as");
}

#[tokio::test]
async fn only_a_rotation_of_the_key_held_replaces_it() {
    let key = AccountKey::generate("u1");
    let (auth, _) = auth_for(key.clone());
    assert_eq!(auth.update_key(AccountKey::generate("u1")).await.unwrap_err().kind, Kind::Untrusted, "a key of another chain");
    auth.update_key(key.rotated()).await.unwrap();
    auth.update_key(key.clone()).await.unwrap_err();
}

#[tokio::test]
async fn signed_batch_without_log_id_is_rejected_without_persisting_floor() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let batch = signed_batch(&auth, &key, 10, "idem-123456789012", b"op").await;
    let err = auth.verify_batches_observed("serverbox", None, &[batch], &Live).await.unwrap_err();
    assert_eq!(err.kind, Kind::Untrusted);
    assert!(keeper.saved.lock().unwrap().is_empty(), "must not persist unscoped signing floor");
}

#[tokio::test]
async fn replacing_an_unsaved_first_signed_log_clamps_replacement_floor_to_one() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let observer = TestObserver::new(true, &keeper);

    // 1. First signed batch on log A fails keeper save -> pending ("log-a", 5),
    //    signed_log_ids["serverbox"] remains None.
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.record_batch_written("serverbox", "log-a", 5, &observer).await.unwrap_err().kind, Kind::Invalid);
    assert_eq!(auth.signed_log_id("serverbox").await, None);

    // Unrelated save must not persist pending log-a.
    keeper.fail.store(false, Ordering::SeqCst);
    auth.record_file_version("gptbox", "backup.age", 1).await.unwrap();
    assert!(!keeper.saved.lock().unwrap().contains("log-a"));

    // 2. Replacement log B verified at seq 10 must persist floor 1 so unsigned
    //    batches below 10 on B cannot bypass signing once pending A is dropped.
    let batch_b10 = signed_batch(&auth, &key, 10, "idem-log-b-seq-10", b"op").await;
    assert!(auth.verify_batches_observed("serverbox", Some("log-b"), &[batch_b10], &Live).await.unwrap());
    let saved = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved.signed_log_ids.get("serverbox").map(String::as_str), Some("log-b"));
    assert_eq!(saved.log_signed_from("serverbox"), Some(1));
    let unsigned_b2 = Batch { seq: 2, body: b"op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert_eq!(auth.verify_batches_observed("serverbox", Some("log-b"), &[unsigned_b2], &Live).await.unwrap_err().kind, Kind::Untrusted);

    // 3. When saving replacement log B fails in record_batch_written, the
    //    preserved unsaved_seq is clamped to 1 so a later flush persists floor 1.
    let (auth2, keeper2) = auth_for(key.clone());
    let obs2 = TestObserver::new(true, &keeper2);
    keeper2.fail.store(true, Ordering::SeqCst);
    assert!(auth2.record_batch_written("serverbox", "log-a", 5, &obs2).await.is_err());
    assert!(auth2.record_batch_written("serverbox", "log-b", 10, &obs2).await.is_err());
    keeper2.fail.store(false, Ordering::SeqCst);
    auth2.flush_pending_versions("serverbox", &obs2).await.unwrap();
    let saved2 = PersonalVersions::from_json(&keeper2.saved.lock().unwrap()).unwrap();
    assert_eq!(saved2.signed_log_ids.get("serverbox").map(String::as_str), Some("log-b"));
    assert_eq!(saved2.log_signed_from("serverbox"), Some(1));

    // 4. A true first signed log (no prior bound log and no pending binding)
    //    keeps its observed floor 10 so legacy unsigned batches below 10 stay readable.
    let (auth3, keeper3) = auth_for(key.clone());
    let batch_first10 = signed_batch(&auth3, &key, 10, "idem-first-seq-10", b"op").await;
    assert!(auth3.verify_batches_observed("serverbox", Some("log-c"), &[batch_first10], &Live).await.unwrap());
    let saved3 = PersonalVersions::from_json(&keeper3.saved.lock().unwrap()).unwrap();
    assert_eq!(saved3.log_signed_from("serverbox"), Some(10));
    let unsigned_c5 = Batch { seq: 5, body: b"op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert!(auth3.verify_batches_observed("serverbox", Some("log-c"), &[unsigned_c5], &Live).await.unwrap());
}

#[tokio::test]
async fn verify_batches_recovering_reuses_conclusive_key_refresh_within_page() {
    let key = AccountKey::generate("u1");
    let stranger1 = AccountKey::generate("u1");
    let stranger2 = AccountKey::generate("u1");
    let (forger1, _) = auth_for(stranger1.clone());
    let (forger2, _) = auth_for(stranger2.clone());

    // 1. Key source returns current key cleanly (Unchanged): two unknown-key
    //    batches in the same page reject cleanly without tripping throttle,
    //    and the trailing valid signed batch still verifies.
    let source = Arc::new(MemSource { key: Mutex::new(Some(key.clone())), reads: AtomicUsize::new(0) });
    let keeper = MemKeeper::new();
    let auth = PersonalAuth::new(key.clone(), PersonalVersions::default(), keeper.clone()).with_key_source(source.clone());

    let b1 = signed_batch(&forger1, &stranger1, 1, "idem-unknown-1", b"bad1").await;
    let b2 = signed_batch(&forger2, &stranger2, 2, "idem-unknown-2", b"bad2").await;
    let b3 = signed_batch(&auth, &key, 3, "idem-valid-3", b"good3").await;
    let (results, bound) = auth
        .verify_batches_recovering_observed(
            "serverbox",
            Some("log-a"),
            vec![RecoveryBatch::Valid(b1.clone()), RecoveryBatch::Valid(b2.clone()), RecoveryBatch::Valid(b3.clone())],
            &Live,
        )
        .await
        .unwrap();
    assert!(bound);
    assert_eq!(source.reads.load(Ordering::SeqCst), 1);
    assert!(matches!(results[0], RecoveryBatch::Rejected { seq: 1, .. }), "{:?}", results[0]);
    assert!(matches!(results[1], RecoveryBatch::Rejected { seq: 2, .. }), "{:?}", results[1]);
    assert!(matches!(&results[2], RecoveryBatch::Valid(b) if b.seq == 3 && b.body == b"good3"), "{:?}", results[2]);

    // 2. Key source returns a rotated key cleanly (Rotated): first batch loads
    //    the rotation, two subsequent unknown-key batches reject without
    //    re-reading, and a later rotated batch verifies.
    let rotated = key.rotated();
    let (rot_writer, _) = auth_for(rotated.clone());
    let rot_source = Arc::new(MemSource { key: Mutex::new(Some(rotated.clone())), reads: AtomicUsize::new(0) });
    let rot_auth = PersonalAuth::new(key.clone(), PersonalVersions::default(), MemKeeper::new()).with_key_source(rot_source.clone());
    let r1 = signed_batch(&rot_writer, &rotated, 1, "idem-rot-1", b"rot1").await;
    let r4 = signed_batch(&rot_writer, &rotated, 4, "idem-rot-4", b"rot4").await;
    let (rot_results, rot_bound) = rot_auth
        .verify_batches_recovering_observed(
            "serverbox",
            Some("log-rot"),
            vec![
                RecoveryBatch::Valid(r1),
                RecoveryBatch::Valid(b1.clone()),
                RecoveryBatch::Valid(b2.clone()),
                RecoveryBatch::Valid(r4),
            ],
            &Live,
        )
        .await
        .unwrap();
    assert!(rot_bound);
    assert_eq!(rot_source.reads.load(Ordering::SeqCst), 1);
    assert!(matches!(&rot_results[0], RecoveryBatch::Valid(b) if b.seq == 1));
    assert!(matches!(rot_results[1], RecoveryBatch::Rejected { seq: 1, .. }));
    assert!(matches!(rot_results[2], RecoveryBatch::Rejected { seq: 2, .. }));
    assert!(matches!(&rot_results[3], RecoveryBatch::Valid(b) if b.seq == 4));

    // 3. Unreadable key source (`None`) still aborts the page with retryable Unreachable.
    let failing_source = Arc::new(MemSource { key: Mutex::new(None), reads: AtomicUsize::new(0) });
    let fail_auth = PersonalAuth::new(key.clone(), PersonalVersions::default(), MemKeeper::new()).with_key_source(failing_source.clone());
    let err = fail_auth
        .verify_batches_recovering_observed(
            "serverbox",
            Some("log-a"),
            vec![RecoveryBatch::Valid(b1), RecoveryBatch::Valid(b3)],
            &Live,
        )
        .await
        .unwrap_err();
    assert_eq!(err.kind, Kind::Unreachable);
    assert_eq!(failing_source.reads.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn discarded_unsaved_binding_still_clamps_later_replacement_log_floor_to_one() {
    let key = AccountKey::generate("u1");
    let (auth, keeper) = auth_for(key.clone());
    let obs_a = TestObserver::new(true, &keeper);

    // 1. First signed batch on log A fails keeper save -> unsaved_bindings["serverbox"] = ("log-a", 5).
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(auth.record_batch_written("serverbox", "log-a", 5, &obs_a).await.unwrap_err().kind, Kind::Invalid);
    assert_eq!(auth.signed_log_id("serverbox").await, None);

    // 2. Empty recovery page observes no log -> flush_pending_versions discards log A's
    //    pending binding without persisting log A.
    keeper.fail.store(false, Ordering::SeqCst);
    let empty_obs = TestObserver::new(false, &keeper);
    auth.flush_pending_versions("serverbox", &empty_obs).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await, None);
    assert!(keeper.saved.lock().unwrap().is_empty(), "log A must not be persisted");

    // Unsigned batches on any replacement log are still rejected via checked().
    let unsigned_b2 = Batch { seq: 2, body: b"op".to_vec(), epoch: None, idempotency_key: None, signed: None };
    assert_eq!(
        auth.verify_batches_observed("serverbox", Some("log-b"), std::slice::from_ref(&unsigned_b2), &Live)
            .await
            .unwrap_err()
            .kind,
        Kind::Untrusted
    );

    // 3. Replacement log B first observed at seq 10 must be clamped to floor 1 (not 10).
    let batch_b10 = signed_batch(&auth, &key, 10, "idem-b-10", b"op").await;
    assert!(auth.verify_batches_observed("serverbox", Some("log-b"), &[batch_b10], &Live).await.unwrap());
    let saved = PersonalVersions::from_json(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved.signed_log_ids.get("serverbox").map(String::as_str), Some("log-b"));
    assert_eq!(saved.log_signed_from("serverbox"), Some(1));
    assert_eq!(
        auth.verify_batches_observed("serverbox", Some("log-b"), &[unsigned_b2], &Live).await.unwrap_err().kind,
        Kind::Untrusted
    );

    // 4. Failure-preserved unsaved_seq on replacement log B after discarding A's
    //    pending binding is also clamped to 1.
    let (auth2, keeper2) = auth_for(key.clone());
    let obs2_a = TestObserver::new(true, &keeper2);
    keeper2.fail.store(true, Ordering::SeqCst);
    assert!(auth2.record_batch_written("serverbox", "log-a", 5, &obs2_a).await.is_err());
    keeper2.fail.store(false, Ordering::SeqCst);
    auth2.flush_pending_versions("serverbox", &TestObserver::new(false, &keeper2)).await.unwrap();
    keeper2.fail.store(true, Ordering::SeqCst);
    let obs2_b = TestObserver::new(true, &keeper2);
    assert!(auth2.record_batch_written("serverbox", "log-b", 10, &obs2_b).await.is_err());
    keeper2.fail.store(false, Ordering::SeqCst);
    auth2.flush_pending_versions("serverbox", &obs2_b).await.unwrap();
    let saved2 = PersonalVersions::from_json(&keeper2.saved.lock().unwrap()).unwrap();
    assert_eq!(saved2.signed_log_ids.get("serverbox").map(String::as_str), Some("log-b"));
    assert_eq!(saved2.log_signed_from("serverbox"), Some(1));
}
