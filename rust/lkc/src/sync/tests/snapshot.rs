//! Snapshot recovery and its log binding.

use super::*;

#[tokio::test]
async fn cached_append_and_snapshot_invalidated_when_personal_log_changes() {
    struct LogState {
        log: Option<String>,
        head: i64,
        snapshot_seq: i64,
    }
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let state = Arc::new(StdMutex::new(LogState {
        log: Some("1a01".to_string()),
        head: 0,
        snapshot_seq: 0,
    }));
    let append_calls = Arc::new(AtomicUsize::new(0));
    let snap_calls = Arc::new(AtomicUsize::new(0));
    let st_c = state.clone();
    let app_c = append_calls.clone();
    let snp_c = snap_calls.clone();

    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("POST", p) if p.ends_with("/log") => {
            app_c.fetch_add(1, Ordering::SeqCst);
            let mut st = st_c.lock().unwrap();
            let cur_log = st.log.get_or_insert_with(|| "1a0f".into()).clone();
            st.head += 1;
            let seq = st.head;
            Response::json(200, json!({ "data": { "log": cur_log, "seq": seq, "live": { "batches": 1, "bytes": 4 }, "compact": false } }))
        }
        ("GET", p) if p.ends_with("/log") => {
            let st = st_c.lock().unwrap();
            Response::json(
                200,
                json!({ "data": { "log": st.log, "batches": [], "head": st.head, "snapshot_seq": st.snapshot_seq, "more": false } }),
            )
        }
        ("PUT", p) if p.ends_with("/snapshot") => {
            let n = snp_c.fetch_add(1, Ordering::SeqCst);
            let seq = r
                .target
                .split_once("seq=")
                .and_then(|(_, v)| v.split('&').next()?.parse::<i64>().ok())
                .unwrap_or(0);
            let mut st = st_c.lock().unwrap();
            if st.log.is_none() || seq <= st.snapshot_seq || seq > st.head {
                return Response::json(409, json!({ "code": 4, "reason": "sync_snapshot_stale", "data": "" }));
            }
            st.snapshot_seq = seq;
            written(if n == 0 { "snap-log2" } else { "snap-other" })
        }
        _ => Response::status(404),
    })
    .await;

    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), keeper.clone()));
    sync.set_personal(Some(auth));

    // 1. Append on log-1 fails local persistence -> cached for log-1 at seq 1 (head = 1).
    keeper.fail.store(true, Ordering::SeqCst);
    let idem = "idempotency-key-1234";
    let err = sync.append(idem, b"batch".to_vec()).await.unwrap_err();
    assert!(matches!(err.committed, Some(Committed::Batch(ref a)) if a.log == "1a01" && a.seq == 1));
    assert_eq!(append_calls.load(Ordering::SeqCst), 1);

    // 2. Server replaces log with log-2 (head = 0); client observes log-2 via read_log.
    *state.lock().unwrap() = LogState { log: Some("1a02".into()), head: 0, snapshot_seq: 0 };
    keeper.fail.store(false, Ordering::SeqCst);
    let _ = sync.read_log(0, None, None).await.unwrap();

    // 3. Retrying append MUST NOT reuse log-1 cached result; sends a fresh append to log-2 (head = 1).
    let appended = sync.append(idem, b"batch".to_vec()).await.unwrap();
    assert_eq!(appended.log, "1a02");
    assert_eq!(appended.seq, 1);
    assert_eq!(append_calls.load(Ordering::SeqCst), 2);

    // 4. Snapshot at seq 1 (<= head 1) on log-2 fails local persistence -> cached for log-2.
    keeper.fail.store(true, Ordering::SeqCst);
    let err = sync.put_snapshot_bytes("1a02", 1, b"snap".to_vec()).await.unwrap_err();
    assert_eq!(err.committed, Some(Committed::Snapshot { etag: "snap-log2".into(), seq: 1, log: None }));
    assert_eq!(snap_calls.load(Ordering::SeqCst), 1);

    // 5. Server resets log to empty (`log: None`, `head: 0`); read_log clears stale cached entries.
    *state.lock().unwrap() = LogState { log: None, head: 0, snapshot_seq: 0 };
    keeper.fail.store(false, Ordering::SeqCst);
    let _ = sync.read_log(0, None, None).await.unwrap();

    // 6. Retrying put_snapshot_bytes MUST NOT reuse log-2 cached result; it sends PUT #2,
    //    which the server rejects because seq 1 exceeds empty head 0.
    let snap_err = sync.put_snapshot_bytes("1a02", 1, b"snap".to_vec()).await.unwrap_err();
    assert_eq!(snap_err.kind, Kind::Refused("sync_snapshot_stale".into()));
    assert_eq!(snap_calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn fresh_auth_snapshot_recovery_reconciles_unknown_log_without_dropping_or_blind_matching() {
    type RemoteSnapshot = (String, String, i64, Vec<u8>, Option<String>);
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let remote_snap: Arc<StdMutex<Option<RemoteSnapshot>>> = Arc::new(StdMutex::new(None));
    let put_calls = Arc::new(AtomicUsize::new(0));
    let rs = remote_snap.clone();
    let pc = put_calls.clone();
    let pk_srv = pub_key.clone();

    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("GET", p) if p.ends_with("/log") => {
            Response::json(200, json!({ "data": { "log": "1a01", "batches": [], "head": 5, "snapshot_seq": 5, "more": false } }))
        }
        ("PUT", p) if p.ends_with("/snapshot") => {
            let n = pc.fetch_add(1, Ordering::SeqCst);
            let seq = r
                .target
                .split_once("seq=")
                .and_then(|(_, v)| v.split('&').next()?.parse::<i64>().ok())
                .unwrap_or(0);
            let mut cur = rs.lock().unwrap();
            if cur.as_ref().is_some_and(|(_, l, s, _, _)| l == "1a01" && seq <= *s) {
                return Response::json(409, json!({ "code": 4, "reason": "sync_snapshot_stale", "data": "" }));
            }
            let etag = format!("snap-{}", n + 1);
            let sig = r.header("x-signature").map(str::to_string);
            let log_id = if n == 0 { "1a01" } else { "1a02" };
            *cur = Some((etag.clone(), log_id.to_string(), seq, r.body.clone(), sig));
            // 204 carries ETag only (no Sync-Log header).
            written(&etag)
        }
        ("GET", p) if p.ends_with("/snapshot") => {
            let cur = rs.lock().unwrap();
            match cur.as_ref() {
                None => Response::status(404),
                Some((etag, log_id, seq, body, sig)) => {
                    let mut resp = Response::status(200)
                        .header("ETag", &format!("\"{etag}\""))
                        .header("Sync-Log", log_id)
                        .header("Sync-Seq", &seq.to_string());
                    if let Some(sig) = sig {
                        resp = resp
                            .header("X-Signer", "u1")
                            .header("X-Signing-Key", &pk_srv)
                            .header("X-Signature", sig);
                    }
                    resp.body(std::str::from_utf8(body).unwrap())
                }
            }
        }
        _ => Response::status(404),
    })
    .await;

    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key.clone(), PersonalVersions::default(), keeper.clone()));
    sync.set_personal(Some(auth.clone()));

    // Case A: Fresh auth (`signed_log_id == None`) commits snapshot on existing `log-1`,
    // keeper fails -> subsequent `read_log` observes `log-1` -> retry MUST reconcile and
    // recover `"snap-1"` without resending PUT (which would fail with `sync_snapshot_stale`).
    keeper.fail.store(true, Ordering::SeqCst);
    let err = sync.put_snapshot_bytes("1a01", 5, b"snap-body".to_vec()).await.unwrap_err();
    assert_eq!(err.committed, Some(Committed::Snapshot { etag: "snap-1".into(), seq: 5, log: None }));
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);

    keeper.fail.store(false, Ordering::SeqCst);
    let _ = sync.read_log(0, None, None).await.unwrap();
    assert_eq!(sync.put_snapshot_bytes("1a01", 5, b"snap-body".to_vec()).await.unwrap(), "snap-1");
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("1a01"));

    // Case B: Fresh auth (`signed_log_id == None`) commits snapshot, keeper fails ->
    // remote snapshot is wiped before retry WITHOUT any `read_log` -> retry MUST NOT treat
    // `Unknown == None` as a blind cache hit; it reconciles (404) and sends PUT #2.
    let keeper_b = TestKeeper::new();
    let auth_b = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), keeper_b.clone()));
    sync.set_personal(Some(auth_b));
    *remote_snap.lock().unwrap() = None;

    keeper_b.fail.store(true, Ordering::SeqCst);
    let err = sync.put_snapshot_bytes("1a02", 5, b"snap-body".to_vec()).await.unwrap_err();
    assert_eq!(err.committed, Some(Committed::Snapshot { etag: "snap-2".into(), seq: 5, log: None }));
    assert_eq!(put_calls.load(Ordering::SeqCst), 2);

    // Wipe remote snapshot (simulating log reset while local `signed_log_id` is still None).
    *remote_snap.lock().unwrap() = None;
    keeper_b.fail.store(false, Ordering::SeqCst);
    assert_eq!(sync.put_snapshot_bytes("1a02", 5, b"snap-body".to_vec()).await.unwrap(), "snap-3");
    assert_eq!(put_calls.load(Ordering::SeqCst), 3);
}

