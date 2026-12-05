//! The key file and the log on LK Cloud.

use super::*;
use crate::lkc::{LkcKeyFile, LkcLog};

/// Saves the signing watermark unless failing.
struct ToggleKeeper {
    saved: Mutex<String>,
    fail: AtomicBool,
}

impl ToggleKeeper {
    fn new(fail: bool) -> Arc<Self> {
        Arc::new(Self { saved: Mutex::new(String::new()), fail: AtomicBool::new(fail) })
    }
}

impl fl_lkc::personal::VersionKeeper for ToggleKeeper {
    fn save(&self, json: String) -> fl_lkc::personal::BoxFuture<'_, std::result::Result<(), String>> {
        if self.fail.load(Ordering::SeqCst) {
            return Box::pin(async { Err("key file watermark save failed".into()) });
        }
        *self.saved.lock().unwrap() = json;
        Box::pin(async { Ok(()) })
    }
}

/// Homebase serving `account_key`'s keys and a conditional `identity.age`,
/// signed in through [Self::client]; stopped when dropped.
struct KeyFileHomebase {
    client: Arc<fl_lkc::sync::SyncClient<MemSessionStore>>,
    /// Key-file PUTs received.
    puts: Arc<AtomicU64>,
    server: tokio::task::JoinHandle<()>,
}

impl Drop for KeyFileHomebase {
    fn drop(&mut self) {
        self.server.abort();
    }
}

impl KeyFileHomebase {
    async fn start(account_key: &fl_lkc::team::identity::AccountKey) -> Self {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        type StoredKeyFile = (Vec<u8>, String, String, String);
        let stored_file: Arc<Mutex<Option<StoredKeyFile>>> = Arc::new(Mutex::new(None));
        let puts = Arc::new(AtomicU64::new(0));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (file_srv, puts_srv) = (stored_file.clone(), puts.clone());
        let (pub_srv, rec_srv) = (account_key.signing_public(), account_key.recipient());
        let server = tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let mut buf = Vec::new();
                let mut tmp = [0u8; 4096];
                let header_end = loop {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => break None,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        break Some(pos + 4);
                    }
                };
                let Some(header_end) = header_end else { continue };
                let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
                let mut parts = head_str.lines().next().unwrap_or("").split_whitespace();
                let method = parts.next().unwrap_or("");
                let path = parts.next().unwrap_or("").split('?').next().unwrap_or("");
                let hdr = |name: &str| {
                    head_str.lines().find_map(|l| {
                        let (k, v) = l.split_once(':')?;
                        k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
                    })
                };
                let content_len: usize = hdr("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
                while buf.len() < header_end + content_len {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                }
                // Cut short: the connection goes, the listener takes a retry.
                let Some(body) = buf.get(header_end..header_end + content_len).map(<[u8]>::to_vec) else { continue };
                let (status, extra_headers, resp_body): (&str, String, Vec<u8>) = match (method, path) {
                    ("GET", "/v2/keys") => (
                        "200 OK",
                        "Content-Type: application/json\r\n".into(),
                        json!({ "data": { "recipient": rec_srv, "signing_key": pub_srv, "next_seq": 2, "prev_signing_key": pub_srv } })
                            .to_string()
                            .into_bytes(),
                    ),
                    ("GET", "/v2/sync/serverbox/identity.age") => match file_srv.lock().unwrap().as_ref() {
                        Some((bytes, etag, ver, sig)) => (
                            "200 OK",
                            format!("ETag: \"{etag}\"\r\nX-Signer: u1\r\nX-Signing-Key: {pub_srv}\r\nX-Signature: {sig}\r\nX-Sync-Version: {ver}\r\n"),
                            bytes.clone(),
                        ),
                        None => ("404 Not Found", String::new(), Vec::new()),
                    },
                    ("PUT", "/v2/sync/serverbox/identity.age") => {
                        let n = puts_srv.fetch_add(1, Ordering::SeqCst) + 1;
                        let mut guard = file_srv.lock().unwrap();
                        let ok = if hdr("if-none-match").as_deref() == Some("*") {
                            guard.is_none()
                        } else if let Some(im) = hdr("if-match") {
                            guard.as_ref().is_some_and(|(_, e, _, _)| format!("\"{e}\"") == im)
                        } else {
                            // A key-file write is always conditional.
                            false
                        };
                        if !ok {
                            ("412 Precondition Failed", String::new(), Vec::new())
                        } else {
                            let etag = format!("kf-e{n}");
                            let ver = hdr("x-sync-version").unwrap_or_else(|| "1".into());
                            let sig = hdr("x-signature").unwrap_or_default();
                            *guard = Some((body, etag.clone(), ver, sig));
                            ("204 No Content", format!("ETag: \"{etag}\"\r\n"), Vec::new())
                        }
                    }
                    _ => ("404 Not Found", String::new(), Vec::new()),
                };
                let head_out = format!("HTTP/1.1 {status}\r\n{extra_headers}Content-Length: {}\r\nConnection: close\r\n\r\n", resp_body.len());
                let _ = stream.write_all(head_out.as_bytes()).await;
                let _ = stream.write_all(&resp_body).await;
            }
        });
        let base = format!("http://{addr}");
        let client = Arc::new(fl_lkc::Client::with(&format!("{base}/auth/v1/"), "app", &base).unwrap());
        let stored = fl_lkc::Stored { access: "tok".into(), refresh: Some("r".into()), expires_at: now_ms() + 3_600_000, refreshing: false };
        let session = Arc::new(fl_lkc::Session::restore(client, MemSessionStore, Some(stored)).await);
        Self { client: Arc::new(fl_lkc::sync::SyncClient::new(session, "serverbox")), puts, server }
    }
}

#[tokio::test]
async fn lkc_key_file_persist_failure_reconciles_and_retries_without_resending_put() {
    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let home = KeyFileHomebase::start(&account_key).await;
    let (sync_client, puts) = (home.client.clone(), home.puts.clone());
    let keeper = ToggleKeeper::new(true);
    let auth = Arc::new(fl_lkc::personal::PersonalAuth::new(account_key, fl_lkc::personal::PersonalVersions::default(), keeper.clone()));
    sync_client.set_personal(Some(auth));

    let kf = Arc::new(LkcKeyFile::new(sync_client, "u1".into()).unwrap());
    let d = Device::new("pw1");

    // 1. Create identity.age: remote PUT commits, local signing watermark fails ->
    //    surfaces Host error, reconciles local epoch=0 + 2fa marker immediately.
    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::Host(_))));
    assert_eq!(puts.load(Ordering::SeqCst), 1);
    assert_eq!(d.secrets.epochs.lock().unwrap().get("u1"), Some(&0));
    assert_eq!(d.secrets.epochs.lock().unwrap().get("2fa:u1"), Some(&1));
    assert!(keeper.saved.lock().unwrap().is_empty());

    // 2. Retrying while keeper still fails MUST NOT resend PUT.
    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::Host(_))));
    assert_eq!(puts.load(Ordering::SeqCst), 1);

    // 3. Keeper recovers -> retry flushes local watermark WITHOUT resending PUT
    //    and opens the key cleanly.
    keeper.fail.store(false, Ordering::SeqCst);
    let key = d.ring.of(kf.clone(), true).await.unwrap();
    assert_eq!(puts.load(Ordering::SeqCst), 1, "committed key-file PUT must not be resent");
    let saved: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["files"]["serverbox/identity.age"], json!(1));
    assert_eq!(key.open(&key.seal(b"kf-ok").unwrap()).unwrap(), b"kf-ok");

    // 4. `rotate()` hitting `KeyFilePersistFailed` clears `opened`/`checked_at` so an
    //    immediate non-forced `check(false, true)` flushes the watermark WITHOUT
    //    being bypassed by the 60s cache and WITHOUT resending PUT.
    keeper.fail.store(true, Ordering::SeqCst);
    assert!(matches!(key.rotate().await, Err(Error::Host(_))));
    assert_eq!(puts.load(Ordering::SeqCst), 2);
    assert!(matches!(key.check(false, true).await, Err(Error::Host(_))));
    assert_eq!(puts.load(Ordering::SeqCst), 2);
    keeper.fail.store(false, Ordering::SeqCst);
    key.check(false, true).await.unwrap();
    assert_eq!(puts.load(Ordering::SeqCst), 2, "rotate retry must not resend PUT");
    let saved2: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved2["files"]["serverbox/identity.age"], json!(2));
}

