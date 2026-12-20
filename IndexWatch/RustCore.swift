import Foundation

struct RustAlert: Identifiable, Equatable {
    let id = UUID()
    let level: String
    let msg: String
    let fix: String

    var isProblem: Bool { level == "WARN" || level == "CRIT" }
}

struct PipelineItem: Identifiable, Equatable {
    let name: String
    let value: Double
    var id: String { name }
}

struct PipelineSummary: Equatable {
    var enabled: String? = nil
    var noResult: Double? = nil
    var bundleCount: Int = 0
    var nonzero: [PipelineItem] = []
    var model: String? = nil
    var graph: String? = nil
    var start: String? = nil
    var done: [PipelineItem] = []
    var error: String? = nil
}

struct RustParseResult {
    let ok: Bool
    let error: String
    let snapshot: [String: Any]
    let rawNumbers: [String: Any]
    let rawTexts: [String: Any]
}

/// Calls the Rust core (rust/indexwatch-core) through the C FFI: the same parser,
/// derived metrics and alert rules the indexwatch CLI uses.
enum RustCore {
    static let version: String = {
        guard let p = iw_version() else { return "?" }
        defer { iw_free(p) }
        return String(cString: p)
    }()

    private static func take(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p = ptr else { return nil }
        defer { iw_free(p) }
        return String(cString: p)
    }

