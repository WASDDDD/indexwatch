//! indexwatch — Spotlight indexing progress dashboard (read-only CLI).
//!
//! Rust port of the reference `indexwatch.py` described in the hand-off spec
//! "Spotlight 索引进度看板（indexwatch）—— 完整实现方案" (2026-12-20).
//! Every metric name, threshold, alert text and exit code mirrors that spec.
//!
//! Known traps (kept from the spec):
//! 1. The heartbeat plist is not real time. It is rewritten when searchd beats;
//!    observed gaps run from minutes to ~9 hours. `_reportTime` and the file mtime
//!    are both shown.
//! 2. `_reportTime` is local time in `YYYY-MM-DD-HH-MM-SS` form, not ISO 8601.
//! 3. Counters are per-session. After a dirty open or a restart `journaled` goes back
//!    to zero, so a `journaled` decrease means the session reset and Δ is not progress.
//! 4. `processed` can exceed `journaled` (seen on index_priority update), so `pct`
//!    is clamped to 100.
//! 5. Only index_c and index_priority carry journaled/processed; the other index
//!    instances only have `_request` counters.
//! 6. pipeline.plist is a binary plist; it can be parsed as a plist but not as XML text.
//! 7. Read-only: nothing under the device paths is written. Only the state file
//!    (~/.indexwatch_state.json), the optional CSV and stdout are written.

use indexmap::IndexMap;
use plist::{Dictionary, Value};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::path::Path;

pub const HB_PATH: &str =
    "/private/var/mobile/Library/Logs/CrashReporter/DiagnosticLogs/Search/spotlight_heartbeat_last.plist";
pub const PIPE_PATH: &str =
    "/private/var/mobile/Library/Preferences/com.apple.spotlightknowledged.pipeline.plist";
pub const KNOW_PATH: &str =
    "/private/var/mobile/Library/Preferences/com.apple.spotlightknowledge.plist";

pub const INDEXES: [&str; 6] = [
    "index_c",
    "index_priority",
    "index_a",
    "index_b",
    "index_cx",
    "index_mail",
];
pub const OPS: [&str; 3] = ["add", "delete", "update"];

// ---------------------------------------------------------------------------
// Formatting helpers (same output as the Python reference)
// ---------------------------------------------------------------------------

/// `f"{s:,}"` for integers.
pub fn grp(n: i64) -> String {
    let neg = n < 0;
    let digits = n.unsigned_abs().to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3 + 1);
    if neg {
        out.push('-');
    }
    for (i, ch) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

/// `f"{n:+,}"` for integers.
pub fn grp_sign(n: i64) -> String {
    if n < 0 {
        grp(n)
    } else {
        format!("+{}", grp(n))
    }
}

/// `age(s)` from the reference: compact Chinese-friendly duration.
pub fn age(s: i64) -> String {
    if s < 60 {
        format!("{}s", s)
    } else if s < 3600 {
        format!("{}m{}s", s / 60, s % 60)
    } else if s < 86400 {
        format!("{}h{}m", s / 3600, (s % 3600) / 60)
    } else {
        format!("{}d{}h", s / 86400, (s % 86400) / 3600)
    }
}

/// `sz(b)` from the reference: binary units, one decimal.
pub fn sz(b: f64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"];
    let mut v = b;
    for (i, u) in units.iter().enumerate() {
        if v < 1024.0 || i == units.len() - 1 {
            return format!("{:.1}{}", v, u);
        }
        v /= 1024.0;
    }
    unreachable!()
}

/// Parse `_reportTime` ("2026-12-20-09-45-50", local time) into epoch seconds.
/// Kept from the spec: the reference defines this helper even though it does not
/// use it in the default render path.
pub fn parse_report_time(s: &str) -> Option<i64> {
    let bytes = s.as_bytes();
    if bytes.len() != 19 {
        return None;
    }
    let num = |a: usize, b: usize| -> Option<i64> { s.get(a..b)?.parse::<i64>().ok() };
    let (y, mo, d) = (num(0, 4)?, num(5, 7)?, num(8, 10)?);
    let (h, mi, se) = (num(11, 13)?, num(14, 16)?, num(17, 19)?);
    if bytes[4] != b'-' || bytes[7] != b'-' || bytes[10] != b'-' || bytes[13] != b'-' || bytes[16] != b'-' {
        return None;
    }
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || se > 60 {
        return None;
    }
    // Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
    let yy = if mo <= 2 { y - 1 } else { y };
    let era = if yy >= 0 { yy } else { yy - 399 } / 400;
    let yoe = yy - era * 400;
    let mp = (mo + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    Some(days * 86400 + h * 3600 + mi * 60 + se)
}

const WEEKDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

/// Weekday name for Unix epoch date (used only by tests/helpers).
pub fn weekday_name(epoch: i64) -> &'static str {
    // 1970-01-01 was a Thursday (index 4).
    let days = epoch.div_euclid(86400);
    WEEKDAYS[(days + 4).rem_euclid(7) as usize]
}

