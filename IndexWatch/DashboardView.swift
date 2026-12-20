import SwiftUI

struct MonitorView: View {
    @EnvironmentObject var model: MonitorModel
    @State private var metric: TrendMetric = .docids
    @State private var sectionIndex = 0

    private var section: IndexSection? {
        guard let hb = model.latest, !hb.sections.isEmpty else { return nil }
        let idx = min(max(0, sectionIndex), hb.sections.count - 1)
        return hb.sections[idx]
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                content
            }
            .navigationTitle("索引监视")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        model.togglePaused()
                    } label: {
                        Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                    }
                    .disabled(!model.accessReady)
                    Button {
                        Task { await model.pollOnce() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!model.accessReady)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if model.bootstrapping && !model.accessReady {
            BootstrappingView()
        } else if !model.accessReady {
            NotReadyView()
        } else {
            ScrollView {
                VStack(spacing: 14) {
                    HeroBanner()
                    if !model.docAlerts.isEmpty {
                        DocAlertsCard()
                    }
                    if let err = model.lastError {
                        Card {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(Theme.red)
                        }
                    }
                    if model.latest == nil {
                        WaitingCard()
                    } else {
                        sectionPicker
                        StatGrid()
                        if let sec = section {
                            QueuesCard(section: sec)
                            MergeCard(section: sec)
                        }
                        ThrottleCard()
                        if let hb = model.latest, hb.sections.count > 1 {
                            AllIndexesCard(sections: hb.sections)
                        }
                        if let p = model.pipeline {
                            PipelineCard(pipeline: p)
                        }
                        TrendCard(metric: $metric)
                        if let ds = model.dirStat {
                            DirActivityCard(stat: ds)
                        }
                        if let hb = model.latest, hb.sections.isEmpty {
                            RawFieldsCard(hb: hb)
                        }
                        EventsCard()
                    }
                    FooterCard()
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .refreshable {
                await model.pollOnce()
            }
        }
    }

    @ViewBuilder private var sectionPicker: some View {
        if let hb = model.latest, hb.sections.count > 1 {
            let active = min(max(0, sectionIndex), hb.sections.count - 1)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(hb.sections.indices, id: \.self) { idx in
                        let sec = hb.sections[idx]
                        Button {
                            sectionIndex = idx
                        } label: {
                            Text(sec.displayName)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(idx == active ? Theme.accent.opacity(0.25) : Theme.card))
                                .overlay(Capsule().stroke(idx == active ? Theme.accent.opacity(0.6) : Theme.cardStroke, lineWidth: 1))
                                .foregroundStyle(idx == active ? Theme.accent : Theme.textDim)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - onboarding states

struct BootstrappingView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Card {
                    HStack(spacing: 12) {
                        ProgressView().tint(Theme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("正在接入").font(.headline)
                            Text("通过 hotd0g 链获取 Library 访问权限，并查找 Spotlight 心跳文件。首次可能需要几秒到十几秒。")
                                .font(.footnote)
                                .foregroundStyle(Theme.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                StepsList()
                LogTailCard()
            }
            .padding(14)
        }
    }
}

struct NotReadyView: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("尚未接入", systemImage: "lock.fill")
                            .font(.headline)
                            .foregroundStyle(Theme.amber)
                        Text("需要先通过 hotd0g 拿到 /private/var/mobile/Library 的访问权。若手机上行不通，下方步骤会显示卡在哪一环。")
                            .font(.footnote)
                            .foregroundStyle(Theme.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            model.bootstrap()
                        } label: {
                            Label("重新接入", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent.opacity(0.22)))
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.bootstrapping)
                    }
                }
                StepsList()
                LogTailCard()
            }
            .padding(14)
        }
    }
}

