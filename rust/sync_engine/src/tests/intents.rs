//! Key-file write intents and committed writes still to settle.

use super::*;
use crate::key::SETTLE_WINDOW;
use tokio::time::Instant;

#[tokio::test]
async fn write_intent_recovers_committed_reseal_when_set_epochs_fails_and_ignores_lost_cas() {
    let file = Arc::new(MemKeyFile::default());
    let d = Device::new("pw1");
    let ka = d.key(&file).await.unwrap();
    let sk = fl_lkc::secret_key::SecretKey::parse(d.secrets.secret_key.lock().unwrap().as_deref().unwrap()).unwrap();

    // 1. Start pw1 -> pw2 reseal while `set_epochs` fails: remote commits "pw2"
    //    at epoch 1, then `set_epoch_2fa` fails -> write intent MUST stay durable.
    d.ring.password_changed(Some("pw1".into())).await.unwrap();
    *d.secrets.password.lock().unwrap() = Some("pw2".into());
    d.secrets.fail_set_epochs.store(true, Ordering::SeqCst);
    assert!(matches!(ka.check(true, true).await, Err(Error::Host(_))));
    assert_eq!(d.secrets.epochs.lock().unwrap().get("account"), Some(&0));
    assert!(d.secrets.pending.lock().unwrap().contains_key("intent:account"));

    // 2. Second password change pw2 -> pw3 while epochs still at 0 and pending still "pw1",
    //    then prefs recover. Inject a transient network failure on the first write
    //    attempt during WriteIntent recovery: the confirmed `(epoch=1, "pw2")` MUST
    //    already be persisted so retrying still succeeds without PasswordMismatch.
    struct FailOnceKeyFile {
        inner: Arc<MemKeyFile>,
        fail_next: AtomicBool,
        next: AtomicU64,
    }
    impl KeyFile for FailOnceKeyFile {
        fn id(&self) -> String {
            "account".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                if self.fail_next.swap(false, Ordering::SeqCst) {
                    return Err(Error::Remote("transient drop before server".into()));
                }
                let mut f = self.inner.file.lock().unwrap();
                if f.as_ref().map(|(_, v)| v) != if_version.as_ref() {
                    return Ok(None);
                }
                let next = format!("vw{}", self.next.fetch_add(1, Ordering::SeqCst) + 1);
                *f = Some((body, next.clone()));
                Ok(Some(next))
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    d.ring.password_changed(Some("pw2".into())).await.unwrap();
    *d.secrets.password.lock().unwrap() = Some("pw3".into());
    d.secrets.fail_set_epochs.store(false, Ordering::SeqCst);
    let flaky = Arc::new(FailOnceKeyFile {
        inner: file.clone(),
        fail_next: AtomicBool::new(true),
        next: AtomicU64::new(0),
    });
    assert!(matches!(d.ring.of(flaky.clone(), true).await, Err(Error::Remote(_))));
    // Confirmed `(epoch=1, "pw2")` was already persisted before the failed new write.
    assert_eq!(d.secrets.epochs.lock().unwrap().get("account"), Some(&1));
    assert_eq!(d.secrets.pending.lock().unwrap().get("account").map(String::as_str), Some("pw2"));

    d.ring.of(flaky, true).await.unwrap();
    assert_eq!(d.secrets.epochs.lock().unwrap().get("account"), Some(&2));
    assert!(d.secrets.pending.lock().unwrap().is_empty());
    let raw = file.file.lock().unwrap().clone().unwrap().0;
    assert!(crate::key::open_with_password(&raw, &sk.combine_passphrase("pw3")).unwrap().is_some());

    // 3. Real lost CAS (`Ok(None)`) MUST clear the write intent and NOT treat the lost
    //    attempt as a committed reseal (another device's write winning the CAS triggers mismatch).
    let other = Device::new("pw3");
    let k_other = other.key(&file).await.unwrap();
    struct LostCasKeyFile {
        inner: Arc<MemKeyFile>,
        other_secrets: Arc<MemSecrets>,
        other_ring: KeyRing,
        other_key: Arc<crate::key::SyncKey>,
        raced: AtomicBool,
    }
    impl KeyFile for LostCasKeyFile {
        fn id(&self) -> String {
            "account".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, _body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                if !self.raced.swap(true, Ordering::SeqCst) {
                    // Right as `d` attempts its CAS write (after staging `intent:account`),
                    // `other` wins the race by resealing `file` to "other-pw" at epoch 3.
                    self.other_ring.password_changed(Some("pw3".into())).await?;
                    *self.other_secrets.password.lock().unwrap() = Some("other-pw".into());
                    self.other_key.check(true, true).await?;
                }
                Ok(None)
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let lost_cas = Arc::new(LostCasKeyFile {
        inner: file.clone(),
        other_secrets: other.secrets.clone(),
        other_ring: other.ring.clone(),
        other_key: k_other,
        raced: AtomicBool::new(false),
    });
    // Attach `lost_cas` to the existing key slot, then force a check for pw3 -> pw4.
    let ka = d.ring.of(lost_cas.clone(), true).await.unwrap();
    d.ring.password_changed(Some("pw3".into())).await.unwrap();
    *d.secrets.password.lock().unwrap() = Some("pw4".into());
    assert!(matches!(ka.check(true, true).await, Err(Error::PasswordMismatch(_))));
    assert!(lost_cas.raced.load(Ordering::SeqCst), "must have entered KeyFile::write and lost CAS");
    assert_eq!(d.secrets.epochs.lock().unwrap().get("account"), Some(&2), "lost CAS must not advance epoch");
    assert!(!d.secrets.pending.lock().unwrap().contains_key("intent:account"));
    assert!(ka.open(&ka.seal(b"still-valid").unwrap()).unwrap() == b"still-valid");
}

#[tokio::test]
async fn restore_retains_pending_write_after_legacy_upgrade_persist_failure() {
    let inner = Arc::new(MemKeyFile::default());
    // Seed a legacy passphrase-only key file (epoch 0).
    let legacy_id = {
        use age::secrecy::ExposeSecret;
        age::x25519::Identity::generate().to_string().expose_secret().to_string()
    };
    let legacy_body = crate::key::seal_with_password(format!("# test, epoch 0\n{legacy_id}").as_bytes(), "pw").unwrap();
    *inner.file.lock().unwrap() = Some((legacy_body, "v1".into()));

    struct FailFirstPersistKeyFile {
        inner: Arc<MemKeyFile>,
        writes: AtomicUsize,
        fail_persist: AtomicBool,
        flushed: Mutex<Vec<(String, Option<i64>)>>,
    }
    impl KeyFile for FailFirstPersistKeyFile {
        fn id(&self) -> String {
            "account".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                self.writes.fetch_add(1, Ordering::SeqCst);
                let mut f = self.inner.file.lock().unwrap();
                if f.as_ref().map(|(_, v)| v) != if_version.as_ref() {
                    return Ok(None);
                }
                let ver = "v2".to_string();
                *f = Some((body, ver.clone()));
                if self.fail_persist.load(Ordering::SeqCst) {
                    return Err(Error::KeyFilePersistFailed {
                        version: ver,
                        sync_version: None,
                        detail: "watermark save failed".into(),
                    });
                }
                Ok(Some(ver))
            })
        }
        fn flush_committed_write(&self, version: String, sync_version: Option<i64>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async move {
                if self.fail_persist.load(Ordering::SeqCst) {
                    return Err(Error::Host("still failing".into()));
                }
                self.flushed.lock().unwrap().push((version, sync_version));
                Ok(())
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let kf = Arc::new(FailFirstPersistKeyFile {
        inner: inner.clone(),
        writes: AtomicUsize::new(0),
        fail_persist: AtomicBool::new(true),
        flushed: Mutex::default(),
    });
    let d = Device::new("pw");

    // Restore (`create = false`) upgrades legacy file; PUT commits, local save fails.
    assert!(matches!(d.ring.of(kf.clone(), false).await, Err(Error::Host(_))));
    assert_eq!(kf.writes.load(Ordering::SeqCst), 1);

    // Local save recovers; next restore retries flush without resending PUT.
    kf.fail_persist.store(false, Ordering::SeqCst);
    let key = d.ring.of(kf.clone(), false).await.unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 1);
    assert_eq!(*kf.flushed.lock().unwrap(), vec![("v2".to_string(), None)], "the committed write's watermark is flushed");
    assert_eq!(key.open(&key.seal(b"restored").unwrap()).unwrap(), b"restored");
}

#[tokio::test]
async fn a_committed_key_write_s_watermark_is_flushed_without_writing_again() {
    struct LocalWatermarkKeyFile {
        inner: Arc<MemKeyFile>,
        writes: AtomicUsize,
        flush_fails: AtomicBool,
        flushed: Mutex<Option<(String, Option<i64>)>>,
    }
    impl KeyFile for LocalWatermarkKeyFile {
        fn id(&self) -> String {
            "account".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                self.writes.fetch_add(1, Ordering::SeqCst);
                let mut file = self.inner.file.lock().unwrap();
                if file.as_ref().map(|(_, v)| v.clone()) != if_version {
                    return Ok(None);
                }
                *file = Some((body, "v1".into()));
                Err(Error::KeyFilePersistFailed { version: "v1".into(), sync_version: Some(1), detail: "save failed".into() })
            })
        }
        fn flush_committed_write(&self, version: String, sync_version: Option<i64>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async move {
                if self.flush_fails.load(Ordering::SeqCst) {
                    return Err(Error::Host("save failed again".into()));
                }
                *self.flushed.lock().unwrap() = Some((version, sync_version));
                Ok(())
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let kf = Arc::new(LocalWatermarkKeyFile {
        inner: Arc::new(MemKeyFile::default()),
        writes: AtomicUsize::new(0),
        flush_fails: AtomicBool::new(true),
        flushed: Mutex::new(None),
    });
    let d = Device::new("pw");
    let other = fl_lkc::secret_key::SecretKey::generate().format().to_string();

    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::Host(_))));
    // A local flush that fails keeps the pending write.
    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::Host(_))));
    assert!(d.ring.store_secret_key(&other).await.is_err(), "the pending write stays");

    kf.flush_fails.store(false, Ordering::SeqCst);
    d.ring.of(kf.clone(), true).await.unwrap();
    assert_eq!(*kf.flushed.lock().unwrap(), Some(("v1".into(), Some(1))));
    assert_eq!(kf.writes.load(Ordering::SeqCst), 1, "the committed write is never sent again");
    d.ring.store_secret_key(&other).await.unwrap();
}