// ---------------------------------------------------------------------------
// Snapshot model
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct OpCounts {
    #[serde(default)]
    pub request: i64,
    #[serde(default)]
    pub journaled: i64,
    #[serde(default)]
    pub processed: i64,
    #[serde(default)]
    pub backlog: i64,
    #[serde(default)]
    pub pct: Option<f64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct IndexEntry {
    #[serde(default)]
    pub docids: i64,
    #[serde(default)]
    pub size: i64,
    #[serde(default)]
    pub files: i64,
    #[serde(default)]
    pub age: i64,
    #[serde(default)]
    pub gen_compacted: i64,
    #[serde(default)]
    pub gen_non_compacted: i64,
    #[serde(default)]
    pub gen_read_only: i64,
    #[serde(default)]
    pub gen_writeable: i64,
    #[serde(default)]
    pub journal_files: i64,
    #[serde(default)]
    pub merge_level: i64,
    #[serde(default)]
    pub merge_end: i64,
    #[serde(default)]
    pub merge_start: i64,
    #[serde(default)]
    pub vacuum_end: i64,
    #[serde(default)]
    pub sync_end: i64,
    #[serde(default)]
    pub open_clean: i64,
    #[serde(default)]
    pub dirty_open: i64,
    #[serde(default)]
    pub open_dirty_cnt: i64,
    #[serde(default)]
    pub queue_pressure: i64,
    #[serde(default)]
    pub drop: i64,
    #[serde(default)]
    pub add: OpCounts,
    #[serde(default)]
    pub delete: OpCounts,
    #[serde(default)]
    pub update: OpCounts,
    #[serde(default)]
    pub backlog: i64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Snapshot {
    #[serde(default)]
    pub report_time: String,
    #[serde(default)]
    pub pid: Option<i64>,
    #[serde(default)]
    pub process: Option<String>,
    #[serde(default)]
    pub build: Option<String>,
    #[serde(default)]
    pub spotlight: Option<String>,
    #[serde(default)]
    pub locale: Option<String>,
    #[serde(default)]
    pub index_age: i64,
    #[serde(default)]
    pub last_hb: i64,
    #[serde(default)]
    pub launch1: i64,
    #[serde(default)]
    pub launch2: i64,
    #[serde(default)]
    pub launch3: i64,
    #[serde(default)]
    pub sw_update: i64,
    #[serde(default)]
    pub thr_mem: i64,
    #[serde(default)]
    pub thr_thermal: i64,
    #[serde(default)]
    pub thr_mem_cnt: i64,
    #[serde(default)]
    pub thr_thermal_cnt: i64,
    #[serde(default)]
    pub fs_free: i64,
    #[serde(default)]
    pub fs_total: i64,
    #[serde(default)]
    pub ram_gb: i64,
    #[serde(default)]
    pub idx: IndexMap<String, IndexEntry>,
}

impl IndexEntry {
    pub fn op(&self, op: &str) -> &OpCounts {
        match op {
            "delete" => &self.delete,
            "update" => &self.update,
            _ => &self.add,
        }
    }
}

impl Snapshot {
    pub fn primary(&self) -> &IndexEntry {
        static ZERO: std::sync::OnceLock<IndexEntry> = std::sync::OnceLock::new();
        self.idx
            .get("index_c")
            .unwrap_or_else(|| ZERO.get_or_init(IndexEntry::default))
    }

    pub fn priority(&self) -> &IndexEntry {
        static ZERO: std::sync::OnceLock<IndexEntry> = std::sync::OnceLock::new();
        self.idx
            .get("index_priority")
            .unwrap_or_else(|| ZERO.get_or_init(IndexEntry::default))
    }
}

// ---------------------------------------------------------------------------
// plist helpers
// ---------------------------------------------------------------------------

fn num_of(v: &Value) -> Option<i64> {
    match v {
        Value::Integer(i) => i.as_signed().or_else(|| i.as_unsigned().map(|u| u as i64)),
        Value::Real(f) => Some(*f as i64),
        // Python's bool is a subclass of int, so plist <true/> behaves like 1.
        Value::Boolean(b) => Some(if *b { 1 } else { 0 }),
        _ => None,
    }
}

/// `N(d, k, dv)`: numeric fields only, anything else falls back to the default.
pub fn n(d: &Dictionary, k: &str, dv: i64) -> i64 {
    d.get(k).and_then(num_of).unwrap_or(dv)
}

fn n_opt(d: &Dictionary, k: &str) -> Option<i64> {
    d.get(k).and_then(num_of)
}

fn str_value(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Integer(i) => Some(i.to_string()),
        Value::Real(f) => Some(f.to_string()),
        Value::Boolean(b) => Some(if *b { "True".into() } else { "False".into() }),
        _ => None,
    }
}

fn s_opt(d: &Dictionary, k: &str) -> Option<String> {
    d.get(k).and_then(str_value)
}

fn get_dict<'a>(v: &'a Value, k: &str) -> Option<&'a Dictionary> {
    v.as_dictionary().and_then(|d| d.get(k)).and_then(|v| v.as_dictionary())
}

/// Load a plist from disk; returns plist::Error wrapped as io error text on failure.
pub fn read_plist(path: &Path) -> Result<(Value, std::time::SystemTime), PlistReadError> {
    let meta = std::fs::metadata(path).map_err(PlistReadError::from_io)?;
    let bytes = std::fs::read(path).map_err(PlistReadError::from_io)?;
    let value = Value::from_reader(std::io::Cursor::new(bytes)).map_err(|e| PlistReadError::Parse(e.to_string()))?;
    Ok((value, meta.modified().unwrap_or(std::time::UNIX_EPOCH)))
}

#[derive(Debug)]
pub enum PlistReadError {
    NotFound(String),
    Permission(String),
    Other(String),
    Parse(String),
}

impl PlistReadError {
    fn from_io(e: std::io::Error) -> Self {
        match e.kind() {
            std::io::ErrorKind::NotFound => PlistReadError::NotFound(e.to_string()),
            std::io::ErrorKind::PermissionDenied => PlistReadError::Permission(e.to_string()),
            _ => PlistReadError::Other(e.to_string()),
        }
    }
}

impl std::fmt::Display for PlistReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PlistReadError::NotFound(m) => write!(f, "NotFound: {}", m),
            PlistReadError::Permission(m) => write!(f, "Permission: {}", m),
            PlistReadError::Other(m) => write!(f, "IO: {}", m),
            PlistReadError::Parse(m) => write!(f, "Parse: {}", m),
        }
    }
}

// ---------------------------------------------------------------------------
// snapshot()
// ---------------------------------------------------------------------------