#[tokio::test]
async fn active_key_pending_write_blocks_conflicting_import_and_flushes_across_auth_rebind() {
    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let home = KeyFileHomebase::start(&account_key).await;
    let (sync_client, puts) = (home.client.clone(), home.puts.clone());
    let auth1 = Arc::new(fl_lkc::personal::PersonalAuth::new(account_key.clone(), fl_lkc::personal::PersonalVersions::default(), ToggleKeeper::new(true)));
    sync_client.set_personal(Some(auth1));

    let kf = Arc::new(LkcKeyFile::new(sync_client.clone(), "u1".into()).unwrap());
    let d = Device::new("pw1");
    let active_a = d.secrets.secret_key.lock().unwrap().clone().unwrap();
    let other_b = fl_lkc::secret_key::SecretKey::generate().format().to_string();

    // 1. PUT commits under active key A (no staged key), local watermark save fails -> retains `pending_write`.
    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::Host(_))));
    assert_eq!(puts.load(Ordering::SeqCst), 1);
    assert!(d.secrets.pending_secret_key.lock().unwrap().is_none());

    // 2. Replacing active key A with B while `pending_write` is outstanding MUST be rejected,
    //    while same-key import A succeeds.
    assert!(d.ring.store_secret_key(&other_b).await.is_err());
    d.ring.store_secret_key(&active_a).await.unwrap();

    // 3. Detaching personal auth AND releasing `"u1"` clears `SyncClient::pending_commits`
    //    and drops the registered `SyncKey` handle, yet `KeyTable::pending_writes` MUST retain
    //    the unpersisted watermark and keep blocking conflicting secret-key replacement.
    d.ring.release("u1");
    assert!(d.ring.store_secret_key(&other_b).await.is_err());
    sync_client.set_personal(None);
    assert!(matches!(d.ring.of(kf.clone(), true).await, Err(Error::SignedOut)));
    assert_eq!(puts.load(Ordering::SeqCst), 1);
    assert!(d.ring.store_secret_key(&other_b).await.is_err());

    // 4. Rebinding a fresh `PersonalAuth` for the same user `u1` flushes the committed
    //    watermark directly without resending PUT, then clears `pending_write`.
    let keeper2 = ToggleKeeper::new(false);
    let auth2 = Arc::new(fl_lkc::personal::PersonalAuth::new(
        account_key,
        fl_lkc::personal::PersonalVersions::default(),
        keeper2.clone(),
    ));
    sync_client.set_personal(Some(auth2));
    let opened = d.ring.of(kf, true).await.unwrap();
    assert_eq!(puts.load(Ordering::SeqCst), 1, "watermark flush after auth rebind must not resend PUT");
    let saved: Value = serde_json::from_str(&keeper2.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["files"]["serverbox/identity.age"], json!(1));
    assert_eq!(opened.open(&opened.seal(b"ok").unwrap()).unwrap(), b"ok");

    // Once `pending_write` has settled, replacing active key A with B is allowed.
    d.ring.store_secret_key(&other_b).await.unwrap();
    assert_eq!(d.secrets.secret_key.lock().unwrap().as_deref(), Some(other_b.as_str()));
}

