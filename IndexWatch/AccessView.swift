import SwiftUI
import UIKit

struct AccessView: View {
    @EnvironmentObject var model: MonitorModel
    @State private var copiedNote: String? = nil
    @State private var prefsEntries: [(String, String)] = []
    @State private var prefsFile: String = ""
    @State private var prefsTruncated: Bool = false
    @State private var prefsLoading: Bool = false
    @State private var prefsError: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        statusCard
                        prefsCard
                        StepsList()
                        candidatesCard
                        settingsCard
                        logCard
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("接入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        copyAccessLog()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
        }
        .task {
            if prefsEntries.isEmpty && prefsError == nil { loadPrefs() }
        }
    }

    private var prefsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionHeader(title: "Siri 与搜索配置", subtitle: prefsFile.isEmpty ? "只读展示" : (prefsFile as NSString).lastPathComponent)
                    Button {
                        loadPrefs()
                    } label: {
                        Image(systemName: "arrow.clockwise").foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(prefsLoading)
                }
                Text("系统把 设置 → Siri 与搜索 里每个 App 的“在搜索中显示”等开关存在偏好 plist 里，这里只读列出原始键值；修改请去系统设置。")
                    .font(.caption2).foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                if prefsLoading {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.accent)
                        Text("读取偏好…").font(.caption).foregroundStyle(Theme.textDim)
                    }
                } else if let e = prefsError {
                    Text(e).font(.caption).foregroundStyle(Theme.amber)
                } else if prefsEntries.isEmpty {
                    Text("没有条目").font(.caption).foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(prefsEntries.indices.prefix(150), id: \.self) { i in
                        let kv = prefsEntries[i]
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kv.0).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textDim).lineLimit(2)
                            Text(kv.1).font(.system(size: 10, design: .monospaced)).foregroundStyle(.white).lineLimit(2)
                        }
                    }
                    if prefsTruncated || prefsEntries.count > 150 {
                        Text("共 \(prefsEntries.count) 条，仅显示前 150 条")
                            .font(.caption2).foregroundStyle(Theme.textFaint)
                    }
                }
            }
        }
    }

    private func loadPrefs() {
        guard !prefsLoading else { return }
        prefsLoading = true
        prefsError = nil
        let candidates = [
            "/private/var/mobile/Library/Preferences/com.apple.Spotlight.plist",
            "/private/var/mobile/Library/Preferences/com.apple.spotlight.plist",
        ]
        Task {
            let r = await Shim.async { () -> (String, [(String, String)], Bool)? in
                for p in candidates {
                    if let d = RustCore.plistDump(path: p, maxEntries: 400) {
                        return (p, d.entries, d.truncated)
                    }
                }
                return nil
            }
            prefsLoading = false
            if let r = r {
                prefsFile = r.0
                prefsEntries = r.1
                prefsTruncated = r.2
            } else {
                prefsFile = ""
                prefsEntries = []
                prefsError = "没有读到 com.apple.Spotlight.plist（可能路径不同或没有权限）"
            }
        }
    }

    private var statusCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: model.accessReady ? "checkmark.shield.fill" : (model.bootstrapping ? "hourglass" : "xmark.shield.fill"))
                        .foregroundStyle(model.accessReady ? Theme.green : (model.bootstrapping ? Theme.accent : Theme.red))
                    Text(model.accessReady ? "已接入" : (model.bootstrapping ? "接入中…" : "未接入"))
                        .font(.headline)
                        .foregroundStyle(model.accessReady ? Theme.green : (model.bootstrapping ? Theme.accent : Theme.red))
                    Spacer()
                    if !model.selectedPath.isEmpty {
                        Text(model.fileExists ? "正在监控" : "文件不存在")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(model.fileExists ? Theme.green : Theme.amber)
                    }
                }
                KeyValueRow(label: "授权目标", value: AccessManager.libraryPath)
                KeyValueRow(label: "候选心跳文件", value: "\(model.candidates.count) 个")
                if let m = model.fileMtime {
                    KeyValueRow(label: "当前文件修改", value: Fmt.dateTime(m))
                    KeyValueRow(label: "当前文件大小", value: Fmt.bytes(Double(model.fileSize)))
                }
                if !model.selectedPath.isEmpty {
                    Text(model.selectedPath)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.textDim)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.discoveryNote.isEmpty {
                    Text(model.discoveryNote)
                        .font(.caption2)
                        .foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = copiedNote {
                    Text(note)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.green)
                }
                HStack(spacing: 10) {
                    Button {
                        model.bootstrap()
                    } label: {
                        Label(model.bootstrapping ? "接入中…" : "重新接入", systemImage: "bolt.horizontal.circle")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accent.opacity(0.2)))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.bootstrapping)

                    Button {
                        model.rescan()
                    } label: {
                        Label(model.scanning ? "扫描中…" : "重新扫描", systemImage: "magnifyingglass")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card2))
                            .foregroundStyle(model.accessReady ? .white : Theme.textFaint)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.accessReady || model.scanning)
                }
            }
        }
    }

    private var candidatesCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "心跳文件候选", subtitle: "点选切换")
                if model.candidates.isEmpty {
                    Text(model.accessReady ? "未发现名称含 heartbeat 的文件。可在日志中查看列目录结果。" : "接入完成后自动扫描。")
                        .font(.caption)
                        .foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(model.candidates) { c in
                        Button {
                            model.select(path: c.path)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: c.path == model.selectedPath ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(c.path == model.selectedPath ? Theme.accent : Theme.textFaint)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(c.name).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                                    Text(c.path)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Theme.textDim)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text("\(Fmt.dateTime(c.mtime)) · \(Fmt.bytes(Double(c.size)))")
                                        .font(.caption2)
                                        .foregroundStyle(Theme.textFaint)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        if c.id != model.candidates.last?.id {
                            Divider().background(Color.white.opacity(0.06))
                        }
                    }
                }
            }
        }
    }

    private var settingsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "监控设置")

                HStack {
                    Text("轮询间隔").font(.footnote).foregroundStyle(Theme.textDim)
                    Spacer()
                    Picker("轮询间隔", selection: $model.pollInterval) {
                        Text("0.5 秒").tag(0.5)
                        Text("1 秒").tag(1.0)
                        Text("2 秒").tag(2.0)
                        Text("5 秒").tag(5.0)
                        Text("10 秒").tag(10.0)
                    }
                    .pickerStyle(.menu)
                    .tint(Theme.accent)
                }

                Toggle(isOn: $model.keepAwake) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("保持屏幕常亮").font(.footnote).foregroundStyle(.white)
                        Text("监控界面打开时不自动锁屏").font(.caption2).foregroundStyle(Theme.textFaint)
                    }
                }
                .tint(Theme.accent)

                Toggle(isOn: $model.alertsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("阈值提醒").font(.footnote).foregroundStyle(.white)
                        Text("合并停滞、分代堆积、删除积压、节流触发时发本地通知")
                            .font(.caption2).foregroundStyle(Theme.textFaint)
                    }
                }
                .tint(Theme.accent)

                Divider().background(Color.white.opacity(0.06))

                Stepper(value: $model.mergeStaleHours, in: 1...72, step: 1) {
                    HStack {
                        Text("合并停滞阈值").font(.footnote).foregroundStyle(Theme.textDim)
                        Spacer()
                        Text("\(Int(model.mergeStaleHours)) 小时").font(.footnote.weight(.medium).monospacedDigit())
                    }
                }
                Stepper(value: $model.genWarnThreshold, in: 1...100, step: 1) {
                    HStack {
                        Text("未压缩分代告警").font(.footnote).foregroundStyle(Theme.textDim)
                        Spacer()
                        Text("\(Int(model.genWarnThreshold)) 代").font(.footnote.weight(.medium).monospacedDigit())
                    }
                }
                Stepper(value: $model.deleteBacklogThreshold, in: 1000...100000, step: 1000) {
                    HStack {
                        Text("删除积压告警").font(.footnote).foregroundStyle(Theme.textDim)
                        Spacer()
                        Text(Fmt.compact(model.deleteBacklogThreshold)).font(.footnote.weight(.medium).monospacedDigit())
                    }
                }
            }
        }
    }

    private var logCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("hotd0g 日志").font(.headline)
                    Spacer()
                    Button("复制") {
                        UIPasteboard.general.string = model.shimLog.joined(separator: "\n")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    Button("清空") {
                        model.clearShimLog()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textDim)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.shimLog.indices, id: \.self) { idx in
                            Text(model.shimLog[idx])
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.textDim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(height: 220)
            }
        }
    }

    private func copyAccessLog() {
        var out: [String] = []
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        out.append("=== IndexWatch 接入诊断 \(f.string(from: Date())) ===")
        out.append("Rust 核心 \(model.rustVersion) · 接入 \(model.accessReady ? "ready" : "not ready")")
        out.append("授权目标 \(AccessManager.libraryPath)")
        out.append("当前心跳 \(model.selectedPath)（\(model.fileExists ? "存在" : "缺失")，\(Fmt.bytes(Double(model.fileSize)))）")
        out.append("候选 \(model.candidates.count) 个：\(model.discoveryNote)")
        out.append("")
        out.append("--- 接入步骤 ---")
        if model.accessSteps.isEmpty { out.append("(尚无)") }
        for st in model.accessSteps {
            out.append("\(st.ok ? "OK " : "ERR") \(st.title)：\(st.detail)")
        }
        out.append("")
        out.append("--- hotd0g 日志 ---")
        out.append(contentsOf: model.shimLog)
        let text = out.joined(separator: "\n")
        UIPasteboard.general.string = text
        copiedNote = "已复制 \(text.count) 字符"
    }

}