pub fn snapshot_from_value(v: &Value) -> Option<Snapshot> {
    let d = v.as_dictionary()?;
    let report_time = match d.get("_reportTime") {
        Some(Value::String(s)) => s.clone(),
        Some(other) => str_value(other).unwrap_or_else(|| "?".to_string()),
        None => "?".to_string(),
    };
    let mut s = Snapshot {
        report_time,
        pid: n_opt(d, "_reportPID"),
        process: s_opt(d, "_reportProcessName"),
        build: s_opt(d, "version_build"),
        spotlight: s_opt(d, "version_spotlight"),
        locale: s_opt(d, "config_locale"),
        index_age: n(d, "age_corespotlight_index", 0),
        last_hb: n(d, "time_since_last_heartbeat", 0),
        launch1: n(d, "time_since_launch_1", 0),
        launch2: n(d, "time_since_launch_2", 0),
        launch3: n(d, "time_since_launch_3", 0),
        sw_update: n(d, "time_since_software_update", 0),
        thr_mem: n(d, "duration_memory_throttle_seconds", 0),
        thr_thermal: n(d, "duration_thermal_throttle_seconds", 0),
        thr_mem_cnt: n(d, "count_memory_throttle", 0),
        thr_thermal_cnt: n(d, "count_thermal_throttle", 0),
        fs_free: n(d, "system_fs_free_space_bytes", 0),
        fs_total: n(d, "system_fs_total_space_bytes", 0),
        ram_gb: n(d, "system_total_ram_gb", 0),
        idx: IndexMap::new(),
    };

    for p in INDEXES {
        let age_key = format!("{}_age", p);
        let docids_key = format!("{}_num_docids", p);
        if !d.contains_key(&age_key) && !d.contains_key(&docids_key) {
            continue;
        }
        let k = |name: &str| -> String { format!("{}_{}", p, name) };
        let mut e = IndexEntry {
            docids: n(d, &k("num_docids"), 0),
            size: n(d, &k("size_bytes"), 0),
            files: n(d, &k("num_file"), 0),
            age: n(d, &k("age"), 0),
            gen_compacted: n(d, &k("num_index_gen_compacted"), 0),
            gen_non_compacted: n(d, &k("num_index_gen_non_compacted"), 0),
            gen_read_only: n(d, &k("num_index_gen_read_only"), 0),
            gen_writeable: n(d, &k("num_index_gen_writeable"), 0),
            journal_files: n(d, &k("num_journal_file"), 0),
            merge_level: n(d, &k("max_index_gen_merge_level"), 0),
            merge_end: n(d, &k("time_since_merge_end"), 0),
            merge_start: n(d, &k("time_since_merge_start"), 0),
            vacuum_end: n(d, &k("time_since_merge_vacuum_end"), 0),
            sync_end: n(d, &k("time_since_sync_end"), 0),
            open_clean: n(d, &k("time_since_last_open_clean"), 0),
            dirty_open: n(d, &k("time_since_last_open_dirty"), 0),
            open_dirty_cnt: n(d, &k("count_open_dirty"), 0),
            queue_pressure: n(d, &k("count_queue_pressure"), 0),
            drop: n(d, &k("count_drop"), 0),
            ..Default::default()
        };
        for op in OPS {
            let rq = n(d, &k(&format!("count_{}_request", op)), 0);
            let jr = n(d, &k(&format!("count_{}_journaled", op)), 0);
            let pr = n(d, &k(&format!("count_{}_processed", op)), 0);
            let pct = if jr != 0 {
                Some(100.0_f64.min(100.0 * (pr as f64) / (jr as f64)))
            } else {
                None
            };
            let backlog = if jr != 0 { (jr - pr).max(0) } else { 0 };
            let counts = OpCounts { request: rq, journaled: jr, processed: pr, backlog, pct };
            match op {
                "add" => e.add = counts,
                "delete" => e.delete = counts,
                _ => e.update = counts,
            }
        }
        e.backlog = e.add.backlog + e.delete.backlog + e.update.backlog;
        s.idx.insert(p.to_string(), e);
    }
    Some(s)
}

pub fn snapshot_from_file(path: &Path) -> Result<Snapshot, PlistReadError> {
    let (value, _) = read_plist(path)?;
    snapshot_from_value(&value).ok_or_else(|| PlistReadError::Parse("root is not a dictionary".into()))
}

/// Flattened raw scalar fields of the heartbeat plist (numbers and strings),
/// used by the iOS app for the "other raw fields" display and header metadata.
pub fn raw_fields(v: &Value) -> (IndexMap<String, i64>, IndexMap<String, String>) {
    let mut numbers: IndexMap<String, i64> = IndexMap::new();
    let mut texts: IndexMap<String, String> = IndexMap::new();
    if let Some(d) = v.as_dictionary() {
        for (k, val) in d.iter() {
            match val {
                Value::Integer(_) | Value::Real(_) | Value::Boolean(_) => {
                    if let Some(n) = num_of(val) {
                        numbers.insert(k.clone(), n);
                    }
                }
                Value::String(st) => {
                    texts.insert(k.clone(), st.clone());
                }
                _ => {}
            }
        }
    }
    (numbers, texts)
}

// ---------------------------------------------------------------------------
// pipeline / knowledge
// ---------------------------------------------------------------------------

/// Result of the optional pipeline panels. Keys and their order mirror the
/// Python reference (a plain dict), so this is an ordered JSON map.
pub type Pipeline = IndexMap<String, serde_json::Value>;

fn py_repr_error(e: &dyn std::fmt::Display, kind: &str) -> String {
    format!("{}({})", kind, e)
}

/// Reproduce Python's `{'a': 1, 'b': 2}` dict repr for a string→int map.
pub fn py_dict_repr(map: &IndexMap<String, i64>) -> String {
    let mut out = String::from("{");
    for (i, (k, v)) in map.iter().enumerate() {
        if i > 0 {
            out.push_str(", ");
        }
        out.push('\'');
        out.push_str(k);
        out.push_str("': ");
        out.push_str(&v.to_string());
    }
    out.push('}');
    out
}

fn value_to_i64(v: &Value) -> Option<i64> {
    num_of(v)
}