#[tokio::test]
async fn lkc_retained_pre_signing_blob_remains_readable_while_stripped_signed_blob_is_rejected() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let pub_key = account_key.signing_public();
    let recipient = account_key.recipient();

    type SigTriple = Option<(String, String, String)>;
    type StoredBlob = (Vec<u8>, SigTriple);
    type StoredBatch = (i64, String, Vec<u8>, SigTriple);
    type StoredSnapshot = (i64, Vec<u8>, SigTriple);
    let blobs: Arc<Mutex<BTreeMap<String, StoredBlob>>> = Arc::new(Mutex::new(BTreeMap::new()));
    let batches: Arc<Mutex<Vec<StoredBatch>>> = Arc::new(Mutex::new(Vec::new()));
    let snapshot: Arc<Mutex<Option<StoredSnapshot>>> = Arc::new(Mutex::new(None));
    let strip_blob: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));

    let blobs_srv = blobs.clone();
    let batches_srv = batches.clone();
    let snap_srv = snapshot.clone();
    let strip_srv = strip_blob.clone();
    let pk_srv = pub_key.clone();
    let rec_srv = recipient.clone();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = Vec::new();
            let mut tmp = [0u8; 4096];
            let header_end = loop {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break None,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break Some(pos + 4);
                }
            };
            let Some(header_end) = header_end else { continue };
            let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
            let first_line = head_str.lines().next().unwrap_or("");
            let mut parts = first_line.split_whitespace();
            let method = parts.next().unwrap_or("");
            let full_path = parts.next().unwrap_or("");
            let (path, query) = full_path.split_once('?').unwrap_or((full_path, ""));
            let find_hdr = |name: &str| -> Option<String> {
                head_str.lines().find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
                })
            };
            let content_len: usize = find_hdr("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
            while buf.len() < header_end + content_len {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
            }
            // Cut short: the connection goes, the listener takes a retry.
            let Some(req_body) = buf.get(header_end..header_end + content_len).map(<[u8]>::to_vec) else { continue };
            let sig_tuple = find_hdr("x-signature").map(|sig| {
                let ver = find_hdr("x-sync-version").unwrap_or_default();
                ("u1".to_string(), pk_srv.clone(), format!("{sig}|{ver}"))
            });

            let (status, extra_headers, body_bytes): (&str, String, Vec<u8>) = match (method, path) {
                ("GET", "/v2/keys") => (
                    "200 OK",
                    "Content-Type: application/json\r\n".into(),
                    json!({ "data": { "recipient": rec_srv, "signing_key": pk_srv, "next_seq": 2, "prev_signing_key": pk_srv } })
                        .to_string()
                        .into_bytes(),
                ),
                ("GET", "/v2/sync/serverbox") => {
                    let list: Vec<Value> = blobs_srv
                        .lock()
                        .unwrap()
                        .iter()
                        .map(|(name, (b, sig))| {
                            let mut obj = json!({
                                "name": name,
                                "etag": "e1",
                                "size": b.len(),
                                "updated_at": "2025-01-01T00:00:00Z",
                            });
                            if let Some((signer, pk, sig_ver)) = sig {
                                let (s, v) = sig_ver.split_once('|').unwrap_or((sig_ver, ""));
                                obj["signer"] = json!(signer);
                                obj["signing_key"] = json!(pk);
                                obj["signature"] = json!(s);
                                if let Ok(vn) = v.parse::<i64>() {
                                    obj["version"] = json!(vn);
                                }
                            }
                            obj
                        })
                        .collect();
                    ("200 OK", "Content-Type: application/json\r\n".into(), json!({ "data": list }).to_string().into_bytes())
                }
                ("PUT", "/v2/sync/serverbox/snapshot") => {
                    let seq: i64 = query.split('&').find_map(|kv| kv.strip_prefix("seq=")?.parse().ok()).unwrap_or(1);
                    *snap_srv.lock().unwrap() = Some((seq, req_body, sig_tuple));
                    ("204 No Content", "ETag: \"snap-1\"\r\nSync-Log: 6f1c\r\n".into(), Vec::new())
                }
                ("GET", "/v2/sync/serverbox/snapshot") => match snap_srv.lock().unwrap().clone() {
                    None => ("404 Not Found", String::new(), Vec::new()),
                    Some((seq, b, sig)) => {
                        let mut hdrs = format!("ETag: \"snap-1\"\r\nSync-Log: 6f1c\r\nSync-Seq: {seq}\r\n");
                        if let Some((signer, pk, sig_ver)) = sig {
                            let (s, _) = sig_ver.split_once('|').unwrap_or((&sig_ver, ""));
                            hdrs.push_str(&format!("X-Signer: {signer}\r\nX-Signing-Key: {pk}\r\nX-Signature: {s}\r\n"));
                        }
                        ("200 OK", hdrs, b)
                    }
                },
                ("POST", "/v2/sync/serverbox/log") => {
                    let idem = find_hdr("idempotency-key").unwrap_or_default();
                    let mut bs = batches_srv.lock().unwrap();
                    let seq = bs.len() as i64 + 1;
                    let compact = seq >= 2;
                    bs.push((seq, idem, req_body, sig_tuple));
                    (
                        "200 OK",
                        "Content-Type: application/json\r\n".into(),
                        json!({ "code": 0, "data": { "log": "6f1c", "seq": seq, "live": { "batches": seq, "bytes": 4 }, "compact": compact } })
                            .to_string()
                            .into_bytes(),
                    )
                }
                ("GET", "/v2/sync/serverbox/log") => {
                    let after: i64 = query.split('&').find_map(|kv| kv.strip_prefix("after=")?.parse().ok()).unwrap_or(0);
                    let snap_seq = snap_srv.lock().unwrap().as_ref().map_or(0, |(s, _, _)| *s);
                    if after == 0 && snap_seq > 0 {
                        (
                            "410 Gone",
                            format!("Content-Type: application/json\r\nSync-Log: 6f1c\r\nSync-Snapshot-Seq: {snap_seq}\r\n"),
                            json!({ "code": 4, "reason": "sync_compacted", "data": "" }).to_string().into_bytes(),
                        )
                    } else {
                        let bs = batches_srv.lock().unwrap();
                        let head = bs.len() as i64;
                        let out: Vec<Value> = bs
                            .iter()
                            .filter(|(s, _, _, _)| *s > after)
                            .map(|(s, idem, b, sig)| {
                                const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
                                let mut b64 = String::new();
                                for c in b.chunks(3) {
                                    let n = ((c[0] as u32) << 16) | ((*c.get(1).unwrap_or(&0) as u32) << 8) | (*c.get(2).unwrap_or(&0) as u32);
                                    b64.push(T[((n >> 18) & 63) as usize] as char);
                                    b64.push(T[((n >> 12) & 63) as usize] as char);
                                    b64.push(if c.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
                                    b64.push(if c.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
                                }
                                let dig = blake3::hash(b).to_hex().to_string();
                                let mut obj = json!({ "seq": s, "body": b64, "digest": dig, "idempotency_key": idem });
                                if let Some((signer, pk, sig_ver)) = sig {
                                    let (sv, _) = sig_ver.split_once('|').unwrap_or((sig_ver, ""));
                                    obj["signer"] = json!(signer);
                                    obj["signing_key"] = json!(pk);
                                    obj["signature"] = json!(sv);
                                }
                                obj
                            })
                            .collect();
                        (
                            "200 OK",
                            "Content-Type: application/json\r\n".into(),
                            json!({ "code": 0, "data": { "log": "6f1c", "batches": out, "head": head, "snapshot_seq": snap_seq, "more": false } })
                                .to_string()
                                .into_bytes(),
                        )
                    }
                }
                ("PUT", p) if p.starts_with("/v2/sync/serverbox/op-") => {
                    let name = p.trim_start_matches("/v2/sync/serverbox/").to_string();
                    let mut map = blobs_srv.lock().unwrap();
                    if let std::collections::btree_map::Entry::Vacant(e) = map.entry(name) {
                        e.insert((req_body, sig_tuple));
                        ("204 No Content", "ETag: \"b1\"\r\n".into(), Vec::new())
                    } else {
                        ("412 Precondition Failed", String::new(), Vec::new())
                    }
                }
                ("GET", p) if p.starts_with("/v2/sync/serverbox/op-") => {
                    let name = p.trim_start_matches("/v2/sync/serverbox/");
                    let stripped = strip_srv.lock().unwrap().as_deref() == Some(name);
                    match blobs_srv.lock().unwrap().get(name).cloned() {
                        None => ("404 Not Found", String::new(), Vec::new()),
                        Some((b, sig)) => {
                            let mut hdrs = "ETag: \"b1\"\r\n".to_string();
                            if !stripped
                                && let Some((signer, pk, sig_ver)) = sig
                            {
                                let (sv, v) = sig_ver.split_once('|').unwrap_or((&sig_ver, "1"));
                                hdrs.push_str(&format!("X-Signer: {signer}\r\nX-Signing-Key: {pk}\r\nX-Signature: {sv}\r\nX-Sync-Version: {v}\r\n"));
                            }
                            ("200 OK", hdrs, b)
                        }
                    }
                }
                _ => ("404 Not Found", String::new(), Vec::new()),
            };
            let head_out = format!(
                "HTTP/1.1 {status}\r\n{extra_headers}Content-Length: {}\r\nConnection: close\r\n\r\n",
                body_bytes.len()
            );
            let _ = stream.write_all(head_out.as_bytes()).await;
            let _ = stream.write_all(&body_bytes).await;
        }
    });

    struct SimpleKeeper(Mutex<String>);
    impl fl_lkc::personal::VersionKeeper for SimpleKeeper {
        fn save(&self, json: String) -> fl_lkc::personal::BoxFuture<'_, std::result::Result<(), String>> {
            *self.0.lock().unwrap() = json;
            Box::pin(async { Ok(()) })
        }
    }


    let base = format!("http://{addr}");
    let make_client = || async {
        let client = Arc::new(fl_lkc::Client::with(&format!("{base}/auth/v1/"), "app", &base).unwrap());
        let stored = fl_lkc::Stored { access: "tok".into(), refresh: Some("r".into()), expires_at: now_ms() + 3_600_000, refreshing: false };
        let session = Arc::new(fl_lkc::Session::restore(client, MemSessionStore, Some(stored)).await);
        Arc::new(fl_lkc::sync::SyncClient::new(session, "serverbox"))
    };

    let key_file = Arc::new(MemKeyFile::default());
    let dev_a = Device::new("pw");
    let sk_a = dev_a.secrets.secret_key.lock().unwrap().clone();
    let sync_key_a = dev_a.key(&key_file).await.unwrap();
    let client_a = make_client().await;
    let log_a = LogSync::new(dev_a.host.clone(), Arc::new(LkcLog::new(client_a.clone(), "u1".into()).unwrap()), sync_key_a);

    // 1. Pre-signing: Device A uploads large record `pre` (>64 KiB) UNSIGNED at seq 1.
    let pre_val = json!({ "a": 1, "payload": "p".repeat(70 << 10) });
    dev_a.host.edit("servers", "pre", Some(pre_val.clone()));
    log_a.sync().await.unwrap();
    assert_eq!(blobs.lock().unwrap().len(), 1);
    let pre_blob_name = blobs.lock().unwrap().keys().next().unwrap().clone();

    // Simulate host model re-serialization changing JSON key order (semantically equal value)
    // without bumping HLC, plus clear `log.legacy_blobs` cache so `Sender` exercises remote
    // ciphertext binding on compaction!
    dev_a.host.lock().state.remove("log.legacy_blobs");
    if let Some((_, val)) = dev_a.host.lock().records.get_mut(&("servers".into(), "pre".into())) {
        *val = Some(json!({ "payload": "p".repeat(70 << 10), "a": 1 }));
    }

    // 2. Post-signing: attach PersonalAuth, upload large record `post` SIGNED at seq 2 (triggers signed snapshot covering `pre` + `post`!).
    let auth_a = Arc::new(fl_lkc::personal::PersonalAuth::new(
        account_key.clone(),
        fl_lkc::personal::PersonalVersions::default(),
        Arc::new(SimpleKeeper(Mutex::new(String::new()))),
    ));
    client_a.set_personal(Some(auth_a));
    let post_val = json!({ "payload": "s".repeat(70 << 10) });
    dev_a.host.edit("servers", "post", Some(post_val.clone()));
    log_a.sync().await.unwrap();
    let post_blob_name = blobs.lock().unwrap().keys().find(|k| *k != &pre_blob_name).unwrap().clone();
    assert!(dev_a.host.lock().state.contains_key(&format!("log.signed_blob.{post_blob_name}")));
    assert!(!dev_a.host.lock().state.contains_key("log.signed_blobs"));

    // Seed an unbound unsigned `op-def.age` on the server as well.
    blobs.lock().unwrap().insert("op-def.age".into(), (b"age-encryption.org/v1\n---\nx\n".to_vec(), None));

    // 3. Device B (with `signed_blobs` active, ordinary files not locked to signed-only) reads
    //    the compacted signed snapshot: `pre_blob_name` (unsigned pre-signing blob retained by
    //    snapshot) MUST remain readable with its original remote ciphertext content, while direct
    //    unbound `download_blob_bytes("op-def.age")` MUST remain `Kind::Untrusted`!
    let dev_b = Device::new("pw");
    *dev_b.secrets.secret_key.lock().unwrap() = sk_a.clone();
    let sync_key_b = dev_b.key(&key_file).await.unwrap();
    let client_b = make_client().await;
    let keeper_b = Arc::new(SimpleKeeper(Mutex::new(String::new())));
    let init_b = fl_lkc::personal::PersonalVersions::from_json(r#"{"v":2,"signed_blobs":["serverbox"]}"#).unwrap();
    client_b.set_personal(Some(Arc::new(fl_lkc::personal::PersonalAuth::new(account_key.clone(), init_b.clone(), keeper_b))));
    assert_eq!(client_b.download_blob_bytes("op-def.age").await.unwrap_err().kind, fl_lkc::sync::Kind::Untrusted);
    let log_b = LogSync::new(dev_b.host.clone(), Arc::new(LkcLog::new(client_b, "u1".into()).unwrap()), sync_key_b);
    log_b.sync().await.unwrap();
    assert_eq!(dev_b.host.value("servers", "pre"), Some(pre_val.clone()));
    assert_eq!(dev_b.host.value("servers", "post"), Some(post_val));

    // 3b. Device B2 with `signed_apps` active (ordinary files locked to signed-only) still reads
    //     the retained pre-signing blob the signed snapshot binds by digest, and its own join
    //     re-binds (migrates) it into the batches and snapshot it writes.
    let dev_b2 = Device::new("pw");
    *dev_b2.secrets.secret_key.lock().unwrap() = sk_a.clone();
    let sync_key_b2 = dev_b2.key(&key_file).await.unwrap();
    let seal_b2 = sync_key_b2.clone();
    let signed_apps_auth = || {
        let init = fl_lkc::personal::PersonalVersions::from_json(r#"{"v":2,"signed_apps":["serverbox"],"signed_blobs":["serverbox"]}"#).unwrap();
        Arc::new(fl_lkc::personal::PersonalAuth::new(account_key.clone(), init, Arc::new(SimpleKeeper(Mutex::new(String::new())))))
    };
    let client_b2 = make_client().await;
    client_b2.set_personal(Some(signed_apps_auth()));
    let log_b2 = LogSync::new(dev_b2.host.clone(), Arc::new(LkcLog::new(client_b2, "u1".into()).unwrap()), sync_key_b2);
    let snapshot_before_b2 = snapshot.lock().unwrap().clone();
    log_b2.sync().await.unwrap();
    assert_eq!(dev_b2.host.value("servers", "pre"), Some(pre_val.clone()));
    assert!(dev_b2.host.lock().state.get("log.legacy_blobs").is_some_and(|raw| raw.contains(&pre_blob_name)));

    // B2 wrote the signed snapshot now on the server, binding `pre` to its original ciphertext.
    let original_pre = blobs.lock().unwrap().get(&pre_blob_name).cloned().unwrap();
    let b2_snapshot = snapshot.lock().unwrap().clone().unwrap();
    assert_ne!(Some(&b2_snapshot), snapshot_before_b2.as_ref());
    assert!(b2_snapshot.2.is_some());
    let (_, b2_doc) = crate::engine::parse(&seal_b2.open(&b2_snapshot.1).unwrap()).unwrap();
    assert_eq!(b2_doc["legacy_blobs"][&pre_blob_name], json!(blake3::hash(&original_pre.0).to_hex().to_string()));

    // A fresh `signed_apps` reader pulls B2's snapshot (writing none) with the original ciphertext...
    let fresh_reader = || async {
        let dev = Device::new("pw");
        *dev.secrets.secret_key.lock().unwrap() = sk_a.clone();
        let sync_key = dev.key(&key_file).await.unwrap();
        let client = make_client().await;
        client.set_personal(Some(signed_apps_auth()));
        let log = LogSync::new(dev.host.clone(), Arc::new(LkcLog::new(client, "u1".into()).unwrap()), sync_key);
        (dev, log)
    };
    let (dev_b3, log_b3) = fresh_reader().await;
    log_b3.pull().await.unwrap();
    assert_eq!(dev_b3.host.value("servers", "pre"), Some(pre_val));

    // 3c. ...while a validly sealed but different unsigned ciphertext under the retained name
    //     fails exactly the digest binding, not a missing one.
    let resealed = seal_b2.seal(&seal_b2.open(&original_pre.0).unwrap()).unwrap();
    assert_ne!(resealed, original_pre.0);
    blobs.lock().unwrap().insert(pre_blob_name.clone(), (resealed, None));
    let (_dev_b4, log_b4) = fresh_reader().await;
    match log_b4.pull().await {
        Err(Error::Untrusted(detail)) => assert_eq!(detail, format!("serverbox/{pre_blob_name}: {}", crate::RETAINED_MISMATCH)),
        other => panic!("expected digest mismatch, got {other:?}"),
    }
    blobs.lock().unwrap().insert(pre_blob_name.clone(), original_pre);

    // 4. Stripping signature from `post_blob_name` (previously signed!) MUST be rejected as `Untrusted`!
    *strip_blob.lock().unwrap() = Some(post_blob_name);
    let dev_c = Device::new("pw");
    *dev_c.secrets.secret_key.lock().unwrap() = sk_a;
    let sync_key_c = dev_c.key(&key_file).await.unwrap();
    let client_c = make_client().await;
    client_c.set_personal(Some(Arc::new(fl_lkc::personal::PersonalAuth::new(
        account_key,
        init_b,
        Arc::new(SimpleKeeper(Mutex::new(String::new()))),
    ))));
    let log_c = LogSync::new(dev_c.host.clone(), Arc::new(LkcLog::new(client_c, "u1".into()).unwrap()), sync_key_c);
    assert!(matches!(log_c.sync().await, Err(Error::Untrusted(_))));

    server.abort();
}

#[tokio::test]
async fn lkc_first_account_selection_probe_release_and_pending_legacy_password() {
    // Part 1: First selecting an account preserves in-flight `of_lkc` / probe for that
    // selected account while invalidating stale other accounts; switching away invalidates it.
    let d = Device::new("pw");
    let u1_started = Arc::new(tokio::sync::Notify::new());
    let u1_release = Arc::new(tokio::sync::Notify::new());
    let u2_started = Arc::new(tokio::sync::Notify::new());
    let u2_release = Arc::new(tokio::sync::Notify::new());

    struct SlowKeyFile {
        id: String,
        inner: Arc<MemKeyFile>,
        started: Arc<tokio::sync::Notify>,
        release: Arc<tokio::sync::Notify>,
    }
    impl KeyFile for SlowKeyFile {
        fn id(&self) -> String {
            self.id.clone()
        }
        fn read(&self) -> BoxFuture<'_, Result<Option<Versioned>>> {
            Box::pin(async {
                self.started.notify_one();
                self.release.notified().await;
                Ok(self.inner.file.lock().unwrap().clone())
            })
        }
        fn write(&self, body: Vec<u8>, _: Option<String>) -> BoxFuture<'_, Result<Option<String>>> {
            Box::pin(async move {
                *self.inner.file.lock().unwrap() = Some((body, "v1".into()));
                Ok(Some("v1".into()))
            })
        }
        fn can_create(&self) -> BoxFuture<'_, Result<bool>> {
            Box::pin(async { Ok(true) })
        }
    }

    let kf1 = Arc::new(SlowKeyFile {
        id: "u1".into(),
        inner: Arc::new(MemKeyFile::default()),
        started: u1_started.clone(),
        release: u1_release.clone(),
    });
    let kf2 = Arc::new(SlowKeyFile {
        id: "u2".into(),
        inner: Arc::new(MemKeyFile::default()),
        started: u2_started.clone(),
        release: u2_release.clone(),
    });
    let kf1_inner = kf1.inner.clone();
    let kf2_inner = kf2.inner.clone();
    let ring1 = d.ring.clone();
    let ring2 = d.ring.clone();
    let t1 = tokio::spawn(async move { ring1.of_lkc(kf1, true).await });
    let t2 = tokio::spawn(async move { ring2.of_lkc(kf2, true).await });
    u1_started.notified().await;
    u2_started.notified().await;

    // First selection (`was_unset == true`): selecting `u1` preserves `u1` and invalidates `u2`!
    d.ring.sync_lkc_account(Some("u1"));
    u1_release.notify_one();
    u2_release.notify_one();
    assert!(t1.await.unwrap().is_ok(), "selected account u1 must be preserved on first selection");
    assert!(matches!(t2.await.unwrap(), Err(Error::SignedOut)), "stale account u2 must be invalidated on first selection");
    assert!(kf1_inner.file.lock().unwrap().is_some(), "u1 must still create its key file");
    assert!(kf2_inner.file.lock().unwrap().is_none(), "invalidated u2 must not write its key file");
    assert!(
        !d.secrets.pending.lock().unwrap().contains_key("intent:u2"),
        "invalidated u2 must not stage a write intent"
    );

    // Part 2: `register_lkc_probe` captures per-ID gen so `release` before polling invalidates
    // the probe while a probe registered AFTER `release` remains eligible.
    let d_probe = Device::new("pw");
    let sk = d_probe.secrets.secret_key.lock().unwrap().clone().unwrap();
    let sealed_kf = Arc::new(MemKeyFile::default());
    d_probe.ring.of(Arc::new(KeyFileOf(sealed_kf.clone(), "u1".into())), true).await.unwrap();
    d_probe.ring.release("u1");
    *d_probe.secrets.secret_key.lock().unwrap() = None;

    let (sw1, id1) = d_probe.ring.register_lkc_probe("u1").unwrap();
    // Release AFTER registration, BEFORE polling `lkc_sealed_with_secret_key`!
    d_probe.ring.release("u1");
    assert!(
        d_probe
            .ring
            .lkc_sealed_with_secret_key(Arc::new(KeyFileOf(sealed_kf.clone(), "u1".into())), sw1, id1)
            .await
            .unwrap()
    );
    assert!(
        !d_probe.ring.secret_key_missing().borrow().contains("u1"),
        "release after probe registration must prevent said_missing"
    );

    // Probe registered AFTER release remains eligible and publishes `secret_key_missing`.
    let (sw2, id2) = d_probe.ring.register_lkc_probe("u1").unwrap();
    assert!(
        d_probe
            .ring
            .lkc_sealed_with_secret_key(Arc::new(KeyFileOf(sealed_kf.clone(), "u1".into())), sw2, id2)
            .await
            .unwrap()
    );
    assert!(d_probe.ring.secret_key_missing().borrow().contains("u1"));
    let _ = sk;

    // Part 3: Legacy probe checks saved pending password + epoch check when legacy is allowed,
    // and preserves secret-key requirement when already marked 2FA.
    let d_leg = Device::new("new-pw");
    *d_leg.secrets.secret_key.lock().unwrap() = None;
    let legacy_body = crate::key::seal_with_password(
        b"# test, epoch 3\nAGE-SECRET-KEY-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ",
        "old-pw",
    )
    .unwrap();
    let leg_kf = Arc::new(MemKeyFile::default());
    *leg_kf.file.lock().unwrap() = Some((legacy_body, "v1".into()));

    d_leg.secrets.pending.lock().unwrap().insert("leg".into(), "old-pw".into());
    d_leg.secrets.epochs.lock().unwrap().insert("leg".into(), 3);
    assert!(
        !d_leg
            .ring
            .sealed_with_secret_key(Arc::new(KeyFileOf(leg_kf.clone(), "leg".into())))
            .await
            .unwrap(),
        "matching pending password + epoch must permit legacy migration"
    );

    // Mismatched epoch (another device bumped it) -> must NOT permit legacy migration.
    d_leg.secrets.epochs.lock().unwrap().insert("leg".into(), 2);
    assert!(
        d_leg
            .ring
            .sealed_with_secret_key(Arc::new(KeyFileOf(leg_kf.clone(), "leg".into())))
            .await
            .unwrap(),
        "mismatched epoch on pending password must require secret key"
    );

    // Already marked 2FA -> must require secret key even if pending/current password opens it.
    d_leg.secrets.epochs.lock().unwrap().insert("leg".into(), 3);
    d_leg.secrets.epochs.lock().unwrap().insert("2fa:leg".into(), 1);
    assert!(
        d_leg
            .ring
            .sealed_with_secret_key(Arc::new(KeyFileOf(leg_kf, "leg".into())))
            .await
            .unwrap(),
        "remote already marked 2fa must require secret key"
    );
}

