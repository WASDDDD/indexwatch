import Foundation

struct Candidate: Identifiable, Equatable, Sendable {
    let path: String
    let name: String
    let mtime: Date
    let size: Int
    var id: String { path }
}

struct AccessStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let ok: Bool
    let detail: String
    init(title: String, ok: Bool, detail: String) {
        self.id = UUID()
        self.title = title
        self.ok = ok
        self.detail = detail
    }
}

struct DiscoveryResult: Sendable {
    var candidates: [Candidate] = []
    var visitedDirs: Int = 0
    var notes: [String] = []
}

struct DirectoryStat: Equatable, Sendable {
    let path: String
    let entries: Int
    let files: Int
    let totalBytes: Double
    let newestModification: Date?
}

enum AccessManager {
    static let libraryPath = "/private/var/mobile/Library"

    static let watchRoots: [String] = [
        "/private/var/mobile/Library/CoreSpotlight",
        "/private/var/mobile/Library/Metadata/CoreSpotlight",
        "/private/var/mobile/Library/Spotlight",
        "/private/var/mobile/Library/Metadata",
        "/private/var/mobile/Library/Caches/com.apple.spotlight",
        "/private/var/mobile/Library/Logs/CrashReporter",
    ]

    static let reportDirs: [String] = [
        "/private/var/mobile/Library/Logs/CrashReporter",
        "/private/var/mobile/Library/Logs/CrashReporter/Retired",
        "/private/var/mobile/Library/Logs/CrashReporter/DiagnosticLogs",
        "/private/var/mobile/Library/Logs/CrashReporter/System",
    ]

    // MARK: - access

    static func canList(_ path: String) -> Bool {
        let r = Shim.dict(hd_list(path))
        return Shim.bool(r, "ok")
    }

    static func entryCount(_ path: String) -> Int {
        let st = Shim.dict(hd_status(path))
        return Int(Shim.double(st, "entryCount") ?? -1)
    }

    static func summarizeFailure(_ d: [String: Any]) -> String {
        var parts: [String] = []
        let stage = Shim.str(d, "stage")
        if !stage.isEmpty { parts.append("stage=\(stage)") }
        let err = Shim.str(d, "error")
        if !err.isEmpty { parts.append(err) }
        let detail = Shim.str(d, "detail")
        if !detail.isEmpty && detail != err { parts.append(detail) }
        let state = Shim.str(d, "state")
        if !state.isEmpty && state != "granted" { parts.append("state=\(state)") }
        let errnoV = Shim.double(d, "errnoValue")
        if let e = errnoV, e != 0, parts.count < 2 { parts.append("errno=\(Int(e))") }
        return parts.isEmpty ? "未返回可用信息" : parts.joined(separator: " · ")
    }

