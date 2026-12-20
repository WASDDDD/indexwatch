//! C FFI for the iOS app shell (and the iOS CLI app).
//!
//! - `iw_run` runs the CLI argument vector in-process and returns `{code,stdout,stderr}`.
//! - `iw_parse` returns the parsed snapshot, plus raw scalar fields, as JSON.
//! - `iw_alerts` returns the spec alert list (using an optional previous state JSON).
//! - `iw_pipeline` returns the SpotlightKnowledge pipeline / knowledge panel as JSON.
//! - `iw_version` returns the crate version.

use crate::{alerts, load_pipeline, load_state, raw_fields, read_plist, run_cli, snapshot_from_value, unix_now, PIPE_PATH, KNOW_PATH};
use serde_json::{json, Value as J};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;
use std::ptr;

fn to_c(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

fn env_path_or(var: &str, default: &str) -> String {
    match std::env::var(var) {
        Ok(v) if !v.is_empty() => v,
        _ => default.to_string(),
    }
}

/// Run the CLI in-process. Returns JSON `{"code":i32,"stdout":str,"stderr":str}`.
/// Free the result with `iw_free`.
///
/// # Safety
/// `argv_json` must be a valid NUL-terminated UTF-8 string (JSON array of strings).
#[no_mangle]
pub unsafe extern "C" fn iw_run(argv_json: *const c_char) -> *mut c_char {
    if argv_json.is_null() {
        return ptr::null_mut();
    }
    let input = CStr::from_ptr(argv_json).to_string_lossy();
    let argv: Vec<String> = serde_json::from_str::<Vec<String>>(&input).unwrap_or_default();
    let outcome = run_cli(&argv);
    to_c(json!({"code": outcome.code, "stdout": outcome.stdout, "stderr": outcome.stderr}).to_string())
}

/// Parse a heartbeat plist. Returns JSON:
/// `{ok, error, snapshot:{...}, raw_numbers:{...}, raw_texts:{...}}`.
///
/// # Safety
/// `plist_path` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn iw_parse(plist_path: *const c_char) -> *mut c_char {
    if plist_path.is_null() {
        return to_c(json!({"ok": false, "error": "null path"}).to_string());
    }
    let path = CStr::from_ptr(plist_path).to_string_lossy().to_string();
    let out = match read_plist(Path::new(&path)) {
        Ok((value, _)) => match snapshot_from_value(&value) {
            Some(snap) => {
                let (numbers, texts) = raw_fields(&value);
                json!({
                    "ok": true,
                    "error": "",
                    "snapshot": snap,
                    "raw_numbers": numbers,
                    "raw_texts": texts,
                })
            }
            None => json!({"ok": false, "error": "plist 根不是字典"}),
        },
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    };
    to_c(out.to_string())
}

/// Spec alert list as JSON `[["CRIT","msg","fix"], ...]`.
/// `prev_state_path` may be null/empty for no previous snapshot.
/// `now_unix` <= 0 means use the current time.
///
/// # Safety
/// String pointers must be valid NUL-terminated UTF-8 or null.
#[no_mangle]
pub unsafe extern "C" fn iw_alerts(
    plist_path: *const c_char,
    prev_state_path: *const c_char,
    now_unix: f64,
) -> *mut c_char {
    if plist_path.is_null() {
        return to_c("[]".to_string());
    }
    let path = CStr::from_ptr(plist_path).to_string_lossy().to_string();
    let prev_path = if prev_state_path.is_null() {
        String::new()
    } else {
        CStr::from_ptr(prev_state_path).to_string_lossy().to_string()
    };
    let now = if now_unix > 0.0 { now_unix } else { unix_now() };
    let out: J = match read_plist(Path::new(&path)) {
        Ok((value, mtime)) => {
            let mtime_f = mtime
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs_f64())
                .unwrap_or(0.0);
            match snapshot_from_value(&value) {
                Some(snap) => {
                    let prev = if prev_path.is_empty() { None } else { load_state(&prev_path) };
                    let list = alerts(&snap, prev.as_ref(), Some(mtime_f), now);
                    J::Array(
                        list.iter()
                            .map(|a| json!([a.level, a.msg.as_str(), a.fix.as_str()]))
                            .collect(),
                    )
                }
                None => J::Array(vec![]),
            }
        }
        Err(_) => J::Array(vec![]),
    };
    to_c(out.to_string())
}

