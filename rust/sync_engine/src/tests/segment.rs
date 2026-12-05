//! The segment sync over a folder.

use super::*;

#[tokio::test]
async fn devices_converge_on_segments() {
    let (files, file) = (Arc::new(MemFiles::default()), Arc::new(MemKeyFile::default()));
    let (a, b) = (Device::new("pw"), Device::new("pw"));
    for d in [&a, &b] {
        SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*d.host, "dav").await.unwrap();
    }
    a.host.edit("k", "a", Some(json!(1)));
    b.host.edit("k", "b", Some(json!(2)));
    let (sa, sb) = (a.segments(&files, &file).await, b.segments(&files, &file).await);
    sa.sync().await.unwrap();
    sb.sync().await.unwrap();
    sa.sync().await.unwrap();
    let expected = BTreeMap::from([
        (("k".to_string(), "a".to_string()), json!(1)),
        (("k".to_string(), "b".to_string()), json!(2)),
    ]);
    assert_eq!(a.host.values(), expected);
    assert_eq!(b.host.values(), expected);
    assert!(files.names().iter().any(|n| n.starts_with("seg-")));
}

#[tokio::test]
async fn a_gap_is_read_from_a_snapshot_and_covered_segments_go() {
    let (files, file) = (Arc::new(MemFiles::default()), Arc::new(MemKeyFile::default()));
    let a = Device::new("pw");
    SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*a.host, "dav").await.unwrap();
    let sa = a.segments(&files, &file).await;
    for i in 0..(crate::segment::COMPACT_EVERY + 2) {
        a.host.edit("k", &format!("r{i}"), Some(json!(i)));
        sa.sync().await.unwrap();
    }
    let mine = format!("{:016x}", a.host.device);
    assert!(files.names().contains(&format!("snap-{mine}.age")));
    // Segments the snapshot covers go: b reads them from it.
    assert!(!files.names().contains(&format!("seg-{mine}-1.age")), "collected");
    assert!(files.names().iter().any(|n| n.starts_with(&format!("seg-{mine}-"))), "a later one stays");
    let b = Device::new("pw");
    SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*b.host, "dav").await.unwrap();
    b.segments(&files, &file).await.sync().await.unwrap();
    assert_eq!(a.host.values(), b.host.values());
}

#[tokio::test]
async fn a_blob_that_has_not_arrived_is_waited_for() {
    let (files, file) = (Arc::new(MemFiles::default()), Arc::new(MemKeyFile::default()));
    let (a, b) = (Device::new("pw"), Device::new("pw"));
    for d in [&a, &b] {
        SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*d.host, "dav").await.unwrap();
    }
    let big = "y".repeat(200 << 10);
    a.host.edit("font", "f1", Some(json!(big)));
    a.segments(&files, &file).await.sync().await.unwrap();
    // The folder has the segment, not yet the blob it names.
    let blob = files.names().into_iter().find(|n| n.starts_with("op-")).unwrap();
    let held = files.files.lock().unwrap().remove(&blob).unwrap();
    let sb = b.segments(&files, &file).await;
    sb.sync().await.unwrap();
    assert_eq!(b.host.value("font", "f1"), None);
    files.files.lock().unwrap().insert(blob, held);
    sb.sync().await.unwrap();
    assert_eq!(b.host.value("font", "f1"), Some(json!(big)));
}

#[tokio::test]
async fn a_blob_its_device_removed_is_not_waited_for() {
    let (files, file) = (Arc::new(MemFiles::default()), Arc::new(MemKeyFile::default()));
    let (a, b) = (Device::new("pw"), Device::new("pw"));
    for d in [&a, &b] {
        SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*d.host, "dav").await.unwrap();
    }
    let sa = a.segments(&files, &file).await;
    a.host.edit("font", "f1", Some(json!("x".repeat(200 << 10))));
    sa.sync().await.unwrap();
    // Replaced, and a's snapshot written past it: the old blob goes.
    a.host.edit("font", "f1", Some(json!("new")));
    for i in 0..crate::segment::COMPACT_EVERY - 1 {
        a.host.edit("k", &format!("r{i}"), Some(json!(i)));
        sa.sync().await.unwrap();
    }
    // b meets the gone blob in segment 1 itself, the snapshot past it there.
    let mine = format!("{:016x}", a.host.device);
    assert!(files.names().contains(&format!("seg-{mine}-1.age")));
    assert!(files.names().contains(&format!("snap-{mine}.age")));
    let blob = files.names().into_iter().find(|n| n.starts_with("op-")).unwrap();
    files.delete_blob(blob).await.unwrap();
    b.segments(&files, &file).await.sync().await.unwrap();
    assert_eq!(b.host.value("font", "f1"), Some(json!("new")));
    assert_eq!(a.host.values(), b.host.values());
}

#[tokio::test]
async fn segment_compact_closes_gap_after_remote_reset() {
    let (files, file) = (Arc::new(MemFiles::default()), Arc::new(MemKeyFile::default()));
    let a = Device::new("old-pw");
    SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*a.host, "dav").await.unwrap();
    let sa = a.segments(&files, &file).await;
    // Advance seg.n past 1 (below COMPACT_EVERY).
    for i in 1..=3 {
        a.host.edit("k", &format!("r{i}"), Some(json!(i)));
        sa.sync().await.unwrap();
    }

    // Simulate remote reset: wipe folder & key, keep device A's local data,
    // forget segment state (seg.n stays 3), switch to new password and compact.
    files.files.lock().unwrap().clear();
    *file.file.lock().unwrap() = None;
    a.ring.forget("account").await.unwrap();
    a.secrets.kept.lock().unwrap().clear();
    *a.secrets.password.lock().unwrap() = Some("new-pw".into());
    SegmentSync::<MemHost, MemFiles, SyncKey>::forget(&*a.host).await.unwrap();

    let sa2 = a.segments(&files, &file).await;
    sa2.compact().await.unwrap();

    // A fresh device joining from cursor 0 reads device A's snapshot + future
    // edits cleanly with no segment gap.
    let b = Device::new("new-pw");
    SegmentSync::<MemHost, MemFiles, SyncKey>::bind(&*b.host, "dav").await.unwrap();
    let sb = b.segments(&files, &file).await;
    sb.sync().await.unwrap();
    assert_eq!(b.host.values(), a.host.values());

    a.host.edit("k", "after", Some(json!("ok")));
    sa2.sync().await.unwrap();
    sb.sync().await.unwrap();
    assert_eq!(b.host.value("k", "after"), Some(json!("ok")));
}
