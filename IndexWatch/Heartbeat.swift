import Foundation

struct QueueCount: Equatable {
    var journaled: Double? = nil
    var processed: Double? = nil

    var backlog: Double? {
        guard let j = journaled else { return nil }
        guard let p = processed else { return max(0, j) }
        return max(0, j - p)
    }

    var fraction: Double? {
        guard let j = journaled, j > 0, let p = processed else { return nil }
        return min(1, max(0, p / j))
    }
}

struct IndexSection: Identifiable, Equatable {
    let id: String                 // e.g. "index_c"
    var docids: Double? = nil
    var sizeBytes: Double? = nil
    var numFile: Double? = nil
    var nonCompacted: Double? = nil
    var mergeEndAge: Double? = nil
    var mergeStartAge: Double? = nil
    var syncEndAge: Double? = nil
    var openDirtyAge: Double? = nil
    var add = QueueCount()
    var update = QueueCount()
    var delete = QueueCount()
    var extraNumbers: [String: Double] = [:]

    var displayName: String {
        switch id {
        case "index_c": return "主索引"
        case "index_priority": return "优先索引"
        default:
            let stripped = id.hasPrefix("index_") ? String(id.dropFirst(6)) : id
            return stripped.isEmpty ? id : "索引 \(stripped)"
        }
    }

    var isMerging: Bool {
        guard let ms = mergeStartAge, let me = mergeEndAge else { return false }
        return ms < me
    }

    /// 上次合并持续时长（未在合并时）：start 比 end 早 starts 秒。
    var lastMergeDuration: Double? {
        guard !isMerging, let ms = mergeStartAge, let me = mergeEndAge else { return nil }
        return max(0, ms - me)
    }

    /// 正在进行的合并已运行时长。
    var currentMergeElapsed: Double? {
        guard isMerging, let ms = mergeStartAge, let me = mergeEndAge else { return nil }
        return max(0, me - ms)
    }

    var totalBacklog: Double {
        (add.backlog ?? 0) + (update.backlog ?? 0) + (delete.backlog ?? 0)
    }

    var totalJournaled: Double {
        (add.journaled ?? 0) + (update.journaled ?? 0) + (delete.journaled ?? 0)
    }

    var totalProcessed: Double {
        (add.processed ?? 0) + (update.processed ?? 0) + (delete.processed ?? 0)
    }
}

struct Heartbeat: Equatable {
    let path: String
    let mtime: Date
    let size: Int
    let fetchedAt: Date
    let numbers: [String: Double]
    let texts: [String: String]
    let sections: [IndexSection]
    let allKeys: [String]

    var timeSinceLastHeartbeat: Double? { numbers["time_since_last_heartbeat"] }
    var memoryThrottleSeconds: Double? {
        numbers["duration_memory_throttle_seconds"] ?? numbers["duration_memory_throttle"]
    }
    var memoryThrottleCount: Double? { numbers["count_memory_throttle"] }
    var thermalThrottleCount: Double? { numbers["count_thermal_throttle"] }
    var pid: Double? { numbers["pid"] ?? numbers["process_id"] ?? numbers["_reportPID"] }
    var uptime: Double? {
        numbers["time_since_launch_1"] ?? numbers["time_since_launch"] ?? numbers["uptime"]
    }

    var primary: IndexSection? {
        sections.first(where: { $0.id == "index_c" }) ?? sections.first
    }

    var totalDocids: Double {
        sections.compactMap { $0.docids }.reduce(0, +)
    }
}

enum HeartbeatParser {
    static func load(path: String, mtime: Date, size: Int, data: Data) -> Heartbeat? {
        guard let root = propertyList(from: data) else { return nil }
        var flat: [String: Any] = [:]
        flatten(root, prefix: "", into: &flat)
        var numbers: [String: Double] = [:]
        var texts: [String: String] = [:]
        for (k, v) in flat {
            if let n = v as? NSNumber { numbers[k] = n.doubleValue }
            else if let d = v as? Date { numbers[k] = d.timeIntervalSince1970 }
            else if let s = v as? String { texts[k] = s }
        }
        let sections = buildSections(numbers)
        return Heartbeat(path: path, mtime: mtime, size: size, fetchedAt: Date(),
                         numbers: numbers, texts: texts, sections: sections,
                         allKeys: flat.keys.sorted())
    }