#[tokio::test]
async fn flush_committed_snapshot_with_none_log_preserves_other_log_entries() {
    let key = AccountKey::generate("u1");
    let (_fake, sync) = homebase(|_| Response::status(404)).await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), keeper));
    sync.set_personal(Some(auth));

    let k_confirmed = ("other-log".into(), 3i64, [1u8; 32]);
    let k_assumed = ("other-log".into(), 4i64, [2u8; 32]);
    let k_unknown_named = ("other-log".into(), 5i64, [4u8; 32]);
    let k_unknown = (String::new(), 5i64, [3u8; 32]);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        let c1 = guard.next_id();
        guard.snapshots.insert(k_confirmed.clone(), (c1, SnapshotLogBinding::Confirmed("other-log".into()), "e-conf".into()));
        let c2 = guard.next_id();
        guard.snapshots.insert(k_assumed.clone(), (c2, SnapshotLogBinding::Assumed("other-log".into()), "e-assm".into()));
        let c3 = guard.next_id();
        guard.snapshots.insert(k_unknown_named.clone(), (c3, SnapshotLogBinding::Unknown, "e-unk-named".into()));
        let c4 = guard.next_id();
        guard.snapshots.insert(k_unknown.clone(), (c4, SnapshotLogBinding::Unknown, "e-unk".into()));
    }

    // Mismatched `expected_user` MUST fail with `SignedOut` without mutating or cleaning up.
    assert_eq!(sync.flush_committed_snapshot("u2", None, 5).await.unwrap_err().kind, Kind::SignedOut);
    assert!(sync.pending_commits.lock().unwrap().snapshots.contains_key(&k_unknown));

    assert!(sync.flush_committed_snapshot("u1", None, 5).await.unwrap());
    {
        let guard = sync.pending_commits.lock().unwrap();
        assert!(guard.snapshots.contains_key(&k_confirmed), "Confirmed entry for another log must be preserved");
        assert!(guard.snapshots.contains_key(&k_assumed), "Assumed entry for another log must be preserved");
        assert!(guard.snapshots.contains_key(&k_unknown_named), "Unknown entry carrying another log's key must be preserved");
        assert!(!guard.snapshots.contains_key(&k_unknown));
    }

    // Flushing explicitly for `other-log` settles its named Unknown entry too.
    assert!(sync.flush_committed_snapshot("u1", Some("other-log"), 5).await.unwrap());
    let guard = sync.pending_commits.lock().unwrap();
    assert!(!guard.snapshots.contains_key(&k_confirmed));
    assert!(!guard.snapshots.contains_key(&k_assumed));
    assert!(!guard.snapshots.contains_key(&k_unknown_named));
}

