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