struct StepsList: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text("接入步骤").font(.headline)
                if model.accessSteps.isEmpty {
                    Text("等待第一步结果…").font(.caption).foregroundStyle(Theme.textFaint)
                }
                ForEach(model.accessSteps) { step in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: step.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(step.ok ? Theme.green : Theme.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.title).font(.subheadline.weight(.medium))
                            Text(step.detail)
                                .font(.caption)
                                .foregroundStyle(Theme.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }
}

struct LogTailCard: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("hotd0g 日志").font(.headline)
                    Spacer()
                    Text("\(model.shimLog.count) 行").font(.caption).foregroundStyle(Theme.textFaint)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        let lines = Array(model.shimLog.suffix(120))
                        ForEach(lines.indices, id: \.self) { idx in
                            Text(lines[idx])
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Theme.textDim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 180)
            }
        }
    }
}

struct WaitingCard: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label("等待心跳文件", systemImage: "hourglass")
                    .font(.headline)
                    .foregroundStyle(Theme.accent)
                Text(model.selectedPath.isEmpty ? "尚未选择心跳文件" : model.selectedPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                if !model.discoveryNote.isEmpty {
                    Text(model.discoveryNote)
                        .font(.caption)
                        .foregroundStyle(Theme.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.selectedPath.isEmpty {
                    Text("到「接入」页重新扫描，或在候选列表里手动选择文件。")
                        .font(.caption)
                        .foregroundStyle(Theme.amber)
                }
            }
        }
    }
}

// MARK: - hero banner

struct HeroBanner: View {
    @EnvironmentObject var model: MonitorModel

    private var phaseColor: Color {
        switch model.phase {
        case .disconnected: return Theme.textFaint
        case .idle: return Theme.green
        case .rebuilding: return Theme.accent
        case .merging: return Theme.purple
        case .stalled: return Theme.amber
        case .throttled: return Theme.red
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let hb = model.latest {
            if let pid = hb.pid { parts.append("PID \(Int(pid))") }
            let fileAge = max(0, model.now.timeIntervalSince(hb.mtime))
            parts.append("心跳文件 \(Fmt.duration(fileAge)) 前写入")
            if let t = hb.timeSinceLastHeartbeat {
                parts.append("plist 心跳间隔 \(Fmt.shortDuration(t))")
            }
        } else {
            parts.append(model.accessReady ? "等待第一份心跳" : "未接入")
        }
        if model.isPaused {
            parts.append("轮询已暂停")
        } else {
            parts.append("每 \(Fmt.intervalLabel(model.pollInterval)) 轮询")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        Circle().fill(phaseColor.opacity(0.18)).frame(width: 44, height: 44)
                        Circle().fill(phaseColor).frame(width: 14, height: 14)
                            .shadow(color: phaseColor.opacity(0.8), radius: 6)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.phase.label)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(phaseColor)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(Fmt.clock(model.now))
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                        Text("\(model.history.count) 份样本")
                            .font(.caption2)
                            .foregroundStyle(Theme.textFaint)
                    }
                }
                if !model.notices.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(model.notices) { n in
                                NoticeChip(notice: n)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct NoticeChip: View {
    let notice: Notice
    var body: some View {
        let color: Color = notice.severity == .bad ? Theme.red : (notice.severity == .warn ? Theme.amber : Theme.accent)
        HStack(spacing: 5) {
            Image(systemName: notice.severity == .info ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption2)
            Text(notice.text).font(.caption2.weight(.medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.14)))
        .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 1))
    }
}

// MARK: - stats