#[tokio::test]
async fn snapshot_reconcile_save_failure_keeps_entry_retryable_across_log_mismatch() {
    type RemoteSnapshot = (String, String, i64, Vec<u8>, Option<String>);
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let remote_snap: Arc<StdMutex<Option<RemoteSnapshot>>> = Arc::new(StdMutex::new(None));
    let put_calls = Arc::new(AtomicUsize::new(0));
    let rs = remote_snap.clone();
    let pc = put_calls.clone();
    let pk_srv = pub_key.clone();

    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("GET", p) if p.ends_with("/log") => {
            Response::json(410, json!({ "code": 4, "reason": "sync_compacted", "data": "" }))
                .header("Sync-Log", "a2")
                .header("Sync-Snapshot-Seq", "5")
        }
        ("PUT", p) if p.ends_with("/snapshot") => {
            let n = pc.fetch_add(1, Ordering::SeqCst);
            if n > 0 {
                return Response::json(409, json!({ "code": 4, "reason": "sync_snapshot_stale", "data": "" }));
            }
            let sig = r.header("x-signature").map(str::to_string);
            *rs.lock().unwrap() = Some(("snap-a2".into(), "a2".into(), 5, r.body.clone(), sig));
            // 204 without Sync-Log header.
            written("snap-a2")
        }
        ("GET", p) if p.ends_with("/snapshot") => {
            let cur = rs.lock().unwrap();
            let (etag, log_id, seq, body, sig) = cur.as_ref().unwrap();
            Response::status(200)
                .header("ETag", &format!("\"{etag}\""))
                .header("Sync-Log", log_id)
                .header("Sync-Seq", &seq.to_string())
                .header("X-Signer", "u1")
                .header("X-Signing-Key", &pk_srv)
                .header("X-Signature", sig.as_deref().unwrap())
                .body(std::str::from_utf8(body).unwrap())
        }
        _ => Response::status(404),
    })
    .await;

    // Step 0: fail PUT's record_snapshot_written (caches Assumed("a1"), dirty=true)
    // Step 1: succeed 410's flush_pending_versions (clears dirty, PersonalAuth still has a1; 410 turns Assumed("a1") -> Unknown)
    // Step 2: fail reconcile's verify_snapshot_digest save (PersonalAuth STILL has a1!)
    // Step 3+: succeed -> next retry MUST reconcile again and return "snap-a2" without resending PUT!
    struct StepSaveKeeper {
        step: AtomicUsize,
    }
    impl crate::personal::VersionKeeper for StepSaveKeeper {
        fn save(&self, _json: String) -> crate::personal::BoxFuture<'_, Result<(), String>> {
            let s = self.step.fetch_add(1, Ordering::SeqCst);
            Box::pin(async move {
                match s {
                    0 | 2 => Err("save failed".into()),
                    _ => Ok(()),
                }
            })
        }
    }

    let keeper = Arc::new(StepSaveKeeper { step: AtomicUsize::new(0) });
    let initial_a1 = PersonalVersions::from_json(
        r#"{"v":2,"signed_log_from":{"serverbox":1},"signed_log_ids":{"serverbox":"a1"}}"#,
    )
    .unwrap();
    let auth = Arc::new(PersonalAuth::new(key, initial_a1, keeper));
    sync.set_personal(Some(auth.clone()));

    // 1. PUT commits on a2 without Sync-Log header; save fails -> cached as Assumed("a1").
    let err = sync.put_snapshot_bytes("a2", 5, b"snap-a2-body".to_vec()).await.unwrap_err();
    assert_eq!(err.committed, Some(Committed::Snapshot { etag: "snap-a2".into(), seq: 5, log: None }));
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);

    // 2. 410 is an unauthenticated compaction hint: it reports `verified = false`
    //    and leaves `observed_log` untouched until a verified follow-up observes `a2`.
    let (compacted, verified) = sync.read_log_checked(1, Some("a1"), None).await.unwrap();
    assert_eq!(compacted, LogRead::Compacted { log: Some("a2".into()), snapshot_seq: 5 });
    assert!(!verified);
    let auth_gen = sync.personal_generation();
    let ticket = sync.observation_ticket(auth_gen);
    assert!(sync.retain_log_commits(auth_gen, Some("a2"), ticket).unwrap());
    auth.flush_pending_versions("serverbox", &sync.observer(auth_gen)).await.unwrap();
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("a1"));

    // 3. First retry reconciles `/snapshot`, confirms match, but step 2 fails saving a2.
    let err = sync.put_snapshot_bytes("a2", 5, b"snap-a2-body".to_vec()).await.unwrap_err();
    assert_eq!(err.committed, Some(Committed::Snapshot { etag: "snap-a2".into(), seq: 5, log: Some("a2".into()) }));
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);

    // 4. Second retry MUST NOT discard the entry due to PersonalAuth still reporting a1;
    //    it reconciles again, saves a2, and returns "snap-a2" with 0 additional PUTs!
    assert_eq!(sync.put_snapshot_bytes("a2", 5, b"snap-a2-body".to_vec()).await.unwrap(), "snap-a2");
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("a2"));
}

