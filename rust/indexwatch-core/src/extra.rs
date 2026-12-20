//! Extra file-level capabilities used by the iOS app: history persistence and CSV
//! export, directory size scans, plist preference dumps, text preview and zip packing.
//! Everything runs inside the Library / Media / Containers scope granted through hotd0g.

use crate::{read_plist, snapshot_from_value};
use indexmap::IndexMap;
use plist::Value;
use serde_json::{json, Map, Value as J};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn mtime_secs(path: &Path) -> i64 {
    fs::metadata(path)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

// ---------------------------------------------------------------------------
// history
// ---------------------------------------------------------------------------

pub const CSV_COLUMNS: [&str; 23] = [
    "mtime", "report_time", "pid", "docids", "size", "files", "backlog", "non_compacted",
    "merge_end", "sync_end", "add_j", "add_p", "add_backlog", "update_j", "update_p",
    "update_backlog", "delete_j", "delete_p", "delete_backlog", "thr_mem", "thr_thermal",
    "last_hb", "prio_docids",
];

/// One history row from the heartbeat plist.
pub fn history_row(plist_path: &str) -> Result<J, String> {
    let (value, mtime) = read_plist(Path::new(plist_path)).map_err(|e| e.to_string())?;
    let s = snapshot_from_value(&value).ok_or_else(|| "plist 根不是字典".to_string())?;
    let c = s.primary();
    let mtime_unix = mtime.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
    Ok(json!({
        "mtime": mtime_unix,
        "report_time": s.report_time,
        "pid": s.pid,
        "docids": c.docids,
        "size": c.size,
        "files": c.files,
        "backlog": c.backlog,
        "non_compacted": c.gen_non_compacted,
        "merge_end": c.merge_end,
        "sync_end": c.sync_end,
        "add_j": c.add.journaled, "add_p": c.add.processed, "add_backlog": c.add.backlog,
        "update_j": c.update.journaled, "update_p": c.update.processed, "update_backlog": c.update.backlog,
        "delete_j": c.delete.journaled, "delete_p": c.delete.processed, "delete_backlog": c.delete.backlog,
        "thr_mem": s.thr_mem, "thr_thermal": s.thr_thermal, "last_hb": s.last_hb,
        "prio_docids": s.priority().docids,
    }))
}

fn read_lines(path: &str) -> Vec<J> {
    let mut rows = Vec::new();
    if let Ok(text) = fs::read_to_string(path) {
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() { continue; }
            if let Ok(v) = serde_json::from_str::<J>(line) { rows.push(v); }
        }
    }
    rows
}

fn row_same(a: &J, b: &J) -> bool {
    const KEYS: [&str; 6] = ["mtime", "pid", "docids", "add_p", "update_p", "delete_p"];
    KEYS.iter().all(|k| a.get(*k) == b.get(*k))
}

/// Append the current heartbeat as a new row to the JSONL history, unless the last row
/// has the same mtime / counters (the heartbeat is rewritten only when something changes).
pub fn history_record(plist_path: &str, jsonl_path: &str) -> J {
    let row = match history_row(plist_path) {
        Ok(r) => r,
        Err(e) => return json!({"ok": false, "error": e}),
    };
    let rows = read_lines(jsonl_path);
    if let Some(last) = rows.last() {
        if row_same(last, &row) {
            return json!({"ok": true, "appended": false, "rows": rows.len(), "row": row});
        }
    }
    let line = format!("{}\n", row);
    let res = OpenOptions::new().create(true).append(true).open(jsonl_path)
        .and_then(|mut f| f.write_all(line.as_bytes()));
    match res {
        Ok(_) => json!({"ok": true, "appended": true, "rows": rows.len() + 1, "row": row}),
        Err(e) => json!({"ok": false, "error": format!("写入历史失败: {}", e)}),
    }
}

pub fn history_info(jsonl_path: &str) -> J {
    let rows = read_lines(jsonl_path);
    json!({
        "ok": true,
        "rows": rows.len(),
        "first": rows.first().cloned().unwrap_or(J::Null),
        "last": rows.last().cloned().unwrap_or(J::Null),
    })
}

fn csv_cell(s: &str) -> String {
    if s.contains(',') || s.contains('"') || s.contains('\n') || s.contains('\r') {
        format!("\"{}\"", s.replace('"', "\"\""))
    } else {
        s.to_string()
    }
}

fn j_cell(v: &J) -> String {
    match v {
        J::String(s) => s.clone(),
        J::Null => String::new(),
        other => other.to_string(),
    }
}

pub fn history_export_csv(jsonl_path: &str, csv_path: &str) -> J {
    let rows = read_lines(jsonl_path);
    if rows.is_empty() {
        return json!({"ok": false, "error": "历史记录为空"});
    }
    let mut out = String::new();
    out.push_str(&CSV_COLUMNS.iter().map(|c| csv_cell(c)).collect::<Vec<_>>().join(","));
    out.push_str("\r\n");
    for r in &rows {
        let cells: Vec<String> = CSV_COLUMNS.iter()
            .map(|c| csv_cell(&j_cell(r.get(*c).unwrap_or(&J::Null))))
            .collect();
        out.push_str(&cells.join(","));
        out.push_str("\r\n");
    }
    match fs::write(csv_path, out.as_bytes()) {
        Ok(_) => json!({"ok": true, "rows": rows.len(), "path": csv_path}),
        Err(e) => json!({"ok": false, "error": format!("写入 CSV 失败: {}", e)}),
    }
}

