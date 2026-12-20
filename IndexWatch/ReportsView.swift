import SwiftUI
import UIKit

struct ReportsView: View {
    @EnvironmentObject var model: MonitorModel
    @State private var reports: [ReportFile] = []
    @State private var loading = false
    @State private var filter: ReportFilter = .relevant
    @State private var loadNote: String? = nil
    @State private var zipURL: URL? = nil
    @State private var zipNote: String? = nil

    enum ReportFilter: String, CaseIterable, Identifiable {
        case relevant = "相关"
        case fileindexerd = "fileindexerd"
        case jetsam = "Jetsam"
        case all = "全部"
        var id: String { rawValue }
    }

    private var filtered: [ReportFile] {
        switch filter {
        case .relevant:
            return reports.filter { r in
                let n = r.name.lowercased()
                return n.contains("fileindexerd") || n.contains("jetsam") || n.contains("spotlight")
                    || n.contains("corespotlight") || n.contains("mds") || n.contains("backupd")
                    || n.contains("streamingunzip") || n.contains("shortcut")
            }
        case .fileindexerd:
            return reports.filter { $0.name.lowercased().contains("fileindexerd") }
        case .jetsam:
            return reports.filter { $0.name.lowercased().contains("jetsam") }
        case .all:
            return reports
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if !model.accessReady {
                    VStack(spacing: 10) {
                        Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(Theme.textFaint)
                        Text("接入完成后可查看 CrashReporter 报告")
                            .font(.footnote)
                            .foregroundStyle(Theme.textDim)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 12) {
                            Picker("筛选", selection: $filter) {
                                ForEach(ReportFilter.allCases) { f in
                                    Text(f.rawValue).tag(f)
                                }
                            }
                            .pickerStyle(.segmented)

                            if let note = loadNote {
                                Card {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(Theme.textDim)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }

                            if !filtered.isEmpty {
                                Card {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            Text("打包归档").font(.subheadline.weight(.semibold))
                                            Spacer()
                                            Button {
                                                packZip()
                                            } label: {
                                                Label("打包当前 \(filtered.count) 份为 ZIP", systemImage: "archivebox")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(Theme.accent)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        if let note = zipNote {
                                            Text(note).font(.caption2).foregroundStyle(Theme.textDim)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        if let u = zipURL {
                                            ShareLink(item: u) {
                                                Label("分享 \(u.lastPathComponent)", systemImage: "square.and.arrow.up")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(Theme.green)
                                            }
                                        }
                                        Text("由 Rust 核心打包到 App 文档目录；单份报告详情页右上角可删除。")
                                            .font(.caption2).foregroundStyle(Theme.textFaint)
                                    }
                                }
                            }

                            if filtered.isEmpty {
                                Card {
                                    Text(loading ? "正在读取…" : "没有匹配的报告（共读取 \(reports.count) 个文件）")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textFaint)
                                }
                            } else {
                                ForEach(filtered) { r in
                                    NavigationLink {
                                        ReportDetailView(report: r)
                                    } label: {
                                        ReportRow(report: r)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                        .padding(.bottom, 28)
                    }
                    .refreshable { await load() }
                }
            }
            .navigationTitle("系统报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!model.accessReady || loading)
                }
            }
        }
        .task {
            if reports.isEmpty { await load() }
        }
        .onChange(of: model.accessReady) { _, ready in
            if ready && reports.isEmpty {
                Task { await load() }
            }
        }
    }

    private func packZip() {
        let paths = filtered.map { $0.path }
        guard !paths.isEmpty else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dest = dir.appendingPathComponent("IndexWatch-reports-\(f.string(from: Date())).zip")
        let r = RustCore.zipPack(paths: paths, dest: dest.path)
        if r.ok {
            zipURL = dest
            zipNote = "已打包 \(r.files) 个文件，\(Fmt.bytes(r.bytes))"
        } else {
            zipURL = nil
            zipNote = "打包失败：\(r.error)"
        }
    }

    private func load() async {
        guard model.accessReady, !loading else { return }
        loading = true
        let list = await model.loadReports()
        reports = list
        loadNote = list.isEmpty
            ? "CrashReporter 目录为空或不可读（扫描路径：\(AccessManager.reportDirs.joined(separator: "、"))）"
            : "共 \(list.count) 个文件 · 最近更新 \(list.first.map { Fmt.dateTime($0.mtime) } ?? "—")"
        loading = false
    }
}

struct ReportRow: View {
    let report: ReportFile

    private var color: Color {
        switch report.kind {
        case .diskWrite: return Theme.amber
        case .jetsam: return Theme.red
        case .cpu: return Theme.red
        case .power: return Theme.purple
        case .crash: return Theme.accent
        case .other: return Theme.textDim
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(color.opacity(0.15))
                    .frame(width: 34, height: 34)
                Image(systemName: report.kind.symbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(report.name)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(report.kind.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(color)
                    if report.isRetired {
                        Text("已归档")
                            .font(.caption2)
                            .foregroundStyle(Theme.textFaint)
                    }
                }
                Text("\(Fmt.dateTime(report.mtime)) · \(Fmt.bytes(Double(report.size)))")
                    .font(.caption2)
                    .foregroundStyle(Theme.textFaint)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(Theme.textFaint)
                .padding(.top, 4)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }
}

struct ReportDetailView: View {
    let report: ReportFile
    @EnvironmentObject var model: MonitorModel
    @Environment(\.dismiss) private var dismiss
    @State private var summary: ReportSummary? = nil
    @State private var loading = true
    @State private var copied = false
    @State private var confirmDelete = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    metaCard
                    if loading {
                        Card {
                            HStack(spacing: 10) {
                                ProgressView().tint(Theme.accent)
                                Text("正在读取报告…").font(.footnote).foregroundStyle(Theme.textDim)
                            }
                        }
                    } else if let s = summary {
                        if !s.facts.isEmpty { factsCard(s) }
                        if !s.header.isEmpty { headerCard(s) }
                        if !s.flattened.isEmpty { fieldsCard(s) }
                        rawCard(s)
                    } else {
                        Card {
                            Text("读取失败").font(.footnote).foregroundStyle(Theme.red)
                        }
                    }
                }
                .padding(14)
            }
        }
        .navigationTitle(report.kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(copied ? "已复制" : "复制原文") {
                    guard let s = summary else { return }
                    UIPasteboard.general.string = s.raw
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                .disabled(summary == nil)
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                }
            }
        }
        .confirmationDialog("删除 \(report.name)？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                let r = Interventions.deleteFile(report.path)
                if r.0 { dismiss() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("从磁盘删除这个报告文件，无法在 App 内恢复。")
        }
        .task { await load() }
    }