#[tokio::test]
async fn detached_snapshot_recovery_requires_signature_and_preserves_recorded_log_binding() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let snap_body = b"snap-recovery-body".to_vec();
    // Signed for the log each answer names.
    let snap_sig = {
        let auth_tmp = PersonalAuth::new(key.clone(), PersonalVersions::default(), TestKeeper::new());
        let mut by_log = std::collections::HashMap::new();
        for log in ["a1", "a2"] {
            by_log.insert(log.to_string(), auth_tmp.sign_snapshot("serverbox", log, 5, &snap_body).await.signature);
        }
        by_log
    };

    // (log_id, seq, signed); `None` answers 404.
    let served: Arc<StdMutex<Option<(String, i64, bool)>>> = Arc::new(StdMutex::new(Some(("a1".into(), 5, false))));
    let served_srv = served.clone();
    let body_srv = snap_body.clone();
    let sig_srv = snap_sig.clone();
    let pk_srv = pub_key.clone();

    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("GET", p) if p.ends_with("/log") => {
            Response::json(410, json!({ "code": 4, "reason": "sync_compacted", "data": "" }))
                .header("Sync-Log", "a2")
                .header("Sync-Snapshot-Seq", "1")
        }
        ("GET", p) if p.ends_with("/snapshot") => {
            let Some((log_id, seq, signed)) = served_srv.lock().unwrap().clone() else {
                return Response::status(404);
            };
            let mut resp = Response::status(200)
                .header("ETag", "\"snap-e\"")
                .header("Sync-Log", &log_id)
                .header("Sync-Seq", &seq.to_string());
            if signed {
                resp = resp
                    .header("X-Signer", "u1")
                    .header("X-Signing-Key", &pk_srv)
                    .header("X-Signature", &sig_srv[&log_id]);
            }
            resp.body(body_srv.clone())
        }
        _ => Response::status(404),
    })
    .await;

    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key.clone(), PersonalVersions::default(), keeper));
    sync.set_personal(Some(auth.clone()));

    // 1. Ordinary download path still accepts an unsigned legacy snapshot.
    let (legacy_snap, legacy_bytes) = sync.download_snapshot_bytes().await.unwrap().unwrap();
    assert_eq!(legacy_snap.log, "a1");
    assert!(legacy_snap.signed.is_none());
    assert_eq!(legacy_bytes, snap_body);

    // 2. Detached snapshot recovery MUST reject a matching unsigned snapshot as Untrusted!
    let err = sync.flush_committed_snapshot_bytes("u1", None, 5, &snap_body).await.unwrap_err();
    assert_eq!(err.kind, Kind::Untrusted);

    // 3. Matching signed snapshot completes detached recovery without another PUT when no conflicting binding exists.
    *served.lock().unwrap() = Some(("a1".into(), 5, true));
    let (recovered, resolved) = sync.flush_committed_snapshot_bytes("u1", None, 5, &snap_body).await.unwrap();
    assert!(recovered);
    assert_eq!(resolved.as_deref(), Some("a1"));
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("a1"));

    // 4. Once a different log binding (`a2`) is recorded under the same auth generation,
    //    detached recovery observing a verified signed snapshot for `a1` MUST NOT replace `a2`
    //    or evict pending commits for `a2`!
    let auth2 = Arc::new(PersonalAuth::new(key.clone(), PersonalVersions::default(), TestKeeper::new()));
    sync.set_personal(Some(auth2.clone()));
    auth2.record_batch_written("serverbox", "a2", 1, &sync.observer(sync.personal_generation())).await.unwrap();
    let _ = sync.read_log(0, Some("a2"), None).await.unwrap();
    let batch_key = ("idem-a2-12345678".to_string(), [7u8; 32]);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        let id = guard.next_id();
        guard.batches.insert(
            batch_key.clone(),
            (id, Appended { log: "a2".into(), seq: 2, live: Live { batches: 1, bytes: 10 }, compact: false }),
        );
    }

    let (recovered2, resolved2) = sync.flush_committed_snapshot_bytes("u1", None, 5, &snap_body).await.unwrap();
    assert!(!recovered2);
    assert!(resolved2.is_none());
    assert_eq!(auth2.signed_log_id("serverbox").await.as_deref(), Some("a2"));
    assert!(sync.pending_commits.lock().unwrap().batches.contains_key(&batch_key));

    // 5. When `observed_log` is `Some("a2")` while `PersonalAuth.signed_log_ids` is still
    //    `None`, flushing with conflicting `log = Some("a1")` MUST NOT bind `PersonalAuth` to `"a1"`.
    let auth3 = Arc::new(PersonalAuth::new(key.clone(), PersonalVersions::default(), TestKeeper::new()));
    sync.set_personal(Some(auth3.clone()));
    let auth3_gen = sync.personal_generation();
    let ticket3 = sync.observation_ticket(auth3_gen);
    assert!(sync.retain_log_commits(auth3_gen, Some("a2"), ticket3).unwrap());
    assert!(!sync.flush_committed_snapshot("u1", Some("a1"), 5).await.unwrap());
    assert_eq!(auth3.signed_log_id("serverbox").await, None, "conflicting flush must not pollute signed_log_ids");
    assert!(sync.flush_committed_snapshot("u1", Some("a2"), 6).await.unwrap());
    assert_eq!(auth3.signed_log_id("serverbox").await.as_deref(), Some("a2"));

    // 5b. Detached recovery of the old seq whose `/snapshot` is gone (404) records the
    //     signed-snapshot marker, leaving the replacement log binding and its floor. A fresh
    //     auth per case keeps an earlier marker from satisfying the assertion.
    let persisted = |keeper: &TestKeeper| {
        let saved: serde_json::Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
        (
            saved["signed_log_ids"]["serverbox"].as_str().map(str::to_string),
            saved["signed_log_from"]["serverbox"].as_i64(),
            saved["signed_snapshots"].as_array().is_some_and(|apps| apps.iter().any(|a| a == "serverbox")),
        )
    };
    *served.lock().unwrap() = None;
    for log in [Some("a1"), None] {
        let keeper = TestKeeper::new();
        let auth = Arc::new(PersonalAuth::new(key.clone(), PersonalVersions::default(), keeper.clone()));
        sync.set_personal(Some(auth.clone()));
        auth.record_batch_written("serverbox", "a2", 6, &sync.observer(sync.personal_generation())).await.unwrap();
        assert_eq!(persisted(&keeper), (Some("a2".into()), Some(6), false), "{log:?}");
        let (recovered, resolved) = sync.flush_committed_snapshot_bytes("u1", log, 5, &snap_body).await.unwrap();
        assert!(!recovered && resolved.is_none(), "{log:?}");
        assert_eq!(persisted(&keeper), (Some("a2".into()), Some(6), true), "{log:?}");
    }

    // 6. Concurrent `read_log` 410 setting `observed_log = Some("a2")` DURING `keeper.save` of
    //    `reconcile_detached_snapshot` (for `"a1"`) MUST NOT leave `PersonalAuth` bound to `"a1"`!
    *served.lock().unwrap() = Some(("a1".into(), 5, true));
    struct RaceOnSaveKeeper {
        sync: std::sync::Weak<SyncClient<Kept>>,
        raced: AtomicBool,
        saved: StdMutex<String>,
    }
    impl crate::personal::VersionKeeper for RaceOnSaveKeeper {
        fn save(&self, json: String) -> crate::personal::BoxFuture<'_, Result<(), String>> {
            *self.saved.lock().unwrap() = json;
            let should_race = !self.raced.swap(true, Ordering::SeqCst);
            let sync = self.sync.upgrade();
            Box::pin(async move {
                if should_race && let Some(sync) = sync {
                    // Simulate a concurrent verified observation of `"a2"` while `keeper.save` awaits.
                    let auth_gen = sync.personal_generation();
                    let ticket = sync.observation_ticket(auth_gen);
                    sync.retain_log_commits(auth_gen, Some("a2"), ticket).unwrap();
                }
                Ok(())
            })
        }
    }
    let race_keeper = Arc::new(RaceOnSaveKeeper {
        sync: Arc::downgrade(&sync),
        raced: AtomicBool::new(false),
        saved: StdMutex::new(String::new()),
    });
    let auth4 = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), race_keeper.clone()));
    sync.set_personal(Some(auth4.clone()));
    let (recovered4, resolved4) = sync.flush_committed_snapshot_bytes("u1", None, 5, &snap_body).await.unwrap();
    assert!(!recovered4);
    assert!(resolved4.is_none());
    assert_eq!(auth4.signed_log_id("serverbox").await, None, "raced detached save must not commit a1");
    let reloaded = PersonalVersions::from_json(&race_keeper.saved.lock().unwrap()).unwrap();
    let auth4_reloaded = PersonalAuth::new(
        AccountKey::generate("u1"),
        reloaded,
        TestKeeper::new(),
    );
    assert_eq!(auth4_reloaded.signed_log_id("serverbox").await, None, "persisted fallback must not contain a1");
}

#[tokio::test]
async fn snapshot_flush_yields_to_a_log_observed_while_its_binding_is_saved() {
    let (_fake, sync) = homebase(|_| Response::status(404)).await;
    /// Observes `b2` live during save number [race_at].
    struct RaceKeeper {
        sync: std::sync::Weak<SyncClient<Kept>>,
        race_at: usize,
        saves: AtomicUsize,
        saved: StdMutex<Vec<String>>,
    }
    impl crate::personal::VersionKeeper for RaceKeeper {
        fn save(&self, json: String) -> crate::personal::BoxFuture<'_, Result<(), String>> {
            self.saved.lock().unwrap().push(json);
            if self.saves.fetch_add(1, Ordering::SeqCst) == self.race_at
                && let Some(sync) = self.sync.upgrade()
            {
                let auth_gen = sync.personal_generation();
                let ticket = sync.observation_ticket(auth_gen);
                sync.retain_log_commits(auth_gen, Some("b2"), ticket).unwrap();
            }
            Box::pin(async { Ok(()) })
        }
    }
    // Save 0 persists the signed-snapshot marker, save 1 the binding to `a1`.
    for race_at in [0, 1, usize::MAX] {
        let keeper = Arc::new(RaceKeeper { sync: Arc::downgrade(&sync), race_at, saves: Default::default(), saved: Default::default() });
        let auth = Arc::new(PersonalAuth::new(AccountKey::generate("u1"), Default::default(), keeper.clone()));
        sync.set_personal(Some(auth.clone()));
        let compatible = sync.flush_committed_snapshot("u1", Some("a1"), 5).await.unwrap();
        let observed = sync.pending_commits.lock().unwrap().observed_log.clone();
        if race_at == usize::MAX {
            assert!(compatible);
            assert_eq!(observed.as_deref(), Some("a1"));
            assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("a1"));
            continue;
        }
        assert!(!compatible, "race at save {race_at}");
        assert_eq!(observed.as_deref(), Some("b2"), "race at save {race_at}: the live observation must be kept");
        // Never bound to `a1` in the end, in memory or as loaded again.
        assert_eq!(auth.signed_log_id("serverbox").await, None, "race at save {race_at}");
        let last = keeper.saved.lock().unwrap().last().cloned().unwrap();
        let loaded = PersonalAuth::new(AccountKey::generate("u1"), PersonalVersions::from_json(&last).unwrap(), TestKeeper::new());
        assert_eq!(loaded.signed_log_id("serverbox").await, None, "race at save {race_at}: {last}");
        if race_at == 0 {
            assert!(keeper.saved.lock().unwrap().iter().all(|json| !json.contains("\"a1\"")));
        }
    }
}