#[tokio::test]
async fn released_handle_late_ok_preserves_replacement_pending_write_and_forget_blocks_reinsert() {
    let d = Device::new("pw");
    let sk = fl_lkc::secret_key::SecretKey::parse(d.secrets.secret_key.lock().unwrap().as_deref().unwrap()).unwrap();
    let other_b = fl_lkc::secret_key::SecretKey::generate().format().to_string();

    let slow_started = Arc::new(tokio::sync::Notify::new());
    let release_slow = Arc::new(tokio::sync::Notify::new());
    struct SlowRotateKeyFile {
        inner: Arc<MemKeyFile>,
        block_write: AtomicBool,
        started: Arc<tokio::sync::Notify>,
        release: Arc<tokio::sync::Notify>,
    }
    impl KeyFile for SlowRotateKeyFile {
        fn id(&self) -> String {
            "remote-1".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                if self.block_write.load(Ordering::SeqCst) {
                    self.started.notify_one();
                    self.release.notified().await;
                    return Ok(Some("v-old".into()));
                }
                *self.inner.file.lock().unwrap() = Some((body, "v0".into()));
                Ok(Some("v0".into()))
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    struct PersistFailThenOkKeyFile {
        inner: Arc<MemKeyFile>,
        fail: AtomicBool,
        puts: AtomicU64,
    }
    impl KeyFile for PersistFailThenOkKeyFile {
        fn id(&self) -> String {
            "remote-1".into()
        }
        // Another store of the remote's: its pending write is its own.
        fn store(&self) -> String {
            "remote-1@replacement".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                self.puts.fetch_add(1, Ordering::SeqCst);
                *self.inner.file.lock().unwrap() = Some((body, "v-new".into()));
                if self.fail.load(Ordering::SeqCst) {
                    return Err(Error::KeyFilePersistFailed {
                        version: "v-new".into(),
                        sync_version: Some(2),
                        detail: "watermark save failed".into(),
                    });
                }
                Ok(Some("v-new".into()))
            })
        }
        fn flush_committed_write(&self, _: String, _: Option<i64>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async {
                if self.fail.load(Ordering::SeqCst) {
                    return Err(Error::Host("watermark save failed".into()));
                }
                Ok(())
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    // Part A: Released handle H1 finishes `Ok(Some)` AFTER replacement handle H2 recorded a pending write.
    let slow_kf = Arc::new(SlowRotateKeyFile {
        inner: Arc::new(MemKeyFile::default()),
        block_write: AtomicBool::new(false),
        started: slow_started.clone(),
        release: release_slow.clone(),
    });
    let h1 = d.ring.of(slow_kf.clone(), true).await.unwrap();
    let h1_at_hook = Arc::new(tokio::sync::Notify::new());
    let h1_resume_hook = Arc::new(tokio::sync::Notify::new());
    let h1_at_c = h1_at_hook.clone();
    let h1_res_c = h1_resume_hook.clone();
    let h1_task = tokio::spawn(async move {
        h1.rotate_after_check(move || {
            Box::pin(async move {
                h1_at_c.notify_one();
                h1_res_c.notified().await;
                Ok(())
            })
        })
        .await
    });
    h1_at_hook.notified().await;

    d.ring.release("remote-1");
    let mem = Arc::new(MemKeyFile::default());
    let replacement_kf = Arc::new(PersistFailThenOkKeyFile { inner: mem, fail: AtomicBool::new(true), puts: AtomicU64::new(0) });
    assert!(matches!(d.ring.of(replacement_kf.clone(), true).await, Err(Error::Host(_))));
    assert!(d.ring.store_secret_key(&other_b).await.is_err());

    // Now let released H1 complete `Ok(Some("v0"))`: H2's pending write MUST remain intact!
    h1_resume_hook.notify_one();
    h1_task.await.unwrap().unwrap();
    assert!(d.ring.store_secret_key(&other_b).await.is_err(), "released handle's late Ok must not clear replacement pending_write");

    replacement_kf.fail.store(false, Ordering::SeqCst);
    d.ring.of(replacement_kf, true).await.unwrap();

    // Part B: `forget(id)` during an in-flight write that later fails watermark persistence MUST NOT
    // re-insert into `pending_writes` or block importing `other_b`.
    let fail_started = Arc::new(tokio::sync::Notify::new());
    let release_fail = Arc::new(tokio::sync::Notify::new());
    struct SlowPersistFailKeyFile {
        started: Arc<tokio::sync::Notify>,
        release: Arc<tokio::sync::Notify>,
    }
    impl KeyFile for SlowPersistFailKeyFile {
        fn id(&self) -> String {
            "remote-forgotten".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(None) })
        }
        fn write(&self, _body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                self.started.notify_one();
                self.release.notified().await;
                Err(Error::KeyFilePersistFailed {
                    version: "v1".into(),
                    sync_version: Some(1),
                    detail: "late fail after forget".into(),
                })
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let ring2 = d.ring.clone();
    let slow_fail_kf = Arc::new(SlowPersistFailKeyFile { started: fail_started.clone(), release: release_fail.clone() });
    let forgotten_task = tokio::spawn(async move { ring2.of(slow_fail_kf, true).await });
    fail_started.notified().await;

    d.ring.forget("remote-forgotten").await.unwrap();
    release_fail.notify_one();
    assert!(matches!(forgotten_task.await.unwrap(), Err(Error::SignedOut)));

    // Forgotten handle MUST NOT resurrect `epochs` (`2fa:`), `pending` (`intent:`), or `pending_writes`.
    assert!(!d.secrets.epochs.lock().unwrap().contains_key("remote-forgotten"));
    assert!(!d.secrets.epochs.lock().unwrap().contains_key("2fa:remote-forgotten"));
    assert!(!d.secrets.pending.lock().unwrap().contains_key("intent:remote-forgotten"));
    let _ = sk;
    d.ring.store_secret_key(&other_b).await.unwrap();
    assert_eq!(d.secrets.secret_key.lock().unwrap().as_deref(), Some(other_b.as_str()));

    // Part C: Released handle H_old finishing `Err(KeyFilePersistFailed)` late AFTER replacement
    // handle H_new already succeeded (`Ok(Some)`): its write committed, so its recovery is kept.
    // Creation order says nothing of which landed last.
    let late_fail_started = Arc::new(tokio::sync::Notify::new());
    let release_late_fail = Arc::new(tokio::sync::Notify::new());
    struct SlowRotatePersistFailKeyFile {
        inner: Arc<MemKeyFile>,
        block_write: AtomicBool,
        started: Arc<tokio::sync::Notify>,
        release: Arc<tokio::sync::Notify>,
        puts: AtomicU64,
        flushed: Mutex<Vec<(String, Option<i64>)>>,
    }
    impl KeyFile for SlowRotatePersistFailKeyFile {
        fn id(&self) -> String {
            "remote-2".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                self.puts.fetch_add(1, Ordering::SeqCst);
                if self.block_write.load(Ordering::SeqCst) {
                    self.started.notify_one();
                    self.release.notified().await;
                    // Committed there; only its watermark save failed.
                    *self.inner.file.lock().unwrap() = Some((body, "v-stale".into()));
                    return Err(Error::KeyFilePersistFailed {
                        version: "v-stale".into(),
                        sync_version: Some(1),
                        detail: "late stale persist failure".into(),
                    });
                }
                *self.inner.file.lock().unwrap() = Some((body, "v0".into()));
                Ok(Some("v0".into()))
            })
        }
        fn flush_committed_write(&self, version: String, sync_version: Option<i64>) -> BoxFuture<'_, Result<()>> {
            self.flushed.lock().unwrap().push((version, sync_version));
            Box::pin(async { Ok(()) })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let h_old_kf = Arc::new(SlowRotatePersistFailKeyFile {
        inner: Arc::new(MemKeyFile::default()),
        block_write: AtomicBool::new(false),
        started: late_fail_started.clone(),
        release: release_late_fail.clone(),
        puts: AtomicU64::new(0),
        flushed: Mutex::new(Vec::new()),
    });
    let h_old = d.ring.of(h_old_kf.clone(), true).await.unwrap();
    let hold_at_hook = Arc::new(tokio::sync::Notify::new());
    let hold_resume_hook = Arc::new(tokio::sync::Notify::new());
    let hold_at_c = hold_at_hook.clone();
    let hold_res_c = hold_resume_hook.clone();
    let h_old_task = tokio::spawn(async move {
        h_old
            .rotate_after_check(move || {
                Box::pin(async move {
                    hold_at_c.notify_one();
                    hold_res_c.notified().await;
                    Ok(())
                })
            })
            .await
    });
    hold_at_hook.notified().await;
    h_old_kf.block_write.store(true, Ordering::SeqCst);

    d.ring.release("remote-2");
    let h_new_kf = Arc::new(PersistFailThenOkKeyFile {
        inner: Arc::new(MemKeyFile::default()),
        fail: AtomicBool::new(false),
        puts: AtomicU64::new(0),
    });
    struct RenamedKeyFile(Arc<PersistFailThenOkKeyFile>);
    impl KeyFile for RenamedKeyFile {
        fn id(&self) -> String {
            "remote-2".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            self.0.read()
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            self.0.write(body, if_version)
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            self.0.can_create()
        }
    }
    d.ring.of(Arc::new(RenamedKeyFile(h_new_kf.clone())), true).await.unwrap();

    hold_resume_hook.notify_one();
    late_fail_started.notified().await;
    release_late_fail.notify_one();
    assert!(h_old_task.await.unwrap().is_err());
    let other_c = fl_lkc::secret_key::SecretKey::generate().format().to_string();
    assert!(d.ring.store_secret_key(&other_c).await.is_err(), "a committed write awaiting its watermark holds the key");

    // Recovered through the store it committed to, with its version, and
    // not sent again.
    let puts = (h_old_kf.puts.load(Ordering::SeqCst), h_new_kf.puts.load(Ordering::SeqCst));
    d.ring.of(Arc::new(RenamedKeyFile(h_new_kf.clone())), true).await.unwrap();
    assert_eq!(*h_old_kf.flushed.lock().unwrap(), vec![("v-stale".to_string(), Some(1))]);
    assert_eq!((h_old_kf.puts.load(Ordering::SeqCst), h_new_kf.puts.load(Ordering::SeqCst)), puts, "no PUT through either store");
    d.ring.store_secret_key(&other_c).await.unwrap();
}

#[tokio::test]
async fn key_write_refused_before_dispatch_rolls_back_only_its_own_intent() {
    let d = Device::new("pw");
    let file = Arc::new(MemKeyFile::default());
    // A write intent this write did not create.
    let prior = serde_json::json!([{ "epoch": 9, "pwd": "older" }]).to_string();
    d.secrets.pending.lock().unwrap().insert("intent:u1".into(), prior.clone());
    // The account switches right after the write intent is staged, before
    // the PUT is dispatched.
    let ring = d.ring.clone();
    let switched = Arc::new(AtomicBool::new(false));
    let flag = switched.clone();
    *d.secrets.on_set_pending.lock().unwrap() = Some(Box::new(move |p| {
        if p.get("intent:u1").is_some_and(|raw| raw.matches("epoch").count() == 2) && !flag.swap(true, Ordering::SeqCst) {
            ring.sync_lkc_account(Some("u2"));
        }
    }));
    let res = d.ring.of_lkc(Arc::new(KeyFileOf(file.clone(), "u1".into())), true).await;
    assert!(matches!(res, Err(Error::SignedOut)), "{:?}", res.err());
    assert!(switched.load(Ordering::SeqCst));
    assert!(file.file.lock().unwrap().is_none(), "no PUT after the refusal");
    assert_eq!(d.secrets.pending.lock().unwrap().get("intent:u1"), Some(&prior), "only the refused write's own intent goes");
}

#[tokio::test(start_paused = true)]
async fn key_write_intent_goes_after_a_lost_cas_and_stays_beside_earlier_ones_after_a_transport_error() {
    struct FlakyKeyFile {
        writes: AtomicU64,
    }
    impl KeyFile for FlakyKeyFile {
        fn id(&self) -> String {
            "remote-1".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(None) })
        }
        fn write(&self, _: Vec<u8>, _: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async {
                // A lost CAS first; then a PUT that may have reached the backend.
                match self.writes.fetch_add(1, Ordering::SeqCst) {
                    0 => Ok(None),
                    _ => Err(Error::Host("connection reset".into())),
                }
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }
    let d = Device::new("pw");
    let older = serde_json::json!({ "epoch": 9, "pwd": "older" });
    let prior = serde_json::json!([older]).to_string();
    d.secrets.pending.lock().unwrap().insert("intent:remote-1".into(), prior.clone());
    let history = Arc::new(Mutex::new(Vec::new()));
    let seen = history.clone();
    *d.secrets.on_set_pending.lock().unwrap() = Some(Box::new(move |p| {
        seen.lock().unwrap().push(p.get("intent:remote-1").cloned());
    }));
    let flaky = Arc::new(FlakyKeyFile { writes: AtomicU64::new(0) });
    let res = d.ring.of(flaky.clone(), true).await;
    assert!(matches!(res, Err(Error::Host(_))), "{:?}", res.err());
    let first = d.ring.intent_since("remote-1", 0, "pw").await.expect("its dispatch is timed");
    // The same attempt failing again adds no second copy of its intent, and
    // its window starts at the retry's dispatch.
    tokio::time::advance(Duration::from_secs(60)).await;
    let before = Instant::now();
    let res = d.ring.of(flaky, true).await;
    let after = Instant::now();
    assert!(matches!(res, Err(Error::Host(_))), "{:?}", res.err());
    let retried = d.ring.intent_since("remote-1", 0, "pw").await.expect("its dispatch is timed");
    assert!(first < before && before <= retried && retried <= after, "{first:?} {before:?} {retried:?} {after:?}");
    let history = history.lock().unwrap().clone();
    let staged = history[0].clone().expect("the first write stages its intent");
    let staged: Vec<serde_json::Value> = serde_json::from_str(&staged).unwrap();
    assert_eq!(staged.len(), 2);
    assert_eq!(staged[0], older, "an earlier attempt that may have committed stays");
    assert_eq!(history[1].as_ref(), Some(&prior), "a lost CAS removes only its own intent");
    let kept: Vec<serde_json::Value> = serde_json::from_str(d.secrets.pending.lock().unwrap().get("intent:remote-1").unwrap()).unwrap();
    assert_eq!(kept, staged, "a PUT that may have landed keeps its intent beside the earlier one");
    assert_eq!(history.len(), 3, "the retry reuses its intent, saving nothing");
}

#[tokio::test]
async fn an_open_settles_only_its_own_write_intent_and_the_other_password_stays_recoverable() {
    let made = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&made).await.unwrap();
    // Read from a store that does not order writes: a lost attempt may still land.
    let file = Arc::new(MemKeyFile { unordered: true, file: Mutex::new(made.file.lock().unwrap().clone()), ..Default::default() });
    let sk = a.secrets.secret_key.lock().unwrap().clone();
    let b = Device::new("pw");
    *b.secrets.secret_key.lock().unwrap() = sk.clone();
    let intents_of = |d: &Device| -> Vec<Value> { serde_json::from_str(d.secrets.pending.lock().unwrap().get("intent:account").expect("intents")).unwrap() };
    // Attempts at epoch 0 under `pw` and under `lost` (the latter may still
    // land, on a store that does not order writes), and one at epoch 1.
    let lost = json!({ "epoch": 0, "pwd": "lost" });
    let later = json!({ "epoch": 1, "pwd": "later" });
    let intents = json!([{ "epoch": 0, "pwd": "pw" }, lost, later]).to_string();
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), intents);

    // Opening at epoch 0 under `pw` settles only that write.
    let key = b.key(&file).await.unwrap();
    assert_eq!(intents_of(&b), vec![lost, later.clone()]);

    // The `lost` write lands after all, and the password here changes: it is
    // recovered from its intent and sealed again under the new one.
    let other = Arc::new(MemKeyFile::default());
    let c = Device::new("lost");
    *c.secrets.secret_key.lock().unwrap() = sk.clone();
    c.key(&other).await.unwrap();
    let landed = other.file.lock().unwrap().clone().unwrap().0;
    *file.file.lock().unwrap() = Some((landed, "landed".into()));
    *b.secrets.password.lock().unwrap() = Some("new".into());
    key.check(true, true).await.unwrap();
    assert_eq!(intents_of(&b), vec![later]);

    let reader = Device::new("new");
    *reader.secrets.secret_key.lock().unwrap() = sk;
    reader.key(&file).await.expect("sealed again under the new password");
}

