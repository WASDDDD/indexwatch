import Foundation

struct IndexLocation: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case store, journal, heartbeat, other
    }

    let path: String
    let name: String
    let kind: Kind
    let isDir: Bool
    let size: Double
    let fileCount: Int
    let mtime: Date

    var id: String { path }

    var kindTitle: String {
        switch kind {
        case .store: return "索引存储"
        case .journal: return "队列/日志"
        case .heartbeat: return "心跳"
        case .other: return "其他"
        }
    }

    var priority: Int {
        switch kind {
        case .store: return isDir ? 0 : 2
        case .journal: return 1
        case .heartbeat: return 3
        case .other: return 4
        }
    }
}

struct HarvestedPath: Identifiable, Equatable, Sendable {
    let path: String
    var exists: Bool
    var isDir: Bool
    var size: Double
    var mtime: Date?
    let source: String

    var id: String { path }
    /// Deletable from inside the app: exists and is a regular file.
    var selectable: Bool { exists && !isDir }
}

struct HarvestResult: Sendable {
    var paths: [HarvestedPath] = []
    var filesScanned: Int = 0
    var bytesScanned: Int = 0
    var notes: [String] = []

    var existing: [HarvestedPath] { paths.filter { $0.exists } }
    var existingBytes: Double { existing.reduce(0) { $0 + $1.size } }
    var existingFiles: [HarvestedPath] { paths.filter { $0.selectable } }
}

/// Index-side tooling: locate the Spotlight store, journal-like files, backups,
/// and harvest file paths out of the binary index files so the delete backlog can
/// be worked through by hand.
enum IndexTools {
    static let maxFileBytes: UInt64 = 12 * 1024 * 1024
    static let maxTotalBytes: UInt64 = 64 * 1024 * 1024
    static let maxPaths = 6000

    static func classify(_ name: String) -> IndexLocation.Kind {
        let n = name.lowercased()
        if n.contains("heartbeat") { return .heartbeat }
        if n.hasSuffix("-wal") || n.hasSuffix("-shm") {
            return .store
        }
        if n.contains("journal") || n.contains("jrnl") || n.contains("updates")
            || n.contains("pending") || n.contains("delete") || n.contains("tombstone")
            || n.contains(".log") {
            return .journal
        }
        if n.hasPrefix("index") || n.hasPrefix("store") || n.hasSuffix(".db")
            || n.contains("sqlite") || n.contains("spotlight") {
            return .store
        }
        return .other
    }

    // MARK: tree size

    static func treeStat(_ dir: String, maxDepth: Int = 3, maxEntries: Int = 6000) -> (size: Double, files: Int) {
        var total: Double = 0
        var files = 0
        var seen = 0
        var stack: [(String, Int)] = [(dir, 0)]
        while let (p, d) = stack.popLast() {
            if seen >= maxEntries { break }
            let list = Intervention.list(p)
            seen += list.count
            for e in list {
                if e.isBackup { continue }
                if e.isDir || e.isLinkDir {
                    if d < maxDepth && !e.isLink { stack.append((e.path, d + 1)) }
                } else {
                    files += 1
                    total += Double(e.size)
                }
            }
        }
        return (total, files)
    }

    // MARK: snapshot of index locations

    static func snapshot(heartbeatPath: String) -> (locations: [IndexLocation], backups: [DirEntry]) {
        var seen = Set<String>()
        var locs: [IndexLocation] = []
        var backups: [DirEntry] = []
        var backupSeen = Set<String>()

        let heartDir = heartbeatPath.isEmpty ? "" : (heartbeatPath as NSString).deletingLastPathComponent
        var roots: [String] = []
        if !heartDir.isEmpty { roots.append(heartDir) }
        for r in AccessManager.watchRoots where !roots.contains(r) { roots.append(r) }

        func consider(_ e: DirEntry) {
            if e.isBackup {
                if backupSeen.insert(e.path).inserted { backups.append(e) }
                return
            }
            if seen.contains(e.path) { return }
            seen.insert(e.path)
            let kind = classify(e.name)
            let isDir = e.isDir || e.isLinkDir
            var size = Double(e.size)
            var files = isDir ? 0 : 1
            if isDir {
                let t = treeStat(e.path)
                size = t.size
                files = t.files
            }
            locs.append(IndexLocation(path: e.path, name: e.name, kind: kind, isDir: isDir,
                                      size: size, fileCount: files, mtime: e.mtime))
        }

        for root in roots {
            let list = Intervention.list(root)
            for e in list {
                consider(e)
                if (e.isDir || e.isLinkDir) && !e.isLink && !e.isBackup {
                    let lower = e.name.lowercased()
                    if lower.contains("index") || lower.contains("spotlight") {
                        for c in Intervention.list(e.path) { consider(c) }
                    }
                }
            }
        }

        // The heartbeat often lives inside the store directory itself.
        if !heartDir.isEmpty && !seen.contains(heartDir) {
            let name = (heartDir as NSString).lastPathComponent
            let lower = name.lowercased()
            if lower.contains("index") || lower.contains("spotlight") {
                let info = Intervention.info(heartDir)
                let t = treeStat(heartDir)
                seen.insert(heartDir)
                locs.append(IndexLocation(path: heartDir, name: name, kind: classify(name),
                                          isDir: info.isDir, size: t.size, fileCount: t.files,
                                          mtime: info.mtime ?? Date()))
            }
        }

        locs.sort { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            if a.size != b.size { return a.size > b.size }
            return a.path < b.path
        }
        backups.sort { $0.path < $1.path }
        return (locs, backups)
    }

