import SwiftUI
import UIKit
import Darwin

enum InterventionKind {
    case kill(Int32)
    case backup([String])
    case restore(String)
    case delete([String])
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
    enum Mode: String, CaseIterable, Identifiable {
        case index = "索引"
        case backlog = "积压文件"
        case monitor = "监控控制"
        var id: String { rawValue }
    }

    @EnvironmentObject var model: MonitorModel
    @State private var mode: Mode = .index
    @State private var pending: PendingIntervention? = nil
    @State private var result: ActionResult? = nil

    // index mode
    @State private var locations: [IndexLocation] = []
    @State private var backups: [DirEntry] = []
    @State private var indexLoading = false
    @State private var triggerBusy = false
    @State private var triggerLines: [String] = []
    @State private var jobLines: [String] = []
    @State private var jobLaunchNames: [String] = []
    @State private var jobLoading = false

    // backlog mode
    @State private var harvest: HarvestResult? = nil
    @State private var harvesting = false
    @State private var selected: Set<String> = []
    @State private var sessionBackups: [String] = []

    // monitor mode
    @State private var manualPath: String = ""
    @State private var exportURL: URL? = nil

    private var heartbeatDir: String {
        model.selectedPath.isEmpty ? "" : (model.selectedPath as NSString).deletingLastPathComponent
    }

    private var rebuildTargets: [String] {
        var dirs = locations.filter { $0.isDir && $0.kind == .store }.map { $0.path }
        if dirs.isEmpty, !heartbeatDir.isEmpty, Intervention.isDirectory(heartbeatDir) {
            dirs = [heartbeatDir]
        }
        return IndexTools.outermost(dirs)
    }