    private var metaCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text(report.name)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                KeyValueRow(label: "类型", value: report.kind.title)
                KeyValueRow(label: "修改时间", value: Fmt.dateTime(report.mtime))
                KeyValueRow(label: "大小", value: Fmt.bytes(Double(report.size)))
                Text(report.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textFaint)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func factsCard(_ s: ReportSummary) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "摘要", subtitle: s.note.isEmpty ? nil : s.note)
                ForEach(s.facts) { f in
                    HStack(alignment: .firstTextBaseline) {
                        Text(f.label).font(.footnote).foregroundStyle(Theme.textDim)
                        Spacer(minLength: 8)
                        Text(f.value)
                            .font(.footnote.weight(f.highlight ? .bold : .medium).monospacedDigit())
                            .foregroundStyle(f.highlight ? Theme.amber : .white)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
    }

    private func headerCard(_ s: ReportSummary) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "报头")
                ForEach(s.header.indices, id: \.self) { idx in
                    let pair = s.header[idx]
                    HStack(alignment: .firstTextBaseline) {
                        Text(pair.0).font(.caption2).foregroundStyle(Theme.textFaint)
                        Spacer(minLength: 8)
                        Text(pair.1)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.textDim)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func fieldsCard(_ s: ReportSummary) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                DisclosureGroup("全部字段（\(s.flattened.count)）") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(s.flattened.indices, id: \.self) { idx in
                            let pair = s.flattened[idx]
                            HStack(alignment: .firstTextBaseline) {
                                Text(pair.0).font(.caption2).foregroundStyle(Theme.textFaint)
                                Spacer(minLength: 8)
                                Text(pair.1)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Theme.textDim)
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.footnote)
                .tint(Theme.accent)
            }
        }
    }

    private func rawCard(_ s: ReportSummary) -> some View {
        let limit = 60_000
        let shown = s.raw.count > limit
            ? String(s.raw.prefix(limit)) + "\n…（原文 \(s.raw.count) 字符，仅显示前 \(limit) 字符）"
            : s.raw
        return Card {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "原文", subtitle: s.truncated ? "读取已截断至 512 KB" : "\(s.raw.count) 字符")
                Text(shown)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func load() async {
        let (text, truncated) = await model.loadReportText(path: report.path)
        summary = ReportParser.summarise(name: report.name, rawText: text, truncated: truncated)
        loading = false
    }
}