pub fn load_pipeline(pipe_path: &Path, know_path: &Path) -> Pipeline {
    let mut out: Pipeline = IndexMap::new();

    // pipeline:Embedding from the binary plist (and the default panel)
    match std::fs::read(pipe_path).map_err(|e| e).and_then(|bytes| {
        Value::from_reader(std::io::Cursor::new(bytes)).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
    }) {
        Ok(pv) => {
            let empty = Dictionary::new();
            let emb: &Dictionary = pv
                .as_dictionary()
                .and_then(|d| d.get("SKDUserDefaultsRoot"))
                .and_then(|v| v.as_dictionary())
                .and_then(|d| d.get("SKDUserDefaultsMap"))
                .and_then(|v| v.as_dictionary())
                .and_then(|d| d.get("pipeline:Embedding"))
                .and_then(|v| v.as_dictionary())
                .unwrap_or(&empty);

            let to_json = |v: Option<&Value>| -> serde_json::Value {
                match v {
                    None => serde_json::Value::Null,
                    Some(Value::String(s)) => serde_json::Value::String(s.clone()),
                    Some(Value::Integer(i)) => json!(i.as_signed().unwrap_or(0)),
                    Some(Value::Real(f)) => json!(f),
                    Some(Value::Boolean(b)) => json!(b),
                    Some(Value::Array(a)) => serde_json::Value::Array(
                        a.iter()
                            .map(|x| match x {
                                Value::String(s) => serde_json::Value::String(s.clone()),
                                Value::Integer(i) => json!(i),
                                Value::Real(f) => json!(f),
                                Value::Boolean(b) => json!(b),
                                _ => serde_json::Value::Null,
                            })
                            .collect(),
                    ),
                    Some(_) => serde_json::Value::Null,
                }
            };

            out.insert("enabled".into(), to_json(emb.get("enabledDate")));
            out.insert("no_result".into(), to_json(emb.get("completedProcessingNoResultCount")));
            out.insert(
                "awaiting_bundles".into(),
                match emb.get("awaitingRedonationBundles") {
                    Some(Value::Array(a)) => serde_json::Value::Array(
                        a.iter()
                            .map(|x| match x {
                                Value::String(s) => serde_json::Value::String(s.clone()),
                                _ => serde_json::Value::String(format!("{:?}", x)),
                            })
                            .collect(),
                    ),
                    _ => serde_json::Value::Array(vec![]),
                },
            );
            let mut nonzero: IndexMap<String, i64> = IndexMap::new();
            for (k, v) in emb.iter() {
                if let Some(rest) = k.strip_prefix("itemsAwaitingRedonation_") {
                    if let Some(iv) = value_to_i64(v) {
                        if iv > 0 {
                            nonzero.insert(rest.to_string(), iv);
                        }
                    }
                }
            }
            out.insert(
                "awaiting_nonzero".into(),
                serde_json::Value::Object(nonzero.iter().map(|(k, v)| (k.clone(), json!(v))).collect()),
            );
        }
        Err(e) => {
            let kind = if e.kind() == std::io::ErrorKind::NotFound { "FileNotFoundError" } else { "OSError" };
            out.insert("error".into(), serde_json::Value::String(py_repr_error(&e, kind)));
        }
    }

    // SpotlightKnowledgeV2 from the XML plist
    let know_bytes = std::fs::read(know_path);
    let know_parsed: Result<Value, String> = match know_bytes {
        Ok(bytes) => Value::from_reader(std::io::Cursor::new(bytes)).map_err(|e| e.to_string()),
        Err(e) => Err(e.to_string()),
    };
    match know_parsed {
        Ok(kv) => {
            let kk: &Dictionary = get_dict(&kv, "SpotlightKnowledgeV2").unwrap_or_else(|| {
                static EMPTY: std::sync::OnceLock<Dictionary> = std::sync::OnceLock::new();
                EMPTY.get_or_init(Dictionary::new)
            });
            let to_json = |v: Option<&Value>| -> serde_json::Value {
                match v {
                    None => serde_json::Value::Null,
                    Some(Value::String(s)) => serde_json::Value::String(s.clone()),
                    Some(Value::Integer(i)) => json!(i.as_signed().unwrap_or(0)),
                    Some(Value::Real(f)) => json!(f),
                    Some(Value::Boolean(b)) => json!(b),
                    Some(_) => serde_json::Value::Null,
                }
            };
            out.insert("embedding_model".into(), to_json(kk.get("embeddingModelVersion")));
            out.insert("embedding_start".into(), to_json(kk.get("embeddingGenStartTime")));
            out.insert("graph_version".into(), to_json(kk.get("graphVersionV2")));
            let mut done: IndexMap<String, i64> = IndexMap::new();
            for (k, v) in kk.iter() {
                if let Some(rest) = k.strip_prefix("embeddingGenCompleteDay#") {
                    if let Some(iv) = value_to_i64(v) {
                        if iv != 0 {
                            done.insert(rest.to_string(), iv);
                        }
                    }
                }
            }
            out.insert(
                "embedding_done".into(),
                serde_json::Value::Object(done.iter().map(|(k, v)| (k.clone(), json!(v))).collect()),
            );
        }
        Err(e) => {
            out.entry("error".to_string()).or_insert_with(|| serde_json::Value::String(format!("OSError({})", e)));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// flat()
// ---------------------------------------------------------------------------

use serde_json::Value as J;

/// Flattened row used by `--json` and `--csv`. Insertion order matches the Python dict.
pub fn flat(s: &Snapshot, hb_mtime: f64, now: f64) -> IndexMap<String, J> {
    let c = s.primary();
    let mut row: IndexMap<String, J> = IndexMap::new();
    row.insert("report_time".into(), J::String(s.report_time.clone()));
    row.insert("pid".into(), s.pid.map(|p| json!(p)).unwrap_or(J::Null));
    row.insert("build".into(), s.build.clone().map(J::String).unwrap_or(J::Null));
    row.insert("hb_mtime".into(), json!(hb_mtime as i64));
    row.insert("now".into(), json!(now as i64));
    row.insert("docids".into(), json!(c.docids));
    row.insert("size".into(), json!(c.size));
    row.insert("files".into(), json!(c.files));
    row.insert("backlog".into(), json!(c.backlog));
    row.insert("non_compacted".into(), json!(c.gen_non_compacted));
    row.insert("merge_end".into(), json!(c.merge_end));
    row.insert("sync_end".into(), json!(c.sync_end));
    row.insert("thr_mem".into(), json!(s.thr_mem));
    row.insert("thr_thermal".into(), json!(s.thr_thermal));
    row.insert("last_hb".into(), json!(s.last_hb));
    row.insert("prio_docids".into(), json!(s.priority().docids));
    row.insert("fs_free".into(), json!(s.fs_free));
    row.insert("index_age".into(), json!(s.index_age));
    for op in OPS {
        let o = c.op(op);
        row.insert(format!("{}_j", op), json!(o.journaled));
        row.insert(format!("{}_p", op), json!(o.processed));
        row.insert(format!("{}_backlog", op), json!(o.backlog));
    }
    row
}

/// CSV header line built from the sorted field names.
pub fn csv_header_line(header: &[String]) -> String {
    header
        .iter()
        .map(|h| {
            if h.contains(',') || h.contains('"') || h.contains('\r') || h.contains('\n') {
                format!("\"{}\"", h.replace('"', "\"\""))
            } else {
                h.clone()
            }
        })
        .collect::<Vec<_>>()
        .join(",")
}

/// One CSV row (without CRLF), values ordered by the sorted header, csv.QUOTE_MINIMAL quoting.
pub fn csv_line(row: &IndexMap<String, J>, header: &[String]) -> String {
    let mut cells: Vec<String> = Vec::with_capacity(header.len());
    for h in header {
        let raw = match row.get(h) {
            Some(J::String(s)) => s.clone(),
            Some(J::Null) | None => "None".to_string(),
            Some(J::Number(n)) => n.to_string(),
            Some(J::Bool(b)) => (if *b { "True" } else { "False" }).to_string(),
            Some(other) => other.to_string(),
        };
        let needs_quote = raw.contains(',') || raw.contains('"') || raw.contains('\r') || raw.contains('\n');
        if needs_quote {
            cells.push(format!("\"{}\"", raw.replace('"', "\"\"")));
        } else {
            cells.push(raw);
        }
    }
    cells.join(",")
}

// ---------------------------------------------------------------------------
// alerts()
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub struct Alert {
    pub level: &'static str,
    pub msg: String,
    pub fix: String,
}

impl Alert {
    fn new(level: &'static str, msg: impl Into<String>, fix: impl Into<String>) -> Self {
        Alert { level, msg: msg.into(), fix: fix.into() }
    }
    pub fn has_action(&self) -> bool {
        self.level == "WARN" || self.level == "CRIT"
    }
}

pub fn alerts(s: &Snapshot, prev: Option<&Snapshot>, hb_mtime: Option<f64>, now: f64) -> Vec<Alert> {
    let mut a: Vec<Alert> = Vec::new();
    let c = match s.idx.get("index_c") {
        Some(c) => c,
        None => return vec![Alert::new("CRIT", "读不到 index_c", "检查 plist 路径/权限")],
    };

    if s.thr_mem > 0 && (s.thr_mem as f64) >= 0.9 * (s.last_hb as f64) {
        a.push(Alert::new(
            "CRIT",
            format!("内存节流中：累计 {} ≈ 距上次心跳 {}", age(s.thr_mem), age(s.last_hb)),
            "腾内存 / 结束夜聊大 App；必要时重启",
        ));
    }
    if c.merge_end > 86400 {
        a.push(Alert::new("CRIT", format!("merge 已 {} 未完成", age(c.merge_end)), "插电+锁屏+Wi-Fi 放整夜，别再重启"));
    } else if c.merge_end > 21600 {
        a.push(Alert::new("WARN", format!("merge 已 {} 未完成", age(c.merge_end)), "同上"));
    }
    if c.gen_non_compacted >= 20 {
        a.push(Alert::new("CRIT", format!("非压缩代 {} 个", c.gen_non_compacted), "队列排空前 merge 不会调度"));
    } else if c.gen_non_compacted >= 8 {
        a.push(Alert::new("WARN", format!("非压缩代 {} 个", c.gen_non_compacted), ""));
    }
    let d = &c.delete;
    if d.journaled > 1000 {
        if let Some(pct) = d.pct {
            if pct < 5.0 {
                a.push(Alert::new(
                    "WARN",
                    format!("删除队列停摆 {}/{} ({:.1}%)", grp(d.processed), grp(d.journaled), pct),
                    "关闭 Siri与搜索→在搜索中显示 / 移除网盘 FileProvider",
                ));
            }
        }
    }
    if s.thr_mem_cnt != 0 {
        a.push(Alert::new("INFO", format!("内存节流累计次数 {}", s.thr_mem_cnt), ""));
    }
    if c.sync_end > 1800 {
        a.push(Alert::new("INFO", format!("sync 已 {} 未结束", age(c.sync_end)), ""));
    } else {
        a.push(Alert::new("OK", format!("sync {}前 · 节流 {}", age(c.sync_end), age(s.thr_mem)), ""));
    }
    if s.fs_free < 20 * 1024 * 1024 * 1024 {
        a.push(Alert::new("WARN", format!("磁盘可用 {}", sz(s.fs_free as f64)), ""));
    }
    if let Some(m) = hb_mtime {
        if m != 0.0 {
            let lag = now - m;
            if lag > 7200.0 {
                a.push(Alert::new(
                    "INFO",
                    format!("心跳文件 {} 未刷新（快照 _reportTime {}）", age(lag as i64), s.report_time),
                    "数值可能过时",
                ));
            }
        }
    }
    if let Some(p) = prev {
        if let Some(pi) = p.idx.get("index_c") {
            if (c.docids as f64) > (pi.docids as f64) * 1.2 {
                a.push(Alert::new(
                    "WARN",
                    format!("docids 激增 {} → {}（重建中）", grp(pi.docids), grp(c.docids)),
                    "",
                ));
            }
            if c.backlog > pi.backlog {
                a.push(Alert::new("INFO", format!("总积压增加 {}", grp_sign(c.backlog - pi.backlog)), ""));
            }
            for op in OPS {
                if c.op(op).journaled < pi.op(op).journaled {
                    a.push(Alert::new(
                        "INFO",
                        format!("{} 计数器回退（会话重置 / dirty open）", op),
                        "Δ 不能当进度",
                    ));
                }
            }
        }
    }
    a
}

// ---------------------------------------------------------------------------
// render()
// ---------------------------------------------------------------------------

/// Python-style display of an optional JSON value inside an f-string.
pub fn py_display(v: Option<&J>) -> String {
    match v {
        None | Some(J::Null) => "None".to_string(),
        Some(J::String(s)) => s.clone(),
        Some(J::Number(n)) => n.to_string(),
        Some(J::Bool(true)) => "True".to_string(),
        Some(J::Bool(false)) => "False".to_string(),
        Some(J::Array(a)) => format!("[{}]", a.iter().map(|x| py_display(Some(x))).collect::<Vec<_>>().join(", ")),
        Some(J::Object(m)) => py_object_repr(m),
    }
}

/// Python dict repr with single quotes: `{'com.apple.SupportFlow': 3}`.
pub fn py_object_repr(m: &serde_json::Map<String, J>) -> String {
    let mut out = String::from("{");
    for (i, (k, v)) in m.iter().enumerate() {
        if i > 0 {
            out.push_str(", ");
        }
        out.push('\'');
        out.push_str(k);
        out.push_str("': ");
        match v {
            J::String(s) => {
                out.push('\'');
                out.push_str(s);
                out.push('\'');
            }
            other => out.push_str(&py_display(Some(other))),
        }
    }
    out.push('}');
    out
}

fn opt_str(v: &Option<String>) -> String {
    match v {
        Some(s) => s.clone(),
        None => "None".to_string(),
    }
}

fn opt_i64(v: Option<i64>) -> String {
    match v {
        Some(i) => i.to_string(),
        None => "None".to_string(),
    }
}

/// Render the dashboard text. `pipeline` is the already-loaded pipeline panel
/// (only read when `verbose` is true, mirroring the reference's lazy call).
pub fn render(
    s: &Snapshot,
    prev: Option<&Snapshot>,
    hb_mtime: Option<f64>,
    verbose: bool,
    pipeline: &Pipeline,
    now: f64,
) -> String {
    let mut l: Vec<String> = Vec::new();
    let c = s.primary();
    l.push(format!(
        "== Spotlight 索引进度 · {} · PID {} ({}) · {} / {} ==",
        s.report_time,
        opt_i64(s.pid),
        opt_str(&s.process),
        opt_str(&s.build),
        opt_str(&s.spotlight)
    ));
    l.push(format!(
        "索引: {} docids | {} | {} 文件 | 索引年龄 {}",
        grp(c.docids),
        sz(c.size as f64),
        grp(c.files),
        age(s.index_age)
    ));
    let prev_c = prev.and_then(|p| p.idx.get("index_c"));
    for (op, name) in [("delete", "删除"), ("update", "更新"), ("add", "新增")] {
        let o = c.op(op);
        let pct = match o.pct {
            Some(v) => format!("{:.1}%", v),
            None => "n/a".to_string(),
        };
        let mut line = format!(
            "  {}  已处理 {} / 入队 {} ({})  积压 {}",
            name,
            grp(o.processed),
            grp(o.journaled),
            pct,
            grp(o.backlog)
        );
        if let Some(pc) = prev_c {
            let po = pc.op(op);
            if o.journaled >= po.journaled {
                line += &format!("   Δ已处理 {}", grp_sign(o.processed - po.processed));
            }
        }
        l.push(line);
    }
    let mut line = format!("  总积压 {}", grp(c.backlog));
    if let Some(pc) = prev_c {
        line += &format!("  Δ {}", grp_sign(c.backlog - pc.backlog));
    }
    l.push(line);
    let mut line = format!(
        "Merge: 上次完成 {}前 · 非压缩代 {}",
        age(c.merge_end),
        c.gen_non_compacted
    );
    if let Some(pc) = prev_c {
        line += &format!(" (Δ {:+})", c.gen_non_compacted - pc.gen_non_compacted);
    }
    l.push(line);
    let p = s.priority();
    l.push(format!(
        "Priority: {} docids | merge {}前 | 非压缩代 {}",
        grp(p.docids),
        age(p.merge_end),
        p.gen_non_compacted
    ));
    l.push(format!(
        "Sync: index_c {}前 · 节流 内存 {} / 热 {}（次数 {}/{}）",
        age(c.sync_end),
        age(s.thr_mem),
        age(s.thr_thermal),
        s.thr_mem_cnt,
        s.thr_thermal_cnt
    ));
    l.push(format!(
        "磁盘: {} / {} · RAM {}GB · launch1 {} · 距上次心跳 {}",
        sz(s.fs_free as f64),
        sz(s.fs_total as f64),
        s.ram_gb,
        age(s.launch1),
        age(s.last_hb)
    ));
    if let Some(pc) = prev_c {
        l.push(format!(
            "Δ docids {} | Δ 体积 {}",
            grp_sign(c.docids - pc.docids),
            sz((c.size - pc.size) as f64)
        ));
    }
    if verbose {
        for (k, e) in s.idx.iter() {
            if k == "index_c" || k == "index_priority" {
                continue;
            }
            l.push(format!(
                "  [{}] docids {} · {} · 代 {} · merge {} · sync {}",
                k,
                grp(e.docids),
                sz(e.size as f64),
                e.gen_non_compacted,
                age(e.merge_end),
                age(e.sync_end)
            ));
        }
        if !pipeline.is_empty() {
            let bundles = pipeline
                .get("awaiting_bundles")
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            l.push(format!(
                "  [pipeline] enabled {} · no_result {} · 待重捐 bundle {} · 非零 {}",
                py_display(pipeline.get("enabled")),
                py_display(pipeline.get("no_result")),
                bundles,
                py_display(pipeline.get("awaiting_nonzero"))
            ));
            l.push(format!(
                "  [knowledge] model v{} · graph v{} · embedding 完成 {}",
                py_display(pipeline.get("embedding_model")),
                py_display(pipeline.get("graph_version")),
                py_display(pipeline.get("embedding_done"))
            ));
        }
    }
    l.push("告警:".to_string());
    for a in alerts(s, prev, hb_mtime, now) {
        let mut line = format!("  [{}] {}", a.level, a.msg);
        if !a.fix.is_empty() {
            line += &format!(" → {}", a.fix);
        }
        l.push(line);
    }
    l.join("\n")
}

// ---------------------------------------------------------------------------
// JSON output
// ---------------------------------------------------------------------------

pub fn json_output(s: &Snapshot, hb_mtime: f64, now: f64, alerts_list: &[Alert], pipeline: Option<&Pipeline>) -> String {
    let mut root = serde_json::Map::new();
    root.insert("snapshot".into(), serde_json::to_value(s).unwrap_or(J::Null));
    root.insert("flat".into(), serde_json::to_value(flat(s, hb_mtime, now)).unwrap_or(J::Null));
    root.insert(
        "alerts".into(),
        J::Array(
            alerts_list
                .iter()
                .map(|a| json!([a.level, a.msg.as_str(), a.fix.as_str()]))
                .collect(),
        ),
    );
    root.insert(
        "pipeline".into(),
        match pipeline {
            Some(p) => serde_json::to_value(p).unwrap_or(J::Null),
            None => J::Null,
        },
    );
    serde_json::to_string_pretty(&J::Object(root)).unwrap_or_else(|_| "{}".to_string())
}

// ---------------------------------------------------------------------------
// CLI entry (shared by the binary and the iOS FFI)
// ---------------------------------------------------------------------------

pub mod extra;
pub mod ffi;

use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const USAGE: &str = "usage: indexwatch [-h] [--plist PLIST] [--state STATE] [--diff] [--watch SEC]\n\
                     [--csv FILE] [--json] [--alerts] [--all]";

pub const HELP: &str = "options:\n\
  -h, --help     show this help message and exit\n\
  --plist PLIST\n\
  --state STATE\n\
  --diff\n\
  --watch SEC\n\
  --csv FILE\n\
  --json\n\
  --alerts\n\
  --all\n";

#[derive(Debug, Clone)]
pub struct Args {
    pub plist: String,
    pub state: String,
    pub diff: bool,
    pub watch: Option<u64>,
    pub csv: Option<String>,
    pub json: bool,
    pub alerts: bool,
    pub all: bool,
}

#[derive(Debug)]
pub enum ArgError {
    Help,
    Usage(String),
}

/// Python: os.path.expanduser("~/.indexwatch_state.json")
fn default_state_path() -> String {
    match std::env::var("HOME") {
        Ok(h) if !h.is_empty() => format!("{}/.indexwatch_state.json", h.trim_end_matches('/')),
        _ => "./.indexwatch_state.json".to_string(),
    }
}

fn usage<T>(msg: impl Into<String>) -> Result<T, ArgError> {
    Err(ArgError::Usage(msg.into()))
}

pub fn parse_args(argv: &[String]) -> Result<Args, ArgError> {
    let mut a = Args {
        plist: HB_PATH.to_string(),
        state: default_state_path(),
        diff: false,
        watch: None,
        csv: None,
        json: false,
        alerts: false,
        all: false,
    };
    let mut i = 0;
    while i < argv.len() {
        let raw = &argv[i];
        // argparse accepts both "--opt value" and "--opt=value".
        let (key, inline) = match raw.split_once('=') {
            Some((k, v)) if k.starts_with("--") => (k.to_string(), Some(v.to_string())),
            _ => (raw.clone(), None),
        };
        let value = |name: &str, idx: &mut usize| -> Result<String, ArgError> {
            if let Some(v) = inline.clone() {
                return Ok(v);
            }
            *idx += 1;
            if *idx >= argv.len() {
                return usage(format!("argument {}: expected one argument", name));
            }
            Ok(argv[*idx].clone())
        };
        match key.as_str() {
            "-h" | "--help" => return Err(ArgError::Help),
            "--plist" => a.plist = value("--plist", &mut i)?,
            "--state" => a.state = value("--state", &mut i)?,
            "--csv" => a.csv = Some(value("--csv", &mut i)?),
            "--watch" => {
                let v = value("--watch", &mut i)?;
                match v.parse::<i64>() {
                    Ok(n) if n >= 0 => a.watch = Some(n as u64),
                    Ok(_) => a.watch = Some(0),
                    Err(_) => return usage(format!("argument --watch: invalid int value: '{}'", v)),
                }
            }
            "--diff" => a.diff = true,
            "--json" => a.json = true,
            "--alerts" => a.alerts = true,
            "--all" => a.all = true,
            other => return usage(format!("unrecognized arguments: {}", other)),
        }
        i += 1;
    }
    Ok(a)
}

pub fn unix_now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as f64 + d.subsec_nanos() as f64 / 1e9)
        .unwrap_or(0.0)
}

fn system_time_to_f64(t: SystemTime) -> f64 {
    t.duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as f64 + d.subsec_nanos() as f64 / 1e9)
        .unwrap_or(0.0)
}