/// Pipeline / knowledge panel as JSON object (see `load_pipeline`).
///
/// # Safety
/// Safe to call from any thread.
#[no_mangle]
pub extern "C" fn iw_pipeline() -> *mut c_char {
    let pipe = env_path_or("INDEXWATCH_PIPELINE_PLIST", PIPE_PATH);
    let know = env_path_or("INDEXWATCH_KNOWLEDGE_PLIST", KNOW_PATH);
    let p = load_pipeline(Path::new(&pipe), Path::new(&know));
    to_c(serde_json::to_string(&p).unwrap_or_else(|_| "{}".to_string()))
}

/// Free a string returned by any function in this module.
///
/// # Safety
/// `p` must be null or a pointer returned by this library.
#[no_mangle]
pub unsafe extern "C" fn iw_free(p: *mut c_char) {
    if !p.is_null() {
        drop(CString::from_raw(p));
    }
}

/// Crate version as a C string, free with `iw_free`.
#[no_mangle]
pub extern "C" fn iw_version() -> *mut c_char {
    to_c(env!("CARGO_PKG_VERSION").to_string())
}


// ---------------------------------------------------------------------------
// extra: history, directory scan, plist dump, text, zip
// ---------------------------------------------------------------------------

use crate::extra;

unsafe fn c_to_string(p: *const c_char) -> String {
    if p.is_null() { String::new() } else { CStr::from_ptr(p).to_string_lossy().to_string() }
}

/// Append the current heartbeat to a JSONL history file.
///
/// # Safety
/// Pointers must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn iw_history_record(plist_path: *const c_char, jsonl_path: *const c_char) -> *mut c_char {
    to_c(extra::history_record(&c_to_string(plist_path), &c_to_string(jsonl_path)).to_string())
}

/// Summary of a JSONL history file: `{ok, rows, first, last}`.
///
/// # Safety
/// Pointer must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn iw_history_info(jsonl_path: *const c_char) -> *mut c_char {
    to_c(extra::history_info(&c_to_string(jsonl_path)).to_string())
}

/// Export a JSONL history file to CSV (header row + one row per sample).
///
/// # Safety
/// Pointers must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn iw_history_export_csv(jsonl_path: *const c_char, csv_path: *const c_char) -> *mut c_char {
    to_c(extra::history_export_csv(&c_to_string(jsonl_path), &c_to_string(csv_path)).to_string())
}

/// Remove the JSONL history file.
///
/// # Safety
/// Pointer must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn iw_history_clear(jsonl_path: *const c_char) -> *mut c_char {
    to_c(extra::history_clear(&c_to_string(jsonl_path)).to_string())
}

/// Top-level entries of a directory with recursive sizes.
/// `prev_path` may be null; when given it holds the previous scan summary for the delta.
///
/// # Safety
/// String pointers must be valid NUL-terminated UTF-8 or null.
#[no_mangle]
pub unsafe extern "C" fn iw_dir_scan(dir: *const c_char, max_depth: i32, max_entries: i32, prev_path: *const c_char) -> *mut c_char {
    let prev = if prev_path.is_null() { None } else { Some(c_to_string(prev_path)) };
    let prev_ref = prev.as_deref().filter(|s| !s.is_empty());
    to_c(extra::dir_scan(&c_to_string(dir), max_depth.max(0), max_entries.max(1) as usize, prev_ref).to_string())
}

/// Flatten a plist into `[key, value]` pairs (dotted paths).
///
/// # Safety
/// Pointer must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn iw_plist_dump(path: *const c_char, max_entries: i32) -> *mut c_char {
    to_c(extra::plist_dump(&c_to_string(path), max_entries.max(1) as usize).to_string())
}

/// Read a text file (UTF-8 lossy) up to max_bytes.
///
/// # Safety
/// Pointer must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn iw_read_text(path: *const c_char, max_bytes: i32) -> *mut c_char {
    to_c(extra::read_text(&c_to_string(path), max_bytes.max(0) as usize).to_string())
}

/// Pack the given files/directories (JSON array of paths) into a zip archive.
///
/// # Safety
/// Pointers must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn iw_zip_pack(paths_json: *const c_char, dest: *const c_char) -> *mut c_char {
    let paths = extra::paths_from_json(&c_to_string(paths_json));
    to_c(extra::zip_pack(&paths, &c_to_string(dest), 2000).to_string())
}