struct StatGrid: View {
    @EnvironmentObject var model: MonitorModel
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        if let hb = model.latest, let sec = hb.primary {
            let r = model.rates.forSection(sec.id)
            let mergeAge = (sec.mergeEndAge ?? 0) + model.elapsedSinceWrite
            LazyVGrid(columns: columns, spacing: 12) {
                StatCard(title: "DOCIDS",
                         value: Fmt.compact(sec.docids ?? 0),
                         lines: [
                            "精确 \(Fmt.grouped(sec.docids ?? 0))",
                            r.docids > 0 ? "增长 \(Fmt.rate(r.docids))" : (sec.docids != nil ? "暂无新增" : "字段缺失")
                         ])
                StatCard(title: "索引体积",
                         value: Fmt.bytes(sec.sizeBytes ?? 0),
                         lines: [
                            "文件 \(Fmt.grouped(sec.numFile ?? 0))",
                            sec.nonCompacted.map { "未压缩分代 \(Int($0))" } ?? "分代字段缺失"
                         ],
                         accent: (sec.nonCompacted ?? 0) >= model.genWarnThreshold ? Theme.amber : nil)
                StatCard(title: "队列积压",
                         value: Fmt.compact(sec.totalBacklog),
                         valueColor: sec.totalBacklog > 1000 ? Theme.amber : Theme.green,
                         lines: [
                            "删 \(Fmt.compact(sec.delete.backlog ?? 0)) · 改 \(Fmt.compact(sec.update.backlog ?? 0))",
                            "增 \(Fmt.compact(sec.add.backlog ?? 0))"
                         ])
                StatCard(title: "上次合并结束",
                         value: Fmt.shortDuration(mergeAge),
                         valueColor: mergeColor(sec, age: mergeAge),
                         lines: [
                            sec.isMerging ? "合并进行中" : "当前未在合并",
                            sec.lastMergeDuration.map { "上次历时 \(Fmt.shortDuration($0))" } ?? "无历时记录"
                         ],
                         accent: mergeAge > model.mergeStaleHours * 3600 && !sec.isMerging ? Theme.amber : nil)
            }
        }
    }

    private func mergeColor(_ sec: IndexSection, age: Double) -> Color {
        if sec.isMerging { return Theme.purple }
        if age > model.mergeStaleHours * 3600 { return Theme.amber }
        return Theme.green
    }
}

struct StatCard: View {
    let title: String
    let value: String
    var valueColor: Color = .white
    var lines: [String] = []
    var accent: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(Theme.textDim)
                Spacer()
                if let a = accent {
                    Circle().fill(a).frame(width: 6, height: 6)
                }
            }
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(valueColor)
                .minimumScaleFactor(0.55)
                .lineLimit(1)
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.caption2)
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(accent?.opacity(0.55) ?? Theme.cardStroke, lineWidth: 1))
    }
}

// MARK: - queues

struct QueuesCard: View {
    @EnvironmentObject var model: MonitorModel
    let section: IndexSection

    var body: some View {
        let r = model.rates.forSection(section.id)
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "\(section.displayName) · 队列", subtitle: section.id)
                QueueRow(title: "删除 DELETE", color: Theme.red, q: section.delete, rate: r.delete,
                         actionTitle: model.deleteBurstBusy ? "处理中…" : "手动启动删除处理",
                         actionBusy: model.deleteBurstBusy,
                         action: { model.triggerDeleteBurst() })
                if let msg = model.deleteBurstMessage {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(msg.hasPrefix("✓") ? Theme.green : Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("XPC 已被沙盒拦截，这里是在被索引的 App 容器里写入再删除 64 个临时文件来制造一批删除事件，促使 fileindexerd 处理事件批次。等下一份心跳看 删除 processed 是否变化。")
                        .font(.caption2)
                        .foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider().background(Color.white.opacity(0.06))
                QueueRow(title: "更新 UPDATE", color: Theme.amber, q: section.update, rate: r.update)
                Divider().background(Color.white.opacity(0.06))
                QueueRow(title: "新增 ADD", color: Theme.green, q: section.add, rate: r.add)
            }
        }
    }
}