pub fn history_clear(jsonl_path: &str) -> J {
    match fs::remove_file(jsonl_path) {
        Ok(_) => json!({"ok": true, "removed": true}),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => json!({"ok": true, "removed": false}),
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    }
}

// ---------------------------------------------------------------------------
// directory scan
// ---------------------------------------------------------------------------

fn walk_sizes(dir: &Path, depth_left: i32, budget: &mut usize) -> (u64, u64, u64) {
    if depth_left < 0 || *budget == 0 { return (0, 0, 0); }
    let mut bytes = 0u64;
    let mut files = 0u64;
    let mut dirs = 0u64;
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            if *budget == 0 { break; }
            *budget -= 1;
            let md = match fs::symlink_metadata(e.path()) { Ok(m) => m, Err(_) => continue };
            let ft = md.file_type();
            if ft.is_symlink() { continue; }
            if ft.is_dir() {
                dirs += 1;
                let (b, f, d) = walk_sizes(&e.path(), depth_left - 1, budget);
                bytes += b; files += f; dirs += d;
            } else if ft.is_file() {
                files += 1;
                bytes += md.len();
            }
        }
    }
    (bytes, files, dirs)
}

/// Top-level entries of `dir`, each with recursive size. Sorted by size descending.
/// If `prev_path` is given, the previous scan summary stored there is compared and the
/// current scan replaces it (timestamp-like growth tracking).
pub fn dir_scan(dir: &str, max_depth: i32, max_entries: usize, prev_path: Option<&str>) -> J {
    let rd = match fs::read_dir(dir) {
        Ok(r) => r,
        Err(e) => return json!({"ok": false, "error": format!("无法读取目录: {}", e)}),
    };
    let mut budget: usize = 20000;
    let mut entries: Vec<(u64, J)> = Vec::new();
    let mut total_bytes = 0u64;
    let mut total_files = 0u64;
    let mut total_dirs = 0u64;
    for e in rd.flatten() {
        if entries.len() >= max_entries { break; }
        let path = e.path();
        let md = match fs::symlink_metadata(&path) { Ok(m) => m, Err(_) => continue };
        let ft = md.file_type();
        let name = e.file_name().to_string_lossy().to_string();
        let mtime = mtime_secs(&path);
        let (is_dir, size, files, dirs) = if ft.is_symlink() {
            (false, 0u64, 0u64, 0u64)
        } else if ft.is_dir() {
            let (b, f, d) = walk_sizes(&path, max_depth - 1, &mut budget);
            (true, b, f, d)
        } else {
            (false, md.len(), 1u64, 0u64)
        };
        total_bytes += size; total_files += files; total_dirs += dirs;
        entries.push((size, json!({
            "name": name,
            "path": path.to_string_lossy(),
            "is_dir": is_dir,
            "is_link": ft.is_symlink(),
            "size": size,
            "files": files,
            "dirs": dirs,
            "mtime": mtime,
        })));
    }
    entries.sort_by(|a, b| b.0.cmp(&a.0));
    let list: Vec<J> = entries.into_iter().map(|(_, v)| v).collect();

    let mut prev = J::Null;
    if let Some(pp) = prev_path {
        if let Ok(text) = fs::read_to_string(pp) {
            if let Ok(v) = serde_json::from_str::<J>(&text) {
                let prev_bytes = v.get("total_bytes").and_then(|x| x.as_i64()).unwrap_or(0);
                prev = json!({"exists": true, "total_bytes": prev_bytes, "delta_bytes": total_bytes as i64 - prev_bytes, "time": v.get("time")});
            }
        }
        if prev.is_null() { prev = json!({"exists": false}); }
        let summary = json!({"total_bytes": total_bytes, "files": total_files, "time": now_secs()});
        let _ = fs::write(pp, summary.to_string());
    }

    json!({
        "ok": true,
        "dir": dir,
        "total_bytes": total_bytes,
        "files": total_files,
        "dirs": total_dirs,
        "entries": list,
        "prev": prev,
    })
}

// ---------------------------------------------------------------------------
// plist preference dump, text preview
// ---------------------------------------------------------------------------