#[tokio::test]
async fn on_a_store_that_orders_writes_an_open_settles_every_attempt_at_its_epoch() {
    let file = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&file).await.unwrap();
    let b = Device::new("pw");
    *b.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    let later = json!({ "epoch": 1, "pwd": "later" });
    let intents = json!([{ "epoch": 0, "pwd": "pw" }, { "epoch": 0, "pwd": "lost" }, later]).to_string();
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), intents);
    b.key(&file).await.unwrap();
    let kept: Vec<Value> = serde_json::from_str(b.secrets.pending.lock().unwrap().get("intent:account").expect("a later attempt stays")).unwrap();
    assert_eq!(kept, vec![later], "the other attempt at epoch 0 lost its condition");
}

fn intents_of(d: &Device, id: &str) -> Option<Vec<Value>> {
    d.secrets.pending.lock().unwrap().get(&format!("intent:{id}")).map(|raw| serde_json::from_str(raw).unwrap())
}

/// Past the settle window on this process's clock, whatever the wall clock says.
async fn past_the_window() {
    tokio::time::advance(SETTLE_WINDOW + Duration::from_secs(1)).await;
}

#[tokio::test(start_paused = true)]
async fn on_a_store_that_does_not_order_writes_an_attempt_past_its_window_is_over() {
    let made = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&made).await.unwrap();
    let file = Arc::new(MemKeyFile { unordered: true, file: Mutex::new(made.file.lock().unwrap().clone()), ..Default::default() });
    let b = Device::new("pw");
    *b.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    let lost = |epoch: i64| json!({ "epoch": epoch, "pwd": "lost" });
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([lost(0), lost(1)]).to_string());
    // Left by an earlier process: how long ago it was sent is not known here.
    let key = b.key(&file).await.unwrap();
    assert_eq!(intents_of(&b, "account"), Some(vec![lost(0), lost(1)]), "a window counts from when this process meets it");

    past_the_window().await;
    let recent = json!({ "epoch": 0, "pwd": "recent" });
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([lost(0), lost(1), recent]).to_string());
    key.check(true, true).await.unwrap();
    assert_eq!(intents_of(&b, "account"), Some(vec![recent]), "an attempt the file does not hold, past its window, is over");
}