    static func propertyList(from data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        var fmt = PropertyListSerialization.PropertyListFormat.xml
        if let any = try? PropertyListSerialization.propertyList(from: data, options: [], format: &fmt) {
            if let d = any as? [String: Any] { return d }
            if let d = any as? [AnyHashable: Any] { return Shim.dict(d) }
            return ["root": any]
        }
        // Tolerate leading BOM / whitespace before the XML declaration.
        if let text = String(data: data, encoding: .utf8),
           let range = text.range(of: "<?xml") ?? text.range(of: "<plist") {
            let trimmed = String(text[range.lowerBound...])
            if let d = trimmed.data(using: .utf8),
               let any = try? PropertyListSerialization.propertyList(from: d, options: [], format: &fmt) {
                if let dd = any as? [String: Any] { return dd }
                if let dd = any as? [AnyHashable: Any] { return Shim.dict(dd) }
            }
        }
        return nil
    }

    static func flatten(_ any: Any, prefix: String, into out: inout [String: Any]) {
        if let d = any as? [String: Any] {
            for (k, v) in d {
                flatten(v, prefix: prefix.isEmpty ? k : prefix + "_" + k, into: &out)
            }
        } else if let d = any as? [AnyHashable: Any] {
            for (k, v) in d {
                let ks = String(describing: k)
                flatten(v, prefix: prefix.isEmpty ? ks : prefix + "_" + ks, into: &out)
            }
        } else if let arr = any as? [Any] {
            for (i, v) in arr.enumerated() {
                flatten(v, prefix: "\(prefix)_\(i)", into: &out)
            }
        } else if !prefix.isEmpty {
            out[prefix] = any
        }
    }

    static func buildSections(_ n: [String: Double]) -> [IndexSection] {
        var prefixes = Set<String>()
        for k in n.keys where k.hasSuffix("_num_docids") {
            prefixes.insert(String(k.dropLast("_num_docids".count)))
        }
        for known in ["index_c", "index_priority"] {
            if n.keys.contains(where: { $0.hasPrefix(known + "_") }) { prefixes.insert(known) }
        }
        let ordered = prefixes.sorted { a, b in
            if a == "index_c" { return b != "index_c" }
            if b == "index_c" { return false }
            if a == "index_priority" { return b != "index_priority" }
            if b == "index_priority" { return false }
            return a < b
        }
        return ordered.map { makeSection(prefix: $0, n: n) }
    }

    /// Look for `<prefix>_<suffix>` exactly first, then any key under the prefix that ends with the suffix.
    static func pick(_ n: [String: Double], _ prefix: String, _ suffixes: [String]) -> Double? {
        for s in suffixes {
            if let v = n[prefix + "_" + s] { return v }
        }
        let scoped = n.filter { $0.key.hasPrefix(prefix + "_") }
        for s in suffixes {
            if let hit = scoped.first(where: { $0.key.hasSuffix(s) }) { return hit.value }
        }
        return nil
    }