#[tokio::test]
async fn a_malformed_410_keeps_pending_commits() {
    let snapshot_seq: Arc<StdMutex<Option<&'static str>>> = Arc::new(StdMutex::new(None));
    let seq_srv = snapshot_seq.clone();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", p) if p.ends_with("/log") => {
            let mut resp = Response::json(410, json!({ "code": 4, "reason": "sync_compacted", "data": "" })).header("Sync-Log", "b2");
            if let Some(seq) = *seq_srv.lock().unwrap() {
                resp = resp.header("Sync-Snapshot-Seq", seq);
            }
            resp
        }
        _ => Response::status(404),
    })
    .await;
    let auth = Arc::new(PersonalAuth::new(AccountKey::generate("u1"), Default::default(), TestKeeper::new()));
    sync.set_personal(Some(auth));
    let batch_key = ("idem-a1-123456789".to_string(), [7u8; 32]);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        let id = guard.next_id();
        guard.batches.insert(batch_key.clone(), (id, Appended { log: "a1".into(), seq: 2, live: Live { batches: 1, bytes: 10 }, compact: false }));
    }

    for bad in [None, Some("x"), Some("-1")] {
        *snapshot_seq.lock().unwrap() = bad;
        assert_eq!(sync.read_log(1, Some("a1"), None).await.unwrap_err().kind, Kind::Invalid, "{bad:?}");
        let guard = sync.pending_commits.lock().unwrap();
        assert!(guard.batches.contains_key(&batch_key), "{bad:?}");
        assert_eq!(guard.observed_log, None, "{bad:?}");
    }

    // A valid 410 is an unauthenticated compaction hint: it reports
    // `verified = false` and must not discard pending recovery receipts or
    // advance `observed_log` until a verified snapshot/page confirms `b2`.
    *snapshot_seq.lock().unwrap() = Some("7");
    let (read, verified) = sync.read_log_checked(1, Some("a1"), None).await.unwrap();
    assert_eq!(read, LogRead::Compacted { log: Some("b2".into()), snapshot_seq: 7 });
    assert!(!verified);
    let guard = sync.pending_commits.lock().unwrap();
    assert!(guard.batches.contains_key(&batch_key));
    assert_eq!(guard.observed_log, None);
}

#[tokio::test]
async fn a_404_settles_only_the_reconciled_snapshot_entry_once_its_marker_is_persisted() {
    let (_fake, sync) = homebase(|_| Response::status(404)).await;
    let body = b"snap-body";
    let hit = (String::new(), 5i64, *blake3::hash(body).as_bytes());
    let unrelated = [(String::new(), 3i64, [1u8; 32]), ("a1".into(), 4i64, [2u8; 32])];
    let attach = |hit_too: bool| {
        let keeper = TestKeeper::new();
        sync.set_personal(Some(Arc::new(PersonalAuth::new(AccountKey::generate("u1"), Default::default(), keeper.clone()))));
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        let id = guard.next_id();
        guard.snapshots.insert(unrelated[0].clone(), (id, SnapshotLogBinding::Unknown, "e3".into()));
        let id = guard.next_id();
        guard.snapshots.insert(unrelated[1].clone(), (id, SnapshotLogBinding::Assumed("a1".into()), "e4".into()));
        if hit_too {
            let id = guard.next_id();
            guard.snapshots.insert(hit.clone(), (id, SnapshotLogBinding::Unknown, "e5".into()));
        }
        keeper
    };
    let pending = |key: &SnapshotCommitKey| sync.pending_commits.lock().unwrap().snapshots.contains_key(key);

    // Cache miss: the 404 is settled without pruning unrelated entries.
    let keeper = attach(false);
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap(), (false, None));
    let saved: serde_json::Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert!(saved["signed_snapshots"].as_array().is_some_and(|apps| apps.iter().any(|a| a == "serverbox")));
    assert!(unrelated.iter().all(pending));

    // Cache hit: the checked entry stays until the marker is persisted, then only it goes.
    let keeper = attach(true);
    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap_err().kind, Kind::Invalid);
    assert!(pending(&hit));
    keeper.fail.store(false, Ordering::SeqCst);
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap(), (false, None));
    assert!(!pending(&hit));
    assert!(unrelated.iter().all(pending));
}

#[tokio::test]
async fn a_replaced_remote_snapshot_settles_the_checked_entry_only_after_verification_persists() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let remote_sig = PersonalAuth::new(key.clone(), Default::default(), TestKeeper::new()).sign_snapshot("serverbox", "c1", 9, b"remote").await.signature;
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", p) if p.ends_with("/snapshot") => Response::status(200)
            .header("ETag", "\"r-e\"")
            .header("Sync-Log", "c1")
            .header("Sync-Seq", "9")
            .header("X-Signer", "u1")
            .header("X-Signing-Key", &pub_key)
            .header("X-Signature", &remote_sig)
            .body("remote"),
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, Default::default(), keeper.clone()));
    sync.set_personal(Some(auth.clone()));
    let body = b"snap-body";
    let hit = (String::new(), 5i64, *blake3::hash(body).as_bytes());
    let unrelated = (String::new(), 3i64, [1u8; 32]);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        let id = guard.next_id();
        guard.snapshots.insert(unrelated.clone(), (id, SnapshotLogBinding::Unknown, "e3".into()));
        let id = guard.next_id();
        guard.snapshots.insert(hit.clone(), (id, SnapshotLogBinding::Unknown, "e5".into()));
    }
    let pending = |key: &SnapshotCommitKey| sync.pending_commits.lock().unwrap().snapshots.contains_key(key);

    keeper.fail.store(true, Ordering::SeqCst);
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap_err().kind, Kind::Invalid);
    assert!(pending(&hit), "the checked entry stays until the replacement is persisted");

    keeper.fail.store(false, Ordering::SeqCst);
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap(), (false, None));
    assert!(!pending(&hit));
    assert!(pending(&unrelated));
    assert_eq!(auth.signed_log_id("serverbox").await.as_deref(), Some("c1"));
}