    private var journalTargets: [String] {
        locations.filter { $0.kind == .journal && !$0.isDir }.map { $0.path }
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
                            modePicker
                            if let r = result { resultCard(r) }
                            switch mode {
                            case .index: indexContent
                            case .backlog: backlogContent
                            case .monitor: monitorContent
                            }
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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        copyDiagnostics()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
            .onAppear {
                if model.accessReady { refreshIndex(); refreshJobInfo() }
            }
            .onChange(of: model.accessReady) { _, ready in
                if ready { refreshIndex(); refreshJobInfo() }
            }
            .onChange(of: mode) { _, m in
                if m == .index { refreshIndex(); refreshJobInfo() }
                if m == .backlog && harvest == nil && !harvesting { startHarvest() }
            }
            .onChange(of: model.selectedPath) { _, _ in
                if mode == .index { refreshIndex() }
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

    // MARK: - mode picker

    private var modePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Mode.allCases) { m in
                    Button {
                        mode = m
                    } label: {
                        Text(m.rawValue)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(m == mode ? Theme.accent.opacity(0.25) : Theme.card))
                            .overlay(Capsule().stroke(m == mode ? Theme.accent.opacity(0.6) : Theme.cardStroke, lineWidth: 1))
                            .foregroundStyle(m == mode ? Theme.accent : Theme.textDim)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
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

    // MARK: - index mode

    @ViewBuilder private var indexContent: some View {
        triggerCard
        jobCard
        if !triggerLines.isEmpty { triggerReportCard }
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "索引干预", subtitle: indexLoading ? "扫描中…" : "\(locations.count) 个位置")
                Text("把索引存储目录整目录备份移走后，系统会当作索引不存在并从头重建。队列/日志文件被移走后，入队与处理计数会重新开始。两者都只做重命名，可随时还原。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)

                let rebuild = rebuildTargets
                Button {
                    guard !rebuild.isEmpty else { return }
                    let listText = rebuild.prefix(5).joined(separator: "\n")
                    let more = rebuild.count > 5 ? "\n… 共 \(rebuild.count) 项" : ""
                    pending = PendingIntervention(
                        kind: .backup(rebuild),
                        title: "重建索引：备份移走索引存储",
                        message: "将重命名以下目录，内容保留：\n\(listText)\(more)\n\n系统之后会重新创建它们并重建索引，期间会比较耗电。",
                        button: "备份并重建")
                } label: {
                    actionLabel("重建索引（备份移走索引存储）", icon: "arrow.triangle.2.circlepath", color: Theme.amber, enabled: !rebuild.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(rebuild.isEmpty)

                let journals = journalTargets
                Button {
                    guard !journals.isEmpty else { return }
                    let listText = journals.prefix(6).map { ($0 as NSString).lastPathComponent }.joined(separator: "、")
                    pending = PendingIntervention(
                        kind: .backup(journals),
                        title: "清理队列/日志文件",
                        message: "将重命名备份这些疑似队列或日志文件：\n\(listText)\n\n清掉后系统可能重新校验索引，也可能触发重建。",
                        button: "备份并移除")
                } label: {
                    actionLabel("清理队列日志（移走 journal / updates 文件）", icon: "trash.slash", color: Theme.purple, enabled: !journals.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(journals.isEmpty)

                if rebuild.isEmpty && journals.isEmpty && !indexLoading {
                    Text("没有识别到索引存储或队列文件。可到「积压文件」模式扫描，或在心跳文件所在目录手动处理。")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionHeader(title: "索引位置", subtitle: "点右侧菜单操作")
                    Button {
                        refreshIndex()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(indexLoading)
                }
                if indexLoading && locations.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.accent)
                        Text("读取目录与统计体积…").font(.caption).foregroundStyle(Theme.textDim)
                    }
                } else if locations.isEmpty {
                    Text("没有可列出的位置").font(.caption).foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(locations) { loc in
                        locationRow(loc)
                        if loc.id != locations.last?.id {
                            Divider().background(Color.white.opacity(0.05))
                        }
                    }
                }
            }
        }

        if !backups.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: "可还原的备份", subtitle: "\(backups.count) 项")
                    ForEach(backups) { b in
                        HStack(spacing: 8) {
                            Image(systemName: "archivebox.fill").font(.caption).foregroundStyle(Theme.amber)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(b.name)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(b.isDir ? "目录" : "文件") · \(Fmt.bytes(Double(b.size))) · \(Fmt.dateTime(b.mtime))")
                                    .font(.caption2).foregroundStyle(Theme.textFaint)
                            }
                            Spacer(minLength: 4)
                            Button("还原") {
                                pending = PendingIntervention(
                                    kind: .restore(b.path),
                                    title: "还原备份",
                                    message: "把 \(b.name) 改回原文件名。若原路径已存在会拒绝执行。",
                                    button: "还原")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                        }
                        if b.id != backups.last?.id {
                            Divider().background(Color.white.opacity(0.05))
                        }
                    }
                }
            }
        }
    }

    // MARK: - system triggers (fileindexerd XPC)

    private var triggerCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "手动启动系统流程", subtitle: "fileindexerd XPC")
                Text("直接调用 fileindexerd 的私有 XPC，先问它要扫描根目录，再对每个根发 startScan，让系统立刻开始索引扫描。删除 GC（清理磁盘上已不存在的索引项）在扫描启动时一并执行，所以「启动删除清理」会先 queue 再 start。服务名从 launchd plist 现场读取，并同时尝试 iOS 27 与 iOS 26 两套协议。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        runTrigger(action: "start", label: "启动索引流程", queueFirst: false)
                    } label: {
                        actionLabel(triggerBusy ? "执行中…" : "启动索引流程", icon: "play.circle.fill", color: Theme.accent, enabled: !triggerBusy)
                    }
                    .buttonStyle(.plain)
                    .disabled(triggerBusy)

                    Button {
                        runTrigger(action: "start", label: "启动删除清理", queueFirst: true)
                    } label: {
                        actionLabel(triggerBusy ? "执行中…" : "启动删除清理", icon: "trash.circle.fill", color: Theme.purple, enabled: !triggerBusy)
                    }
                    .buttonStyle(.plain)
                    .disabled(triggerBusy)
                }

                Button {
                    runIndexDrop()
                } label: {
                    actionLabel("发送触发通知（indexDrop + LaunchEvents）", icon: "bolt.circle.fill", color: Theme.amber, enabled: !triggerBusy)
                }
                .buttonStyle(.plain)
                .disabled(triggerBusy)

                Button {
                    runFSEventsBump()
                } label: {
                    actionLabel("触发 FSEvents（写入并删除 App 容器临时文件）", icon: "waveform.path", color: Theme.green, enabled: !triggerBusy)
                }
                .buttonStyle(.plain)
                .disabled(triggerBusy)

                Text("任务定义显示 fileindexerd 的 LaunchEvents 只有 FSEvents（Containers/Shared/AppGroup、Containers/Data/Application）和系统 BGTask（auto-trash），没有 notifyd 通知名，所以上面那几个 LaunchEvents 名字只能当事件流名看。XPC 已被沙盒拒绝（4099）。FSEvents 按钮在 App 自己的容器（位于 Containers/Data/Application 下）写入并删除临时文件，产生 LaunchEvent 路径上的文件事件：守护进程若因内存压力退出，launchd 会按 LaunchEvents 把它拉起并开始扫描；若在运行，则收到一次文件事件。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var jobCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionHeader(title: "launchd 任务定义", subtitle: "com.apple.fileindexerd")
                    Button {
                        copyDiagnostics()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    Button {
                        refreshJobInfo()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(jobLoading)
                }
                if jobLines.isEmpty {
                    Text(jobLoading ? "读取中…" : "没有读到任务定义（launchd plist 不可读）")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(jobLines.indices, id: \.self) { i in
                        Text(jobLines[i])
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textDim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                if !jobLaunchNames.isEmpty {
                    Text("LaunchEvents 名称")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.amber)
                        .padding(.top, 2)
                    ForEach(jobLaunchNames, id: \.self) { n in
                        Text(n)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.amber)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func refreshJobInfo() {
        guard model.accessReady, !jobLoading else { return }
        jobLoading = true
        Task {
            let info = await Shim.async { SystemTrigger.jobInfo() }
            jobLines = info.job
            jobLaunchNames = info.launchNames
            jobLoading = false
        }
    }

    private var triggerReportCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SectionHeader(title: "触发诊断", subtitle: triggerBusy ? "执行中…" : "最近一次")
                    Button("复制") {
                        copyDiagnostics()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    Button("清空") {
                        triggerLines = []
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textDim)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(triggerLines.indices, id: \.self) { i in
                            Text(triggerLines[i])
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.textDim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
    }

    private func runTrigger(action: String, label: String, queueFirst: Bool) {
        guard !triggerBusy else { return }
        triggerBusy = true
        triggerLines = ["正在\(label)…"]
        Task {
            let report = await Shim.async {
                SystemTrigger.run(action: action, queueFirst: queueFirst)
            }
            triggerLines = report.lines
            triggerBusy = false
            result = ActionResult(title: label, ok: report.ok,
                                  detail: report.ok ? "系统已接受请求，接着看心跳里的队列与合并计数是否变化" : "未能触发，详见下方诊断")
            Task { await model.pollOnce() }
        }
    }

    private func buildDiagnosticText() -> String {
        var out: [String] = []
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        out.append("=== IndexWatch 诊断 \(f.string(from: Date())) ===")
        out.append("Rust 核心 \(model.rustVersion) · 接入 \(model.accessReady ? "ready" : "not ready") · 文件 \(model.selectedPath)")
        out.append("")
        out.append("--- launchd 任务定义 (com.apple.fileindexerd) ---")
        if jobLines.isEmpty {
            out.append("(未读取)")
        } else {
            out.append(contentsOf: jobLines)
        }
        if !jobLaunchNames.isEmpty {
            out.append("--- LaunchEvents 名称 ---")
            out.append(contentsOf: jobLaunchNames)
        }
        out.append("")
        out.append("--- 触发诊断 ---")
        if triggerLines.isEmpty {
            out.append("(尚无)")
        } else {
            out.append(contentsOf: triggerLines)
        }
        return out.joined(separator: "\n")
    }

    private func copyDiagnostics() {
        let text = buildDiagnosticText()
        UIPasteboard.general.string = text
        result = ActionResult(title: "复制诊断", ok: true, detail: "已复制 \(text.count) 字符，直接粘贴发送即可")
    }

    private func runFSEventsBump() {
        guard !triggerBusy else { return }
        let r = FSEventsTrigger.bump()
        triggerLines = ["FSEvents 触发：" + r.1]
        result = ActionResult(title: "触发 FSEvents", ok: r.0,
                              detail: r.0 ? "已在 App 容器制造文件事件，过一会儿看心跳计数与 PID 是否变化" : r.1)
        Task { await model.pollOnce() }
    }

    private func runIndexDrop() {
        guard !triggerBusy else { return }
        var names = [SystemTrigger.indexDropNotification]
        for n in jobLaunchNames where !names.contains(n) { names.append(n) }
        var lines: [String] = []
        var allOK = true
        for n in names {
            let r = SystemTrigger.postNotification(n)
            lines.append("notify_post \(n)：\(r.1)")
            if r.0 != 0 { allOK = false }
        }
        if jobLaunchNames.isEmpty {
            lines.append("（任务定义里没有解析到 LaunchEvents 名称，只发了 indexDrop）")
        }
        triggerLines = lines
        result = ActionResult(title: "通知触发", ok: allOK,
                              detail: allOK ? "已投递 \(names.count) 条 Darwin 通知，观察心跳计数是否变化" : "部分通知投递失败，详见诊断")
        Task { await model.pollOnce() }
    }

    private func locationRow(_ loc: IndexLocation) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon(for: loc))
                .font(.caption)
                .foregroundStyle(color(for: loc.kind))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(loc.name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(loc.kindTitle) · \(loc.isDir ? "目录" : "文件") · \(Fmt.bytes(loc.size))\(loc.isDir ? " · \(loc.fileCount) 个文件" : "")")
                    .font(.caption2)
                    .foregroundStyle(Theme.textFaint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            Menu {
                Button {
                    pending = PendingIntervention(
                        kind: .backup([loc.path]),
                        title: "备份改名 \(loc.name)",
                        message: "重命名为 \(loc.name)\(Intervention.backupMarker)时间。内容保留，可在备份列表一键还原。",
                        button: "备份改名")
                } label: {
                    Label("备份改名", systemImage: "archivebox")
                }
                if !loc.isDir {
                    Button(role: .destructive) {
                        pending = PendingIntervention(
                            kind: .delete([loc.path]),
                            title: "删除文件 \(loc.name)",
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

    private func icon(for loc: IndexLocation) -> String {
        switch loc.kind {
        case .store: return loc.isDir ? "externaldrive.fill" : "cylinder.split.1x2.fill"
        case .journal: return "list.bullet.rectangle.fill"
        case .heartbeat: return "waveform.path.ecg"
        case .other: return loc.isDir ? "folder.fill" : "doc.fill"
        }
    }

    private func color(for kind: IndexLocation.Kind) -> Color {
        switch kind {
        case .store: return Theme.accent
        case .journal: return Theme.purple
        case .heartbeat: return Theme.green
        case .other: return Theme.textDim
        }
    }

    // MARK: - backlog mode

    @ViewBuilder private var backlogContent: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader(title: "积压文件")
                Text("从索引存储与日志文件里提取 /private/var/mobile 路径，再逐个检查磁盘上是否还在。仍在的文件可以直接删除或备份移走，省掉系统之后的索引工作量。已经不在磁盘上的条目需要靠系统跑完删除队列，或到「索引」模式重置。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if harvesting {
            Card {
                HStack(spacing: 10) {
                    ProgressView().tint(Theme.accent)
                    Text("正在读取索引文件并提取路径…")
                        .font(.footnote).foregroundStyle(Theme.textDim)
                }
            }
        } else if let h = harvest {
            backlogSummary(h)
            backlogActions(h)
            backlogList(h)
            if !sessionBackups.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(title: "本次会话的备份", subtitle: "\(sessionBackups.count) 项")
                        ForEach(sessionBackups, id: \.self) { b in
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
                                        title: "还原备份",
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
        } else {
            Card {
                Button {
                    startHarvest()
                } label: {
                    actionLabel("开始扫描索引文件", icon: "magnifyingglass", color: Theme.accent, enabled: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func backlogSummary(_ h: HarvestResult) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "扫描结果", subtitle: "上限 64 MB")
                KeyValueRow(label: "扫描文件", value: "\(h.filesScanned) 个 · \(Fmt.bytes(Double(h.bytesScanned)))")
                KeyValueRow(label: "提取路径", value: "\(Fmt.grouped(Double(h.paths.count))) 条")
                KeyValueRow(label: "仍存在", value: "\(Fmt.grouped(Double(h.existing.count))) 条 · \(Fmt.bytes(h.existingBytes))",
                            valueColor: h.existing.isEmpty ? .white : Theme.amber)
                KeyValueRow(label: "可删除文件", value: "\(Fmt.grouped(Double(h.existingFiles.count))) 个",
                            valueColor: h.existingFiles.isEmpty ? .white : Theme.amber)
                ForEach(Array(h.notes.prefix(3)), id: \.self) { n in
                    Text(n).font(.caption2).foregroundStyle(Theme.textFaint)
                }
            }
        }
    }

    private func backlogActions(_ h: HarvestResult) -> some View {
        let sel = selectedPaths(h)
        let selBytes = h.paths.filter { selected.contains($0.path) }.reduce(0.0) { $0 + $1.size }
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "批量操作", subtitle: "已选 \(sel.count) 个 · \(Fmt.bytes(selBytes))")
                HStack(spacing: 10) {
                    smallButton("全选可删", icon: "checkmark.circle") {
                        selected = Set(h.paths.filter { $0.selectable }.map { $0.path })
                    }
                    smallButton("清空选择", icon: "xmark.circle") {
                        selected.removeAll()
                    }
                    smallButton(harvesting ? "扫描中" : "重新扫描", icon: "arrow.clockwise") {
                        startHarvest()
                    }
                    .disabled(harvesting)
                }
                HStack(spacing: 10) {
                    Button {
                        guard !sel.isEmpty else { return }
                        let sample = sel.prefix(3).joined(separator: "\n")
                        let more = sel.count > 3 ? "\n… 共 \(sel.count) 个" : ""
                        pending = PendingIntervention(
                            kind: .delete(sel),
                            title: "删除 \(sel.count) 个积压文件",
                            message: "将从磁盘直接删除以下文件，合计 \(Fmt.bytes(selBytes))，无法从 App 内恢复：\n\(sample)\(more)",
                            button: "删除 \(sel.count) 个")
                    } label: {
                        actionLabel("删除选中", icon: "trash.fill", color: Theme.red, enabled: !sel.isEmpty)
                    }
                    .buttonStyle(.plain)
                    .disabled(sel.isEmpty)

                    Button {
                        guard !sel.isEmpty else { return }
                        pending = PendingIntervention(
                            kind: .backup(sel),
                            title: "备份移走 \(sel.count) 个文件",
                            message: "将重命名为原名加 .indexwatch-bak-时间 后缀，内容保留，可在下方“本次会话的备份”里还原。",
                            button: "备份移走")
                    } label: {
                        actionLabel("备份移走", icon: "archivebox.fill", color: Theme.accent, enabled: !sel.isEmpty)
                    }
                    .buttonStyle(.plain)
                    .disabled(sel.isEmpty)
                }
                if !sel.isEmpty {
                    Button("复制选中路径") {
                        UIPasteboard.general.string = sel.sorted().joined(separator: "\n")
                        result = ActionResult(title: "复制路径", ok: true, detail: "已复制 \(sel.count) 条路径")
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                }
            }
        }
    }

    private func backlogList(_ h: HarvestResult) -> some View {
        let shown = Array(h.paths.prefix(1200))
        return Card {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader(title: "路径列表", subtitle: shown.count < h.paths.count ? "显示前 \(shown.count) / \(h.paths.count) 条，选择不受影响" : "\(h.paths.count) 条")
                if shown.isEmpty {
                    Text("没有提取到 /private/var/mobile 路径。文件里可能只存了相对路径或哈希，可到「索引」模式重置索引。")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown) { p in
                            pathRow(p)
                            Divider().background(Color.white.opacity(0.05))
                        }
                    }
                }
            }
        }
    }

    private func pathRow(_ p: HarvestedPath) -> some View {
        let isSelected = selected.contains(p.path)
        return Button {
            guard p.selectable else { return }
            if isSelected { selected.remove(p.path) } else { selected.insert(p.path) }
        } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: p.selectable ? (isSelected ? "checkmark.circle.fill" : "circle") : (p.isDir ? "folder" : "circle.dashed"))
                    .font(.footnote)
                    .foregroundStyle(p.selectable ? (isSelected ? Theme.accent : Theme.textFaint) : Theme.textFaint)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(p.exists ? .white : Theme.textFaint)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if p.exists {
                            Text(p.isDir ? "目录" : Fmt.bytes(p.size))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.green)
                            if let m = p.mtime {
                                Text(Fmt.dateTime(m)).font(.caption2).foregroundStyle(Theme.textFaint)
                            }
                        } else {
                            Text("已不存在").font(.caption2).foregroundStyle(Theme.textFaint)
                        }
                        Text("来源 \(p.source)")
                            .font(.caption2).foregroundStyle(Theme.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func selectedPaths(_ h: HarvestResult) -> [String] {
        h.paths.filter { selected.contains($0.path) && $0.selectable }.map { $0.path }
    }

    private func startHarvest() {
        guard model.accessReady, !harvesting else { return }
        harvesting = true
        selected.removeAll()
        let path = model.selectedPath
        Task {
            let res = await Shim.async { IndexTools.harvest(heartbeatPath: path) }
            harvest = res
            harvesting = false
        }
    }

    // MARK: - monitor mode (previous controls)

    @ViewBuilder private var monitorContent: some View {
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
                        refreshIndex()
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.accent.opacity(0.2)))
                }
            }
        }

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
                        actionLabel("重启索引进程（SIGTERM）", icon: "arrow.clockwise.circle.fill", color: Theme.red, enabled: true)
                    }
                    .buttonStyle(.plain)
                    Text("App 沙盒通常会以 EPERM 拒绝跨进程信号，失败时会显示原因。")
                        .font(.caption2).foregroundStyle(Theme.textFaint)
                } else {
                    Text("心跳里没有 PID 字段，无法定位进程")
                        .font(.caption).foregroundStyle(Theme.textFaint)
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "心跳文件", subtitle: model.fileExists ? "存在" : "文件缺失")
                Text(model.selectedPath.isEmpty ? "尚未选择文件" : model.selectedPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    guard !model.selectedPath.isEmpty else { return }
                    pending = PendingIntervention(
                        kind: .backup([model.selectedPath]),
                        title: "移除当前心跳文件",
                        message: "把文件重命名为带 .indexwatch-bak-时间 的后缀，内容不删除，可在「索引」模式的备份列表还原。系统会在下次心跳时重新写出新文件。",
                        button: "备份改名")
                } label: {
                    actionLabel("备份并移走心跳文件", icon: "archivebox", color: Theme.accent, enabled: !model.selectedPath.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(model.selectedPath.isEmpty)
            }
        }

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

    // MARK: - shared UI helpers

    private func actionLabel(_ title: String, icon: String, color: Color, enabled: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(enabled ? 0.18 : 0.06)))
            .foregroundStyle(enabled ? color : Theme.textFaint)
    }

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

    // MARK: - data refresh

    private func refreshIndex() {
        guard model.accessReady, !indexLoading else { return }
        indexLoading = true
        let path = model.selectedPath
        Task {
            let snap = await Shim.async { IndexTools.snapshot(heartbeatPath: path) }
            locations = snap.locations
            backups = snap.backups
            indexLoading = false
        }
    }

    // MARK: - execution

    private func execute(_ p: PendingIntervention) {
        pending = nil
        switch p.kind {
        case .kill(let pid):
            let r = Intervention.sendSignal(pid, SIGTERM)
            result = ActionResult(title: "重启索引进程", ok: r.0, detail: r.1)
            Task { await model.pollOnce() }

        case .backup(let paths):
            let r = Intervention.bulkBackup(paths)
            if !r.created.isEmpty { sessionBackups.append(contentsOf: r.created) }
            let ok = r.failures.isEmpty
            let detail: String
            if r.created.isEmpty && r.failures.isEmpty {
                detail = "没有可处理的项目"
            } else if ok {
                detail = "已备份 \(r.ok) 项，可在备份列表还原"
            } else {
                detail = "成功 \(r.ok) 项，失败 \(r.failures.count) 项：\(r.failures.prefix(3).joined(separator: "；"))"
            }
            result = ActionResult(title: "备份改名", ok: ok, detail: detail)
            refreshIndex()
            model.rescan()
            Task { await model.pollOnce() }

        case .restore(let path):
            let r = Intervention.restore(backupPath: path)
            result = ActionResult(title: "还原备份", ok: r.0, detail: r.1)
            if r.0 { sessionBackups.removeAll { $0 == path } }
            refreshIndex()
            model.rescan()
            Task { await model.pollOnce() }

        case .delete(let paths):
            let r = Intervention.bulkDelete(paths)
            let ok = r.failures.isEmpty
            let detail: String
            if ok {
                detail = "已删除 \(r.ok) 个文件"
            } else {
                detail = "已删除 \(r.ok) 个，失败 \(r.failures.count) 个：\(r.failures.prefix(3).joined(separator: "；"))"
            }
            result = ActionResult(title: "删除文件", ok: ok, detail: detail)
            refreshAfterDelete()
            refreshIndex()
            Task { await model.pollOnce() }

        case .resetBaseline:
            model.resetBaseline()
            result = ActionResult(title: "建立新基线", ok: true, detail: "历史与事件已清空，当前快照作为趋势起点")
        }
    }

    private func refreshAfterDelete() {
        guard var h = harvest else { return }
        IndexTools.restat(&h)
        harvest = h
        let existing = Set(h.paths.filter { $0.selectable }.map { $0.path })
        selected = selected.intersection(existing)
    }
}
