import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AuditLogView: View {
    @Environment(AuditLogStore.self) private var auditStore

    @State private var filterLevel: AuditLogLevel? = nil
    @State private var searchText: String = ""
    @State private var cachedFilteredEntries: [AuditLogEntry] = []
    @State private var selectedEntry: AuditLogEntry? = nil
    @State private var showClearConfirm: Bool = false

    var body: some View {
        ZStack {
            LiquidAmbientBackground(accent: Color(hex: "#38BDF8"))

            ScrollView {
                LazyVStack(spacing: 10) {
                    configCard
                        .padding(.bottom, 4)

                    filterBar
                        .padding(.bottom, 4)

                    if cachedFilteredEntries.isEmpty {
                        emptyStateCard
                    } else {
                        ForEach(cachedFilteredEntries) { entry in
                            AuditLogRowView(entry: entry) {
                                selectedEntry = entry
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .navigationTitle("日志审计")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索站点、错误原因、事件...")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 10) {
                    ShareLink(
                        item: AuditLogExportDocument(entries: auditStore.entries, config: auditStore.config),
                        preview: SharePreview("RelayPulse 审计日志.log")
                    ) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(auditStore.entries.isEmpty)

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(auditStore.entries.isEmpty)
                }
            }
        }
        .onAppear {
            updateFilteredEntries()
        }
        .onChange(of: auditStore.revision) { _, _ in
            updateFilteredEntries()
        }
        .onChange(of: filterLevel) { _, _ in
            updateFilteredEntries()
        }
        .onChange(of: searchText) { _, _ in
            updateFilteredEntries()
        }
        .sheet(item: $selectedEntry) { entry in
            AuditLogDetailSheet(entry: entry)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert("清空全部审计日志？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                auditStore.clearAll()
            }
        } message: {
            Text("将删除当前本地保存的 \(auditStore.entries.count) 条审计日志记录。")
        }
    }

    private func updateFilteredEntries() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = auditStore.entries

        if filterLevel == nil && query.isEmpty {
            cachedFilteredEntries = source
            return
        }

        cachedFilteredEntries = source.filter { entry in
            if let level = filterLevel, entry.level != level {
                return false
            }
            if !query.isEmpty {
                let matches = entry.message.localizedCaseInsensitiveContains(query)
                    || (entry.detail?.localizedCaseInsensitiveContains(query) ?? false)
                    || (entry.stationName?.localizedCaseInsensitiveContains(query) ?? false)
                    || entry.category.rawValue.localizedCaseInsensitiveContains(query)
                    || entry.level.title.localizedCaseInsensitiveContains(query)
                if !matches {
                    return false
                }
            }
            return true
        }
    }

    // MARK: - Config Card

    private var configCard: some View {
        @Bindable var bindableStore = auditStore

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("审计日志策略", systemImage: "doc.text.magnifyingglass")
                    .font(.headline.weight(.semibold))
                Spacer()
                Toggle("", isOn: $bindableStore.config.isEnabled)
                    .labelsHidden()
                    .tint(Color(hex: "#38BDF8"))
            }

            if auditStore.config.isEnabled {
                Divider().opacity(0.22)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("保留日志级别（记录此级别及以上）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(auditStore.config.minimumLevel.chineseTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(auditStore.config.minimumLevel.color)
                    }

                    Picker("日志级别", selection: $bindableStore.config.minimumLevel) {
                        ForEach(AuditLogLevel.allCases) { level in
                            Text(level.title).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("日志保留时间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("保留时间", selection: $bindableStore.config.retentionDays) {
                            ForEach(AuditLogRetention.allCases) { ret in
                                Text(ret.title).tag(ret)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(Color(hex: "#38BDF8"))
                    }
                }
            }

            Divider().opacity(0.22)

            HStack(spacing: 12) {
                Label("共 \(auditStore.entries.count) 条", systemImage: "list.bullet")
                if auditStore.warningOrErrorCount > 0 {
                    Label("\(auditStore.warningOrErrorCount) 条告警/错误", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(hex: "#F59E0B"))
                }
                Spacer()
                Button("立即清理过期") {
                    auditStore.pruneEntries()
                }
                .font(.caption2.weight(.semibold))
                .glassButtonStyle()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    filterChip(title: "全部 (\(auditStore.entries.count))", level: nil, color: Color(hex: "#38BDF8"))
                    ForEach(AuditLogLevel.allCases.reversed()) { level in
                        let count = auditStore.levelCounts[level, default: 0]
                        filterChip(title: "\(level.title) (\(count))", level: level, color: level.color)
                    }
                }
            }
        }
    }

    private func filterChip(title: String, level: AuditLogLevel?, color: Color) -> some View {
        let active = filterLevel == level
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                filterLevel = level
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(active ? color : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .liquidGlassPill(tint: active ? color.opacity(0.28) : nil, interactive: true)
    }

    // MARK: - Empty State

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.shield")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(auditStore.entries.isEmpty ? "暂无审计日志" : "当前筛选条件下无匹配日志")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .liquidGlassCard(cornerRadius: 22)
    }
}

// MARK: - Lightweight Log Row

private struct AuditLogRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1.0)
    }
}