#[tokio::test]
async fn a_cached_snapshot_on_another_log_than_the_observed_one_settles_nothing() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let body = b"snap-body";
    let sig = PersonalAuth::new(key.clone(), Default::default(), TestKeeper::new()).sign_snapshot("serverbox", "c1", 5, body).await.signature;
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", p) if p.ends_with("/snapshot") => Response::status(200)
            .header("ETag", "\"e5\"")
            .header("Sync-Log", "c1")
            .header("Sync-Seq", "5")
            .header("X-Signer", "u1")
            .header("X-Signing-Key", &pub_key)
            .header("X-Signature", &sig)
            .body("snap-body"),
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, Default::default(), keeper.clone()));
    sync.set_personal(Some(auth.clone()));
    let hit = (String::new(), 5i64, *blake3::hash(body).as_bytes());
    let confirmed = ("a2".into(), 3i64, [1u8; 32]);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        // Kept under the session signed in, as a write keeps them.
        guard.session = sync.session().identity();
        guard.observed_log = Some("a2".into());
        let id = guard.next_id();
        guard.snapshots.insert(confirmed.clone(), (id, SnapshotLogBinding::Confirmed("a2".into()), "e3".into()));
        let id = guard.next_id();
        guard.snapshots.insert(hit.clone(), (id, SnapshotLogBinding::Unknown, "e5".into()));
    }

    assert_eq!(sync.flush_committed_snapshot_bytes("u1", None, 5, body).await.unwrap(), (false, None));
    {
        let guard = sync.pending_commits.lock().unwrap();
        assert_eq!(guard.observed_log.as_deref(), Some("a2"), "the live observation stays");
        assert!(guard.snapshots.contains_key(&hit));
        assert!(matches!(guard.snapshots.get(&confirmed), Some((_, SnapshotLogBinding::Confirmed(l), _)) if l == "a2"));
    }
    assert_eq!(auth.signed_log_id("serverbox").await, None, "the conflicting log binds nothing");
    assert!(!keeper.saved.lock().unwrap().contains("c1"), "nor is it saved");
}

#[tokio::test]
async fn a_signature_counts_as_verified_only_when_personal_auth_checked_it() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let signer = PersonalAuth::new(key.clone(), Default::default(), TestKeeper::new());
    let batch_sig = signer.sign_batch("serverbox", "k1", b"one").await.signature;
    let snap_sig = signer.sign_snapshot("serverbox", "6f1c", 5, b"snap").await.signature;
    let (_fake, sync) = homebase(move |r| match r.path() {
        "/v2/sync/serverbox/log" => Response::json(200, json!({ "code": 0, "data": { "log": "6f1c", "batches": [{
            "seq": 1, "size": 3, "digest": blake3::hash(b"one").to_hex().as_str(), "body": BASE64.encode(b"one"),
            "idempotency_key": "k1", "signer": "u1", "signing_key": &pub_key, "signature": &batch_sig,
        }], "head": 1, "snapshot_seq": 0, "more": false } })),
        "/v2/sync/serverbox/snapshot" => Response::status(200)
            .header("ETag", "\"e5\"")
            .header("Sync-Log", "6f1c")
            .header("Sync-Seq", "5")
            .header("X-Signer", "u1")
            .header("X-Signing-Key", &pub_key)
            .header("X-Signature", &snap_sig)
            .body("snap"),
        _ => Response::status(404),
    })
    .await;
    let signed_batch = |read: &LogRead| matches!(read, LogRead::Page { batches, .. } if batches[0].signed.is_some());

    // Signature fields alone, with nothing to check them.
    let (read, verified) = sync.read_log_checked(0, None, None).await.unwrap();
    assert!(signed_batch(&read) && !verified);
    let (found, verified) = sync.download_snapshot_bytes_checked().await.unwrap();
    assert!(found.unwrap().0.signed.is_some() && !verified);

    sync.set_personal(Some(Arc::new(PersonalAuth::new(key, Default::default(), TestKeeper::new()))));
    let (read, verified) = sync.read_log_checked(0, None, None).await.unwrap();
    assert!(signed_batch(&read) && verified);
    let (found, verified) = sync.download_snapshot_bytes_checked().await.unwrap();
    assert!(found.is_some() && verified);
}

/// A personal client whose log answers come from log-a while, during each
/// write, a read observes log-b.
async fn observed_mid_write() -> (Fake, Arc<SyncClient<Kept>>, Arc<PersonalAuth>) {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let auth = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), TestKeeper::new()));
    let batch_sig = auth.sign_batch("serverbox", KEY, b"batch").await;
    let snap_sig = auth.sign_snapshot("serverbox", "1a0a", 3, b"snap").await;
    let client: Arc<OnceLock<Arc<SyncClient<Kept>>>> = Arc::default();
    let observe = {
        let client = client.clone();
        move || {
            let sync = client.get().unwrap();
            let auth_gen = sync.personal_generation();
            let ticket = sync.observation_ticket(auth_gen);
            sync.retain_log_commits(auth_gen, Some("1a0b"), ticket).unwrap();
        }
    };
    let (fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("POST", p) if p.ends_with("/log") => {
            observe();
            Response::json(200, json!({ "data": { "log": "1a0a", "seq": 3, "live": { "batches": 1, "bytes": 4 }, "compact": false } }))
        }
        ("GET", p) if p.ends_with("/log") => {
            observe();
            let batch = json!({
                "seq": 3, "digest": blake3::hash(b"batch").to_hex().as_str(), "body": BASE64.encode(b"batch"),
                "idempotency_key": KEY, "signer": "u1", "signing_key": pub_key, "signature": batch_sig.signature,
            });
            Response::json(200, json!({ "data": { "log": "1a0a", "batches": [batch], "head": 3, "snapshot_seq": 0, "more": false } }))
        }
        ("PUT", p) if p.ends_with("/snapshot") => {
            observe();
            written("snap-a").header("sync-log", "1a0a")
        }
        ("GET", p) if p.ends_with("/snapshot") => {
            observe();
            Response::status(200)
                .header("ETag", "\"snap-a\"")
                .header("sync-log", "1a0a")
                .header("sync-seq", "3")
                .header("X-Signer", "u1")
                .header("X-Signing-Key", &pub_key)
                .header("X-Signature", &snap_sig.signature)
                .body("snap")
        }
        _ => Response::status(404),
    })
    .await;
    client.set(sync.clone()).ok().unwrap();
    sync.set_personal(Some(auth.clone()));
    (fake, sync, auth)
}

#[tokio::test]
async fn a_delayed_append_answer_leaves_the_log_observed_since() {
    let (_fake, sync, auth) = observed_mid_write().await;
    let appended = sync.append(KEY, b"batch".to_vec()).await.unwrap();
    assert_eq!(appended.log, "1a0a");
    assert_eq!(sync.pending_commits.lock().unwrap().observed_log.as_deref(), Some("1a0b"));
    assert_ne!(auth.signed_log_id("serverbox").await.as_deref(), Some("1a0a"), "log-b's binding is not replaced");
}

#[tokio::test]
async fn a_delayed_snapshot_answer_leaves_the_log_observed_since() {
    let (_fake, sync, auth) = observed_mid_write().await;
    sync.put_snapshot_bytes("1a0a", 3, b"snap".to_vec()).await.unwrap();
    assert_eq!(sync.pending_commits.lock().unwrap().observed_log.as_deref(), Some("1a0b"));
    assert_eq!(auth.signed_log_id("serverbox").await, None, "log-b's observation leaves log-a unbound");
}

