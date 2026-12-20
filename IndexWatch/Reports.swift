import Foundation

enum ReportKind {
    case diskWrite, jetsam, cpu, power, crash, other

    init(name: String) {
        let n = name.lowercased()
        if n.contains("jetsam") { self = .jetsam }
        else if n.contains("diskwrites") { self = .diskWrite }
        else if n.contains("cpu_resource") { self = .cpu }
        else if n.contains("power") || n.contains("energy") { self = .power }
        else if n.hasSuffix(".ips") { self = .crash }
        else { self = .other }
    }

    var title: String {
        switch self {
        case .diskWrite: return "磁盘写入超限"
        case .jetsam: return "内存压力 (Jetsam)"
        case .cpu: return "CPU 功耗超限"
        case .power: return "功耗报告"
        case .crash: return "崩溃/资源报告"
        case .other: return "其他日志"
        }
    }

    var symbol: String {
        switch self {
        case .diskWrite: return "internaldrive"
        case .jetsam: return "memorychip"
        case .cpu: return "flame"
        case .power: return "bolt"
        case .crash: return "exclamationmark.triangle"
        case .other: return "doc"
        }
    }
}

struct ReportFile: Identifiable, Equatable, Sendable {
    let path: String
    let name: String
    let mtime: Date
    let size: Int
    let dir: String
    var id: String { path }
    var kind: ReportKind { ReportKind(name: name) }
    var isRetired: Bool { dir.contains("Retired") }
}

struct ReportFact: Identifiable, Equatable, Sendable {
    let id = UUID()
    let label: String
    let value: String
    let highlight: Bool
}

struct ReportSummary {
    var header: [(String, String)] = []
    var facts: [ReportFact] = []
    var flattened: [(String, String)] = []
    var raw: String = ""
    var note: String = ""
    var truncated: Bool = false
}

enum ReportParser {
    static let maxRead: UInt64 = 512 * 1024

    static func summarise(name: String, rawText: String, truncated: Bool) -> ReportSummary {
        var out = ReportSummary()
        out.raw = rawText
        out.truncated = truncated

        // Header line (JSON on iOS 15+ .ips files)
        let lines = rawText.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        var payloadText = ""
        if let first = lines.first, first.hasPrefix("{"), let data = first.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let dict = Shim.dict(obj)
            let order = ["timestamp", "app_name", "bundleID", "bug_type", "os_version", "incident_id"]
            for k in order where dict[k] != nil {
                out.header.append((k, display(dict[k])))
            }
            for k in dict.keys.sorted() where !order.contains(k) {
                out.header.append((k, display(dict[k])))
            }
            payloadText = lines.count > 1 ? lines[1] : ""
        } else {
            payloadText = rawText
        }