    static func parse(path: String) -> RustParseResult {
        guard let text = path.withCString({ take(iw_parse($0)) }),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return RustParseResult(ok: false, error: "Rust 核心无响应", snapshot: [:], rawNumbers: [:], rawTexts: [:])
        }
        return RustParseResult(
            ok: (obj["ok"] as? Bool) ?? false,
            error: (obj["error"] as? String) ?? "",
            snapshot: (obj["snapshot"] as? [String: Any]) ?? [:],
            rawNumbers: (obj["raw_numbers"] as? [String: Any]) ?? [:],
            rawTexts: (obj["raw_texts"] as? [String: Any]) ?? [:]
        )
    }

    static func alerts(path: String, prevStatePath: String?, now: Double) -> [RustAlert] {
        let text: String? = path.withCString { p in
            if let prev = prevStatePath, !prev.isEmpty {
                return prev.withCString { ph in take(iw_alerts(p, ph, now)) }
            }
            return take(iw_alerts(p, nil, now))
        }
        guard let t = text, let data = t.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return [] }
        return arr.compactMap { row in
            guard row.count >= 3, let lv = row[0] as? String, let msg = row[1] as? String else { return nil }
            return RustAlert(level: lv, msg: msg, fix: (row[2] as? String) ?? "")
        }
    }

    static func pipeline() -> PipelineSummary? {
        guard let text = take(iw_pipeline()),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var p = PipelineSummary()
        p.enabled = obj["enabled"] as? String
        p.noResult = (obj["no_result"] as? NSNumber)?.doubleValue
        p.bundleCount = (obj["awaiting_bundles"] as? [Any])?.count ?? 0
        if let nz = obj["awaiting_nonzero"] as? [String: Any] {
            p.nonzero = nz.compactMap { (k, v) in
                guard let n = v as? NSNumber else { return nil }
                return PipelineItem(name: k, value: n.doubleValue)
            }.sorted { $0.name < $1.name }
        }
        p.model = numberString(obj["embedding_model"])
        p.graph = numberString(obj["graph_version"])
        p.start = obj["embedding_start"] as? String
        if let done = obj["embedding_done"] as? [String: Any] {
            p.done = done.compactMap { (k, v) in
                guard let n = v as? NSNumber else { return nil }
                return PipelineItem(name: k, value: n.doubleValue)
            }.sorted { $0.name < $1.name }
        }
        p.error = obj["error"] as? String
        return p
    }

    private static func numberString(_ v: Any?) -> String? {
        if let n = v as? NSNumber { return n.stringValue }
        if let s = v as? String { return s }
        return nil
    }

    /// Write the parsed snapshot to `url` so the next `alerts` call can diff against it.
    static func saveSnapshot(path: String, to url: URL) {
        let r = parse(path: path)
        guard r.ok, JSONSerialization.isValidJSONObject(r.snapshot),
              let data = try? JSONSerialization.data(withJSONObject: r.snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}


// MARK: - extra file-level capabilities (history, dir scan, plist dump, text, zip)

struct HistorySummary: Equatable {
    var rows: Int = 0
    var lastDocids: Double? = nil
    var lastMtime: Double? = nil
}

struct ScanEntry: Identifiable, Equatable {
    let name: String
    let path: String
    let isDir: Bool
    let isLink: Bool
    let size: Double
    let files: Double
    let dirs: Double
    let mtime: Date
    var id: String { path }
}

struct DirScanSummary: Equatable {
    var dir: String = ""
    var totalBytes: Double = 0
    var files: Double = 0
    var dirs: Double = 0
    var entries: [ScanEntry] = []
    var prevExists: Bool = false
    var deltaBytes: Double? = nil
    var error: String? = nil
}

struct ZipSummary: Equatable {
    var ok: Bool = false
    var files: Int = 0
    var bytes: Double = 0
    var path: String = ""
    var error: String = ""
}

extension RustCore {
    private static func obj(_ text: String?) -> [String: Any]? {
        guard let t = text, let d = t.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o
    }

    static func historyRecord(plist: String, jsonl: String) -> (ok: Bool, appended: Bool, rows: Int) {
        let text = plist.withCString { p in jsonl.withCString { j in take(iw_history_record(p, j)) } }
        guard let o = obj(text) else { return (false, false, 0) }
        return ((o["ok"] as? Bool) ?? false, (o["appended"] as? Bool) ?? false, (o["rows"] as? NSNumber)?.intValue ?? 0)
    }

    static func historyInfo(jsonl: String) -> HistorySummary {
        let text = jsonl.withCString { take(iw_history_info($0)) }
        guard let o = obj(text) else { return HistorySummary() }
        var s = HistorySummary()
        s.rows = (o["rows"] as? NSNumber)?.intValue ?? 0
        if let last = o["last"] as? [String: Any] {
            s.lastDocids = (last["docids"] as? NSNumber)?.doubleValue
            s.lastMtime = (last["mtime"] as? NSNumber)?.doubleValue
        }
        return s
    }

    static func historyExportCSV(jsonl: String, csv: String) -> (ok: Bool, rows: Int, error: String) {
        let text = jsonl.withCString { j in csv.withCString { c in take(iw_history_export_csv(j, c)) } }
        guard let o = obj(text) else { return (false, 0, "Rust 核心无响应") }
        return ((o["ok"] as? Bool) ?? false, (o["rows"] as? NSNumber)?.intValue ?? 0, (o["error"] as? String) ?? "")
    }

    static func historyClear(jsonl: String) -> Bool {
        let text = jsonl.withCString { take(iw_history_clear($0)) }
        return ((obj(text)?["ok"] as? Bool) ?? false)
    }

    static func dirScan(dir: String, maxDepth: Int, maxEntries: Int, prevPath: String?) -> DirScanSummary {
        let text: String? = dir.withCString { d in
            if let p = prevPath, !p.isEmpty {
                return p.withCString { pp in take(iw_dir_scan(d, Int32(maxDepth), Int32(maxEntries), pp)) }
            }
            return take(iw_dir_scan(d, Int32(maxDepth), Int32(maxEntries), nil))
        }
        guard let o = obj(text) else { return DirScanSummary(error: "Rust 核心无响应") }
        if !((o["ok"] as? Bool) ?? false) {
            return DirScanSummary(dir: dir, error: (o["error"] as? String) ?? "扫描失败")
        }
        var s = DirScanSummary()
        s.dir = dir
        s.totalBytes = (o["total_bytes"] as? NSNumber)?.doubleValue ?? 0
        s.files = (o["files"] as? NSNumber)?.doubleValue ?? 0
        s.dirs = (o["dirs"] as? NSNumber)?.doubleValue ?? 0
        if let prev = o["prev"] as? [String: Any] {
            s.prevExists = (prev["exists"] as? Bool) ?? false
            s.deltaBytes = (prev["delta_bytes"] as? NSNumber)?.doubleValue
        }
        if let arr = o["entries"] as? [[String: Any]] {
            s.entries = arr.compactMap { e in
                guard let name = e["name"] as? String, let path = e["path"] as? String else { return nil }
                return ScanEntry(name: name, path: path,
                                 isDir: (e["is_dir"] as? Bool) ?? false,
                                 isLink: (e["is_link"] as? Bool) ?? false,
                                 size: (e["size"] as? NSNumber)?.doubleValue ?? 0,
                                 files: (e["files"] as? NSNumber)?.doubleValue ?? 0,
                                 dirs: (e["dirs"] as? NSNumber)?.doubleValue ?? 0,
                                 mtime: Date(timeIntervalSince1970: (e["mtime"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return s
    }

    static func plistDump(path: String, maxEntries: Int) -> (entries: [(String, String)], truncated: Bool)? {
        let text = path.withCString { take(iw_plist_dump($0, Int32(maxEntries))) }
        guard let o = obj(text), ((o["ok"] as? Bool) ?? false) else { return nil }
        let arr = (o["entries"] as? [[Any]]) ?? []
        let entries: [(String, String)] = arr.compactMap { row in
            guard row.count >= 2, let k = row[0] as? String else { return nil }
            let v: String
            if let s = row[1] as? String { v = s }
            else if let n = row[1] as? NSNumber { v = n.stringValue }
            else { v = "\(row[1])" }
            return (k, v)
        }
        return (entries, (o["truncated"] as? Bool) ?? false)
    }

    static func readText(path: String, maxBytes: Int) -> (text: String, truncated: Bool, size: Double)? {
        let text = path.withCString { take(iw_read_text($0, Int32(maxBytes))) }
        guard let o = obj(text), ((o["ok"] as? Bool) ?? false) else { return nil }
        return ((o["text"] as? String) ?? "", (o["truncated"] as? Bool) ?? false, (o["size"] as? NSNumber)?.doubleValue ?? 0)
    }

    static func zipPack(paths: [String], dest: String) -> ZipSummary {
        guard JSONSerialization.isValidJSONObject(paths),
              let data = try? JSONSerialization.data(withJSONObject: paths),
              let json = String(data: data, encoding: .utf8) else { return ZipSummary(error: "路径列表无效") }
        let text = json.withCString { j in dest.withCString { d in take(iw_zip_pack(j, d)) } }
        guard let o = obj(text) else { return ZipSummary(error: "Rust 核心无响应") }
        var z = ZipSummary()
        z.ok = (o["ok"] as? Bool) ?? false
        z.files = (o["files"] as? NSNumber)?.intValue ?? 0
        z.bytes = (o["bytes"] as? NSNumber)?.doubleValue ?? 0
        z.path = (o["path"] as? String) ?? dest
        z.error = (o["error"] as? String) ?? ""
        return z
    }
}
