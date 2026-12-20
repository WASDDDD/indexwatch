import Foundation
import SwiftUI
import UIKit
import UserNotifications

struct SectionRates: Equatable, Sendable {
    var add: Double = 0
    var update: Double = 0
    var delete: Double = 0
    var docids: Double = 0
}

struct Rates: Equatable, Sendable {
    var bySection: [String: SectionRates] = [:]
    var interval: Double = 0
    func forSection(_ id: String) -> SectionRates { bySection[id] ?? SectionRates() }
}

struct ChangeEvent: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case info, good, warn, bad }
    let id = UUID()
    let time: Date
    let kind: Kind
    let title: String
    let detail: String
}

struct Notice: Identifiable, Equatable, Sendable {
    enum Severity: Sendable { case info, warn, bad }
    let key: String
    let severity: Severity
    let text: String
    var id: String { key }
}

struct TrendPoint: Identifiable, Sendable {
    let id = UUID()
    let t: Double
    let v: Double
}

enum TrendMetric: String, CaseIterable, Identifiable {
    case docids = "Docids"
    case backlog = "积压"
    case gens = "分代"
    case mergeAge = "合并间隔"
    case size = "索引体积"
    var id: String { rawValue }
}

enum DiffEngine {
    static func diff(prev: Heartbeat, cur: Heartbeat) -> [ChangeEvent] {
        let dt = max(1, cur.mtime.timeIntervalSince(prev.mtime))
        var out: [(ChangeEvent.Kind, String, String)] = []

        if let pp = prev.pid, let cp = cur.pid, Int(pp) != Int(cp) {
            out.append((.info, "进程重启", "PID \(Int(pp)) → \(Int(cp))"))
        }
        if let pt = prev.memoryThrottleSeconds, let ct = cur.memoryThrottleSeconds, ct > pt + 1 {
            out.append((.warn, "内存节流 +\(Fmt.duration(ct - pt))", "累计 \(Fmt.duration(ct))"))
        } else if let pt = prev.memoryThrottleSeconds, let ct = cur.memoryThrottleSeconds, ct + 1 < pt {
            out.append((.good, "内存节流计时清零", "\(Fmt.duration(pt)) → \(Fmt.duration(ct))"))
        }
        if let pt = prev.memoryThrottleCount, let ct = cur.memoryThrottleCount, ct > pt {
            out.append((.warn, "内存节流触发 \(Int(ct - pt)) 次", "累计 \(Int(ct)) 次"))
        }
        if let pt = prev.thermalThrottleCount, let ct = cur.thermalThrottleCount, ct > pt {
            out.append((.warn, "热节流触发 \(Int(ct - pt)) 次", "累计 \(Int(ct)) 次"))
        }

        let prevSecs = Dictionary(prev.sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for cs in cur.sections {
            let name = cs.displayName
            guard let ps = prevSecs[cs.id] else {
                out.append((.info, "出现\(name)", "docids \(Fmt.grouped(cs.docids ?? 0))"))
                continue
            }
            if let pd = ps.docids, let cd = cs.docids, Int(pd) != Int(cd) {
                let d = cd - pd
                out.append((d > 0 ? .info : .good, "\(name) docids \(Fmt.delta(d))",
                            "\(Fmt.grouped(pd)) → \(Fmt.grouped(cd))"))
            }
            if let pg = ps.nonCompacted, let cg = cs.nonCompacted, Int(pg) != Int(cg) {
                let up = cg > pg
                out.append((up ? .warn : .good, "\(name) 未压缩分代 \(up ? "增加" : "减少")",
                            "\(Int(pg)) → \(Int(cg))"))
            }
            if let pe = ps.mergeEndAge, let ce = cs.mergeEndAge, ce + 2 < pe {
                var durText = ""
                if let psStart = ps.mergeStartAge {
                    durText = "，历时 \(Fmt.duration(psStart + dt))"
                }
                out.append((.good, "\(name) 合并完成", "距上次合并结束计时已重置\(durText)"))
            }
            if let pstart = ps.mergeStartAge, let cstart = cs.mergeStartAge, cstart + 2 < pstart {
                out.append((.info, "\(name) 合并开始", "merge_start 计时已重置"))
            }
            for (label, pq, cq) in [("新增", ps.add, cs.add), ("更新", ps.update, cs.update), ("删除", ps.delete, cs.delete)] {
                if let pj = pq.journaled, let cj = cq.journaled, cj + 1 < pj {
                    out.append((.warn, "\(name) \(label)计数重置",
                                "journaled \(Fmt.grouped(pj)) → \(Fmt.grouped(cj))，索引会话可能已重启"))
                }
            }
        }
        return out.map { ChangeEvent(time: cur.fetchedAt, kind: $0.0, title: $0.1, detail: $0.2) }
    }

    static func rates(prev: Heartbeat, cur: Heartbeat) -> Rates {
        let dt = max(1, cur.mtime.timeIntervalSince(prev.mtime))
        var rates = Rates()
        rates.interval = dt
        let prevSecs = Dictionary(prev.sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for cs in cur.sections {
            guard let ps = prevSecs[cs.id] else { continue }
            var r = SectionRates()
            func rate(_ p: QueueCount, _ c: QueueCount) -> Double {
                guard let pp = p.processed, let cp = c.processed, cp >= pp else { return 0 }
                return (cp - pp) / dt
            }
            r.add = rate(ps.add, cs.add)
            r.update = rate(ps.update, cs.update)
            r.delete = rate(ps.delete, cs.delete)
            if let pd = ps.docids, let cd = cs.docids, cd >= pd { r.docids = (cd - pd) / dt }
            rates.bySection[cs.id] = r
        }
        return rates
    }
}

@MainActor
final class MonitorModel: ObservableObject {
    enum Phase {
        case disconnected, idle, rebuilding, merging, stalled, throttled

        var label: String {
            switch self {
            case .disconnected: return "未接入"
            case .idle: return "空闲"
            case .rebuilding: return "重建中"
            case .merging: return "合并中"
            case .stalled: return "合并停滞"
            case .throttled: return "被节流"
            }
        }
    }

    // MARK: access state
    @Published var accessReady = false
    @Published var bootstrapping = false
    @Published var accessSteps: [AccessStep] = []
    @Published var candidates: [Candidate] = []
    @Published var discoveryNote = ""
    @Published var scanning = false

    // MARK: monitoring state
    @Published var selectedPath: String = ""
    @Published var latest: Heartbeat? = nil
    @Published var docAlerts: [RustAlert] = []
    @Published var pipeline: PipelineSummary? = nil
    @Published var rustVersion: String = RustCore.version
    @Published var historyRows = 0
    @Published var historyMessage: String? = nil
    @Published var history: [Heartbeat] = []
    @Published var events: [ChangeEvent] = []
    @Published var rates = Rates()
    @Published var now = Date()
    @Published var isPolling = false
    @Published var isPaused = false
    @Published var lastBackupPath: String? = nil
    @Published var fileExists = true
    @Published var fileMtime: Date? = nil
    @Published var fileSize = 0
    @Published var lastError: String? = nil
    @Published var dirStat: DirectoryStat? = nil
    @Published var dirRate: Double = 0

    // MARK: shim log
    @Published var shimLog: [String] = []

    // MARK: settings
    @Published var pollInterval: Double {
        didSet { UserDefaults.standard.set(pollInterval, forKey: "pollInterval") }
    }
    @Published var keepAwake: Bool {
        didSet {
            UserDefaults.standard.set(keepAwake, forKey: "keepAwake")
            applyIdleSetting()
        }
    }
    @Published var alertsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(alertsEnabled, forKey: "alertsEnabled")
            if alertsEnabled { requestNotificationAuth() } else { rearmAlerts() }
        }
    }
    @Published var mergeStaleHours: Double {
        didSet { UserDefaults.standard.set(mergeStaleHours, forKey: "mergeStaleHours") }
    }
    @Published var genWarnThreshold: Double {
        didSet { UserDefaults.standard.set(genWarnThreshold, forKey: "genWarnThreshold") }
    }
    @Published var deleteBacklogThreshold: Double {
        didSet { UserDefaults.standard.set(deleteBacklogThreshold, forKey: "deleteBacklogThreshold") }
    }

