import SwiftUI
import UIKit
import Darwin

enum InterventionKind {
    case backup([String])
    case restore(String)
    case delete([String])
    case resetBaseline
    case clearHistory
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
        case storage = "目录"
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

    // backlog mode
    @State private var harvest: HarvestResult? = nil
    @State private var harvesting = false
    @State private var selected: Set<String> = []
    @State private var sessionBackups: [String] = []

    // storage mode (Rust iw_dir_scan)
    @State private var storageRoot: String = ""
    @State private var storageScan: DirScanSummary? = nil
    @State private var storageLoading = false
    @State private var storageSelected: Set<String> = []

    // monitor mode
    @State private var manualPath: String = ""
    @State private var exportURL: URL? = nil
    @State private var csvURL: URL? = nil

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
                            case .storage: storageContent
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
            .onAppear {
                if model.accessReady { refreshIndex() }
            }
            .onChange(of: model.accessReady) { _, ready in
                if ready { refreshIndex() }
            }
            .onChange(of: mode) { _, m in
                if m == .index { refreshIndex() }
                if m == .backlog && harvest == nil && !harvesting { startHarvest() }
                if m == .storage && storageScan == nil && !storageLoading { startStorageScan() }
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

    // MARK: - storage mode (directory sizes via Rust iw_dir_scan)

    private var storagePresets: [(name: String, path: String)] {
        let hbDir = heartbeatDir.isEmpty ? AccessManager.libraryPath : heartbeatDir
        return [
            ("心跳目录", hbDir),
            ("CoreSpotlight", "/private/var/mobile/Library/CoreSpotlight"),
            ("Caches", "/private/var/mobile/Library/Caches"),
            ("Media", "/private/var/mobile/Media"),
            ("DCIM", "/private/var/mobile/Media/DCIM"),
            ("Library", AccessManager.libraryPath),
        ]
    }

    private func scanPrevPath(_ path: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("iw_scan_prev_\(String(h, radix: 16)).json").path
    }

    private func storageSelectedPaths(_ s: DirScanSummary) -> [String] {
        s.entries.filter { storageSelected.contains($0.path) && !$0.isDir && !$0.isLink }.map { $0.path }
    }

    private func startStorageScan() {
        guard model.accessReady, !storageLoading else { return }
        let path = storageRoot.isEmpty ? (storagePresets.first?.path ?? "") : storageRoot
        storageRoot = path
        storageLoading = true
        storageSelected.removeAll()
        let prev = scanPrevPath(path)
        Task {
            let r = await Shim.async { RustCore.dirScan(dir: path, maxDepth: 3, maxEntries: 400, prevPath: prev) }
            storageScan = r
            storageLoading = false
        }
    }

    @ViewBuilder private var storageContent: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "目录占用", subtitle: "Rust iw_dir_scan")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(storagePresets.indices, id: \.self) { i in
                            let p = storagePresets[i]
                            Button {
                                storageRoot = p.path
                                startStorageScan()
                            } label: {
                                Text(p.name)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(storageRoot == p.path ? Theme.accent.opacity(0.25) : Theme.card2))
                                    .overlay(Capsule().stroke(storageRoot == p.path ? Theme.accent.opacity(0.6) : Theme.cardStroke, lineWidth: 1))
                                    .foregroundStyle(storageRoot == p.path ? Theme.accent : Theme.textDim)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text(storageRoot.isEmpty ? "—" : storageRoot)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let sc = storageScan {
                    if let err = sc.error {
                        Text(err).font(.caption).foregroundStyle(Theme.amber)
                    } else {
                        KeyValueRow(label: "合计", value: "\(Fmt.bytes(sc.totalBytes)) · \(Fmt.grouped(sc.files)) 文件")
                        if sc.prevExists, let d = sc.deltaBytes {
                            KeyValueRow(label: "较上次扫描", value: (d >= 0 ? "+" : "-") + Fmt.bytes(abs(d)),
                                        valueColor: d > 0 ? Theme.amber : (d < 0 ? Theme.green : .white))
                        } else {
                            KeyValueRow(label: "较上次扫描", value: "首次扫描")
                        }
                    }
                }
                smallButton(storageLoading ? "扫描中…" : "重新扫描", icon: "arrow.clockwise") { startStorageScan() }
                    .disabled(storageLoading)
                Text("每个顶层条目按递归体积排序（深度 3、上限 20000 个条目）。目录不能删除，只能备份改名；普通文件可删除或备份。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if let sc = storageScan, sc.error == nil {
            let sel = storageSelectedPaths(sc)
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "条目（按体积排序）", subtitle: "已选 \(sel.count) 个")
                    HStack(spacing: 10) {
                        smallButton("清空选择", icon: "xmark.circle") { storageSelected.removeAll() }
                        smallButton("备份移走", icon: "archivebox.fill") {
                            guard !sel.isEmpty else { return }
                            pending = PendingIntervention(kind: .backup(sel), title: "备份移走 \(sel.count) 项",
                                message: "将重命名为原名加 .indexwatch-bak-时间 后缀，内容保留，可在下方「本次会话的备份」还原。", button: "备份移走")
                        }
                        Button {
                            guard !sel.isEmpty else { return }
                            pending = PendingIntervention(kind: .delete(sel), title: "删除 \(sel.count) 个文件",
                                message: "将直接删除选中的普通文件（目录只能备份移走），无法从 App 内恢复。", button: "删除 \(sel.count) 个")
                        } label: {
                            Label("删除选中", systemImage: "trash.fill")
                                .font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                                .frame(maxWidth: .infinity).padding(.vertical, 9)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.red.opacity(sel.isEmpty ? 0.06 : 0.18)))
                                .foregroundStyle(sel.isEmpty ? Theme.textFaint : Theme.red)
                        }
                        .buttonStyle(.plain)
                        .disabled(sel.isEmpty)
                    }
                    if storageLoading {
                        HStack(spacing: 8) {
                            ProgressView().tint(Theme.accent)
                            Text("扫描目录…").font(.caption).foregroundStyle(Theme.textDim)
                        }
                    } else if sc.entries.isEmpty {
                        Text("目录为空或不可读").font(.caption).foregroundStyle(Theme.textFaint)
                    } else {
                        ForEach(sc.entries) { e in
                            storageRow(e)
                            if e.id != sc.entries.last?.id {
                                Divider().background(Color.white.opacity(0.05))
                            }
                        }
                    }
                }
            }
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
                                    pending = PendingIntervention(kind: .restore(b), title: "还原备份",
                                        message: "把 \((b as NSString).lastPathComponent) 改回原文件名。若原路径已存在会拒绝执行。", button: "还原")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }
        }
    }

    private func storageRow(_ e: ScanEntry) -> some View {
        let selectable = !e.isDir && !e.isLink
        let isSel = storageSelected.contains(e.path)
        return Button {
            guard selectable else { return }
            if isSel { storageSelected.remove(e.path) } else { storageSelected.insert(e.path) }
        } label: {
            HStack(alignment: .center, spacing: 9) {
                Image(systemName: selectable ? (isSel ? "checkmark.circle.fill" : "circle") : (e.isDir ? "folder" : "link"))
                    .font(.footnote)
                    .foregroundStyle(selectable ? (isSel ? Theme.accent : Theme.textFaint) : Theme.textFaint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.name)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(e.isDir ? "目录 · \(Fmt.grouped(e.files)) 文件" : "文件")
                        .font(.caption2)
                        .foregroundStyle(Theme.textFaint)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(Fmt.bytes(e.size)).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.textDim)
                    Text(Fmt.dateTime(e.mtime)).font(.caption2).foregroundStyle(Theme.textFaint)
                }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                SectionHeader(title: "睡眠辅助")
                Text("App 不能强制锁屏或让设备睡眠。这里做能做的：屏幕亮度调到 0、放开“保持屏幕常亮”、退回桌面；「设置 → 显示与亮度 → 自动锁定」到时间后系统自己锁屏进入睡眠。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button {
                        model.keepAwake = false
                        let msg = SleepHelper.prepareSleep()
                        result = ActionResult(title: "睡眠辅助", ok: true, detail: msg)
                    } label: {
                        actionLabel("调暗并准备睡眠", icon: "moon.zzz.fill", color: Theme.purple, enabled: true)
                    }
                    .buttonStyle(.plain)
                    smallButton("恢复亮度", icon: "sun.max") {
                        result = ActionResult(title: "恢复亮度", ok: true, detail: SleepHelper.restoreBrightness())
                    }
                }
                smallButton("打开 显示与亮度 设置", icon: "gearshape") {
                    result = ActionResult(title: "设置", ok: true, detail: SleepHelper.openDisplaySettings())
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "心跳历史", subtitle: "持久化在 App 文档目录")
                KeyValueRow(label: "已记录", value: "\(model.historyRows) 条")
                if let m = model.historyMessage {
                    Text(m).font(.caption2).foregroundStyle(Theme.green)
                }
                HStack(spacing: 10) {
                    smallButton("导出 CSV", icon: "square.and.arrow.up") {
                        csvURL = model.exportHistoryCSV()
                    }
                    Button {
                        pending = PendingIntervention(kind: .clearHistory, title: "清空心跳历史",
                            message: "删除 App 内保存的全部历史采样，不影响设备上的任何文件。", button: "清空")
                    } label: {
                        Label("清空历史", systemImage: "trash")
                            .font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity).padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card2))
                            .foregroundStyle(Theme.textDim)
                    }
                    .buttonStyle(.plain)
                }
                if let u = csvURL {
                    ShareLink(item: u) {
                        Label("分享 \(u.lastPathComponent)", systemImage: "square.and.arrow.up")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.green)
                    }
                }
                Text("每次心跳文件变化由 Rust 核心追加一行（mtime、docids、体积、积压、分代、merge/sync、三个队列、节流），App 重启后保留。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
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
            if mode == .storage { startStorageScan() }
            model.rescan()
            Task { await model.pollOnce() }

        case .restore(let path):
            let r = Intervention.restore(backupPath: path)
            result = ActionResult(title: "还原备份", ok: r.0, detail: r.1)
            if r.0 { sessionBackups.removeAll { $0 == path } }
            refreshIndex()
            if mode == .storage { startStorageScan() }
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
            if mode == .storage { startStorageScan() }
            Task { await model.pollOnce() }

        case .resetBaseline:
            model.resetBaseline()
            result = ActionResult(title: "建立新基线", ok: true, detail: "历史与事件已清空，当前快照作为趋势起点")

        case .clearHistory:
            model.clearHistory()
            csvURL = nil
            result = ActionResult(title: "清空心跳历史", ok: true, detail: "App 内保存的历史采样已删除")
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