        var flat: [String: Any] = [:]
        if let data = payloadText.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            flatten(obj, prefix: "", into: &flat)
            out.note = "负载为 JSON"
        } else {
            // Legacy text payload: collect "Key: Value" lines.
            for line in payloadText.split(separator: "\n").map(String.init) {
                guard let r = line.range(of: ":") else { continue }
                let k = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let v = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !k.isEmpty && k.count <= 64 && !v.isEmpty { flat[k] = v }
            }
            out.note = flat.isEmpty ? "未能解析负载结构" : "负载为文本 key: value 格式"
        }

        // Flattened listing for the raw-fields disclosure
        for k in flat.keys.sorted() {
            let v = display(flat[k])
            if v.count <= 160 { out.flattened.append((k, v)) }
        }

        out.facts = makeFacts(kind: ReportKind(name: name), flat: flat, raw: rawText)
        if out.facts.isEmpty && flat.isEmpty {
            out.note += " · 仅显示原文"
        }
        return out
    }

    private static func display(_ any: Any?) -> String {
        guard let any = any else { return "" }
        if let d = any as? [Any] { return "[\(d.count) 项]" }
        if let d = any as? [AnyHashable: Any] { return "{\(d.count) 字段}" }
        if let n = any as? NSNumber { return n.stringValue }
        if let s = any as? String { return s }
        if let d = any as? Date { return Fmt.dateTime(d) }
        return String(describing: any)
    }

    private static func flatten(_ any: Any, prefix: String, into out: inout [String: Any]) {
        if let dict = any as? [String: Any] {
            for (k, v) in dict {
                flatten(v, prefix: prefix.isEmpty ? k : prefix + "." + k, into: &out)
            }
        } else if let arr = any as? [Any] {
            for (i, v) in arr.enumerated() where i < 40 {
                flatten(v, prefix: "\(prefix)[\(i)]", into: &out)
            }
        } else if !prefix.isEmpty {
            out[prefix] = any
        }
    }

    private static func number(_ d: [String: Any], _ key: String) -> Double? {
        if let n = d[key] as? NSNumber { return n.doubleValue }
        if let s = d[key] as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func findNumber(_ flat: [String: Any], tokens: [String], exclude: [String] = []) -> (String, Double)? {
        for key in flat.keys.sorted() {
            let lower = key.lowercased()
            guard tokens.allSatisfy({ lower.contains($0) }) else { continue }
            if exclude.contains(where: { lower.contains($0) }) { continue }
            if let v = number(flat, key) { return (key, v) }
        }
        return nil
    }

    private static func findString(_ flat: [String: Any], tokens: [String]) -> (String, String)? {
        for key in flat.keys.sorted() {
            let lower = key.lowercased()
            guard tokens.allSatisfy({ lower.contains($0) }) else { continue }
            if let s = flat[key] as? String, !s.isEmpty { return (key, s) }
        }
        return nil
    }

    private static func makeFacts(kind: ReportKind, flat: [String: Any], raw: String) -> [ReportFact] {
        var facts: [ReportFact] = []
        func add(_ label: String, _ value: String, highlight: Bool = false) {
            facts.append(ReportFact(label: label, value: value, highlight: highlight))
        }

        if kind == .jetsam {
            if let m = firstMatch(in: raw, pattern: "\"largestProcess\"\\s*:\\s*\"([^\"]+)\"") {
                add("最大内存进程", m, highlight: true)
            }
            if let total = findNumber(flat, tokens: ["physical", "footprint"]) {
                add("物理内存占用", Fmt.bytes(total.1))
            }
            if let pages = findNumber(flat, tokens: ["page", "size"]) {
                add("页大小字段", Fmt.grouped(pages.1))
            }
        }

        let bytesHit = findNumber(flat, tokens: ["written", "byte"])
            ?? findNumber(flat, tokens: ["bytes", "written"])
            ?? findNumber(flat, tokens: ["write", "bytes"], exclude: ["rate", "limit", "threshold"])
        let durationHit = findNumber(flat, tokens: ["duration"])
            ?? findNumber(flat, tokens: ["window"])
            ?? findNumber(flat, tokens: ["elapsed"])
        let thresholdHit = findNumber(flat, tokens: ["threshold"])
        let actionHit = findString(flat, tokens: ["action"])
        let pidHit = findNumber(flat, tokens: ["pid"], exclude: ["ppid"])
        let energyHit = findNumber(flat, tokens: ["energy"])

        if let b = bytesHit {
            add("写入量（\(b.0)）", "\(Fmt.bytes(b.1))（\(Fmt.grouped(b.1)) B）", highlight: true)
        }
        if let d = durationHit, d.1 > 0 {
            add("统计时长（\(d.0)）", Fmt.duration(d.1))
        }
        if let b = bytesHit, let d = durationHit, d.1 > 0 {
            let perSec = b.1 / d.1
            add("平均写入速率", "\(String(format: "%.2f", perSec / 1024)) KB/s · \(Fmt.bytes(perSec))/s", highlight: true)
            if let t = thresholdHit, t.1 > 0 {
                let ratio = b.1 / t.1
                add("写入量 / 阈值", String(format: "%.2f 倍", ratio), highlight: ratio > 1)
                add("阈值字段（\(t.0)）", "\(Fmt.grouped(t.1, digits: 2))（单位以原文为准）")
            }
        } else if let t = thresholdHit {
            add("阈值字段（\(t.0)）", "\(Fmt.grouped(t.1, digits: 2))（单位以原文为准）")
        }
        if let a = actionHit { add("处理动作", a.1) }
        if let p = pidHit { add("进程 PID", String(format: "%.0f", p.1)) }
        if let e = energyHit { add("能量", "\(Fmt.grouped(e.1)) uWh") }
        if let s = findNumber(flat, tokens: ["sampling", "count"]) ?? findNumber(flat, tokens: ["sample", "count"]) {
            add("采样数（\(s.0)）", String(format: "%.0f", s.1))
        }
        return facts
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let m = re.firstMatch(in: text, options: [], range: range), m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