#[tokio::test(start_paused = true)]
async fn a_refused_password_keeps_only_the_write_intents_within_their_window() {
    let file = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&file).await.unwrap();
    let b = Device::new("other");
    *b.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    let stale = json!({ "epoch": 1, "pwd": "never-landed" });
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([stale]).to_string());
    assert!(matches!(b.key(&file).await, Err(Error::PasswordMismatch(_))));
    assert_eq!(intents_of(&b, "account"), Some(vec![stale.clone()]), "not yet a window since this process met it");

    past_the_window().await;
    let recent = json!({ "epoch": 1, "pwd": "unsettled" });
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([stale, recent]).to_string());
    b.secrets.pending.lock().unwrap().insert("account".into(), "older".into());
    // Read again now, past the check kept for a minute.
    b.ring.recheck().await;
    assert_eq!(intents_of(&b, "account"), Some(vec![recent]), "one past its window that the file does not hold is over");
    assert!(!b.secrets.pending.lock().unwrap().contains_key("account"));
}

#[tokio::test(start_paused = true)]
async fn no_file_on_a_store_that_orders_writes_settles_only_the_attempts_past_their_window() {
    let stale = json!({ "epoch": 0, "pwd": "never-landed" });
    let recent = json!({ "epoch": 0, "pwd": "recent" });
    for unordered in [false, true] {
        let file = Arc::new(MemKeyFile { unordered, ..Default::default() });
        let d = Device::new("pw");
        d.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([stale]).to_string());
        let restore = || d.ring.of(Arc::new(KeyFileOf(file.clone(), "account".into())), false);
        assert!(matches!(restore().await, Err(Error::KeyNotHere(_))));
        assert_eq!(intents_of(&d, "account"), Some(vec![stale.clone()]), "unordered: {unordered}");

        past_the_window().await;
        d.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([stale, recent]).to_string());
        d.secrets.pending.lock().unwrap().insert("account".into(), "older".into());
        assert!(matches!(restore().await, Err(Error::KeyNotHere(_))));
        assert_eq!(d.secrets.pending.lock().unwrap().get("account").map(String::as_str), Some("older"), "a password change still to seal stays");
        // Where none may only not have arrived yet, an attempt past its window
        // never landed; elsewhere it may still arrive.
        let kept = if unordered { vec![stale.clone(), recent.clone()] } else { vec![recent.clone()] };
        assert_eq!(intents_of(&d, "account"), Some(kept), "unordered: {unordered}");
    }
}