    /// Remove nested targets: if a parent directory is already being moved, its
    /// children cannot be renamed afterwards.
    static func outermost(_ paths: [String]) -> [String] {
        let sorted = paths.sorted { $0.count < $1.count }
        var kept: [String] = []
        for p in sorted {
            if kept.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { continue }
            kept.append(p)
        }
        return kept
    }

    // MARK: path harvest

    static func harvest(heartbeatPath: String,
                        maxTotal: UInt64 = maxTotalBytes,
                        maxFile: UInt64 = maxFileBytes) -> HarvestResult {
        var res = HarvestResult()
        let heartDir = heartbeatPath.isEmpty ? "" : (heartbeatPath as NSString).deletingLastPathComponent

        var files: [String] = []
        var fileSeen = Set<String>()

        func collect(_ dir: String, depth: Int, maxDepth: Int) {
            for e in Intervention.list(dir) {
                if e.isBackup { continue }
                if e.isDir || e.isLinkDir {
                    if depth < maxDepth && !e.isLink { collect(e.path, depth: depth + 1, maxDepth: maxDepth) }
                    continue
                }
                let lower = e.name.lowercased()
                if lower.contains("heartbeat") { continue }
                if fileSeen.insert(e.path).inserted { files.append(e.path) }
            }
        }

        if !heartDir.isEmpty { collect(heartDir, depth: 0, maxDepth: 3) }
        for root in AccessManager.watchRoots where root != heartDir {
            guard AccessManager.canList(root) else { continue }
            collect(root, depth: 0, maxDepth: 2)
        }

        var found: [String: String] = [:]
        var total: UInt64 = 0
        for f in files {
            if total >= maxTotal {
                res.notes.append("已读取 \(total / 1_048_576) MB，达到上限后停止")
                break
            }
            let st = Shim.dict(hd_status(f))
            let size = UInt64(max(0, Shim.double(st, "size") ?? 0))
            if size == 0 { continue }
            let cap = min(size, maxFile)
            if size > maxFile {
                res.notes.append("\((f as NSString).lastPathComponent) 超过 12 MB，只读前 12 MB")
            }
            let r = Shim.dict(hd_read(f, 0, cap))
            guard Shim.bool(r, "ok"), let data = r["data"] as? Data else { continue }
            res.filesScanned += 1
            res.bytesScanned += data.count
            total += UInt64(data.count)
            let source = (f as NSString).lastPathComponent
            for p in extractPaths(from: data) where found[p] == nil {
                found[p] = source
                if found.count >= maxPaths {
                    res.notes.append("路径数量达到上限 \(maxPaths)")
                    break
                }
            }
            if found.count >= maxPaths { break }
        }

        if files.isEmpty {
            res.notes.append("索引目录下没有可扫描的文件")
        }

        var list: [HarvestedPath] = []
        list.reserveCapacity(found.count)
        for (p, src) in found {
            let info = Intervention.info(p)
            list.append(HarvestedPath(path: p, exists: info.exists, isDir: info.isDir,
                                      size: info.size, mtime: info.mtime, source: src))
        }
        list.sort { a, b in
            if a.exists != b.exists { return a.exists }
            if a.isDir != b.isDir { return !a.isDir }
            if a.size != b.size { return a.size > b.size }
            return a.path < b.path
        }
        res.paths = list
        return res
    }

    static func restat(_ res: inout HarvestResult) {
        res.paths = res.paths.map { p in
            let info = Intervention.info(p.path)
            var np = p
            np.exists = info.exists
            np.isDir = info.isDir
            np.size = info.size
            np.mtime = info.mtime
            return np
        }
    }

    static func extractPaths(from data: Data) -> [String] {
        var out: [String] = []
        let prefixes = ["/private/var/mobile/", "/var/mobile/"]
        var run: [UInt8] = []
        run.reserveCapacity(1024)

        func flush() {
            defer { run.removeAll(keepingCapacity: true) }
            guard run.count >= 12 else { return }
            let s = String(decoding: run, as: UTF8.self)
            for pre in prefixes {
                var search = s.startIndex..<s.endIndex
                while let r = s.range(of: pre, range: search) {
                    var token = String(s[r.lowerBound...])
                    while let last = token.unicodeScalars.last,
                          ",;)'\"}]>".unicodeScalars.contains(last) {
                        token.removeLast()
                    }
                    if token.hasPrefix("/var/") { token = "/private" + token }
                    if token.count > 12 && token.count < 700 { out.append(token) }
                    search = r.upperBound..<s.endIndex
                }
            }
        }

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for b in raw {
                if b >= 0x20 && b != 0x7F {
                    run.append(b)
                    if run.count >= 1024 { flush() }
                } else {
                    flush()
                }
            }
        }
        flush()
        return out
    }
}
