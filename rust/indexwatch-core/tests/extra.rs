//! Tests for the extra file-level capabilities (history, dir scan, plist dump, text, zip).

use indexwatch_core::extra;
use std::path::PathBuf;

fn fix(name: &str) -> String {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(name).to_string_lossy().to_string()
}

fn tmp(name: &str) -> String {
    let p = std::env::temp_dir().join(format!("iw-extra-{}-{}", std::process::id(), name));
    p.to_string_lossy().to_string()
}

#[test]
fn history_record_and_csv() {
    let jsonl = tmp("history.jsonl");
    let csv = tmp("history.csv");
    let _ = std::fs::remove_file(&jsonl);
    let _ = std::fs::remove_file(&csv);

    let r1 = extra::history_record(&fix("heartbeat.plist"), &jsonl);
    assert_eq!(r1["ok"], true);
    assert_eq!(r1["appended"], true);
    assert_eq!(r1["rows"], 1);
    assert_eq!(r1["row"]["docids"], 458080);
    assert_eq!(r1["row"]["delete_p"], 97);
    assert_eq!(r1["row"]["backlog"], 195074);

    // same heartbeat again: no duplicate row
    let r2 = extra::history_record(&fix("heartbeat.plist"), &jsonl);
    assert_eq!(r2["appended"], false);
    assert_eq!(r2["rows"], 1);

    let info = extra::history_info(&jsonl);
    assert_eq!(info["rows"], 1);
    assert_eq!(info["first"]["docids"], 458080);

    let out = extra::history_export_csv(&jsonl, &csv);
    assert_eq!(out["ok"], true);
    assert_eq!(out["rows"], 1);
    let text = std::fs::read_to_string(&csv).unwrap();
    let mut lines = text.split("\r\n");
    assert!(lines.next().unwrap().starts_with("mtime,report_time,pid,docids,size,files,backlog"));
    let row = lines.next().unwrap();
    assert!(row.contains("458080"));
    assert!(row.contains("195074"));

    let clr = extra::history_clear(&jsonl);
    assert_eq!(clr["ok"], true);
    assert!(!std::path::Path::new(&jsonl).exists());
}

#[test]
fn dir_scan_sizes_and_delta() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures");
    let prev = tmp("scan-prev.json");
    let _ = std::fs::remove_file(&prev);

    let first = extra::dir_scan(dir.to_str().unwrap(), 3, 100, Some(&prev));
    assert_eq!(first["ok"], true);
    let entries = first["entries"].as_array().unwrap();
    assert!(!entries.is_empty());
    // sorted by size descending
    let sizes: Vec<u64> = entries.iter().map(|e| e["size"].as_u64().unwrap()).collect();
    assert!(sizes.windows(2).all(|w| w[0] >= w[1]), "entries not sorted by size");
    let hb = entries.iter().find(|e| e["name"] == "heartbeat.plist").unwrap();
    assert_eq!(hb["is_dir"], false);
    assert!(hb["size"].as_u64().unwrap() > 1000);
    assert_eq!(first["prev"]["exists"], false);

    // second scan sees the stored previous total and reports delta 0
    let second = extra::dir_scan(dir.to_str().unwrap(), 3, 100, Some(&prev));
    assert_eq!(second["prev"]["exists"], true);
    assert_eq!(second["prev"]["delta_bytes"], 0);
    let _ = std::fs::remove_file(&prev);

    // missing directory
    let bad = extra::dir_scan("/nonexistent-dir-iw", 2, 10, None);
    assert_eq!(bad["ok"], false);
}

#[test]
fn plist_dump_and_read_text() {
    let d = extra::plist_dump(&fix("knowledge.plist"), 100);
    assert_eq!(d["ok"], true);
    let entries = d["entries"].as_array().unwrap();
    assert!(entries.iter().any(|e| e[0] == "SpotlightKnowledgeV2.embeddingModelVersion" && e[1] == "12"));
    assert!(entries.iter().any(|e| e[0].as_str().unwrap().contains("embeddingGenCompleteDay#com.apple.mobilenotes")));

    let t = extra::read_text(&fix("knowledge.plist"), 100);
    assert_eq!(t["ok"], true);
    assert_eq!(t["truncated"], true);
    assert!(t["text"].as_str().unwrap().len() <= 100);

    let missing = extra::plist_dump("/nonexistent-iw.plist", 10);
    assert_eq!(missing["ok"], false);
}

#[test]
fn zip_pack_files_and_dir() {
    let zip_path = tmp("pack.zip");
    let _ = std::fs::remove_file(&zip_path);
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures");
    let out = extra::zip_pack(
        &[fix("heartbeat.plist"), dir.to_string_lossy().to_string()],
        &zip_path,
        100,
    );
    assert_eq!(out["ok"], true);
    assert!(out["files"].as_u64().unwrap() >= 4);
    assert!(std::path::Path::new(&zip_path).exists());

    let f = std::fs::File::open(&zip_path).unwrap();
    let mut ar = zip::ZipArchive::new(f).unwrap();
    let names: Vec<String> = (0..ar.len()).map(|i| ar.by_index(i).unwrap().name().to_string()).collect();
    assert!(names.iter().any(|n| n == "heartbeat.plist"), "{:?}", names);
    assert!(names.iter().any(|n| n.starts_with("fixtures/")), "{:?}", names);
    let _ = std::fs::remove_file(&zip_path);
}