pub fn expand_path(p: &str) -> String {
    if let Some(rest) = p.strip_prefix("~/") {
        if let Ok(h) = std::env::var("HOME") {
            return format!("{}/{}", h.trim_end_matches('/'), rest);
        }
    }
    p.to_string()
}

pub fn load_state(path: &str) -> Option<Snapshot> {
    let text = std::fs::read_to_string(expand_path(path)).ok()?;
    serde_json::from_str::<Snapshot>(&text).ok()
}

fn save_state(path: &str, s: &Snapshot) {
    if let Ok(text) = serde_json::to_string(s) {
        let _ = std::fs::write(expand_path(path), text);
    }
}

fn append_csv(path: &str, s: &Snapshot, hb_mtime: f64, now: f64) -> std::io::Result<()> {
    let path = expand_path(path);
    let p = Path::new(&path);
    let is_new = !p.exists();
    let row = flat(s, hb_mtime, now);
    let mut header: Vec<String> = row.keys().cloned().collect();
    header.sort();
    let mut f = OpenOptions::new().create(true).append(true).open(p)?;
    if is_new {
        f.write_all(csv_header_line(&header).as_bytes())?;
        f.write_all(b"\r\n")?;
    }
    f.write_all(csv_line(&row, &header).as_bytes())?;
    f.write_all(b"\r\n")?;
    Ok(())
}