// Pre-signing batches below the signing floor: accepted unsigned, while the
// account's blob policy refuses an unsigned blob read strictly.

#[tokio::test]
async fn a_released_handle_settles_nothing() {
    let file = Arc::new(MemKeyFile::default());
    let d = Device::new("pw");
    let old = d.key(&file).await.unwrap();
    d.ring.release("account");
    let _replacement = d.key(&file).await.unwrap();
    let own = json!({ "epoch": 0, "pwd": "pw" });
    d.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([own]).to_string());
    d.secrets.pending.lock().unwrap().insert("account".into(), "older".into());
    old.check(true, true).await.unwrap();
    assert_eq!(intents_of(&d, "account"), Some(vec![own]), "its own write's intent is the replacement's to settle");
    assert_eq!(d.secrets.pending.lock().unwrap().get("account").map(String::as_str), Some("older"));
}

#[tokio::test]
async fn a_refusal_through_a_released_handle_leaves_the_pending_password() {
    let file = Arc::new(MemKeyFile::default());
    let d = Device::new("pw");
    let old = d.key(&file).await.unwrap();
    d.ring.release("account");
    let _replacement = d.key(&file).await.unwrap();
    *d.secrets.password.lock().unwrap() = Some("other".into());
    d.secrets.pending.lock().unwrap().insert("account".into(), "older".into());
    assert!(matches!(old.check(true, true).await, Err(Error::PasswordMismatch(_))));
    assert_eq!(d.secrets.pending.lock().unwrap().get("account").map(String::as_str), Some("older"), "the replacement's to settle");
}

#[tokio::test]
async fn a_refusal_drops_only_the_pending_password_it_tried() {
    let file = Arc::new(MemKeyFile::default());
    let d = Device::new("pw1");
    d.key(&file).await.unwrap();
    // Tried with pw0; pw2 set as pending before the refusal settles.
    d.secrets.pending.lock().unwrap().insert("account".into(), "pw2".into());
    d.ring.refused_for_test("account", Some("pw0")).await.unwrap();
    assert_eq!(d.secrets.pending.lock().unwrap().get("account").map(String::as_str), Some("pw2"));
    // The one it tried goes.
    d.ring.refused_for_test("account", Some("pw2")).await.unwrap();
    assert!(!d.secrets.pending.lock().unwrap().contains_key("account"));
}

#[tokio::test]
async fn a_rotation_committed_before_its_watermark_failed_is_finished_not_made_again() {
    struct PersistToggleKeyFile {
        inner: Arc<MemKeyFile>,
        writes: AtomicUsize,
        fail_persist: AtomicBool,
    }
    impl KeyFile for PersistToggleKeyFile {
        fn id(&self) -> String {
            "account".into()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async { Ok(self.inner.file.lock().unwrap().clone()) })
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                let n = self.writes.fetch_add(1, Ordering::SeqCst) + 1;
                let mut f = self.inner.file.lock().unwrap();
                if f.as_ref().map(|(_, v)| v) != if_version.as_ref() {
                    return Ok(None);
                }
                let ver = format!("v{n}");
                *f = Some((body, ver.clone()));
                if self.fail_persist.load(Ordering::SeqCst) {
                    return Err(Error::KeyFilePersistFailed { version: ver, sync_version: None, detail: "watermark save failed".into() });
                }
                Ok(Some(ver))
            })
        }
        fn flush_committed_write(&self, _version: String, _sync_version: Option<i64>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async move {
                if self.fail_persist.load(Ordering::SeqCst) {
                    return Err(Error::Host("still failing".into()));
                }
                Ok(())
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let kf = Arc::new(PersistToggleKeyFile { inner: Arc::new(MemKeyFile::default()), writes: AtomicUsize::new(0), fail_persist: AtomicBool::new(false) });
    let d = Device::new("pw");
    let key = d.ring.of(kf.clone(), true).await.unwrap();
    let before = key.seal(b"before").unwrap();
    kf.fail_persist.store(true, Ordering::SeqCst);
    assert!(matches!(key.rotate().await, Err(Error::Host(_))));
    let rotated = key.seal(b"rotated").unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 2);
    // Retried once the watermark saves: finished, no other key made.
    kf.fail_persist.store(false, Ordering::SeqCst);
    key.rotate().await.unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 2, "no other key-file write");
    assert_eq!(key.open(&rotated).unwrap(), b"rotated");
    assert_eq!(key.open(&before).unwrap(), b"before");
    // A rotation after it makes a new key again.
    key.rotate().await.unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 3);

    // The keychain refusing the new identities as well: finished, and kept,
    // by the next rotation.
    let kept_before = d.secrets.kept.lock().unwrap().get("account").cloned().unwrap();
    kf.fail_persist.store(true, Ordering::SeqCst);
    d.secrets.fail_set_kept.store(true, Ordering::SeqCst);
    assert!(key.rotate().await.is_err());
    assert_eq!(kf.writes.load(Ordering::SeqCst), 4);
    let sealed = key.seal(b"fourth").unwrap();
    kf.fail_persist.store(false, Ordering::SeqCst);
    d.secrets.fail_set_kept.store(false, Ordering::SeqCst);
    key.rotate().await.unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 4, "no other key-file write");
    let kept = d.secrets.kept.lock().unwrap().get("account").cloned().unwrap();
    assert_ne!(kept, kept_before, "the new identities kept");
    // What is kept opens what the rotation sealed: a restart reads it.
    let opens = kept.lines().filter_map(|l| l.parse::<age::x25519::Identity>().ok()).any(|i| age::decrypt(&i, &sealed).is_ok_and(|p| p == b"fourth"));
    assert!(opens, "the kept identities open what was sealed under the rotation");
    assert_eq!(key.open(&sealed).unwrap(), b"fourth");

    // Local finalization failure (e.g. `set_kept` failing) even when remote PUT
    // succeeded without `persist_err` must STILL mark `rotation_unsettled` so
    // retrying `rotate()` finalizes without issuing a second PUT.
    d.secrets.fail_set_kept.store(true, Ordering::SeqCst);
    assert!(key.rotate().await.is_err());
    assert_eq!(kf.writes.load(Ordering::SeqCst), 5);
    d.secrets.fail_set_kept.store(false, Ordering::SeqCst);
    key.rotate().await.unwrap();
    assert_eq!(kf.writes.load(Ordering::SeqCst), 5, "no duplicate PUT after local finalization retry");
}

#[tokio::test]
async fn ordered_store_settlement_preserves_other_stores_intents() {
    struct StoredKeyFile {
        inner: KeyFileOf,
        store_id: String,
    }
    impl KeyFile for StoredKeyFile {
        fn id(&self) -> String { self.inner.id() }
        fn store(&self) -> String { self.store_id.clone() }
        fn orders_writes(&self) -> bool { self.inner.orders_writes() }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> { self.inner.read() }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            self.inner.write(body, if_version)
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> { self.inner.can_create() }
    }

    let file = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&file).await.unwrap();

    let b = Device::new("pw");
    *b.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    let other_store_intent = json!({ "epoch": 0, "pwd": "lost-on-a", "store": "store-a" });
    let same_store_intent = json!({ "epoch": 0, "pwd": "lost-on-b", "store": "store-b" });
    b.secrets
        .pending
        .lock()
        .unwrap()
        .insert("intent:account".into(), json!([other_store_intent, same_store_intent]).to_string());

    let store_b = Arc::new(StoredKeyFile { inner: KeyFileOf(file.clone(), "account".into()), store_id: "store-b".into() });
    b.ring.of(store_b, true).await.unwrap();

    let kept = intents_of(&b, "account").expect("store-a's intent must remain");
    assert_eq!(kept, vec![other_store_intent], "store-b's ordered settlement must not drop store-a's intent");
}