struct QueueRow: View {
    let title: String
    let color: Color
    let q: QueueCount
    let rate: Double
    var actionTitle: String? = nil
    var actionBusy: Bool = false
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(color)
                if let j = q.journaled, let p = q.processed {
                    Text("已处理 \(Fmt.grouped(p)) / 入队 \(Fmt.grouped(j))")
                        .font(.caption)
                        .foregroundStyle(Theme.textDim)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else {
                    Text("无数据").font(.caption).foregroundStyle(Theme.textFaint)
                }
                Spacer(minLength: 4)
                if let f = q.fraction {
                    Text(String(format: "%.1f%%", f * 100))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(f >= 0.999 ? Theme.green : .white)
                }
            }
            if let action = action, let title = actionTitle {
                HStack {
                    Spacer()
                    Button(action: action) {
                        Label(title, systemImage: "play.circle.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(color.opacity(actionBusy ? 0.08 : 0.18)))
                            .foregroundStyle(actionBusy ? Theme.textFaint : color)
                    }
                    .buttonStyle(.plain)
                    .disabled(actionBusy)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule().fill(color)
                        .frame(width: max(2, geo.size.width * CGFloat(q.fraction ?? 0)))
                }
            }
            .frame(height: 6)
            HStack(spacing: 6) {
                if let b = q.backlog {
                    Text("积压 \(Fmt.grouped(b))")
                        .font(.caption)
                        .foregroundStyle(b > 0 ? Theme.amber : Theme.green)
                        .monospacedDigit()
                }
                Spacer()
                Text("速率 \(Fmt.rate(rate))")
                    .font(.caption)
                    .foregroundStyle(Theme.textDim)
                    .monospacedDigit()
                if let b = q.backlog, b > 0, rate > 0 {
                    Text("· 清空预计 \(Fmt.shortDuration(b / rate))")
                        .font(.caption)
                        .foregroundStyle(Theme.textDim)
                        .monospacedDigit()
                }
            }
        }
    }
}

// MARK: - merge / throttle / directory

struct MergeCard: View {
    @EnvironmentObject var model: MonitorModel
    let section: IndexSection

    var body: some View {
        let elapsed = model.elapsedSinceWrite
        let endAge = (section.mergeEndAge ?? 0) + elapsed
        let mergeElapsed = section.currentMergeElapsed.map { $0 + elapsed }
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "\(section.displayName) · 合并与同步", subtitle: section.id)
                if let me = mergeElapsed {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Theme.purple)
                        Text("合并进行中 · 已运行 \(Fmt.duration(me))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.purple)
                    }
                } else if section.mergeEndAge != nil {
                    let stale = endAge > model.mergeStaleHours * 3600
                    HStack(spacing: 8) {
                        Image(systemName: stale ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                            .foregroundStyle(stale ? Theme.amber : Theme.green)
                        Text("距上次合并结束 \(Fmt.duration(endAge))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(stale ? Theme.amber : .white)
                        if stale {
                            Text("超过 \(Fmt.staleLabel(model.mergeStaleHours))")
                                .font(.caption)
                                .foregroundStyle(Theme.textDim)
                        }
                    }
                } else {
                    Text("心跳中没有合并字段")
                        .font(.caption)
                        .foregroundStyle(Theme.textFaint)
                }
                KeyValueRow(label: "合并开始计时", value: model.liveAge(section.mergeStartAge).map { Fmt.duration($0) } ?? "—")
                KeyValueRow(label: "上次合并历时", value: section.lastMergeDuration.map { Fmt.duration($0) } ?? "—")
                KeyValueRow(label: "未压缩分代",
                            value: section.nonCompacted.map { "\(Int($0))" } ?? "—",
                            valueColor: (section.nonCompacted ?? 0) >= model.genWarnThreshold ? Theme.amber : .white)
                KeyValueRow(label: "上次同步结束", value: model.liveAge(section.syncEndAge).map { Fmt.duration($0) } ?? "—")
                KeyValueRow(label: "脏状态打开计时", value: model.liveAge(section.openDirtyAge).map { Fmt.duration($0) } ?? "—")
                if !section.extraNumbers.isEmpty {
                    DisclosureGroup("其他原始字段（\(section.extraNumbers.count)）") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(section.extraNumbers.keys.sorted(), id: \.self) { k in
                                HStack {
                                    Text(k).font(.caption2).foregroundStyle(Theme.textDim)
                                    Spacer()
                                    Text(Fmt.grouped(section.extraNumbers[k] ?? 0, digits: 2))
                                        .font(.caption2.monospacedDigit())
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                    .tint(Theme.accent)
                }
            }
        }
    }
}