fn env_path(var: &str, default: &str) -> PathBuf {
    match std::env::var(var) {
        Ok(v) if !v.is_empty() => PathBuf::from(v),
        _ => PathBuf::from(default),
    }
}

pub fn alert_line(a: &Alert) -> String {
    if a.fix.is_empty() {
        format!("[{}] {}", a.level, a.msg)
    } else {
        format!("[{}] {} → {}", a.level, a.msg, a.fix)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct CliOutcome {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

/// Run the CLI once (or in watch mode: until the process is stopped).
/// stdout chunks are also handed to `emit` as they are produced, so a terminal
/// or `--watch` sees them immediately.
pub fn run_cli_with(
    argv: &[String],
    now_fn: &dyn Fn() -> f64,
    sleep_fn: &dyn Fn(u64),
    emit: &dyn Fn(&str),
) -> CliOutcome {
    let args = match parse_args(argv) {
        Ok(a) => a,
        Err(ArgError::Help) => {
            let text = format!("{}\n\n{}\n", USAGE, HELP);
            emit(&text);
            return CliOutcome { code: 0, stdout: text, stderr: String::new() };
        }
        Err(ArgError::Usage(msg)) => {
            return CliOutcome {
                code: 2,
                stdout: String::new(),
                stderr: format!("{}\nindexwatch: error: {}\n", USAGE, msg),
            }
        }
    };

    // Hidden hooks used by the differential test-suite; on a device the default
    // constant paths are always used.
    let pipe_path = env_path("INDEXWATCH_PIPELINE_PLIST", PIPE_PATH);
    let know_path = env_path("INDEXWATCH_KNOWLEDGE_PLIST", KNOW_PATH);

    let mut prev: Option<Snapshot> = if args.diff { load_state(&args.state) } else { None };
    let mut stdout = String::new();
    let mut stderr = String::new();

    loop {
        let now = now_fn();
        let (value, mtime_sys) = match read_plist(Path::new(&args.plist)) {
            Ok(v) => v,
            Err(PlistReadError::NotFound(_)) => {
                stderr.push_str(&format!("找不到心跳文件: {}\n", args.plist));
                return CliOutcome { code: 2, stdout, stderr };
            }
            Err(PlistReadError::Permission(_)) => {
                stderr.push_str(&format!(
                    "读不到（沙盒权限）: [Errno 13] Permission denied: '{}'\n",
                    args.plist
                ));
                return CliOutcome { code: 3, stdout, stderr };
            }
            Err(other) => {
                stderr.push_str(&format!("读取失败: {}\n", other));
                return CliOutcome { code: 1, stdout, stderr };
            }
        };
        let hb_mtime = system_time_to_f64(mtime_sys);
        let s = match snapshot_from_value(&value) {
            Some(s) => s,
            None => {
                stderr.push_str("心跳 plist 解析失败: 根不是字典\n");
                return CliOutcome { code: 1, stdout, stderr };
            }
        };

        let al = alerts(&s, prev.as_ref(), Some(hb_mtime), now);

        let chunk = if args.json {
            let pl = if args.all { Some(load_pipeline(&pipe_path, &know_path)) } else { None };
            format!("{}\n", json_output(&s, hb_mtime, now, &al, pl.as_ref()))
        } else if args.alerts {
            let mut t = String::new();
            for a in &al {
                t.push_str(&alert_line(a));
                t.push('\n');
            }
            t
        } else {
            let pl = if args.all { load_pipeline(&pipe_path, &know_path) } else { Pipeline::new() };
            format!(
                "{}\n",
                render(&s, prev.as_ref(), Some(hb_mtime), args.all, &pl, now)
            )
        };
        emit(&chunk);
        stdout.push_str(&chunk);

        // State file: failures are ignored, like the reference's try/except.
        save_state(&args.state, &s);

        if let Some(csv) = &args.csv {
            if let Err(e) = append_csv(csv, &s, hb_mtime, now) {
                stderr.push_str(&format!("CSV 写入失败: {}\n", e));
                return CliOutcome { code: 1, stdout, stderr };
            }
        }

        let exit_code = if al.iter().any(|a| a.has_action()) { 1 } else { 0 };
        let watch = match args.watch {
            Some(w) => w,
            None => return CliOutcome { code: exit_code, stdout, stderr },
        };
        prev = Some(s);
        sleep_fn(watch);
    }
}

/// Run the CLI, buffering stdout/stderr. Used by `main` and the FFI.
pub fn run_cli(argv: &[String]) -> CliOutcome {
    run_cli_with(argv, &unix_now, &|s| std::thread::sleep(Duration::from_secs(s)), &|_| {})
}