fn flatten_value(v: &Value, prefix: &str, out: &mut IndexMap<String, String>, limit: usize) {
    if out.len() >= limit { return; }
    match v {
        Value::Dictionary(d) => {
            for (k, val) in d.iter() {
                let key = if prefix.is_empty() { k.clone() } else { format!("{}.{}", prefix, k) };
                flatten_value(val, &key, out, limit);
                if out.len() >= limit { return; }
            }
        }
        Value::Array(a) => {
            for (i, val) in a.iter().enumerate() {
                if i >= 40 {
                    out.insert(format!("{}[+{}]", prefix, a.len() - 40), "...".into());
                    return;
                }
                flatten_value(val, &format!("{}[{}]", prefix, i), out, limit);
                if out.len() >= limit { return; }
            }
        }
        Value::String(s) => { out.insert(prefix.to_string(), s.clone()); }
        Value::Integer(i) => { out.insert(prefix.to_string(), i.to_string()); }
        Value::Real(f) => { out.insert(prefix.to_string(), format!("{}", f)); }
        Value::Boolean(b) => { out.insert(prefix.to_string(), if *b { "true".into() } else { "false".into() }); }
        Value::Date(d) => { out.insert(prefix.to_string(), format!("{:?}", d)); }
        Value::Data(d) => { out.insert(prefix.to_string(), format!("<{} bytes>", d.len())); }
        _ => {}
    }
}

pub fn plist_dump(path: &str, max_entries: usize) -> J {
    let limit = max_entries.max(1);
    match read_plist(Path::new(path)) {
        Ok((value, _)) => {
            let mut out: IndexMap<String, String> = IndexMap::new();
            let root_name = Path::new(path).file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
            flatten_value(&value, "", &mut out, limit + 1);
            let truncated = out.len() > limit;
            let entries: Vec<J> = out.into_iter().take(limit).map(|(k, v)| json!([k, v])).collect();
            json!({"ok": true, "file": root_name, "entries": entries, "truncated": truncated})
        }
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    }
}

pub fn read_text(path: &str, max_bytes: usize) -> J {
    match fs::read(path) {
        Ok(data) => {
            let size = data.len();
            let truncated = size > max_bytes;
            let slice = if truncated { &data[..max_bytes] } else { &data[..] };
            json!({"ok": true, "size": size, "truncated": truncated,
                   "text": String::from_utf8_lossy(slice).to_string()})
        }
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    }
}

// ---------------------------------------------------------------------------
// zip packing
// ---------------------------------------------------------------------------

fn zip_add_file(zw: &mut zip::ZipWriter<std::fs::File>, path: &Path, name: &str,
                opts: zip::write::SimpleFileOptions, files: &mut usize, bytes: &mut u64) {
    if let Ok(mut f) = std::fs::File::open(path) {
        if zw.start_file(name, opts).is_ok() {
            let n = std::io::copy(&mut f, zw).unwrap_or(0);
            *bytes += n;
            *files += 1;
        }
    }
}

fn zip_add_dir(zw: &mut zip::ZipWriter<std::fs::File>, dir: &Path, prefix: &str,
               opts: zip::write::SimpleFileOptions, files: &mut usize, bytes: &mut u64, budget: &mut usize) {
    if *budget == 0 { return; }
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            if *budget == 0 { break; }
            *budget -= 1;
            let p = e.path();
            let Ok(md) = fs::symlink_metadata(&p) else { continue };
            if md.file_type().is_symlink() { continue; }
            let name = format!("{}/{}", prefix, e.file_name().to_string_lossy());
            if md.is_dir() {
                zip_add_dir(zw, &p, &name, opts, files, bytes, budget);
            } else if md.is_file() {
                zip_add_file(zw, &p, &name, opts, files, bytes);
            }
        }
    }
}

/// Pack the given files and directories into a zip archive. Returns counts.
pub fn zip_pack(paths: &[String], dest: &str, max_files: usize) -> J {
    let file = match std::fs::File::create(dest) {
        Ok(f) => f,
        Err(e) => return json!({"ok": false, "error": format!("无法创建 zip: {}", e)}),
    };
    let mut zw = zip::ZipWriter::new(file);
    let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let mut files = 0usize;
    let mut bytes = 0u64;
    let mut budget = max_files.max(1);
    let mut used: IndexMap<String, usize> = IndexMap::new();
    for p in paths {
        if budget == 0 { break; }
        let path = Path::new(p);
        let base = path.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_else(|| "file".into());
        let md = match fs::symlink_metadata(path) { Ok(m) => m, Err(_) => continue };
        if md.file_type().is_symlink() { continue; }
        if md.is_dir() {
            zip_add_dir(&mut zw, path, &base, opts, &mut files, &mut bytes, &mut budget);
        } else if md.is_file() {
            let n = used.entry(base.clone()).or_insert(0);
            let name = if *n == 0 { base.clone() } else { format!("{}.{}", base, n) };
            *n += 1;
            budget -= 1;
            zip_add_file(&mut zw, path, &name, opts, &mut files, &mut bytes);
        }
    }
    match zw.finish() {
        Ok(_) => json!({"ok": true, "files": files, "bytes": bytes, "path": dest}),
        Err(e) => json!({"ok": false, "error": format!("写入 zip 失败: {}", e)}),
    }
}

/// Convert a list of relative paths into a JSON string array (helper for callers).
pub fn paths_from_json(json_text: &str) -> Vec<String> {
    serde_json::from_str::<Vec<String>>(json_text).unwrap_or_default()
}

#[allow(dead_code)]
fn _unused(_m: Map<String, J>, _p: PathBuf) {}
