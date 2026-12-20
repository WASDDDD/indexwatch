import SwiftUI

enum InterventionKind {
    case kill(Int32)
    case backupHeartbeat(String)
    case backup(String)
    case restore(String)
    case delete(String)
    case resetBaseline
}

struct PendingIntervention: Identifiable {
    let id = UUID()
    let kind: InterventionKind
    let title: String
    let message: String
    let button: String
}

struct InterveneView: View {
    @EnvironmentObject var model: MonitorModel
    @State private var pending: PendingIntervention? = nil
    @State private var result: ActionResult? = nil
    @State private var dirPath: String = ""
    @State private var entries: [DirEntry] = []
    @State private var dirLoading = false
    @State private var manualPath: String = ""
    @State private var exportURL: URL? = nil
    @State private var backups: [String] = []
    @State private var busy = false

    private var defaultDir: String {
        if !model.selectedPath.isEmpty {
            return (model.selectedPath as NSString).deletingLastPathComponent
        }
        return AccessManager.libraryPath
    }

    private var parentDir: String? {
        let p = (dirPath as NSString).deletingLastPathComponent
        guard dirPath.hasPrefix(AccessManager.libraryPath + "/"), p.hasPrefix(AccessManager.libraryPath) else { return nil }
        return p
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if !model.accessReady {
                    VStack(spacing: 10) {
                        Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(Theme.textFaint)
                        Text("先在「接入」页完成接入，才能进行干预")
                            .font(.footnote)
                            .foregroundStyle(Theme.textDim)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 14) {
                            controlCard
                            if let r = result { resultCard(r) }
                            processCard
                            heartbeatCard
                            dirCard
                            exportCard
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                        .padding(.bottom, 28)
                    }
                }
            }
            .navigationTitle("干预")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .onAppear {
                if dirPath.isEmpty { dirPath = defaultDir }
                if entries.isEmpty { loadDir(dirPath) }
                refreshBackups()
            }
            .onChange(of: model.selectedPath) { _, _ in
                refreshBackups()
                if dirPath.isEmpty || dirPath == AccessManager.libraryPath {
                    loadDir(defaultDir)
                }
            }
            .alert(pending?.title ?? "",
                   isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { p in
                Button(p.button, role: .destructive) { execute(p) }
                Button("取消", role: .cancel) { pending = nil }
            } message: { p in
                Text(p.message)
            }
        }
    }

    // MARK: - cards

    private var controlCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "监控控制", subtitle: model.isPaused ? "已暂停" : "运行中")
                Toggle(isOn: Binding(
                    get: { model.isPaused },
                    set: { paused in
                        if paused { model.pausePolling() } else { model.resumePolling() }
                    })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("暂停轮询").font(.footnote).foregroundStyle(.white)
                        Text("保留当前画面与历史，不再读取心跳文件")
                            .font(.caption2).foregroundStyle(Theme.textFaint)
                    }
                }
                .tint(Theme.accent)

                HStack(spacing: 10) {
                    smallButton("立即刷新", icon: "arrow.clockwise") {
                        Task { await model.pollOnce() }
                    }
                    smallButton("重新扫描", icon: "magnifyingglass") {
                        model.rescan()
                    }
                    smallButton("建立新基线", icon: "flag.checkered") {
                        pending = PendingIntervention(
                            kind: .resetBaseline,
                            title: "建立新基线",
                            message: "清空趋势历史与变化事件，只保留当前这一份心跳作为起点。",
                            button: "清空并重建")
                    }
                }

                Divider().background(Color.white.opacity(0.06))

                Text("手动指定心跳文件").font(.footnote).foregroundStyle(Theme.textDim)
                HStack(spacing: 8) {
                    TextField("粘贴完整路径", text: $manualPath)
                        .font(.system(size: 11, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.card2))
                        .foregroundStyle(.white)
                    Button("使用") {
                        let raw = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        let normalized = raw.hasPrefix("/var/") ? "/private" + raw : raw
                        model.selectManual(path: raw)
                        if let err = model.lastError {
                            result = ActionResult(title: "手动路径", ok: false, detail: err)
                        } else if normalized.hasPrefix("/") && !Intervention.exists(normalized) {
                            result = ActionResult(title: "手动路径", ok: false,
                                                  detail: "文件暂不存在，已设为监控目标等待它出现：\(normalized)")
                        } else {
                            result = ActionResult(title: "手动路径", ok: true, detail: model.selectedPath)
                        }
                        refreshBackups()
                        loadDir(defaultDir)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.accent.opacity(0.2)))
                }
            }
        }
    }

    private func resultCard(_ r: ActionResult) -> some View {
        Card {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(r.ok ? Theme.green : Theme.red)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(r.title).font(.footnote.weight(.semibold))
                        Spacer()
                        Text(Fmt.clock(r.time)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.textFaint)
                    }
                    Text(r.detail)
                        .font(.caption)
                        .foregroundStyle(r.ok ? Theme.green : Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var processCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "索引进程", subtitle: "fileindexerd")
                if let pidD = model.latest?.pid {
                    let pid = Int32(pidD)
                    KeyValueRow(label: "PID", value: "\(pid)")
                    let alive = Intervention.processAlive(pid)
                    KeyValueRow(label: "存活探测", value: alive ? "运行中（kill 0 成功）" : "无响应",
                                valueColor: alive ? Theme.green : Theme.amber)
                    Button {
                        pending = PendingIntervention(
                            kind: .kill(pid),
                            title: "向 PID \(pid) 发送 SIGTERM",
                            message: "请求系统结束 fileindexerd，由 launchd 重新拉起后开始新一轮索引会话。若沙盒不允许信号，会返回 EPERM，不会产生副作用。",
                            button: "发送 SIGTERM")
                    } label: {
                        Label("重启索引进程（SIGTERM）", systemImage: "arrow.clockwise.circle.fill")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.red.opacity(0.18)))
                            .foregroundStyle(Theme.red)
                    }
                    .buttonStyle(.plain)
                    Text("App 沙盒通常会以 EPERM 拒绝跨进程信号，失败时以上方结果为准。")
                        .font(.caption2).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("心跳里没有 PID 字段，无法定位进程")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    private var heartbeatCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "心跳文件", subtitle: model.fileExists ? "存在" : "文件缺失")
                Text(model.selectedPath.isEmpty ? "尚未选择文件" : model.selectedPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    smallButton("备份并移走", icon: "archivebox") {
                        guard !model.selectedPath.isEmpty else { return }
                        pending = PendingIntervention(
                            kind: .backupHeartbeat(model.selectedPath),
                            title: "移除当前心跳文件",
                            message: "把文件重命名为带 .indexwatch-bak-时间 的后缀，内容不删除，可随时还原。系统会在下次心跳时重新写出新文件。",
                            button: "备份改名")
                    }
                    smallButton("刷新候选", icon: "arrow.triangle.2.circlepath") {
                        model.rescan()
                    }
                }
                if !backups.isEmpty {
                    Divider().background(Color.white.opacity(0.06))
                    Text("心跳文件备份").font(.caption).foregroundStyle(Theme.textDim)
                    ForEach(backups, id: \.self) { b in
                        HStack(spacing: 8) {
                            Text((b as NSString).lastPathComponent)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.textDim)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("还原") {
                                pending = PendingIntervention(
                                    kind: .restore(b),
                                    title: "还原心跳文件",
                                    message: "把 \((b as NSString).lastPathComponent) 改回原文件名。若原路径已存在会拒绝执行。",
                                    button: "还原")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
        }
    }

    /// Heartbeat backups sitting next to the selected file, read through hd_list.
    private func refreshBackups() {
        guard !model.selectedPath.isEmpty else {
            backups = []
            return
        }
        let dir = (model.selectedPath as NSString).deletingLastPathComponent
        Task {
            let list = await Shim.async {
                Intervention.list(dir)
                    .filter { $0.isBackup && $0.name.lowercased().contains("heartbeat") }
                    .map { $0.path }
                    .sorted()
            }
            backups = list
        }
    }

    private var dirCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "索引目录操作", subtitle: "\(entries.count) 项")
                Text(dirPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    if let p = parentDir {
                        smallButton("上一层", icon: "chevron.up") { loadDir(p) }
                    }
                    smallButton("回到心跳目录", icon: "scope") { loadDir(defaultDir) }
                    smallButton("刷新", icon: "arrow.clockwise") { loadDir(dirPath) }
                }
                Text("「备份改名」把条目重命名为原文件名加 .indexwatch-bak-时间 后缀，目录与文件都适用。把索引存储目录或分代文件移走后，系统会把它当作不存在而重新生成，可在需要时用「还原」改回去。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)

                if dirLoading {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.accent)
                        Text("读取目录…").font(.caption).foregroundStyle(Theme.textDim)
                    }
                } else if entries.isEmpty {
                    Text("目录为空或不可读")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(entries) { e in
                        dirRow(e)
                        if e.id != entries.last?.id {
                            Divider().background(Color.white.opacity(0.05))
                        }
                    }
                }
            }
        }
    }

    private func dirRow(_ e: DirEntry) -> some View {
        HStack(spacing: 9) {
            Image(systemName: e.isBackup ? "archivebox.fill" : (e.isDir || e.isLinkDir ? "folder.fill" : "doc.fill"))
                .font(.caption)
                .foregroundStyle(e.isBackup ? Theme.amber : (e.isDir || e.isLinkDir ? Theme.accent : Theme.textDim))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(e.isDir ? "目录" : "文件") · \(Fmt.bytes(Double(e.size))) · \(Fmt.dateTime(e.mtime))")
                    .font(.caption2)
                    .foregroundStyle(Theme.textFaint)
            }
            Spacer(minLength: 4)
            Menu {
                if e.isDir || e.isLinkDir {
                    Button {
                        loadDir(e.path)
                    } label: {
                        Label("进入", systemImage: "folder")
                    }
                }
                if e.isBackup {
                    Button {
                        pending = PendingIntervention(
                            kind: .restore(e.path),
                            title: "还原 \(e.name)",
                            message: "把该条目改回原文件名。若原路径已存在会拒绝执行。",
                            button: "还原")
                    } label: {
                        Label("还原", systemImage: "arrow.uturn.backward")
                    }
                } else {
                    Button {
                        pending = PendingIntervention(
                            kind: .backup(e.path),
                            title: "备份改名 \(e.name)",
                            message: "重命名为 \(e.name)\(Intervention.backupMarker)时间。内容保留，可以在列表里一键还原。",
                            button: "备份改名")
                    } label: {
                        Label("备份改名", systemImage: "archivebox")
                    }
                }
                if !(e.isDir || e.isLinkDir) {
                    Button(role: .destructive) {
                        pending = PendingIntervention(
                            kind: .delete(e.path),
                            title: "删除文件 \(e.name)",
                            message: "直接删除该普通文件，无法从 App 内恢复。确定要删除吗？",
                            button: "删除")
                    } label: {
                        Label("删除文件", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(Theme.textDim)
                    .padding(.vertical, 4)
                    .padding(.leading, 4)
            }
        }
    }

    private var exportCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "诊断导出")
                Text("把最新心跳数值、分区、历史采样、变化事件、接入步骤和 hotd0g 日志打包成一个 JSON 文件。")
                    .font(.caption).foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    smallButton("生成诊断包", icon: "square.and.arrow.up.on.square") {
                        exportURL = model.exportDiagnostics()
                        if exportURL == nil {
                            result = ActionResult(title: "导出", ok: false, detail: "写入临时文件失败")
                        }
                    }
                    if let url = exportURL {
                        ShareLink(item: url) {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .font(.footnote.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.green.opacity(0.18)))
                                .foregroundStyle(Theme.green)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let url = exportURL {
                    Text(url.lastPathComponent)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    // MARK: - helpers

    private func smallButton(_ title: String, icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card2))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func loadDir(_ p: String) {
        guard p.hasPrefix("/") else { return }
        dirLoading = true
        Task {
            let list = await Shim.async { Intervention.list(p) }
            dirPath = p
            entries = list
            dirLoading = false
        }
    }

    private func execute(_ p: PendingIntervention) {
        pending = nil
        switch p.kind {
        case .kill(let pid):
            perform("重启索引进程") { Intervention.sendSignal(pid, SIGTERM) }
        case .backupHeartbeat(let path):
            perform("备份心跳文件", after: { model.rescan() }) { Intervention.backup(path) }
        case .backup(let path):
            perform("备份改名", after: { model.rescan() }) { Intervention.backup(path) }
        case .restore(let path):
            perform("还原", after: { model.rescan() }) { Intervention.restore(backupPath: path) }
        case .delete(let path):
            perform("删除文件", after: { model.rescan() }) { Intervention.deleteFile(path) }
        case .resetBaseline:
            model.resetBaseline()
            result = ActionResult(title: "建立新基线", ok: true, detail: "历史与事件已清空，当前快照作为趋势起点")
        }
    }

    private func perform(_ title: String, after: (() -> Void)? = nil, _ work: @escaping () -> (Bool, String)) {
        busy = true
        Task {
            let r = await Shim.async { work() }
            result = ActionResult(title: title, ok: r.0, detail: r.1)
            busy = false
            if r.0 { after?() }
            loadDir(dirPath.isEmpty ? defaultDir : dirPath)
            refreshBackups()
            Task { await model.pollOnce() }
        }
    }
}
