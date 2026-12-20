import Foundation
import Darwin

struct DirEntry: Identifiable, Equatable, Sendable {
    let name: String
    let path: String
    let isDir: Bool
    let isLink: Bool
    let isLinkDir: Bool
    let size: Int
    let mtime: Date
    var id: String { path }
    var isBackup: Bool { name.contains(Intervention.backupMarker) }
}

struct ActionResult: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let ok: Bool
    let detail: String
    let time: Date = Date()
}

/// Manual intervention primitives. Everything runs inside the Library scope granted
/// through hotd0g, so plain POSIX calls work: lstat / rename / unlink / kill.
enum Intervention {
    static let backupMarker = ".indexwatch-bak-"

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func errText(_ code: Int32) -> String {
        "errno=\(code)（\(String(cString: strerror(code)))）"
    }

    // MARK: directory listing

    static func list(_ dir: String) -> [DirEntry] {
        let r = Shim.dict(hd_list(dir))
        guard Shim.bool(r, "ok") else { return [] }
        return Shim.entries(r).compactMap { e in
            let name = Shim.str(e, "name")
            let path = Shim.str(e, "path")
            if name.isEmpty || path.isEmpty { return nil }
            return DirEntry(
                name: name,
                path: path,
                isDir: Shim.bool(e, "isDir"),
                isLink: Shim.bool(e, "isLink"),
                isLinkDir: Shim.bool(e, "linkIsDir"),
                size: Int(Shim.double(e, "size") ?? 0),
                mtime: Date(timeIntervalSince1970: Shim.double(e, "mtime") ?? 0)
            )
        }
    }

    // MARK: file mutations

    static func backupName(for path: String) -> String {
        path + backupMarker + stampFormatter.string(from: Date())
    }

    static func originalPath(forBackup path: String) -> String? {
        guard let r = path.range(of: backupMarker, options: .backwards) else { return nil }
        return String(path[..<r.lowerBound])
    }

    private static func fileType(_ mode: mode_t) -> mode_t {
        mode & mode_t(S_IFMT)
    }

    static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return fileType(st.st_mode) == mode_t(S_IFREG)
    }

    static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return fileType(st.st_mode) == mode_t(S_IFDIR)
    }

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Rename to `<name>.indexwatch-bak-<timestamp>` in the same directory.
    static func backup(_ path: String) -> (Bool, String) {
        let newPath = backupName(for: path)
        if rename(path, newPath) == 0 {
            return (true, "已重命名为 \((newPath as NSString).lastPathComponent)")
        }
        return (false, "重命名失败 \(errText(errno))")
    }

    static func restore(backupPath: String) -> (Bool, String) {
        guard let original = originalPath(forBackup: backupPath) else {
            return (false, "文件名里没有 \(backupMarker) 标记")
        }
        if exists(original) {
            return (false, "原路径已存在，未还原。请先处理 \((original as NSString).lastPathComponent)")
        }
        if rename(backupPath, original) == 0 {
            return (true, "已还原为 \((original as NSString).lastPathComponent)")
        }
        return (false, "还原失败 \(errText(errno))")
    }

    /// Only regular files can be deleted from the app.
    static func deleteFile(_ path: String) -> (Bool, String) {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return (false, "文件不存在 \(errText(errno))")
        }
        guard fileType(st.st_mode) == mode_t(S_IFREG) else {
            return (false, "只允许删除普通文件，目录请用“备份改名”")
        }
        if unlink(path) == 0 {
            return (true, "已删除 \((path as NSString).lastPathComponent)")
        }
        return (false, "删除失败 \(errText(errno))")
    }

    // MARK: info / bulk

    struct PathInfo: Sendable {
        let exists: Bool
        let isDir: Bool
        let size: Double
        let mtime: Date?
    }

    static func info(_ path: String) -> PathInfo {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return PathInfo(exists: false, isDir: false, size: 0, mtime: nil)
        }
        let isDir = fileType(st.st_mode) == mode_t(S_IFDIR)
        let mt = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
        return PathInfo(exists: true, isDir: isDir, size: isDir ? 0 : Double(st.st_size), mtime: mt)
    }

    static func bulkBackup(_ paths: [String]) -> (ok: Int, failures: [String], created: [String]) {
        var ok = 0
        var failures: [String] = []
        var created: [String] = []
        for p in paths {
            let newPath = backupName(for: p)
            if rename(p, newPath) == 0 {
                ok += 1
                created.append(newPath)
            } else {
                failures.append("\((p as NSString).lastPathComponent)：重命名失败 \(errText(errno))")
            }
        }
        return (ok, failures, created)
    }

    static func bulkDelete(_ paths: [String]) -> (ok: Int, failures: [String]) {
        var ok = 0
        var failures: [String] = []
        for p in paths {
            let r = deleteFile(p)
            if r.0 { ok += 1 } else { failures.append("\((p as NSString).lastPathComponent)：\(r.1)") }
        }
        return (ok, failures)
    }

    // MARK: process

    static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    static func sendSignal(_ pid: Int32, _ sig: Int32) -> (Bool, String) {
        guard pid > 0 else { return (false, "PID 无效") }
        if kill(pid, sig) == 0 {
            return (true, "已向 PID \(pid) 发送信号 \(sig == SIGTERM ? "SIGTERM" : "\(sig)")")
        }
        let e = errno
        if e == EPERM {
            return (false, "沙盒拒绝了信号（EPERM）。fileindexerd 与 App 不在同一授权域，只能从系统侧重启")
        }
        if e == ESRCH {
            return (false, "进程不存在（ESRCH），可能已经退出")
        }
        return (false, "kill 失败 \(errText(e))")
    }
}