#[tokio::test]
async fn cached_open_rejects_advanced_epoch_floor() {
    let file = Arc::new(MemKeyFile::default());
    let d = Device::new("pw");
    let key = d.key(&file).await.unwrap();
    // Advance verified epoch floor externally above the cached epoch (0 -> 5).
    d.secrets.epochs.lock().unwrap().insert("account".into(), 5);
    // Both recent-open shortcut and same-version cached open must reject epoch 0 < 5.
    assert!(matches!(key.check(false, true).await, Err(Error::Untrusted(_))));
    assert!(matches!(key.check(true, true).await, Err(Error::Untrusted(_))));
}

#[tokio::test(start_paused = true)]
async fn absent_settlement_intersects_rebound_file_policy_under_pending_lock() {
    use tokio::sync::Notify;

    struct ConfigurableKeyFile {
        inner: Arc<MemKeyFile>,
        ordered: bool,
        window: Duration,
        pause_read: Option<(Arc<Notify>, Arc<Notify>)>,
    }
    impl KeyFile for ConfigurableKeyFile {
        fn id(&self) -> String { "account".into() }
        fn orders_writes(&self) -> bool { self.ordered }
        fn settle_window(&self) -> Duration { self.window }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async {
                if let Some((started, release)) = &self.pause_read {
                    started.notify_one();
                    release.notified().await;
                }
                Ok(self.inner.file.lock().unwrap().clone())
            })
        }
        fn write(&self, _: Vec<u8>, _: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async { Ok(None) })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(false) })
        }
    }

    let empty = Arc::new(MemKeyFile::default());
    let d = Device::new("pw");
    let stale = json!({ "epoch": 0, "pwd": "never-landed", "store": "account" });
    d.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([stale]).to_string());

    // First ordered restore establishes `st.since` for `stale`, then we advance past SETTLE_WINDOW.
    let ordered_file = Arc::new(ConfigurableKeyFile {
        inner: empty.clone(),
        ordered: true,
        window: SETTLE_WINDOW,
        pause_read: None,
    });
    assert!(matches!(d.ring.of(ordered_file, false).await, Err(Error::KeyNotHere(_))));
    past_the_window().await;

    // Start a second ordered restore that pauses mid-read; while paused, rebind
    // the same-store handle to an unordered KeyFile before `absent_for` runs.
    let (started, release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let paused_ordered = Arc::new(ConfigurableKeyFile {
        inner: empty.clone(),
        ordered: true,
        window: SETTLE_WINDOW,
        pause_read: Some((started.clone(), release.clone())),
    });
    let ring1 = d.ring.clone();
    let task1 = tokio::spawn(async move { ring1.of(paused_ordered, false).await.map(drop) });
    started.notified().await;

    let unordered_rebind = Arc::new(ConfigurableKeyFile {
        inner: empty.clone(),
        ordered: false,
        window: SETTLE_WINDOW,
        pause_read: None,
    });
    let ring2 = d.ring.clone();
    let task2 = tokio::spawn(async move { ring2.of(unordered_rebind, false).await.map(drop) });
    while d.ring.lookups_of("account") < 2 {
        tokio::task::yield_now().await;
    }

    release.notify_one();
    assert!(matches!(task1.await.unwrap(), Err(Error::KeyNotHere(_))));
    assert!(matches!(task2.await.unwrap(), Err(Error::KeyNotHere(_))));
    assert_eq!(
        intents_of(&d, "account"),
        Some(vec![stale]),
        "rebound unordered policy intersected under pending_lock must keep the intent"
    );
}

#[tokio::test(start_paused = true)]
async fn refusal_and_open_settlement_intersect_longer_window_of_rebound_file() {
    use tokio::sync::Notify;

    struct WindowKeyFile {
        inner: Arc<MemKeyFile>,
        ordered: bool,
        window: Duration,
        pause_read: Option<(Arc<Notify>, Arc<Notify>)>,
    }
    impl KeyFile for WindowKeyFile {
        fn id(&self) -> String { "account".into() }
        fn orders_writes(&self) -> bool { self.ordered }
        fn settle_window(&self) -> Duration { self.window }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async {
                if let Some((started, release)) = &self.pause_read {
                    started.notify_one();
                    release.notified().await;
                }
                Ok(self.inner.file.lock().unwrap().clone())
            })
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                let mut f = self.inner.file.lock().unwrap();
                if f.as_ref().map(|(_, v)| v.clone()) != if_version {
                    return Ok(None);
                }
                let ver = format!("v{}", VERSIONS.fetch_add(1, Ordering::SeqCst));
                *f = Some((body, ver.clone()));
                Ok(Some(ver))
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(false) })
        }
    }

    let short_window = Duration::from_secs(60);
    let long_window = Duration::from_secs(600);

    // Seed remote file sealed under "pw".
    let file = Arc::new(MemKeyFile::default());
    let a = Device::new("pw");
    a.key(&file).await.unwrap();

    // 1. Refusal path (`settle_unheld` / `refused_password_for`):
    let b = Device::new("wrong");
    *b.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    let intent = json!({ "epoch": 1, "pwd": "in-flight", "store": "account" });
    b.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([intent]).to_string());

    // Establish `st.since` on the first refusal (`create = false` unregisters
    // the temporary handle so the next lookup performs a real read).
    let short_kf = Arc::new(WindowKeyFile { inner: file.clone(), ordered: false, window: short_window, pause_read: None });
    assert!(matches!(b.ring.of(short_kf, false).await, Err(Error::PasswordMismatch(_))));
    // Advance past `short_window` (60s) but still within `long_window` (600s).
    tokio::time::advance(Duration::from_secs(120)).await;
    let (started, release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let paused_short = Arc::new(WindowKeyFile {
        inner: file.clone(),
        ordered: false,
        window: short_window,
        pause_read: Some((started.clone(), release.clone())),
    });
    let ring1 = b.ring.clone();
    let task1 = tokio::spawn(async move { ring1.of(paused_short, true).await.map(drop) });
    started.notified().await;

    let long_kf = Arc::new(WindowKeyFile { inner: file.clone(), ordered: false, window: long_window, pause_read: None });
    let ring2 = b.ring.clone();
    let task2 = tokio::spawn(async move { ring2.of(long_kf, true).await.map(drop) });
    while b.ring.lookups_of("account") < 2 {
        tokio::task::yield_now().await;
    }

    release.notify_one();
    assert!(matches!(task1.await.unwrap(), Err(Error::PasswordMismatch(_))));
    assert!(matches!(task2.await.unwrap(), Err(Error::PasswordMismatch(_))));
    assert_eq!(
        intents_of(&b, "account"),
        Some(vec![intent.clone()]),
        "refusal must intersect with rebound file's longer settle_window"
    );

    // 2. Clean open path (`clear_pending_if_settled`):
    let c = Device::new("pw");
    *c.secrets.secret_key.lock().unwrap() = a.secrets.secret_key.lock().unwrap().clone();
    c.secrets.pending.lock().unwrap().insert("intent:account".into(), json!([intent]).to_string());
    let short_open = Arc::new(WindowKeyFile { inner: file.clone(), ordered: false, window: short_window, pause_read: None });
    c.ring.of(short_open, true).await.unwrap();
    assert_eq!(intents_of(&c, "account"), Some(vec![intent.clone()]));
    // Release the cached handle so the next lookup performs a fresh read.
    c.ring.release("account");

    tokio::time::advance(Duration::from_secs(120)).await;
    let (started2, release2) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let paused_short_open = Arc::new(WindowKeyFile {
        inner: file.clone(),
        ordered: false,
        window: short_window,
        pause_read: Some((started2.clone(), release2.clone())),
    });
    let ring_c1 = c.ring.clone();
    let task_c1 = tokio::spawn(async move { ring_c1.of(paused_short_open, true).await.map(drop) });
    started2.notified().await;

    let long_open = Arc::new(WindowKeyFile { inner: file.clone(), ordered: false, window: long_window, pause_read: None });
    let ring_c2 = c.ring.clone();
    let task_c2 = tokio::spawn(async move { ring_c2.of(long_open, true).await.map(drop) });
    while c.ring.lookups_of("account") < 2 {
        tokio::task::yield_now().await;
    }

    release2.notify_one();
    task_c1.await.unwrap().unwrap();
    task_c2.await.unwrap().unwrap();
    assert_eq!(
        intents_of(&c, "account"),
        Some(vec![intent]),
        "open settlement must intersect with rebound file's longer settle_window"
    );
}