    static func makeSection(prefix: String, n: [String: Double]) -> IndexSection {
        var s = IndexSection(id: prefix)
        s.docids = pick(n, prefix, ["num_docids", "docids", "num_documents", "count_docids"])
        s.sizeBytes = pick(n, prefix, ["size_bytes", "index_size_bytes", "total_size_bytes", "size"])
        s.numFile = pick(n, prefix, ["num_file", "num_files", "file_count"])
        s.nonCompacted = pick(n, prefix, [
            "num_index_gen_non_compacted", "index_gen_non_compacted",
            "num_non_compacted", "non_compacted"
        ])
        s.mergeEndAge = pick(n, prefix, ["time_since_merge_end"])
        s.mergeStartAge = pick(n, prefix, ["time_since_merge_start"])
        s.syncEndAge = pick(n, prefix, ["time_since_sync_end"])
        s.openDirtyAge = pick(n, prefix, ["time_since_last_open_dirty"])

        s.add = QueueCount(
            journaled: pick(n, prefix, ["count_add_journaled", "add_journaled", "journaled_add"]),
            processed: pick(n, prefix, ["count_add_processed", "add_processed", "processed_add"])
        )
        s.update = QueueCount(
            journaled: pick(n, prefix, ["count_update_journaled", "update_journaled", "journaled_update"]),
            processed: pick(n, prefix, ["count_update_processed", "update_processed", "processed_update"])
        )
        s.delete = QueueCount(
            journaled: pick(n, prefix, ["count_delete_journaled", "delete_journaled", "journaled_delete"]),
            processed: pick(n, prefix, ["count_delete_processed", "delete_processed", "processed_delete"])
        )

        let known = Set([
            "num_docids", "docids", "num_documents", "count_docids",
            "size_bytes", "index_size_bytes", "total_size_bytes", "size",
            "num_file", "num_files", "file_count", "num_index_gen_non_compacted",
            "index_gen_non_compacted", "num_non_compacted",
            "time_since_merge_end", "time_since_merge_start", "time_since_sync_end",
            "time_since_last_open_dirty", "count_add_journaled", "count_add_processed",
            "count_update_journaled", "count_update_processed",
            "count_delete_journaled", "count_delete_processed"
        ])
        for (k, v) in n where k.hasPrefix(prefix + "_") {
            let tail = String(k.dropFirst(prefix.count + 1))
            if let tailEnd = known.first(where: { tail.hasSuffix($0) }), tail == tailEnd { continue }
            if tail.contains("journal") || tail.contains("process") { continue }
            s.extraNumbers[tail] = v
        }
        return s
    }
}


// MARK: - Rust core snapshot bridge

extension Heartbeat {
    /// Build the app's model from the Rust core's `iw_parse` JSON.
    /// Keeps the same field names the rest of the app already reads.
    static func fromRust(path: String, mtime: Date, size: Int,
                         snapshot: [String: Any], rawNumbers: [String: Any], rawTexts: [String: Any]) -> Heartbeat? {
        guard let idx = snapshot["idx"] as? [String: Any], !idx.isEmpty else { return nil }
        var numbers: [String: Double] = [:]
        for (k, v) in rawNumbers {
            if let n = v as? NSNumber { numbers[k] = n.doubleValue }
        }
        var texts: [String: String] = [:]
        for (k, v) in rawTexts {
            if let s = v as? String { texts[k] = s }
        }

        func op(_ e: [String: Any], _ key: String) -> QueueCount {
            guard let d = e[key] as? [String: Any] else { return QueueCount() }
            return QueueCount(journaled: (d["journaled"] as? NSNumber)?.doubleValue,
                              processed: (d["processed"] as? NSNumber)?.doubleValue)
        }
        let mapped: Set<String> = ["docids", "size", "files", "gen_non_compacted", "merge_end",
                                   "merge_start", "sync_end", "dirty_open", "add", "delete", "update", "backlog"]

        var sections: [IndexSection] = []
        for (id, raw) in idx {
            guard let e = raw as? [String: Any] else { continue }
            var s = IndexSection(id: id)
            s.docids = (e["docids"] as? NSNumber)?.doubleValue
            s.sizeBytes = (e["size"] as? NSNumber)?.doubleValue
            s.numFile = (e["files"] as? NSNumber)?.doubleValue
            s.nonCompacted = (e["gen_non_compacted"] as? NSNumber)?.doubleValue
            s.mergeEndAge = (e["merge_end"] as? NSNumber)?.doubleValue
            s.mergeStartAge = (e["merge_start"] as? NSNumber)?.doubleValue
            s.syncEndAge = (e["sync_end"] as? NSNumber)?.doubleValue
            s.openDirtyAge = (e["dirty_open"] as? NSNumber)?.doubleValue
            s.add = op(e, "add")
            s.update = op(e, "update")
            s.delete = op(e, "delete")
            var extras: [String: Double] = [:]
            for (k, v) in e where !mapped.contains(k) {
                if let n = v as? NSNumber { extras[k] = n.doubleValue }
            }
            s.extraNumbers = extras
            sections.append(s)
        }
        sections.sort { a, b in
            if a.id == "index_c" { return b.id != "index_c" }
            if b.id == "index_c" { return false }
            if a.id == "index_priority" { return b.id != "index_priority" }
            if b.id == "index_priority" { return false }
            return a.id < b.id
        }

        return Heartbeat(path: path, mtime: mtime, size: size, fetchedAt: Date(),
                         numbers: numbers, texts: texts, sections: sections,
                         allKeys: numbers.keys.sorted())
    }
}