/// LaunchEvents of com.apple.fileindexerd watch FSEvents under
/// /private/var/mobile/Containers/Data/Application and .../Shared/AppGroup.
/// Writing and removing a temp file in the app's own container (which lives under
/// Containers/Data/Application) produces such an event; launchd uses these events to
/// launch the daemon when it is not running (EnablePressuredExit / Adaptive).
enum FSEventsTrigger {
    static func bump() -> (Bool, String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return (false, "没有 Documents 目录")
        }
        var lines: [String] = []
        let stamp = Int(Date().timeIntervalSince1970)
        do {
            let f1 = docs.appendingPathComponent(".indexwatch-bump-\(stamp)")
            try Data("bump".utf8).write(to: f1, options: .atomic)
            try fm.removeItem(at: f1)
            lines.append("Documents 写入并删除 .indexwatch-bump-\(stamp)")

            let dir = docs.appendingPathComponent("indexwatch-bump", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f2 = dir.appendingPathComponent("bump.tmp")
            try Data("bump".utf8).write(to: f2, options: .atomic)
            try fm.removeItem(at: f2)
            try? fm.removeItem(at: dir)
            lines.append("子目录写入并删除 indexwatch-bump/bump.tmp")
            lines.append("容器路径位于 /private/var/mobile/Containers/Data/Application，命中 fileindexerd 的 LaunchEvent 路径")
            return (true, lines.joined(separator: "；"))
        } catch {
            lines.append("失败：\(error.localizedDescription)")
            return (false, lines.joined(separator: "；"))
        }
    }
}


/// The delete queue is drained by fileindexerd's event loop. XPC is blocked by the
/// app sandbox, so the one lever left is to create delete events inside an indexed
/// root: the app's own container lives under /private/var/mobile/Containers/Data/Application,
/// one of the paths fileindexerd subscribes to. Writing N temp files and removing them
/// yields a burst of add+delete events for the daemon to process.
enum DeleteBurst {
    static func run(count: Int = 64) -> (ok: Bool, detail: String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return (false, "没有 Documents 目录")
        }
        let dir = docs.appendingPathComponent("iw-delete-burst", isDirectory: true)
        do {
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = Data(repeating: 0x41, count: 64)
            for i in 0..<count {
                let f = dir.appendingPathComponent("d-\(i).tmp")
                try payload.write(to: f, options: [])
            }
            for i in 0..<count {
                try? fm.removeItem(at: dir.appendingPathComponent("d-\(i).tmp"))
            }
            try? fm.removeItem(at: dir)
            return (true, "在 App 容器写入并删除 \(count) 个临时文件，产生一批删除事件（\(dir.path)）")
        } catch {
            return (false, "失败：\(error.localizedDescription)")
        }
    }
}