fn b64(bytes: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for c in bytes.chunks(3) {
        let n = ((c[0] as u32) << 16) | ((*c.get(1).unwrap_or(&0) as u32) << 8) | (*c.get(2).unwrap_or(&0) as u32);
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if c.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if c.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
    }
    out
}

#[tokio::test]
async fn two_large_records_sharing_zero_stamp_keep_distinct_signed_blobs() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let key_file = Arc::new(MemKeyFile::default());
    let dev_a = Device::new("pw");
    let sync_key_a = dev_a.key(&key_file).await.unwrap();
    let sk_a = dev_a.secrets.secret_key.lock().unwrap().clone();

    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let pub_key = account_key.signing_public();
    let recipient = account_key.recipient();

    type BlobEntry = (Vec<u8>, Option<(i64, String, String, String)>);
    type BatchEntry = (i64, String, Vec<u8>, Option<(String, String, String)>);
    let blobs: Arc<Mutex<BTreeMap<String, BlobEntry>>> = Arc::new(Mutex::new(BTreeMap::new()));
    let log_batches: Arc<Mutex<Vec<BatchEntry>>> = Arc::new(Mutex::new(Vec::new()));
    let hide_blob: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let conflicts = Arc::new(AtomicU64::new(0));
    let log_id = "1a0a";

    let blobs_srv = blobs.clone();
    let batches_srv = log_batches.clone();
    let hide_srv = hide_blob.clone();
    let conflicts_srv = conflicts.clone();
    let pub_srv = pub_key.clone();
    let rec_srv = recipient.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = Vec::new();
            let mut tmp = [0u8; 4096];
            let header_end = loop {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break None,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break Some(pos + 4);
                }
            };
            let Some(header_end) = header_end else { continue };
            let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
            let first_line = head_str.lines().next().unwrap_or("");
            let mut parts = first_line.split_whitespace();
            let method = parts.next().unwrap_or("");
            let target = parts.next().unwrap_or("");
            let path = target.split('?').next().unwrap_or(target);
            let hdr = |name: &str| {
                head_str.lines().find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
                })
            };
            let content_len: usize = hdr("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
            while buf.len() < header_end + content_len {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
            }
            let Some(body) = buf.get(header_end..header_end + content_len).map(<[u8]>::to_vec) else { continue };
            let resp = match (method, path) {
                ("GET", "/v2/keys") => {
                    let body = json!({ "data": { "recipient": rec_srv, "signing_key": pub_srv, "next_seq": 2, "prev_signing_key": pub_srv } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).into_bytes()
                }
                ("GET", "/v2/sync/serverbox") => {
                    let hidden = hide_srv.lock().unwrap().clone();
                    let items: Vec<Value> = blobs_srv
                        .lock()
                        .unwrap()
                        .iter()
                        .filter(|(n, _)| hidden.as_deref() != Some(n.as_str()))
                        .map(|(n, (_, sig))| json!({ "name": n, "etag": "e1", "size": 1, "updated_at": "2025-01-01T00:00:00Z", "signed": sig.is_some() }))
                        .collect();
                    let body = json!({ "code": 0, "data": items }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).into_bytes()
                }
                ("PUT", p) if p.starts_with("/v2/sync/serverbox/") && p != "/v2/sync/serverbox/snapshot" => {
                    let name = p.trim_start_matches("/v2/sync/serverbox/").to_string();
                    let mut map = blobs_srv.lock().unwrap();
                    if hdr("if-none-match").is_some() && map.contains_key(&name) {
                        conflicts_srv.fetch_add(1, Ordering::SeqCst);
                        let body = json!({ "code": 4, "reason": "sync_conflict" }).to_string();
                        format!("HTTP/1.1 412 Precondition Failed\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).into_bytes()
                    } else {
                        let sig = hdr("x-signature").map(|s| {
                            let ver = hdr("x-sync-version").and_then(|v| v.parse::<i64>().ok()).unwrap_or(1);
                            (ver, hdr("x-signer").unwrap_or_else(|| "u1".into()), hdr("x-signing-key").unwrap_or_else(|| pub_srv.clone()), s)
                        });
                        map.insert(name, (body, sig));
                        b"HTTP/1.1 204 No Content\r\nETag: \"e1\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
                    }
                }
                ("GET", p) if p.starts_with("/v2/sync/serverbox/") && p != "/v2/sync/serverbox/log" && p != "/v2/sync/serverbox/snapshot" => {
                    let name = p.trim_start_matches("/v2/sync/serverbox/");
                    match blobs_srv.lock().unwrap().get(name).cloned() {
                        None => b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec(),
                        Some((bytes, sig)) => {
                            let mut head = format!("HTTP/1.1 200 OK\r\nETag: \"e1\"\r\nContent-Length: {}\r\nConnection: close\r\n", bytes.len());
                            if let Some((ver, signer, pk, s)) = sig {
                                head.push_str(&format!("X-Sync-Version: {ver}\r\nX-Signer: {signer}\r\nX-Signing-Key: {pk}\r\nX-Signature: {s}\r\n"));
                            }
                            head.push_str("\r\n");
                            let mut out = head.into_bytes();
                            out.extend_from_slice(&bytes);
                            out
                        }
                    }
                }
                ("POST", "/v2/sync/serverbox/log") => {
                    let idem = hdr("idempotency-key").unwrap_or_default();
                    let sig = hdr("x-signature").map(|s| {
                        (hdr("x-signer").unwrap_or_else(|| "u1".into()), hdr("x-signing-key").unwrap_or_else(|| pub_srv.clone()), s)
                    });
                    let mut b = batches_srv.lock().unwrap();
                    let seq = b.len() as i64 + 1;
                    b.push((seq, idem, body, sig));
                    let resp = json!({ "code": 0, "data": { "log": log_id, "seq": seq, "live": { "batches": seq, "bytes": 100 }, "compact": false } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp}", resp.len()).into_bytes()
                }
                ("GET", "/v2/sync/serverbox/log") => {
                    let after = target
                        .split('?')
                        .nth(1)
                        .and_then(|q| q.split('&').find_map(|kv| kv.strip_prefix("after=")))
                        .and_then(|s| s.parse::<i64>().ok())
                        .unwrap_or(0);
                    let b = batches_srv.lock().unwrap();
                    let head = b.len() as i64;
                    let items: Vec<Value> = b
                        .iter()
                        .filter(|(seq, _, _, _)| *seq > after)
                        .map(|(seq, idem, bytes, sig)| {
                            let mut m = json!({
                                "seq": seq,
                                "size": bytes.len(),
                                "digest": blake3::hash(bytes).to_hex().to_string(),
                                "body": b64(bytes),
                                "idempotency_key": idem,
                            });
                            if let Some((signer, pk, s)) = sig {
                                m["signer"] = json!(signer);
                                m["signing_key"] = json!(pk);
                                m["signature"] = json!(s);
                            }
                            m
                        })
                        .collect();
                    let resp = json!({ "code": 0, "data": { "log": log_id, "batches": items, "head": head, "snapshot_seq": 0, "more": false } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp}", resp.len()).into_bytes()
                }
                _ => b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec(),
            };
            let _ = stream.write_all(&resp).await;
        }
    });

    let base = format!("http://{addr}");
    let make_client = || {
        let key = account_key.clone();
        let base = base.clone();
        async move {
            let http = Arc::new(fl_lkc::Client::with(&format!("{base}/auth/v1/"), "app", &base).unwrap());
            let stored = fl_lkc::Stored { access: "tok".into(), refresh: Some("ref".into()), expires_at: now_ms() + 3_600_000, refreshing: false };
            let session = Arc::new(fl_lkc::Session::restore(http, MemSessionStore, Some(stored)).await);
            let sync = Arc::new(fl_lkc::sync::SyncClient::new(session, "serverbox"));
            sync.set_personal(Some(Arc::new(fl_lkc::personal::PersonalAuth::new(
                key,
                fl_lkc::personal::PersonalVersions::default(),
                ToggleKeeper::new(false),
            ))));
            sync
        }
    };

    // Two distinct >INLINE_MAX records both stamped at Hlc::ZERO.
    let val_a = json!({ "payload": "A".repeat(70 << 10) });
    let val_b = json!({ "payload": "B".repeat(70 << 10) });
    {
        let mut s = dev_a.host.lock();
        s.records.insert(("servers".into(), "rec-a".into()), (Hlc::ZERO, Some(val_a.clone())));
        s.records.insert(("servers".into(), "rec-b".into()), (Hlc::ZERO, Some(val_b.clone())));
    }

    let log_a = LogSync::new(dev_a.host.clone(), Arc::new(LkcLog::new(make_client().await, "u1".into()).unwrap()), sync_key_a);
    log_a.sync().await.unwrap();
    assert_eq!(blobs.lock().unwrap().len(), 2, "distinct records sharing Hlc::ZERO must upload two distinct signed blobs");

    let dev_b = Device::new("pw");
    *dev_b.secrets.secret_key.lock().unwrap() = sk_a.clone();
    let sync_key_b = dev_b.key(&key_file).await.unwrap();
    let log_b = LogSync::new(dev_b.host.clone(), Arc::new(LkcLog::new(make_client().await, "u1".into()).unwrap()), sync_key_b);
    log_b.sync().await.unwrap();
    assert_eq!(dev_b.host.value("servers", "rec-a"), Some(val_a.clone()));
    assert_eq!(dev_b.host.value("servers", "rec-b"), Some(val_b.clone()));

    // Simulate a concurrent device whose listing is stale (omits the shared
    // base `Hlc::ZERO` blob name) and whose new record `"rec-0"` sorts before
    // `"rec-a"`, so its `put_blob_signed` directly hits HTTP 412 conflict on
    // the shared name, detects content mismatch, and uploads a scoped blob.
    let dev_c = Device::new("pw");
    *dev_c.secrets.secret_key.lock().unwrap() = sk_a;
    let sync_key_c = dev_c.key(&key_file).await.unwrap();
    let base_zero_blob = format!("op-{}.age", sync_key_c.name_of(Hlc::ZERO.to_string().as_bytes()));
    *hide_blob.lock().unwrap() = Some(base_zero_blob);
    let val_c = json!({ "payload": "C".repeat(70 << 10) });
    dev_c.host.lock().records.insert(("servers".into(), "rec-0".into()), (Hlc::ZERO, Some(val_c.clone())));
    let conflicts_before = conflicts.load(Ordering::SeqCst);
    let log_c = LogSync::new(dev_c.host.clone(), Arc::new(LkcLog::new(make_client().await, "u1".into()).unwrap()), sync_key_c);
    log_c.sync().await.unwrap();
    assert_eq!(conflicts.load(Ordering::SeqCst) - conflicts_before, 1, "stale listing must hit exactly one HTTP 412 conflict");
    assert_eq!(blobs.lock().unwrap().len(), 3, "412 conflict on shared Hlc::ZERO must upload a distinct scoped signed blob");
    *hide_blob.lock().unwrap() = None;

    log_b.sync().await.unwrap();
    assert_eq!(dev_b.host.value("servers", "rec-a"), Some(val_a));
    assert_eq!(dev_b.host.value("servers", "rec-b"), Some(val_b));
    assert_eq!(dev_b.host.value("servers", "rec-0"), Some(val_c));

    server.abort();
}

#[tokio::test]
async fn lkc_recovery_recovers_valid_signed_batch_after_rejected_batch_in_same_page() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let pub_key = account_key.signing_public();
    let rec = account_key.recipient();
    let log_id = "6f1c";

    let key_file = Arc::new(MemKeyFile::default());
    let dev = Device::new("pw");
    let sync_key = dev.key(&key_file).await.unwrap();
    let keeper = ToggleKeeper::new(false);
    let auth = Arc::new(fl_lkc::personal::PersonalAuth::new(
        account_key.clone(),
        fl_lkc::personal::PersonalVersions::default(),
        keeper.clone(),
    ));

    // seq 1: forged signature carrying `poison` (must be rejected).
    let poison_op = Op {
        c: "servers".into(),
        id: "poison".into(),
        h: dev.host.clock.lock().unwrap().tick(now_ms() as u64),
        d: Some(json!("forged")),
    };
    let poison_body = sync_key.seal(&crate::engine::encode(&[poison_op], serde_json::Map::new()).unwrap()).unwrap();
    let poison_idem = "idem-poison-00000001";
    let bad_sig = b64(&[0u8; 64]);

    // seq 2: valid signed inline edit in the SAME page (must be recovered).
    let good_op = Op {
        c: "servers".into(),
        id: "good_inline".into(),
        h: dev.host.clock.lock().unwrap().tick(now_ms() as u64),
        d: Some(json!("recovered")),
    };
    let good_body = sync_key.seal(&crate::engine::encode(&[good_op], serde_json::Map::new()).unwrap()).unwrap();
    let good_idem = "idem-good-0000000002";
    let good_sig = auth.sign_batch("serverbox", good_idem, &good_body).await.signature;

    type StoredBatch = (i64, String, Vec<u8>, Option<(String, String, String)>);
    let batches: Arc<Mutex<Vec<StoredBatch>>> = Arc::new(Mutex::new(vec![
        (1, poison_idem.into(), poison_body, Some(("u1".into(), pub_key.clone(), bad_sig))),
        (2, good_idem.into(), good_body, Some(("u1".into(), pub_key.clone(), good_sig))),
    ]));
    type StoredSnap = (i64, Vec<u8>);
    let stored_snap: Arc<Mutex<Option<StoredSnap>>> = Arc::new(Mutex::new(None));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let batches_srv = batches.clone();
    let snap_srv = stored_snap.clone();
    let pub_srv = pub_key.clone();
    let rec_srv = rec.clone();
    let server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = Vec::new();
            let mut tmp = [0u8; 4096];
            let header_end = loop {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break None,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break Some(pos + 4);
                }
            };
            let Some(header_end) = header_end else { continue };
            let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
            let mut parts = head_str.lines().next().unwrap_or("").split_whitespace();
            let method = parts.next().unwrap_or("");
            let target = parts.next().unwrap_or("");
            let (path, query) = target.split_once('?').unwrap_or((target, ""));
            let hdr = |name: &str| {
                head_str.lines().find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
                })
            };
            let content_len: usize = hdr("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let Some(body_end) = header_end.checked_add(content_len) else { continue };
            while buf.len() < body_end {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
            }
            let Some(body) = buf.get(header_end..body_end).map(<[u8]>::to_vec) else { continue };
            let resp = match (method, path) {
                ("GET", "/v2/keys") => {
                    let j = json!({ "data": { "recipient": rec_srv, "signing_key": pub_srv, "next_seq": 2, "prev_signing_key": pub_srv } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                }
                ("GET", "/v2/sync/serverbox/log") => {
                    let after: i64 = query.split('&').find_map(|kv| kv.strip_prefix("after=")?.parse().ok()).unwrap_or(0);
                    let b = batches_srv.lock().unwrap();
                    let head = b.len() as i64;
                    let items: Vec<Value> = b
                        .iter()
                        .filter(|(seq, _, _, _)| *seq > after)
                        .map(|(seq, idem, bytes, sig)| {
                            let mut m = json!({
                                "seq": seq,
                                "size": bytes.len(),
                                "digest": blake3::hash(bytes).to_hex().to_string(),
                                "body": b64(bytes),
                                "idempotency_key": idem,
                            });
                            if let Some((signer, pk, s)) = sig {
                                m["signer"] = json!(signer);
                                m["signing_key"] = json!(pk);
                                m["signature"] = json!(s);
                            }
                            m
                        })
                        .collect();
                    let j = json!({ "code": 0, "data": { "log": log_id, "batches": items, "head": head, "snapshot_seq": 0, "more": false } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                }
                ("POST", "/v2/sync/serverbox/log") => {
                    let idem = hdr("idempotency-key").unwrap_or_default();
                    let sig = hdr("x-signature").map(|s| ("u1".into(), pub_srv.clone(), s));
                    let mut b = batches_srv.lock().unwrap();
                    let seq = b.len() as i64 + 1;
                    b.push((seq, idem, body, sig));
                    let j = json!({ "code": 0, "data": { "log": log_id, "seq": seq, "live": { "batches": seq, "bytes": 100 }, "compact": false } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                }
                ("PUT", "/v2/sync/serverbox/snapshot") => {
                    let seq: i64 = query.split('&').find_map(|kv| kv.strip_prefix("seq=")?.parse().ok()).unwrap_or(0);
                    *snap_srv.lock().unwrap() = Some((seq, body));
                    b"HTTP/1.1 204 No Content\r\nETag: \"snap-3\"\r\nSync-Log: 6f1c\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
                }
                _ => b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec(),
            };
            let _ = stream.write_all(&resp).await;
        }
    });

    let base = format!("http://{addr}");
    let http = Arc::new(fl_lkc::Client::with(&format!("{base}/auth/v1/"), "app", &base).unwrap());
    let stored = fl_lkc::Stored { access: "tok".into(), refresh: Some("ref".into()), expires_at: now_ms() + 3_600_000, refreshing: false };
    let session = Arc::new(fl_lkc::Session::restore(http, MemSessionStore, Some(stored)).await);
    let sync_client = Arc::new(fl_lkc::sync::SyncClient::new(session, "serverbox"));
    sync_client.set_personal(Some(auth));

    dev.host.edit("servers", "local_edit", Some(json!("mine")));
    let log_sync = LogSync::new(dev.host.clone(), Arc::new(LkcLog::new(sync_client, "u1".into()).unwrap()), sync_key.clone());

    // Normal pull MUST stay strictly fail-closed on the tampered batch in seq 1.
    assert!(matches!(log_sync.pull().await, Err(Error::Untrusted(_))));
    assert_eq!(dev.host.value("servers", "poison"), None);
    assert_eq!(dev.host.value("servers", "good_inline"), None);

    // Compact recovers valid signed seq 2 in the SAME page while rejecting seq 1.
    log_sync.compact().await.unwrap();
    assert_eq!(dev.host.value("servers", "poison"), None, "forged seq 1 must remain rejected");
    assert_eq!(dev.host.value("servers", "good_inline"), Some(json!("recovered")), "valid signed seq 2 in same page must be recovered");
    assert_eq!(dev.host.value("servers", "local_edit"), Some(json!("mine")));
    assert!(!dev.host.lock().warnings.is_empty(), "recovery must warn about skipped seq 1");

    // Watermark floor was set from verified seq 2 (not rejected seq 1).
    let saved: Value = serde_json::from_str(&keeper.saved.lock().unwrap()).unwrap();
    assert_eq!(saved["signed_log_ids"]["serverbox"], log_id);
    assert_eq!(saved["signed_log_from"]["serverbox"], 2);

    // Superseding snapshot at seq 3 contains `good_inline` + `local_edit`, not `poison`.
    let (snap_seq, snap_bytes) = stored_snap.lock().unwrap().clone().expect("superseding snapshot written");
    assert_eq!(snap_seq, 3);
    let plain = sync_key.open(&snap_bytes).unwrap();
    let (ops, _) = crate::engine::parse(&plain).unwrap();
    assert!(ops.iter().any(|op| op.id == "good_inline"));
    assert!(ops.iter().any(|op| op.id == "local_edit"));
    assert!(!ops.iter().any(|op| op.id == "poison"));

    server.abort();
}

#[tokio::test]
async fn lkc_recovery_skips_rejected_snapshot_and_recovers_subsequent_signed_batches() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let account_key = fl_lkc::team::identity::AccountKey::generate("u1");
    let pub_key = account_key.signing_public();
    let rec = account_key.recipient();
    let log_id = "6f1c";

    let key_file = Arc::new(MemKeyFile::default());
    let dev = Device::new("pw");
    let sync_key = dev.key(&key_file).await.unwrap();
    let keeper = ToggleKeeper::new(false);
    // Device already saw a signed snapshot previously, so an unsigned snapshot is Untrusted.
    let init_versions = fl_lkc::personal::PersonalVersions::from_json(r#"{"v":2,"signed_snapshots":["serverbox"]}"#).unwrap();
    let auth = Arc::new(fl_lkc::personal::PersonalAuth::new(account_key.clone(), init_versions, keeper.clone()));

    let poison_snap_op = Op {
        c: "servers".into(),
        id: "poison_snap".into(),
        h: dev.host.clock.lock().unwrap().tick(now_ms() as u64),
        d: Some(json!("stripped-snap")),
    };
    let poison_snap_body = sync_key
        .seal(&crate::engine::encode(&[poison_snap_op], serde_json::Map::new()).unwrap())
        .unwrap();

    let after_op = Op {
        c: "servers".into(),
        id: "after_snap".into(),
        h: dev.host.clock.lock().unwrap().tick(now_ms() as u64),
        d: Some(json!("valid-after-rejected-snap")),
    };
    let after_body = sync_key.seal(&crate::engine::encode(&[after_op], serde_json::Map::new()).unwrap()).unwrap();
    let after_idem = "idem-after-snap-0002";
    let after_sig = auth.sign_batch("serverbox", after_idem, &after_body).await.signature;

    type StoredBatch = (i64, String, Vec<u8>, Option<(String, String, String)>);
    let batches: Arc<Mutex<Vec<StoredBatch>>> = Arc::new(Mutex::new(vec![(
        2,
        after_idem.into(),
        after_body,
        Some(("u1".into(), pub_key.clone(), after_sig)),
    )]));
    type StoredSnap = (i64, Vec<u8>);
    let written_snap: Arc<Mutex<Option<StoredSnap>>> = Arc::new(Mutex::new(None));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let batches_srv = batches.clone();
    let written_snap_srv = written_snap.clone();
    let pub_srv = pub_key.clone();
    let rec_srv = rec.clone();
    let server = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = Vec::new();
            let mut tmp = [0u8; 4096];
            let header_end = loop {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break None,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break Some(pos + 4);
                }
            };
            let Some(header_end) = header_end else { continue };
            let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
            let mut parts = head_str.lines().next().unwrap_or("").split_whitespace();
            let method = parts.next().unwrap_or("");
            let target = parts.next().unwrap_or("");
            let (path, query) = target.split_once('?').unwrap_or((target, ""));
            let hdr = |name: &str| {
                head_str.lines().find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
                })
            };
            let content_len: usize = hdr("content-length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let Some(body_end) = header_end.checked_add(content_len) else { continue };
            while buf.len() < body_end {
                let n = match stream.read(&mut tmp).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&tmp[..n]);
            }
            let Some(body) = buf.get(header_end..body_end).map(<[u8]>::to_vec) else { continue };
            let resp = match (method, path) {
                ("GET", "/v2/keys") => {
                    let j = json!({ "data": { "recipient": rec_srv, "signing_key": pub_srv, "next_seq": 2, "prev_signing_key": pub_srv } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                }
                ("GET", "/v2/sync/serverbox/log") => {
                    let after: i64 = query.split('&').find_map(|kv| kv.strip_prefix("after=")?.parse().ok()).unwrap_or(0);
                    if after == 0 {
                        b"HTTP/1.1 410 Gone\r\nSync-Log: 6f1c\r\nSync-Snapshot-Seq: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
                    } else {
                        let b = batches_srv.lock().unwrap();
                        let head = b.last().map_or(1, |(s, _, _, _)| *s);
                        let items: Vec<Value> = b
                            .iter()
                            .filter(|(seq, _, _, _)| *seq > after)
                            .map(|(seq, idem, bytes, sig)| {
                                let mut m = json!({
                                    "seq": seq,
                                    "size": bytes.len(),
                                    "digest": blake3::hash(bytes).to_hex().to_string(),
                                    "body": b64(bytes),
                                    "idempotency_key": idem,
                                });
                                if let Some((signer, pk, s)) = sig {
                                    m["signer"] = json!(signer);
                                    m["signing_key"] = json!(pk);
                                    m["signature"] = json!(s);
                                }
                                m
                            })
                            .collect();
                        let j = json!({ "code": 0, "data": { "log": log_id, "batches": items, "head": head, "snapshot_seq": 1, "more": false } }).to_string();
                        format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                    }
                }
                ("GET", "/v2/sync/serverbox/snapshot") => {
                    // Unsigned snapshot at seq 1 (server stripped signature).
                    let mut out = format!(
                        "HTTP/1.1 200 OK\r\nETag: \"s-unsigned\"\r\nSync-Log: 6f1c\r\nSync-Seq: 1\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        poison_snap_body.len()
                    )
                    .into_bytes();
                    out.extend_from_slice(&poison_snap_body);
                    out
                }
                ("POST", "/v2/sync/serverbox/log") => {
                    let idem = hdr("idempotency-key").unwrap_or_default();
                    let sig = hdr("x-signature").map(|s| ("u1".into(), pub_srv.clone(), s));
                    let mut b = batches_srv.lock().unwrap();
                    let seq = b.last().map_or(2, |(s, _, _, _)| *s + 1);
                    b.push((seq, idem, body, sig));
                    let j = json!({ "code": 0, "data": { "log": log_id, "seq": seq, "live": { "batches": seq, "bytes": 100 }, "compact": false } }).to_string();
                    format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len()).into_bytes()
                }
                ("PUT", "/v2/sync/serverbox/snapshot") => {
                    let seq: i64 = query.split('&').find_map(|kv| kv.strip_prefix("seq=")?.parse().ok()).unwrap_or(0);
                    *written_snap_srv.lock().unwrap() = Some((seq, body));
                    b"HTTP/1.1 204 No Content\r\nETag: \"snap-3\"\r\nSync-Log: 6f1c\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
                }
                _ => b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec(),
            };
            let _ = stream.write_all(&resp).await;
        }
    });

    let base = format!("http://{addr}");
    let http = Arc::new(fl_lkc::Client::with(&format!("{base}/auth/v1/"), "app", &base).unwrap());
    let stored = fl_lkc::Stored { access: "tok".into(), refresh: Some("ref".into()), expires_at: now_ms() + 3_600_000, refreshing: false };
    let session = Arc::new(fl_lkc::Session::restore(http, MemSessionStore, Some(stored)).await);
    let sync_client = Arc::new(fl_lkc::sync::SyncClient::new(session, "serverbox"));
    sync_client.set_personal(Some(auth));

    dev.host.edit("servers", "local", Some(json!("keep")));
    let log_sync = LogSync::new(dev.host.clone(), Arc::new(LkcLog::new(sync_client, "u1".into()).unwrap()), sync_key.clone());

    // Normal pull fails closed on the stripped snapshot.
    assert!(matches!(log_sync.pull().await, Err(Error::Untrusted(_))));
    assert_eq!(dev.host.value("servers", "poison_snap"), None);
    assert_eq!(dev.host.value("servers", "after_snap"), None);

    // Compact skips the rejected snapshot, recovers valid signed batch 2, and supersedes at seq 3.
    log_sync.compact().await.unwrap();
    assert_eq!(dev.host.value("servers", "poison_snap"), None, "rejected snapshot body must never be applied");
    assert_eq!(dev.host.value("servers", "after_snap"), Some(json!("valid-after-rejected-snap")));
    assert_eq!(dev.host.value("servers", "local"), Some(json!("keep")));
    assert!(!dev.host.lock().warnings.is_empty(), "recovery must warn about skipped rejected snapshot");

    let (snap_seq, snap_bytes) = written_snap.lock().unwrap().clone().expect("superseding snapshot written");
    assert_eq!(snap_seq, 3);
    let plain = sync_key.open(&snap_bytes).unwrap();
    let (ops, _) = crate::engine::parse(&plain).unwrap();
    assert!(ops.iter().any(|op| op.id == "after_snap"));
    assert!(ops.iter().any(|op| op.id == "local"));
    assert!(!ops.iter().any(|op| op.id == "poison_snap"));

    server.abort();
}