    /// Whole access chain, run off the main thread. `onStep` is invoked as work progresses.
    @discardableResult
    static func acquire(onStep: ((AccessStep) -> Void)? = nil) -> Bool {
        func emit(_ t: String, _ ok: Bool, _ detail: String) {
            onStep?(AccessStep(title: t, ok: ok, detail: detail))
        }

        let c = Shim.dict(hd_connect())
        let connected = Shim.bool(c, "ok")
        if connected {
            let ctrl = Shim.str(c, "control")
            let n = Shim.double(c, "shortcutCount").map { $0 >= 0 ? " · 快捷指令 \(Int($0))" : "" } ?? ""
            emit("连接 VoiceShortcuts.xpc", true, (ctrl.isEmpty ? "已连接" : ctrl) + n)
        } else {
            let err = Shim.str(c, "error")
            let ctrl = Shim.str(c, "control")
            emit("连接 VoiceShortcuts.xpc", false, err.isEmpty ? (ctrl.isEmpty ? "连接失败" : ctrl) : err)
            return false
        }

        if canList(libraryPath) {
            emit("Library 已可访问", true, "条目 \(entryCount(libraryPath))")
            return true
        }

        // Route 1: classic bookmark via resolveBookmarkData
        let g = Shim.dict(hd_grant(libraryPath))
        if Shim.bool(g, "ok") && canList(libraryPath) {
            emit("bookmark 授权 Library", true, "token=\(Shim.str(g, "tokenClass"))")
            return true
        }
        emit("bookmark 授权 Library", false, summarizeFailure(g))

        // Route 2: locate the Library inode with fsgetpath, grant it via LocalStorage fid=
        let f = Shim.dict(hd_find_inode(libraryPath, 4_000_000, 12))
        if Shim.bool(f, "ok"), let ino = Shim.double(f, "ino") {
            let fr = Shim.dict(hd_fid_grant_ino(UInt64(ino)))
            if Shim.bool(fr, "ok") && canList(libraryPath) {
                emit("fid= 授权 Library", true,
                     "inode \(Int(ino))（扫描 \(Int(Shim.double(f, "scanned") ?? 0)) 个）· token=\(Shim.str(fr, "tokenClass"))")
                return true
            }
            emit("fid= 授权 Library", false, "inode \(Int(ino)) 命中但授权失败：" + summarizeFailure(fr))
        } else {
            let scanned = Int(Shim.double(f, "scanned") ?? 0)
            let why = Shim.str(f, "error")
            emit("fid= 授权 Library", false, "扫描 \(scanned) 个 inode 未命中" + (why.isEmpty ? "" : "（\(why)）"))
        }

        // Route 3: full inode sweep, then hd_fid_grant by path
        let sw = Shim.dict(hd_inode_sweep(1_200_000, 10))
        let resolved = Int(Shim.double(sw, "resolved") ?? 0)
        let fr2 = Shim.dict(hd_fid_grant(libraryPath))
        if Shim.bool(fr2, "ok") && canList(libraryPath) {
            emit("整卷 inode 扫描后授权", true, "sweep resolved \(resolved) · token=\(Shim.str(fr2, "tokenClass"))")
            return true
        }
        emit("整卷 inode 扫描后授权", false, "sweep resolved \(resolved) · " + summarizeFailure(fr2))

        // Route 4: PhotosFileProvider traversal (proves the chain works for Containers)
        let p = Shim.dict(hd_photos_grant("/private/var/mobile/Containers/Data/Application"))
        let pok = Shim.bool(p, "ok")
        emit("PhotosFileProvider → Containers", pok,
             pok ? "可达（备用通道正常，但容器内没有 Spotlight 心跳文件）" : summarizeFailure(p))
        return false
    }

    /// Make sure a directory is listable, granting its inode through fid= if needed.
    static func ensureListable(_ dir: String) -> Bool {
        if canList(dir) { return true }
        let f = Shim.dict(hd_find_inode(dir, 4_000_000, 8))
        if Shim.bool(f, "ok"), let ino = Shim.double(f, "ino") {
            _ = Shim.dict(hd_fid_grant_ino(UInt64(ino)))
            return canList(dir)
        }
        return false
    }

    // MARK: - discovery