    // MARK: private
    private var pollTask: Task<Void, Never>?
    private var lastReadMtime: Date? = nil
    private var lastReadSize: Int = -1
    private var pollCounter = 0
    private var lastDirTime: Date? = nil
    private var lastDirBytes: Double? = nil
    private var notifiedKeys = Set<String>()
    private var loggerInstalled = false
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var didBootstrapOnce = false

    var historyURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("indexwatch_history.jsonl")
    }
    var historyCSVURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("indexwatch_history.csv")
    }
    private let docPrevURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("indexwatch_doc_prev.json")
    }()

    init() {
        let d = UserDefaults.standard
        pollInterval = d.object(forKey: "pollInterval") as? Double ?? 1.0
        keepAwake = d.object(forKey: "keepAwake") as? Bool ?? true
        alertsEnabled = d.object(forKey: "alertsEnabled") as? Bool ?? true
        mergeStaleHours = d.object(forKey: "mergeStaleHours") as? Double ?? 12.0
        genWarnThreshold = d.object(forKey: "genWarnThreshold") as? Double ?? 10.0
        deleteBacklogThreshold = d.object(forKey: "deleteBacklogThreshold") as? Double ?? 5000
        selectedPath = d.string(forKey: "selectedPath") ?? ""
    }

    // MARK: - lifecycle

    func start() {
        installLogger()
        applyIdleSetting()
        refreshHistoryInfo()
        if !didBootstrapOnce {
            didBootstrapOnce = true
            bootstrap()
        } else if accessReady {
            if pollTask == nil && !isPaused { startPolling() }
        } else if !bootstrapping {
            bootstrap()
        }
    }

    func installLogger() {
        guard !loggerInstalled else { return }
        loggerInstalled = true
        hd_set_logger { [weak self] line in
            let text = line ?? ""
            DispatchQueue.main.async {
                self?.appendShimLog(text)
            }
        }
    }

    private func appendShimLog(_ line: String) {
        let stamped = "\(Fmt.clock(Date()))  \(line)"
        shimLog.append(stamped)
        if shimLog.count > 400 { shimLog.removeFirst(shimLog.count - 400) }
    }

    func clearShimLog() { shimLog.removeAll() }

    func applyIdleSetting() {
        UIApplication.shared.isIdleTimerDisabled = keepAwake && accessReady
    }

    // MARK: - access / discovery

    func bootstrap() {
        guard !bootstrapping else { return }
        bootstrapping = true
        accessReady = false
        accessSteps = []
        discoveryNote = "正在接入…"
        let onStep: (AccessStep) -> Void = { [weak self] step in
            Task { @MainActor in self?.accessSteps.append(step) }
        }
        Task.detached(priority: .userInitiated) {
            let ok = AccessManager.acquire(onStep: onStep)
            var result = DiscoveryResult()
            if ok { result = AccessManager.discover() }
            let candidates = result.candidates
            let note = result.notes.joined(separator: "；")
            let visited = result.visitedDirs
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.accessReady = ok
                self.candidates = candidates
                self.bootstrapping = false
                self.applyIdleSetting()
                if ok {
                    self.discoveryNote = note.isEmpty ? "已检查 \(visited) 个目录" : "\(note)（共 \(visited) 个目录）"
                    if self.selectedPath.isEmpty || !candidates.contains(where: { $0.path == self.selectedPath }) {
                        self.selectedPath = self.defaultCandidate(candidates)?.path ?? ""
                        UserDefaults.standard.set(self.selectedPath, forKey: "selectedPath")
                    }
                    self.startPolling()
                } else {
                    self.discoveryNote = "接入未完成，请查看上方步骤"
                }
            }
        }
    }

    private func defaultCandidate(_ list: [Candidate]) -> Candidate? {
        // Freshest heartbeat file wins; "last" only breaks ties.
        list.sorted { a, b in
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            let al = a.name.contains("last"), bl = b.name.contains("last")
            if al != bl { return al }
            return a.name < b.name
        }.first
    }

    func rescan() {
        guard accessReady, !scanning else { return }
        scanning = true
        Task.detached(priority: .userInitiated) {
            let result = AccessManager.discover()
            let candidates = result.candidates
            let note = result.notes.joined(separator: "；")
            let visited = result.visitedDirs
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.scanning = false
                self.candidates = candidates
                self.discoveryNote = note.isEmpty ? "已检查 \(visited) 个目录" : "\(note)（共 \(visited) 个目录）"
                if !candidates.isEmpty && !candidates.contains(where: { $0.path == self.selectedPath }) {
                    self.select(path: self.defaultCandidate(candidates)?.path ?? candidates[0].path)
                }
            }
        }
    }

    func selectManual(path raw: String) {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/var/") { p = "/private" + p }
        guard p.hasPrefix("/") else {
            lastError = "需要填写以 / 开头的完整路径"
            return
        }
        select(path: p, force: true)
    }

    func select(path: String, force: Bool = false) {
        guard path != selectedPath || force else { return }
        selectedPath = path
        UserDefaults.standard.set(path, forKey: "selectedPath")
        latest = nil
        history = []
        events = []
        rates = Rates()
        lastReadMtime = nil
        lastReadSize = -1
        lastError = nil
        dirStat = nil
        dirRate = 0
        lastDirTime = nil
        lastDirBytes = nil
        docAlerts = []
        rearmAlerts()
        pollCounter = 0
    }

    // MARK: - polling

    func startPolling() {
        pollTask?.cancel()
        isPaused = false
        isPolling = true
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                let iv = self?.pollInterval ?? 1.0
                try? await Task.sleep(nanoseconds: UInt64(max(0.25, iv) * 1_000_000_000))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        isPolling = false
    }

    func pausePolling() {
        stopPolling()
        isPaused = true
    }

    func resumePolling() {
        isPaused = false
        startPolling()
    }

    func togglePaused() {
        if isPaused { resumePolling() } else { pausePolling() }
    }

    /// Keep only the newest sample so the trend chart restarts from here.
    func resetBaseline() {
        history = latest.map { [$0] } ?? []
        events = []
        rates = Rates()
        rearmAlerts()
    }

    /// Write a JSON diagnostics bundle to the temporary directory and return its URL.
    func exportDiagnostics() -> URL? {
        var root: [String: Any] = [:]
        root["exportedAt"] = ISO8601DateFormatter().string(from: Date())
        root["heartbeatPath"] = selectedPath
        root["pollInterval"] = pollInterval
        root["fileExists"] = fileExists
        if let m = fileMtime { root["fileMtime"] = ISO8601DateFormatter().string(from: m) }
        root["fileSize"] = fileSize
        if let hb = latest {
            let hbDict: [String: Any] = [
                "numbers": hb.numbers,
                "texts": hb.texts,
                "mtime": ISO8601DateFormatter().string(from: hb.mtime),
            ]
            root["heartbeat"] = hbDict
            root["sections"] = hb.sections.map { sec -> [String: Any] in
                var d: [String: Any] = ["id": sec.id]
                if let v = sec.docids { d["docids"] = v }
                if let v = sec.sizeBytes { d["sizeBytes"] = v }
                if let v = sec.numFile { d["numFile"] = v }
                if let v = sec.nonCompacted { d["nonCompacted"] = v }
                if let v = sec.mergeEndAge { d["mergeEndAge"] = v }
                if let v = sec.mergeStartAge { d["mergeStartAge"] = v }
                if let v = sec.syncEndAge { d["syncEndAge"] = v }
                if let v = sec.openDirtyAge { d["openDirtyAge"] = v }
                let add: [String: Any] = ["journaled": sec.add.journaled ?? -1, "processed": sec.add.processed ?? -1]
                let upd: [String: Any] = ["journaled": sec.update.journaled ?? -1, "processed": sec.update.processed ?? -1]
                let del: [String: Any] = ["journaled": sec.delete.journaled ?? -1, "processed": sec.delete.processed ?? -1]
                d["add"] = add
                d["update"] = upd
                d["delete"] = del
                return d
            }
        }
        root["history"] = history.map { hb -> [String: Any] in
            var d: [String: Any] = ["mtime": hb.mtime.timeIntervalSince1970]
            if let p = hb.primary {
                d["docids"] = p.docids ?? 0
                d["backlog"] = p.totalBacklog
                d["nonCompacted"] = p.nonCompacted ?? 0
                d["mergeEndAge"] = p.mergeEndAge ?? 0
            }
            return d
        }
        root["events"] = events.prefix(300).map { ev -> [String: Any] in
            ["time": ISO8601DateFormatter().string(from: ev.time), "title": ev.title, "detail": ev.detail]
        }
        root["shimLog"] = shimLog
        root["accessSteps"] = accessSteps.map { (step: AccessStep) -> [String: Any] in
            var d: [String: Any] = ["title": step.title, "detail": step.detail]
            d["ok"] = step.ok
            return d
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("IndexWatch-export-\(f.string(from: Date())).json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func pollOnce() async {
        now = Date()
        guard accessReady, !selectedPath.isEmpty else { return }
        let path = selectedPath
        pollCounter += 1

        let status = await Shim.async { Shim.dict(hd_status(path)) }
        let exists = Shim.bool(status, "exists")
        if !exists {
            fileExists = false
            return
        }
        fileExists = true
        let size = Int(Shim.double(status, "size") ?? 0)
        let mtime = Date(timeIntervalSince1970: Shim.double(status, "mtime") ?? 0)
        fileMtime = mtime
        fileSize = size

        let changed = (latest == nil) || (lastReadMtime != mtime) || (lastReadSize != size)
        if changed {
            // Parsing and derived metrics come from the Rust core (iw_parse).
            let parsed = await Shim.async { RustCore.parse(path: path) }
            if parsed.ok,
               let hb = Heartbeat.fromRust(path: path, mtime: mtime, size: size,
                                           snapshot: parsed.snapshot,
                                           rawNumbers: parsed.rawNumbers,
                                           rawTexts: parsed.rawTexts) {
                lastError = nil
                lastReadMtime = mtime
                lastReadSize = size
                ingest(hb)
            } else {
                lastError = parsed.ok ? "Rust 快照缺少索引分区" : "解析失败：\(parsed.error)"
            }
        }

        // Directory activity is a heavier scan; sample it every ~6 seconds.
        let every = max(1, Int((6.0 / max(0.25, pollInterval)).rounded()))
        if pollCounter % every == 0 {
            let dir = (path as NSString).deletingLastPathComponent
            let stat = await Shim.async { AccessManager.directoryStat(dir) }
            if let stat {
                let t = Date()
                if let prevT = lastDirTime, let prevB = lastDirBytes, t.timeIntervalSince(prevT) > 1 {
                    dirRate = (stat.totalBytes - prevB) / t.timeIntervalSince(prevT)
                }
                lastDirTime = t
                lastDirBytes = stat.totalBytes
                dirStat = stat
            }
        }
    }

    private func ingest(_ hb: Heartbeat) {
        if let prev = latest {
            let evs = DiffEngine.diff(prev: prev, cur: hb)
            rates = DiffEngine.rates(prev: prev, cur: hb)
            for e in evs.reversed() { events.insert(e, at: 0) }
            if events.count > 300 { events.removeLast(events.count - 300) }
        } else {
            rates = Rates()
            events.insert(ChangeEvent(time: Date(), kind: .info, title: "开始监控",
                                      detail: hb.path), at: 0)
        }
        latest = hb
        history.append(hb)
        if history.count > 1440 { history.removeFirst(history.count - 1440) }
        evaluateAlerts(hb)
        refreshDocPanels(path: hb.path)
        recordHistory(path: hb.path)
    }

    // MARK: - persistent heartbeat history (Rust core)

    private func refreshHistoryInfo() {
        let jsonl = historyURL.path
        Task.detached(priority: .utility) { [weak self] in
            let info = RustCore.historyInfo(jsonl: jsonl)
            await MainActor.run { [weak self] in self?.historyRows = info.rows }
        }
    }

    private func recordHistory(path: String) {
        let jsonl = historyURL.path
        Task.detached(priority: .utility) { [weak self] in
            let r = RustCore.historyRecord(plist: path, jsonl: jsonl)
            if r.ok {
                await MainActor.run { [weak self] in self?.historyRows = r.rows }
            }
        }
    }

    func exportHistoryCSV() -> URL? {
        let r = RustCore.historyExportCSV(jsonl: historyURL.path, csv: historyCSVURL.path)
        if r.ok {
            historyMessage = "已导出 \(r.rows) 行到 \(historyCSVURL.lastPathComponent)"
            return historyCSVURL
        }
        historyMessage = r.error.isEmpty ? "导出失败" : "导出失败：\(r.error)"
        return nil
    }

    func clearHistory() {
        _ = RustCore.historyClear(jsonl: historyURL.path)
        historyRows = 0
        historyMessage = "已清空历史记录"
    }

    /// Spec alerts (iw_alerts) and the pipeline panel (iw_pipeline) from the Rust core.
    private func refreshDocPanels(path: String) {
        let prevURL = docPrevURL
        Task.detached(priority: .utility) { [weak self] in
            let now = Date().timeIntervalSince1970
            let alerts = RustCore.alerts(path: path, prevStatePath: prevURL.path, now: now)
            let pipe = RustCore.pipeline()
            RustCore.saveSnapshot(path: path, to: prevURL)
            await MainActor.run { [weak self] in
                self?.docAlerts = alerts
                self?.pipeline = pipe
            }
        }
    }

    // MARK: - derived views of state

    var elapsedSinceWrite: Double {
        guard let hb = latest else { return 0 }
        return max(0, now.timeIntervalSince(hb.mtime))
    }

    func liveAge(_ value: Double?) -> Double? {
        guard let v = value else { return nil }
        return v + elapsedSinceWrite
    }

    var phase: Phase {
        guard let hb = latest else { return accessReady ? .idle : .disconnected }
        if let mt = hb.memoryThrottleSeconds, mt > 30 { return .throttled }
        if let p = hb.primary {
            if p.isMerging { return .merging }
            let age = (p.mergeEndAge ?? 0) + elapsedSinceWrite
            if age > mergeStaleHours * 3600 && (p.nonCompacted ?? 0) >= genWarnThreshold { return .stalled }
            if p.totalBacklog > 500 || (p.nonCompacted ?? 0) > 4 { return .rebuilding }
        }
        return .idle
    }

    var notices: [Notice] {
        guard let hb = latest else { return [] }
        var out: [Notice] = []
        for sec in hb.sections {
            if let me = sec.mergeEndAge {
                let age = me + elapsedSinceWrite
                if !sec.isMerging && age > mergeStaleHours * 3600 {
                    out.append(Notice(key: "merge-\(sec.id)", severity: .warn,
                                      text: "\(sec.displayName) \(Fmt.duration(age)) 未合并"))
                }
            }
            if let nc = sec.nonCompacted, nc >= genWarnThreshold {
                out.append(Notice(key: "gen-\(sec.id)", severity: .warn,
                                  text: "\(sec.displayName) 未压缩分代 \(Int(nc))"))
            }
            if let b = sec.delete.backlog, b >= deleteBacklogThreshold {
                out.append(Notice(key: "del-\(sec.id)", severity: .warn,
                                  text: "\(sec.displayName) 删除积压 \(Fmt.compact(b))"))
            }
        }
        if let mt = hb.memoryThrottleSeconds, mt >= 60 {
            out.append(Notice(key: "memory-throttle", severity: .bad, text: "内存节流 \(Fmt.duration(mt))"))
        }
        if let th = hb.thermalThrottleCount, th > 0 {
            out.append(Notice(key: "thermal-throttle", severity: .warn, text: "热节流 \(Int(th)) 次"))
        }
        return out
    }

    func trend(_ metric: TrendMetric) -> [TrendPoint] {
        var pts: [TrendPoint] = []
        for hb in history {
            let v: Double?
            switch metric {
            case .docids:
                v = hb.primary?.docids ?? (hb.totalDocids > 0 ? hb.totalDocids : nil)
            case .backlog:
                v = hb.primary.map { $0.totalBacklog }
            case .gens:
                v = hb.primary?.nonCompacted
            case .mergeAge:
                v = hb.primary?.mergeEndAge.map { $0 / 3600 }
            case .size:
                v = hb.primary?.sizeBytes.map { $0 / 1_048_576 }
            }
            if let v = v { pts.append(TrendPoint(t: hb.mtime.timeIntervalSince1970, v: v)) }
        }
        return pts
    }

    // MARK: - alerts

    private func rearmAlerts() {
        notifiedKeys.removeAll()
    }

    func requestNotificationAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func evaluateAlerts(_ hb: Heartbeat) {
        guard alertsEnabled else { return }
        let active = Set(notices.map { $0.key })
        let fresh = active.subtracting(notifiedKeys)
        notifiedKeys = active
        for key in fresh {
            guard let n = notices.first(where: { $0.key == key }) else { continue }
            if n.severity == .info { continue }
            let content = UNMutableNotificationContent()
            content.title = "索引监视"
            content.body = n.text
            content.sound = .default
            let req = UNNotificationRequest(identifier: "indexwatch-\(key)-\(Int(Date().timeIntervalSince1970))",
                                            content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
            events.insert(ChangeEvent(time: Date(), kind: .warn, title: "告警：\(n.text)",
                                      detail: "已发送本地通知"), at: 0)
        }
    }

    // MARK: - background / scene

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            beginBackgroundTask()
        case .active:
            endBackgroundTask()
            now = Date()
        default:
            break
        }
    }

    private func beginBackgroundTask() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "IndexWatchPoll") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    // MARK: - reports

    func loadReports() async -> [ReportFile] {
        var extra: [String] = []
        if !selectedPath.isEmpty {
            extra.append((selectedPath as NSString).deletingLastPathComponent)
        }
        return await Shim.async { AccessManager.listReports(extraDirs: extra) }
    }

    func loadReportText(path: String) async -> (text: String, truncated: Bool) {
        await Shim.async {
            let st = Shim.dict(hd_status(path))
            let size = UInt64(max(0, Shim.double(st, "size") ?? 0))
            let cap = min(size + 16, ReportParser.maxRead)
            let r = Shim.dict(hd_read(path, 0, cap))
            guard Shim.bool(r, "ok"), let data = r["data"] as? Data else { return ("", false) }
            return (String(decoding: data, as: UTF8.self), size + 16 > cap)
        }
    }
}