struct KeyValueRow: View {
    let label: String
    let value: String
    var valueColor: Color = .white
    var body: some View {
        HStack {
            Text(label).font(.footnote).foregroundStyle(Theme.textDim)
            Spacer()
            Text(value)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(valueColor)
        }
    }
}

struct ThrottleCard: View {
    @EnvironmentObject var model: MonitorModel

    var body: some View {
        if let hb = model.latest {
            let mt = hb.memoryThrottleSeconds ?? 0
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "节流与进程")
                    HStack(alignment: .firstTextBaseline) {
                        Text("内存节流").font(.footnote).foregroundStyle(Theme.textDim)
                        Spacer()
                        Text(mt > 0 ? Fmt.duration(mt) : "无")
                            .font(.title3.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(mt > 0 ? Theme.red : Theme.green)
                    }
                    KeyValueRow(label: "内存节流次数", value: hb.memoryThrottleCount.map { "\(Int($0))" } ?? "—")
                    KeyValueRow(label: "热节流次数", value: hb.thermalThrottleCount.map { "\(Int($0))" } ?? "—")
                    Divider().background(Color.white.opacity(0.06))
                    KeyValueRow(label: "进程 PID", value: hb.pid.map { "\(Int($0))" } ?? "—")
                    KeyValueRow(label: "已运行", value: hb.uptime.map { Fmt.duration($0 + model.elapsedSinceWrite) } ?? "—")
                    KeyValueRow(label: "plist 记录的心跳间隔", value: hb.timeSinceLastHeartbeat.map { Fmt.duration($0) } ?? "—")
                    KeyValueRow(label: "文件大小 / 字段数", value: "\(Fmt.bytes(Double(hb.size))) · \(hb.numbers.count + hb.texts.count) 个")
                }
            }
        }
    }
}

struct DirActivityCard: View {
    @EnvironmentObject var model: MonitorModel
    let stat: DirectoryStat

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "目录活动（近似）", subtitle: (stat.path as NSString).lastPathComponent)
                KeyValueRow(label: "顶层文件数", value: "\(stat.files)（共 \(stat.entries) 项）")
                KeyValueRow(label: "顶层文件合计", value: Fmt.bytes(stat.totalBytes))
                let r = model.dirRate
                KeyValueRow(label: "体积变化速率",
                            value: r == 0 ? "无变化" : (r > 0 ? "+" : "-") + Fmt.bytes(r) + "/秒",
                            valueColor: r > 0 ? Theme.amber : (r < 0 ? Theme.green : .white))
                if let nm = stat.newestModification {
                    KeyValueRow(label: "最新文件修改", value: "\(Fmt.duration(max(0, model.now.timeIntervalSince(nm))))前")
                }
                Text("每约 6 秒统计一次心跳文件所在目录的顶层文件，用来在心跳写入间隔里观察索引磁盘活动。")
                    .font(.caption2)
                    .foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - trend

struct TrendCard: View {
    @EnvironmentObject var model: MonitorModel
    @Binding var metric: TrendMetric