private struct AuditLogRowView: View {
    let entry: AuditLogEntry
    let onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: entry.level.iconName)
                        .font(.caption)
                        .foregroundStyle(entry.level.color)

                    Text(entry.level.title.uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(entry.level.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(entry.level.color.opacity(0.16), in: Capsule())

                    Text(entry.category.rawValue)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())

                    if let station = entry.stationName, !station.isEmpty {
                        Text(station)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if let ms = entry.durationMs {
                        Text(Self.formatDuration(ms))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ms >= 29_000 ? Color(hex: "#F59E0B") : .secondary)
                            .monospacedDigit()
                    }
                }

                Text(entry.message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 4) {
                    Text(Self.timestampFormatter.string(from: entry.timestamp))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                    Spacer()
                    Text("查看详情")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.white.opacity(0.78))
            )
            .overlay(
                shape
                    .strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08),
                        lineWidth: 0.6
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(AuditLogRowButtonStyle())
    }

    static func formatDuration(_ ms: Int) -> String {
        if ms >= 1000 {
            return String(format: "%.1fs", Double(ms) / 1000.0)
        }
        return "\(ms)ms"
    }

    private static let timestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()
}

// MARK: - Log Detail Sheet

private struct AuditLogDetailSheet: View {
    let entry: AuditLogEntry

    @Environment(\.dismiss) private var dismiss
    @State private var didCopy: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground(accent: entry.level.color)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        metadataCard
                        messageCard
                        detailCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("日志详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(didCopy ? "已复制" : "复制") {
                        copyEntryToPasteboard()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var metadataCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: entry.level.iconName)
                    .font(.title3)
                    .foregroundStyle(entry.level.color)

                Text(entry.level.chineseTitle)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(entry.level.color)

                Spacer()

                Text(entry.category.rawValue)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }

            Divider().opacity(0.22)

            VStack(alignment: .leading, spacing: 8) {
                metadataRow(label: "记录时间", value: Self.fullTimestampFormatter.string(from: entry.timestamp))
                if let station = entry.stationName, !station.isEmpty {
                    metadataRow(label: "关联站点", value: station)
                }
                if let ms = entry.durationMs {
                    metadataRow(label: "操作耗时", value: "\(AuditLogRowView.formatDuration(ms)) (\(ms) ms)")
                }
                metadataRow(label: "日志 ID", value: entry.id.uuidString)
            }
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var messageCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("事件摘要")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Text(entry.message)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("详细信息")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let detail = entry.detail, !detail.isEmpty {
                Text(detail)
                    .font(.callout.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("无附加详情")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22)
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyEntryToPasteboard() {
        var lines: [String] = [
            "[\(Self.fullTimestampFormatter.string(from: entry.timestamp))] [\(entry.level.title.uppercased())] [\(entry.category.rawValue)]"
        ]
        if let station = entry.stationName, !station.isEmpty {
            lines[0] += " [\(station)]"
        }
        lines[0] += " \(entry.message)"
        if let ms = entry.durationMs {
            lines[0] += " (\(ms)ms)"
        }
        if let detail = entry.detail, !detail.isEmpty {
            lines.append("详情: \(detail)")
        }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        didCopy = true
    }

    private static let fullTimestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()
}

// MARK: - On-Demand Plain-Text Export

private struct AuditLogExportDocument: Transferable, Sendable {
    let entries: [AuditLogEntry]
    let config: AuditLogConfig

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { document in
            Data(AuditLogStore.formatPlainText(entries: document.entries, config: document.config).utf8)
        }
    }
}