#[tokio::test]
async fn a_committed_snapshot_on_an_unknown_log_keeps_only_its_marker() {
    let key = AccountKey::generate("u1");
    let (_fake, sync) = homebase(|_| Response::status(404)).await;
    let keeper = TestKeeper::new();
    let versions = PersonalVersions::from_json(r#"{"v":2,"signed_log_from":{"serverbox":10},"signed_log_ids":{"serverbox":"1a0a"}}"#).unwrap();
    sync.set_personal(Some(Arc::new(PersonalAuth::new(key, versions, keeper.clone()))));
    assert!(sync.flush_committed_snapshot("u1", None, 3).await.unwrap());
    let saved: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["signed_log_from"]["serverbox"], 10, "log 1a0a's floor stays: seq 3 is not known to be its");
    assert!(saved["signed_snapshots"].as_array().unwrap().iter().any(|a| a == "serverbox"));
}

#[test]
fn a_snapshot_one_retry_recovered_answers_the_others_until_another_log_is_seen() {
    let key = ("1a0a".to_string(), 4i64, [7u8; 32]);
    let other_log_key = ("1a0b".to_string(), 4i64, [7u8; 32]);
    let mut pending = PendingCommits::default();
    pending.observe("1a0a");
    pending.snapshots.insert(key.clone(), (1, SnapshotLogBinding::Confirmed("1a0a".into()), "e4".into()));
    pending.recovered_snapshot(key.clone(), 1, "e4");
    assert!(pending.snapshots.is_empty());
    assert_eq!(pending.recovered_etag(&key, 1).as_deref(), Some("e4"), "a retry holding entry 1 takes its ETag");
    assert_eq!(pending.recovered_etag(&other_log_key, 1), None, "a different log never takes another log's recovered ETag");
    assert_eq!(pending.recovered_etag(&key, 2), None, "not another entry's");
    pending.observe("1a0b");
    assert_eq!(pending.recovered_etag(&key, 1), None, "on another log a fresh write is due");
}

#[tokio::test]
async fn snapshot_recovery_keys_isolate_different_logs_with_same_seq_and_body() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let put_calls = Arc::new(AtomicUsize::new(0));
    let pc = put_calls.clone();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("PUT", p) if p.ends_with("/snapshot") => {
            let n = pc.fetch_add(1, Ordering::SeqCst) + 1;
            Response::status(204)
                .header("ETag", &format!("\"snap-{n}\""))
                .header("Sync-Log", "a2")
                .header("Sync-Seq", "5")
        }
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, Default::default(), keeper));
    sync.set_personal(Some(auth));

    let body = b"identical-snapshot-body".to_vec();
    let digest = *blake3::hash(&body).as_bytes();
    let key_a1 = ("a1".to_string(), 5i64, digest);
    {
        let mut guard = sync.pending_commits.lock().unwrap();
        guard.session = sync.session().identity();
        let id = guard.next_id();
        guard.snapshots.insert(key_a1.clone(), (id, SnapshotLogBinding::Confirmed("a1".into()), "etag-a1".into()));
    }

    // While a1 is observed, flushing for a2 must neither match a1's Confirmed entry nor drop it.
    sync.pending_commits.lock().unwrap().observed_log = Some("a1".into());
    assert_eq!(sync.flush_committed_snapshot_bytes("u1", Some("a2"), 5, &body).await.unwrap(), (false, None));
    assert!(sync.pending_commits.lock().unwrap().snapshots.contains_key(&key_a1), "a1's receipt stays intact");

    // Putting for a2 with the same seq and body must not return a1's ETag; it sends its own PUT.
    let etag_a2 = sync.put_snapshot_bytes("a2", 5, body).await.unwrap();
    assert_eq!(etag_a2, "snap-1");
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);
}

#[test]
fn an_observation_sent_earlier_and_answered_later_replaces_none_sent_after_it() {
    let mut pending = PendingCommits::default();
    let read = pending.ticket();
    let write = pending.ticket();
    assert!(pending.observe_at("1a0a", write), "the write's answer");
    assert!(!pending.observe_at("1a0b", read), "a read sent before it, answered late");
    assert_eq!(pending.observed_log.as_deref(), Some("1a0a"));
    let later = pending.ticket();
    assert!(pending.observe_at("1a0b", later), "one sent after it does");
    assert_eq!(pending.observed_log.as_deref(), Some("1a0b"));
}

#[tokio::test]
async fn a_page_sent_before_another_log_was_observed_binds_nothing() {
    let (_fake, sync, auth) = observed_mid_write().await;
    assert_eq!(sync.read_log(2, Some("1a0a"), None).await.unwrap_err().kind, Kind::Changed, "not taken: read again from there");
    assert_eq!(sync.pending_commits.lock().unwrap().observed_log.as_deref(), Some("1a0b"));
    assert_ne!(auth.signed_log_id("serverbox").await.as_deref(), Some("1a0a"), "log-b's binding is not replaced");
}

#[tokio::test]
async fn a_snapshot_read_on_a_log_observed_replaced_meanwhile_is_not_taken() {
    let (_fake, sync, auth) = observed_mid_write().await;
    assert_eq!(sync.download_snapshot_bytes().await.unwrap_err().kind, Kind::Changed);
    let dir = tempdir::Dir::new();
    let to = file(&dir, "snap", b"held");
    assert_eq!(sync.download_snapshot(&to).await.unwrap_err().kind, Kind::Changed);
    assert_eq!(std::fs::read(&to).unwrap(), b"held", "not published");
    assert_eq!(sync.pending_commits.lock().unwrap().observed_log.as_deref(), Some("1a0b"));
    assert_ne!(auth.signed_log_id("serverbox").await.as_deref(), Some("1a0a"));
}

#[tokio::test]
async fn a_snapshot_answered_without_its_log_leaves_what_is_there() {
    let (_fake, sync) = homebase(|_| Response::status(200).header("ETag", "\"s1\"").header("sync-log", "log/old").header("sync-seq", "3").body("snap")).await;
    let dir = tempdir::Dir::new();
    let to = file(&dir, "snap", b"held");
    assert_eq!(sync.download_snapshot(&to).await.unwrap_err().kind, Kind::Invalid);
    assert_eq!(std::fs::read(&to).unwrap(), b"held");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1, "no staged part is left behind");
}

#[test]
fn no_log_observed_later_stops_an_earlier_answer_binding_one() {
    let mut pending = PendingCommits::default();
    pending.observe("1a0a");
    let write = pending.ticket();
    let read = pending.ticket();
    assert!(pending.observe_none(read), "the later read finds no log");
    assert!(!pending.observe_at("1a0a", write), "an answer sent before binds nothing");
    assert_eq!(pending.observed_log, None);
    let after = pending.ticket();
    assert!(pending.observe_at("1a0b", after));
}

#[tokio::test]
async fn a_snapshot_written_with_a_malformed_log_still_answers_its_version() {
    let (_fake, sync) = homebase(|_| written("s1").header("Sync-Log", "not a log!")).await;
    assert_eq!(sync.put_snapshot_bytes("6f1c", 1, b"snap".to_vec()).await.unwrap(), "s1");
}