    var body: some View {
        let pts = model.trend(metric)
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "趋势", subtitle: "\(pts.count) 个采样点")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TrendMetric.allCases) { m in
                            Button {
                                metric = m
                            } label: {
                                Text(m.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(m == metric ? color(m).opacity(0.22) : Theme.card2))
                                    .overlay(Capsule().stroke(m == metric ? color(m).opacity(0.6) : Theme.cardStroke, lineWidth: 1))
                                    .foregroundStyle(m == metric ? color(m) : Theme.textDim)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                TrendChart(points: pts, color: color(metric), format: { v in formatValue(v, metric) })
                if let first = pts.first, let last = pts.last {
                    HStack {
                        Text("起始 \(formatValue(first.v, metric))")
                            .font(.caption2).foregroundStyle(Theme.textDim).monospacedDigit()
                        Spacer()
                        let d = last.v - first.v
                        Text("变化 \(formatDelta(d, metric))")
                            .font(.caption2.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(d >= 0 ? Theme.amber : Theme.green)
                        Spacer()
                        Text("当前 \(formatValue(last.v, metric))")
                            .font(.caption2).foregroundStyle(Theme.textDim).monospacedDigit()
                    }
                }
            }
        }
    }

    private func color(_ m: TrendMetric) -> Color {
        switch m {
        case .docids: return Theme.accent
        case .backlog: return Theme.amber
        case .gens: return Theme.pink
        case .mergeAge: return Theme.purple
        case .size: return Theme.green
        }
    }

    private func formatValue(_ v: Double, _ m: TrendMetric) -> String {
        switch m {
        case .docids: return Fmt.compact(v)
        case .backlog: return Fmt.compact(v)
        case .gens: return "\(Int(v)) 代"
        case .mergeAge: return String(format: "%.1f 时", v)
        case .size: return String(format: "%.1f MB", v)
        }
    }

    private func formatDelta(_ d: Double, _ m: TrendMetric) -> String {
        switch m {
        case .docids, .backlog: return Fmt.delta(d)
        case .gens: return String(format: "%+.0f 代", d)
        case .mergeAge: return String(format: "%+.1f 时", d)
        case .size: return String(format: "%+.1f MB", d)
        }
    }
}

// MARK: - events

