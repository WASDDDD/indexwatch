import Foundation

struct FIProbe: Identifiable, Equatable, Sendable {
    let id = UUID()
    let service: String
    let api: String
    let ok: Bool
    let roots: [String]
    let error: String
    let events: [String]
}

struct FITriggerOutcome: Sendable {
    let ok: Bool
    let value: Int64
    let error: String
    let events: [String]
}

struct FITriggerReport: Equatable, Sendable {
    let ok: Bool
    let lines: [String]
    var text: String { lines.joined(separator: "\n") }
}

/// Talks to fileindexerd's private XPC listener (FileIndexerDaemon.FileIndexerProtocol).
enum SystemTrigger {
    static let candidateServices: [String] = [
        "com.apple.fileindexerd",
        "com.apple.fileindexerd.indexing",
        "com.apple.fileindexerd.service",
        "com.apple.fileindexerd.xpc",
        "com.apple.fileindexerd.scan",
        "com.apple.fileindexerd.index",
    ]

    static let indexDropNotification = "com.apple.fileIndexer.indexDrop"

    static func discover() -> (services: [String], notes: [String], job: [String], launchNames: [String]) {
        let d = Shim.dict(fi_discover_services())
        let found = (d["services"] as? [Any])?.compactMap { $0 as? String } ?? []
        let notes = (d["notes"] as? [Any])?.compactMap { $0 as? String } ?? []
        let job = (d["job"] as? [Any])?.compactMap { $0 as? String } ?? []
        let launch = (d["launch_events"] as? [Any])?.compactMap { $0 as? String } ?? []
        var out: [String] = []
        for s in found + candidateServices where !out.contains(s) { out.append(s) }
        return (out, notes, job, launch)
    }

    /// Task definition (job lines) and LaunchEvents notification / event names.
    static func jobInfo() -> (job: [String], launchNames: [String]) {
        let d = discover()
        return (d.job, d.launchNames)
    }

    private static func dedupeAdjacent(_ lines: [String]) -> [String] {
        var out: [String] = []
        for l in lines where out.last != l { out.append(l) }
        return out
    }

    static func probe(_ service: String, timeout: Double = 1.5) -> FIProbe {
        let d = Shim.dict(fi_probe(service, timeout))
        return FIProbe(service: service,
                       api: Shim.str(d, "api"),
                       ok: Shim.bool(d, "ok"),
                       roots: (d["roots"] as? [Any])?.compactMap { $0 as? String } ?? [],
                       error: Shim.str(d, "error"),
                       events: (d["events"] as? [Any])?.compactMap { $0 as? String } ?? [])
    }

    static func trigger(_ service: String, api: String, action: String,
                        rootID: String?, timeout: Double = 4.0) -> FITriggerOutcome {
        let d = Shim.dict(fi_trigger(service, api, action, rootID, timeout))
        return FITriggerOutcome(ok: Shim.bool(d, "ok"),
                                value: Int64(Shim.double(d, "value") ?? 0),
                                error: Shim.str(d, "error"),
                                events: (d["events"] as? [Any])?.compactMap { $0 as? String } ?? [])
    }

    static func postNotification(_ name: String) -> (Int32, String) {
        let code = fi_darwin_post(name)?.int32Value ?? -1
        if code == 0 { return (0, "notify_post 已投递 \(name)") }
        return (code, "notify_post 返回状态码 \(code)")
    }

    static func statusText(_ v: Int64) -> String {
        "状态码 \(v)"
    }

    /// Discover a responsive service, then run `action` (start/stop) for every root.
    /// queueFirst also sends queueScanFor: before starting (iOS 27 API only).
    static func run(action: String, queueFirst: Bool = false) -> FITriggerReport {
        var lines: [String] = []
        let d = discover()
        let services = d.services
        for n in d.notes { lines.append("· " + n) }
        if !d.launchNames.isEmpty {
            lines.append("LaunchEvents 名称：" + d.launchNames.joined(separator: "、"))
        }
        lines.append("候选服务：" + services.joined(separator: "、"))

        var hit: FIProbe? = nil
        for s in services {
            let p = probe(s)
            if p.ok {
                lines.append("✓ \(s) 响应（协议 \(p.api)）")
                lines.append("  roots：" + (p.roots.isEmpty ? "（空）" : p.roots.joined(separator: "、")))
                hit = p
                break
            } else {
                lines.append("✗ \(s)：\(p.error)")
                for ev in p.events.prefix(4) { lines.append("    " + ev) }
            }
        }
        guard let p = hit else {
            lines.append("没有服务响应。NSCocoaErrorDomain 4099 / 4097「无法与帮助程序通信」表示连接被立即作废，通常是 App 沙盒拒绝 mach-lookup，此时 App 内无法直连该守护进程。")
            return FITriggerReport(ok: false, lines: dedupeAdjacent(lines))
        }

        var allOK = true
        if p.api == "27" {
            let roots = p.roots.isEmpty ? [""] : p.roots
            for root in roots {
                let label = root.isEmpty ? "（空 root）" : root
                if queueFirst {
                    let q = trigger(p.service, api: "27", action: "queue", rootID: root)
                    lines.append((q.ok ? "✓" : "✗") + " queue \(label)：" + (q.ok ? "已排队" : q.error))
                    if !q.ok { allOK = false }
                }
                let r = trigger(p.service, api: "27", action: action, rootID: root)
                lines.append((r.ok ? "✓" : "✗") + " \(action) \(label)：" + (r.ok ? "完成" : r.error))
                if !r.ok { allOK = false }
                let st = trigger(p.service, api: "27", action: "status", rootID: root)
                if st.ok { lines.append("  \(label) " + statusText(st.value)) }
            }
        } else {
            let r = trigger(p.service, api: "26", action: action, rootID: nil)
            lines.append((r.ok ? "✓" : "✗") + " \(action)：" + (r.ok ? "完成" : r.error))
            if !r.ok { allOK = false }
            let st = trigger(p.service, api: "26", action: "status", rootID: nil)
            if st.ok { lines.append("  " + statusText(st.value)) }
        }
        return FITriggerReport(ok: allOK, lines: dedupeAdjacent(lines))
    }
}