#[tokio::test]
async fn a_headerless_snapshot_ack_does_not_lower_a_different_bound_log_floor() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        // Headerless 204 acknowledgement (no Sync-Log header).
        ("PUT", "/v2/sync/serverbox/snapshot") => written("s-headerless"),
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let versions = PersonalVersions::from_json(r#"{"v":2,"signed_log_from":{"serverbox":10},"signed_log_ids":{"serverbox":"1a0b"}}"#).unwrap();
    let auth = Arc::new(PersonalAuth::new(key, versions, keeper.clone()));
    sync.set_personal(Some(auth.clone()));
    assert_eq!(sync.put_snapshot_bytes("1a0a", 5, b"snap".to_vec()).await.unwrap(), "s-headerless");
    let saved: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["signed_log_ids"]["serverbox"], "1a0b");
    assert_eq!(saved["signed_log_from"]["serverbox"], 10, "log 1a0b floor must stay at 10");
    assert!(saved["signed_snapshots"].as_array().unwrap().iter().any(|a| a == "serverbox"));
}

#[tokio::test]
async fn a_superseded_headerless_snapshot_ack_does_not_cache_an_assumed_receipt() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let puts = Arc::new(AtomicUsize::new(0));
    let puts_srv = puts.clone();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("PUT", "/v2/sync/serverbox/snapshot") => {
            let n = puts_srv.fetch_add(1, Ordering::SeqCst);
            if n == 0 { written("s-stale-a") } else { written("s-fresh-a") }
        }
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    // Log A is still bound in auth (e.g. log B's binding save failed), while
    // live observation already moved to log B.
    let versions = PersonalVersions::from_json(r#"{"v":2,"signed_log_from":{"serverbox":1},"signed_log_ids":{"serverbox":"1a0a"}}"#).unwrap();
    let auth = Arc::new(PersonalAuth::new(key, versions, keeper.clone()));
    sync.set_personal(Some(auth.clone()));
    let auth_gen = sync.personal_generation();
    let ticket = sync.observation_ticket(auth_gen);
    assert!(sync.retain_log_commits(auth_gen, Some("1a0b"), ticket).unwrap());

    // Headerless PUT for superseded log A fails keeper save -> must NOT cache
    // `Assumed("1a0a")` or attach a committed receipt.
    keeper.fail.store(true, Ordering::SeqCst);
    let err = sync.put_snapshot_bytes("1a0a", 5, b"snap".to_vec()).await.unwrap_err();
    assert_eq!(err.kind, Kind::Invalid);
    assert!(err.committed.is_none(), "superseded headerless ack must not attach receipt");
    assert!(sync.pending_commits.lock().unwrap().snapshots.is_empty(), "superseded headerless ack must not cache Assumed receipt");

    // Retrying after keeper recovers sends a fresh PUT rather than returning `s-stale-a`.
    keeper.fail.store(false, Ordering::SeqCst);
    let etag = sync.put_snapshot_bytes("1a0a", 5, b"snap".to_vec()).await.unwrap();
    assert_eq!(etag, "s-fresh-a");
    assert_eq!(puts.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn a_headerless_snapshot_ack_merges_into_pending_binding_and_preserves_lower_floor() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        ("POST", "/v2/sync/serverbox/log") => Response::json(200, json!({ "code": 0, "data": { "log": "1a0a", "seq": 10, "live": { "batches": 1, "bytes": 4 }, "compact": false } })),
        ("PUT", "/v2/sync/serverbox/snapshot") => written("s-headerless"),
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), keeper.clone()));
    sync.set_personal(Some(auth.clone()));

    // 1. Batch at seq 10 on log 1a0a fails keeper save -> pending binding ("1a0a", 10).
    keeper.fail.store(true, Ordering::SeqCst);
    assert!(sync.append("k1-pending-binding", b"b1".to_vec()).await.unwrap_err().committed.is_some());
    assert_eq!(auth.signed_log_id("serverbox").await, None);

    // 2. Headerless snapshot for log 1a0a at seq 5 also fails keeper save ->
    //    must merge lower floor 5 into the pending binding for 1a0a.
    let auth_gen = sync.personal_generation();
    let ticket = sync.observation_ticket(auth_gen);
    let session = sync.session().identity().unwrap();
    assert!(
        auth.record_snapshot_written_headerless("serverbox", "1a0a", 5, &sync.observer_at_for(auth_gen, ticket, session))
            .await
            .is_err()
    );

    // 3. Keeper recovers and flushes -> persists 1a0a with merged lower floor 5 and snapshot marker.
    keeper.fail.store(false, Ordering::SeqCst);
    auth.flush_pending_versions("serverbox", &sync.observer_for(auth_gen, session)).await.unwrap();
    let saved: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["signed_log_ids"]["serverbox"], "1a0a");
    assert_eq!(saved["signed_log_from"]["serverbox"], 5, "lower floor from headerless snapshot must be preserved");
    assert!(saved["signed_snapshots"].as_array().unwrap().iter().any(|a| a == "serverbox"));
}

#[tokio::test]
async fn reconcile_snapshot_commit_rejects_unsigned_matching_snapshot_and_keeps_receipt() {
    let key = AccountKey::generate("u1");
    let pub_key = key.signing_public();
    let recipient = key.recipient();
    let (_fake, sync) = homebase(move |r| match (r.method.as_str(), r.path()) {
        ("GET", "/v2/keys") => Response::json(200, json!({ "data": { "recipient": recipient, "signing_key": pub_key, "next_seq": 2, "prev_signing_key": pub_key } })),
        // Conflicting Sync-Log on PUT caches an `Unknown` receipt without persisting `signed_snapshots`.
        ("PUT", "/v2/sync/serverbox/snapshot") => written("s-1").header("Sync-Log", "7a2b"),
        // Reconciliation GET returns the same snapshot ETag/seq/digest UNSIGNED (stripped signature).
        ("GET", "/v2/sync/serverbox/snapshot") => Response::status(200)
            .header("ETag", "\"s-1\"")
            .header("Sync-Log", "8c3d")
            .header("Sync-Seq", "2")
            .body(b"snap".to_vec()),
        _ => Response::status(404),
    })
    .await;
    let keeper = TestKeeper::new();
    let auth = Arc::new(PersonalAuth::new(key, PersonalVersions::default(), keeper));
    sync.set_personal(Some(auth));

    let first_err = sync.put_snapshot_bytes("8c3d", 2, b"snap".to_vec()).await.unwrap_err();
    assert_eq!(first_err.kind, Kind::Invalid);
    assert_eq!(sync.pending_commits.lock().unwrap().snapshots.len(), 1);

    // Retry reconciles the `Unknown` receipt against `/snapshot`: must reject
    // the unsigned matching snapshot as `Untrusted` and preserve the receipt.
    let retry_err = sync.put_snapshot_bytes("8c3d", 2, b"snap".to_vec()).await.unwrap_err();
    assert_eq!(retry_err.kind, Kind::Untrusted);
    assert_eq!(
        sync.pending_commits.lock().unwrap().snapshots.len(),
        1,
        "Unknown receipt must not be cleared when server strips signature"
    );
}