struct EventsCard: View {
    @EnvironmentObject var model: MonitorModel

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "变化事件", subtitle: model.events.isEmpty ? nil : "\(model.events.count) 条")
                if model.events.isEmpty {
                    Text("心跳更新时这里会记录 docids、分代、合并、计数重置等变化。")
                        .font(.caption)
                        .foregroundStyle(Theme.textFaint)
                } else {
                    ForEach(Array(model.events.prefix(14))) { ev in
                        EventRow(event: ev)
                    }
                    if model.events.count > 14 {
                        NavigationLink {
                            EventsListView()
                        } label: {
                            HStack {
                                Text("查看全部 \(model.events.count) 条").font(.footnote.weight(.medium))
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
        }
    }
}

struct EventsListView: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            List {
                ForEach(model.events) { ev in
                    EventRow(event: ev)
                        .listRowBackground(Theme.card)
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("变化事件")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct EventRow: View {
    let event: ChangeEvent

    private var color: Color {
        switch event.kind {
        case .info: return Theme.accent
        case .good: return Theme.green
        case .warn: return Theme.amber
        case .bad: return Theme.red
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle().fill(color).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                if !event.detail.isEmpty {
                    Text(event.detail)
                        .font(.caption2)
                        .foregroundStyle(Theme.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Text(Fmt.clock(event.time))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.textFaint)
        }
    }
}

struct FooterCard: View {
    @EnvironmentObject var model: MonitorModel
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("数据来源").font(.caption.weight(.semibold)).foregroundStyle(Theme.textDim)
                Text(model.selectedPath.isEmpty ? "—" : model.selectedPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textFaint)
                    .textSelection(.enabled)
                Text("时间类字段（合并 / 同步 / 脏打开）按文件写入时刻继续计时。心跳文件由系统按自身节奏刷新，期间数值保持不变属正常。")
                    .font(.caption2)
                    .foregroundStyle(Theme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}


struct RawFieldsCard: View {
    let hb: Heartbeat

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "原始字段", subtitle: "未识别到索引分区，直接列出 plist 数值")
                ForEach(hb.numbers.keys.sorted(), id: \.self) { k in
                    HStack(alignment: .firstTextBaseline) {
                        Text(k)
                            .font(.caption2)
                            .foregroundStyle(Theme.textDim)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(Fmt.grouped(hb.numbers[k] ?? 0, digits: 2))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                if hb.numbers.isEmpty {
                    Text("plist 中没有数值字段").font(.caption).foregroundStyle(Theme.textFaint)
                }
            }
        }
    }
}


// MARK: - Rust core cards

/// Alerts produced by the Rust core with the indexwatch spec rules (fixed thresholds).
struct DocAlertsCard: View {
    @EnvironmentObject var model: MonitorModel

    private func color(_ level: String) -> Color {
        switch level {
        case "CRIT": return Theme.red
        case "WARN": return Theme.amber
        case "OK": return Theme.green
        default: return Theme.accent
        }
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "体检", subtitle: "indexwatch 规则 · Rust 核心 v\(model.rustVersion)")
                ForEach(model.docAlerts) { a in
                    HStack(alignment: .top, spacing: 8) {
                        Text(a.level)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(color(a.level))
                            .frame(width: 44)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(color(a.level).opacity(0.15)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.msg)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                            if !a.fix.isEmpty {
                                Text("→ \(a.fix)")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textDim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }
}

/// Every index instance reported by the heartbeat (index_c, priority, a, b, cx, mail...).
struct AllIndexesCard: View {
    @EnvironmentObject var model: MonitorModel
    let sections: [IndexSection]

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "全部索引实例", subtitle: "\(sections.count) 个")
                ForEach(sections) { sec in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(sec.displayName)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("\(sec.id) · \(Fmt.grouped(sec.docids ?? 0)) docids · \(Fmt.bytes(sec.sizeBytes ?? 0)) · \(Fmt.grouped(sec.numFile ?? 0)) 文件")
                                .font(.caption2)
                                .foregroundStyle(Theme.textDim)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("代 \(Int(sec.nonCompacted ?? 0))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle((sec.nonCompacted ?? 0) >= 8 ? Theme.amber : .white)
                            Text("merge \(Fmt.shortDuration((sec.mergeEndAge ?? 0) + model.elapsedSinceWrite))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.textDim)
                        }
                    }
                    if sec.id != sections.last?.id {
                        Divider().background(Color.white.opacity(0.05))
                    }
                }
            }
        }
    }
}

/// spotlightknowledged pipeline + SpotlightKnowledge embedding panel (iw_pipeline).
struct PipelineCard: View {
    let pipeline: PipelineSummary

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "Pipeline / Knowledge", subtitle: "spotlightknowledged")
                if let e = pipeline.error, !e.isEmpty {
                    Text(e)
                        .font(.caption)
                        .foregroundStyle(Theme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                KeyValueRow(label: "Embedding 启用", value: pipeline.enabled ?? "—")
                KeyValueRow(label: "无结果已处理", value: pipeline.noResult.map { Fmt.grouped($0) } ?? "—")
                KeyValueRow(label: "待重捐 bundle", value: "\(pipeline.bundleCount)")
                KeyValueRow(label: "非零待重捐",
                            value: pipeline.nonzero.isEmpty ? "无" : pipeline.nonzero.map { "\($0.name): \(Fmt.grouped($0.value))" }.joined(separator: "、"),
                            valueColor: pipeline.nonzero.isEmpty ? .white : Theme.amber)
                KeyValueRow(label: "模型 / 图版本", value: "v\(pipeline.model ?? "—") / v\(pipeline.graph ?? "—")")
                KeyValueRow(label: "Embedding 开始", value: pipeline.start ?? "—")
                KeyValueRow(label: "已完成轮次", value: pipeline.done.isEmpty ? "—" : "\(pipeline.done.count) 个 App")
                if !pipeline.done.isEmpty {
                    Text(pipeline.done.map { "\($0.name) \(Int($0.value))" }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