#[tokio::test]
async fn stage_and_admit_rolls_back_intent_and_skips_put_when_invalidated_during_staging() {
    use tokio::sync::Notify;

    struct GatedPendingSecrets {
        inner: Arc<MemSecrets>,
        pause_on_intent: AtomicBool,
        entered: Arc<Notify>,
        release: Arc<Notify>,
    }
    impl Secrets for GatedPendingSecrets {
        fn password(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.password() }
        fn secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.secret_key() }
        fn set_secret_key(&self, key: String) -> BoxFuture<'_, Result<()>> { self.inner.set_secret_key(key) }
        fn pending_secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.pending_secret_key() }
        fn set_pending_secret_key(&self, key: Option<String>) -> BoxFuture<'_, Result<()>> { self.inner.set_pending_secret_key(key) }
        fn allow_auto_generate_secret_key(&self) -> BoxFuture<'_, Result<bool>> { self.inner.allow_auto_generate_secret_key() }
        fn kept(&self, id: String) -> BoxFuture<'_, Result<Option<String>>> { self.inner.kept(id) }
        fn set_kept(&self, id: String, identities: String) -> BoxFuture<'_, Result<()>> { self.inner.set_kept(id, identities) }
        fn epochs(&self) -> BoxFuture<'_, Result<HashMap<String, i64>>> { self.inner.epochs() }
        fn set_epochs(&self, epochs: HashMap<String, i64>) -> BoxFuture<'_, Result<()>> { self.inner.set_epochs(epochs) }
        fn pending(&self) -> BoxFuture<'_, Result<HashMap<String, String>>> { self.inner.pending() }
        fn set_pending(&self, pending: HashMap<String, String>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async move {
                let has_intent = pending.contains_key("intent:acct-a");
                self.inner.set_pending(pending).await?;
                if has_intent && self.pause_on_intent.swap(false, Ordering::SeqCst) {
                    self.entered.notify_one();
                    self.release.notified().await;
                }
                Ok(())
            })
        }
    }

    struct CountingKeyFile {
        inner: KeyFileOf,
        writes: AtomicUsize,
    }
    impl KeyFile for CountingKeyFile {
        fn id(&self) -> String { "acct-a".into() }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            self.inner.read()
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            self.writes.fetch_add(1, Ordering::SeqCst);
            self.inner.write(body, if_version)
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let inner_secrets = MemSecrets::with("pw1");
    let (entered, release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let secrets = Arc::new(GatedPendingSecrets {
        inner: inner_secrets.clone(),
        pause_on_intent: AtomicBool::new(false),
        entered: entered.clone(),
        release: release.clone(),
    });
    let ring = KeyRing::new(secrets.clone(), "Test sync key");
    ring.sync_lkc_account(Some("acct-a"));

    let kf = Arc::new(CountingKeyFile { inner: KeyFileOf(Arc::new(MemKeyFile::default()), "acct-a".into()), writes: AtomicUsize::new(0) });
    let handle = ring.of_lkc(kf.clone(), true).await.unwrap();
    kf.writes.store(0, Ordering::SeqCst);

    // Prepare password change pw1 -> pw2, pausing right after `set_pending` stages the intent.
    ring.password_changed(Some("pw1".into())).await.unwrap();
    *inner_secrets.password.lock().unwrap() = Some("pw2".into());
    secrets.pause_on_intent.store(true, Ordering::SeqCst);

    let h = handle.clone();
    let task = tokio::spawn(async move { h.check(true, true).await });
    entered.notified().await;

    // Switch active LK Cloud account while `stage_and_admit_write` holds `pending_lock`.
    ring.sync_lkc_account(Some("acct-b"));
    release.notify_one();

    let res = task.await.unwrap();
    assert!(matches!(res, Err(Error::SignedOut)), "expected SignedOut, got {res:?}");
    assert_eq!(kf.writes.load(Ordering::SeqCst), 0, "invalidated write must not dispatch PUT");
    assert!(
        !inner_secrets.pending.lock().unwrap().contains_key("intent:acct-a"),
        "newly staged intent must be rolled back before releasing pending_lock"
    );
}

#[tokio::test(start_paused = true)]
async fn concurrent_settlement_cannot_drop_intent_between_staging_and_put() {
    use std::future::{Future, poll_fn};
    use std::task::Poll;
    use tokio::sync::Notify;

    struct GatedStageSecrets {
        inner: Arc<MemSecrets>,
        pause_on_intent: AtomicBool,
        entered: Arc<Notify>,
        release: Arc<Notify>,
    }
    impl Secrets for GatedStageSecrets {
        fn password(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.password() }
        fn secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.secret_key() }
        fn set_secret_key(&self, key: String) -> BoxFuture<'_, Result<()>> { self.inner.set_secret_key(key) }
        fn pending_secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.pending_secret_key() }
        fn set_pending_secret_key(&self, key: Option<String>) -> BoxFuture<'_, Result<()>> { self.inner.set_pending_secret_key(key) }
        fn allow_auto_generate_secret_key(&self) -> BoxFuture<'_, Result<bool>> { self.inner.allow_auto_generate_secret_key() }
        fn kept(&self, id: String) -> BoxFuture<'_, Result<Option<String>>> { self.inner.kept(id) }
        fn set_kept(&self, id: String, identities: String) -> BoxFuture<'_, Result<()>> { self.inner.set_kept(id, identities) }
        fn epochs(&self) -> BoxFuture<'_, Result<HashMap<String, i64>>> { self.inner.epochs() }
        fn set_epochs(&self, epochs: HashMap<String, i64>) -> BoxFuture<'_, Result<()>> { self.inner.set_epochs(epochs) }
        fn pending(&self) -> BoxFuture<'_, Result<HashMap<String, String>>> { self.inner.pending() }
        fn set_pending(&self, pending: HashMap<String, String>) -> BoxFuture<'_, Result<()>> {
            Box::pin(async move {
                let has_intent = pending.contains_key("intent:account");
                self.inner.set_pending(pending).await?;
                if has_intent && self.pause_on_intent.swap(false, Ordering::SeqCst) {
                    self.entered.notify_one();
                    self.release.notified().await;
                }
                Ok(())
            })
        }
    }

    struct InspectIntentOnWrite {
        inner: KeyFileOf,
        secrets: Arc<MemSecrets>,
        saw_intent_on_write: AtomicBool,
    }
    impl KeyFile for InspectIntentOnWrite {
        fn id(&self) -> String { "account".into() }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            self.inner.read()
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            let present = self.secrets.pending.lock().unwrap().contains_key("intent:account");
            self.saw_intent_on_write.store(present, Ordering::SeqCst);
            self.inner.write(body, if_version)
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let inner_secrets = MemSecrets::with("pw1");
    let (entered, release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let secrets = Arc::new(GatedStageSecrets {
        inner: inner_secrets.clone(),
        pause_on_intent: AtomicBool::new(false),
        entered: entered.clone(),
        release: release.clone(),
    });
    let ring = KeyRing::new(secrets.clone(), "Test sync key");
    let kf = Arc::new(InspectIntentOnWrite {
        inner: KeyFileOf(Arc::new(MemKeyFile::default()), "account".into()),
        secrets: inner_secrets.clone(),
        saw_intent_on_write: AtomicBool::new(false),
    });
    let handle = ring.of(kf.clone(), true).await.unwrap();
    kf.saw_intent_on_write.store(false, Ordering::SeqCst);

    ring.password_changed(Some("pw1".into())).await.unwrap();
    *inner_secrets.password.lock().unwrap() = Some("pw2".into());
    secrets.pause_on_intent.store(true, Ordering::SeqCst);

    let h = handle.clone();
    let write_task = tokio::spawn(async move { h.check(true, true).await });
    entered.notified().await;

    // While `stage_and_admit_write` holds `pending_lock`, advance time past
    // SETTLE_WINDOW and drive a refusal settlement up to its first `.await`
    // (`pending_lock.lock().await`), proving it is blocked on `pending_lock`
    // before `write_task` is released.
    past_the_window().await;
    let settle_fut = ring.refused_for_test("account", None);
    tokio::pin!(settle_fut);
    poll_fn(|cx| {
        assert!(
            settle_fut.as_mut().poll(cx).is_pending(),
            "refused_for_test must block on pending_lock held by stage_and_admit_write"
        );
        Poll::Ready(())
    })
    .await;

    release.notify_one();
    let (write_res, settle_res) = tokio::join!(write_task, settle_fut);
    write_res.unwrap().unwrap();
    settle_res.unwrap();
    assert!(
        kf.saw_intent_on_write.load(Ordering::SeqCst),
        "durable write intent must remain present when KeyFile::write is dispatched"
    );
}

#[tokio::test]
async fn released_ordered_handle_record_committed_write_preserves_unordered_replacement_intent() {
    use tokio::sync::Notify;

    struct GatedPendingReadSecrets {
        inner: Arc<MemSecrets>,
        pause_next_pending: AtomicBool,
        entered: Arc<Notify>,
        release: Arc<Notify>,
    }
    impl Secrets for GatedPendingReadSecrets {
        fn password(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.password() }
        fn secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.secret_key() }
        fn set_secret_key(&self, key: String) -> BoxFuture<'_, Result<()>> { self.inner.set_secret_key(key) }
        fn pending_secret_key(&self) -> BoxFuture<'_, Result<Option<String>>> { self.inner.pending_secret_key() }
        fn set_pending_secret_key(&self, key: Option<String>) -> BoxFuture<'_, Result<()>> { self.inner.set_pending_secret_key(key) }
        fn allow_auto_generate_secret_key(&self) -> BoxFuture<'_, Result<bool>> { self.inner.allow_auto_generate_secret_key() }
        fn kept(&self, id: String) -> BoxFuture<'_, Result<Option<String>>> { self.inner.kept(id) }
        fn set_kept(&self, id: String, identities: String) -> BoxFuture<'_, Result<()>> { self.inner.set_kept(id, identities) }
        fn epochs(&self) -> BoxFuture<'_, Result<HashMap<String, i64>>> { self.inner.epochs() }
        fn set_epochs(&self, epochs: HashMap<String, i64>) -> BoxFuture<'_, Result<()>> { self.inner.set_epochs(epochs) }
        fn pending(&self) -> BoxFuture<'_, Result<HashMap<String, String>>> {
            Box::pin(async {
                if self.pause_next_pending.swap(false, Ordering::SeqCst) {
                    self.entered.notify_one();
                    self.release.notified().await;
                }
                self.inner.pending().await
            })
        }
        fn set_pending(&self, pending: HashMap<String, String>) -> BoxFuture<'_, Result<()>> { self.inner.set_pending(pending) }
    }

    struct OrderedStopAfterRecordFile {
        inner: KeyFileOf,
        cas_miss_next_write: AtomicBool,
        fail_next_read: AtomicBool,
    }
    impl KeyFile for OrderedStopAfterRecordFile {
        fn id(&self) -> String { self.inner.id() }
        fn orders_writes(&self) -> bool { true }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            if self.fail_next_read.load(Ordering::SeqCst) {
                return Box::pin(async { Err(Error::Remote("stop after record_committed_write".into())) });
            }
            self.inner.read()
        }
        fn write(&self, body: Vec<u8>, if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            if self.cas_miss_next_write.load(Ordering::SeqCst) {
                self.fail_next_read.store(true, Ordering::SeqCst);
                return Box::pin(async { Ok(None) });
            }
            self.inner.write(body, if_version)
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> { self.inner.can_create() }
    }

    struct FailingUnorderedFile {
        inner: KeyFileOf,
    }
    impl KeyFile for FailingUnorderedFile {
        fn id(&self) -> String { self.inner.id() }
        fn orders_writes(&self) -> bool { false }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> { self.inner.read() }
        fn write(&self, _body: Vec<u8>, _if_version: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async { Err(Error::Remote("in-flight unordered write".into())) })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> { Box::pin(async { Ok(false) }) }
    }

    let inner_secrets = MemSecrets::with("pw1");
    let (entered, release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    let secrets = Arc::new(GatedPendingReadSecrets {
        inner: inner_secrets.clone(),
        pause_next_pending: AtomicBool::new(false),
        entered: entered.clone(),
        release: release.clone(),
    });
    let ring = KeyRing::new(secrets.clone(), "Test sync key");

    // 1. Open an ordered handle at epoch 0 under "pw1".
    let ordered_mem = Arc::new(MemKeyFile::default());
    let ordered_kf = Arc::new(OrderedStopAfterRecordFile {
        inner: KeyFileOf(ordered_mem.clone(), "account".into()),
        cas_miss_next_write: AtomicBool::new(false),
        fail_next_read: AtomicBool::new(false),
    });
    let old_handle = ring.of(ordered_kf.clone(), true).await.unwrap();
    let epoch0_snapshot = ordered_mem.file.lock().unwrap().clone();

    // 2. Commit a reseal to epoch 1 under "pw2" while `set_epochs` fails so
    //    `(epoch=1, "pw2")` stays as a durable write intent and `epochs` stays 0.
    ring.password_changed(Some("pw1".into())).await.unwrap();
    *inner_secrets.password.lock().unwrap() = Some("pw2".into());
    inner_secrets.fail_set_epochs.store(true, Ordering::SeqCst);
    assert!(matches!(old_handle.check(true, true).await, Err(Error::Host(_))));
    inner_secrets.fail_set_epochs.store(false, Ordering::SeqCst);

    // 3. Change password to "pw3" and start `old_handle.check(true, true)`,
    //    pausing right before its intent-recovery `record_committed_write`.
    ring.password_changed(Some("pw2".into())).await.unwrap();
    *inner_secrets.password.lock().unwrap() = Some("pw3".into());
    secrets.pause_next_pending.store(true, Ordering::SeqCst);
    ordered_kf.cas_miss_next_write.store(true, Ordering::SeqCst);

    let old_h = old_handle.clone();
    let old_task = tokio::spawn(async move { old_h.check(true, true).await });
    entered.notified().await;

    // 4. Release the old ordered handle and open an unordered replacement
    //    handle on the same `(id, store)` that stages its own epoch-1 intent
    //    under "pw3" and fails with a transient transport error.
    ring.release("account");
    let unordered_mem = Arc::new(MemKeyFile {
        file: Mutex::new(epoch0_snapshot),
        unordered: true,
        ..Default::default()
    });
    let unordered_kf = Arc::new(FailingUnorderedFile {
        inner: KeyFileOf(unordered_mem, "account".into()),
    });
    assert!(matches!(ring.of(unordered_kf, true).await, Err(Error::Remote(_))));

    // 5. Resume the released ordered handle: its `record_committed_write` for
    //    `(epoch=1, "pw2")` must settle its own intent and advance epoch to 1,
    //    but MUST NOT treat the store as ordered and delete the unordered
    //    replacement handle's same-epoch `(epoch=1, "pw3")` intent.
    release.notify_one();
    assert!(matches!(old_task.await.unwrap(), Err(Error::Remote(_))));
    assert_eq!(inner_secrets.epochs.lock().unwrap().get("account"), Some(&1));
    let remaining: Vec<Value> = serde_json::from_str(
        inner_secrets
            .pending
            .lock()
            .unwrap()
            .get("intent:account")
            .expect("replacement handle's same-epoch intent must survive"),
    )
    .unwrap();
    assert_eq!(
        remaining,
        vec![json!({ "epoch": 1, "pwd": "pw3", "store": "account" })],
        "released ordered handle must preserve unordered replacement handle's same-epoch intent"
    );
}