    static func discover() -> DiscoveryResult {
        var res = DiscoveryResult()
        var found: [String: Candidate] = [:]
        var visited = Set<String>()
        let skipNames: Set<String> = [
            ".Trash", "Caches", "Photos", "Mail", "Safari", "Accounts",
            "Mobile Documents", "Keyboard", "Accessibility", "Biome",
            "DuetExpertCenter", "Trial", "PersonalizationPortrait", "Shortcuts",
            "Siri", "Widgets", "SpringBoard", "Health", "CallHistoryDB",
            "IdentityServices", "UserNotifications", "Reminders", "Passes"
        ]

        func scan(_ dir: String, depth: Int, maxDepth: Int, maxDirs: Int) {
            if visited.contains(dir) || visited.count >= maxDirs { return }
            let r = Shim.dict(hd_list(dir))
            guard Shim.bool(r, "ok") else { return }
            visited.insert(dir)
            for e in Shim.entries(r) {
                if visited.count >= maxDirs { break }
                let name = Shim.str(e, "name")
                let full = Shim.str(e, "path")
                if name.isEmpty || full.isEmpty { continue }
                let lower = name.lowercased()
                let isDir = Shim.bool(e, "isDir") || Shim.bool(e, "linkIsDir")
                if isDir {
                    if depth < maxDepth && !name.hasPrefix(".") && !skipNames.contains(name) {
                        scan(full, depth: depth + 1, maxDepth: maxDepth, maxDirs: maxDirs)
                    }
                    continue
                }
                if lower.contains("heartbeat") && !lower.hasSuffix(".ips") {
                    let m = Shim.double(e, "mtime") ?? 0
                    let sz = Int(Shim.double(e, "size") ?? 0)
                    found[full] = Candidate(path: full, name: name,
                                            mtime: Date(timeIntervalSince1970: m), size: sz)
                }
            }
        }

        for root in watchRoots where canList(root) {
            scan(root, depth: 0, maxDepth: 3, maxDirs: 800)
        }
        if found.isEmpty {
            // A directory grant is normally recursive, but if it is not, grant the
            // two most important roots individually before falling back to a Library walk.
            for root in watchRoots.prefix(2) where !canList(root) {
                if ensureListable(root) {
                    res.notes.append("补授权 \(root)")
                    scan(root, depth: 0, maxDepth: 3, maxDirs: 800)
                }
            }
        }
        if found.isEmpty {
            if canList(libraryPath) {
                res.notes.append("已知目录未发现心跳文件，开始浅层遍历 Library")
                scan(libraryPath, depth: 0, maxDepth: 3, maxDirs: 1200)
            } else {
                res.notes.append("Library 不可列目录，无法发现心跳文件")
            }
        }

        res.visitedDirs = visited.count
        res.candidates = found.values.sorted { a, b in
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.name < b.name
        }
        if res.candidates.isEmpty {
            res.notes.append("已检查 \(visited.count) 个目录，未发现名称含 heartbeat 的文件")
        }
        return res
    }

    // MARK: - directory activity

    static func directoryStat(_ dir: String) -> DirectoryStat? {
        let r = Shim.dict(hd_list(dir))
        guard Shim.bool(r, "ok") else { return nil }
        let es = Shim.entries(r)
        var files = 0
        var total: Double = 0
        var newest: Date? = nil
        for e in es {
            if Shim.bool(e, "isDir") || Shim.bool(e, "linkIsDir") { continue }
            files += 1
            total += Shim.double(e, "size") ?? 0
            let m = Date(timeIntervalSince1970: Shim.double(e, "mtime") ?? 0)
            if m.timeIntervalSince1970 > 0 {
                if let n = newest { if m > n { newest = m } } else { newest = m }
            }
        }
        return DirectoryStat(path: dir, entries: es.count, files: files,
                             totalBytes: total, newestModification: newest)
    }

    // MARK: - crash reports

    static func listReports(extraDirs: [String] = []) -> [ReportFile] {
        var out: [ReportFile] = []
        var seen = Set<String>()
        for dir in reportDirs + extraDirs {
            let r = Shim.dict(hd_list(dir))
            guard Shim.bool(r, "ok") else { continue }
            for e in Shim.entries(r) {
                if Shim.bool(e, "isDir") || Shim.bool(e, "linkIsDir") { continue }
                let name = Shim.str(e, "name")
                let full = Shim.str(e, "path")
                if name.isEmpty || full.isEmpty || seen.contains(full) { continue }
                seen.insert(full)
                let m = Shim.double(e, "mtime") ?? 0
                let sz = Int(Shim.double(e, "size") ?? 0)
                out.append(ReportFile(path: full, name: name,
                                      mtime: Date(timeIntervalSince1970: m), size: sz, dir: dir))
            }
        }
        return out.sorted { $0.mtime > $1.mtime }
    }
}
