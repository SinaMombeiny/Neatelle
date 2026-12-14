import AppKit
import SwiftUI

struct NeatelleLogsView: View {
    @ObservedObject private var logger = NeatelleLogger.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var selectedLevel: LevelFilter = .all
    @State private var selectedCategory = "All Categories"
    @State private var showDebug = false
    @State private var autoScroll = true
    @State private var showInspector = true

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case info = "Info"
        case warning = "Warnings"
        case error = "Errors"

        var id: String { rawValue }
    }

    private var availableCategories: [String] {
        let categories = Set(logger.entries.map(\.category))
        return ["All Categories"] + categories.sorted()
    }

    private var filteredEntries: [NeatelleLogEntry] {
        logger.entries.filter { entry in
            if !showDebug && entry.level == .debug {
                return false
            }
            switch selectedLevel {
            case .all: break
            case .info:
                if entry.level != .info && entry.level != .debug { return false }
            case .warning:
                if entry.level != .warning { return false }
            case .error:
                if entry.level != .error { return false }
            }
            if selectedCategory != "All Categories" && entry.category != selectedCategory {
                return false
            }
            if searchText.isEmpty { return true }
            return entry.message.localizedCaseInsensitiveContains(searchText)
                || entry.category.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Color.primary.opacity(0.08))
            if showInspector {
                inspectorBar
                Divider().overlay(Color.primary.opacity(0.08))
            }
            filterBar
            Divider().overlay(Color.primary.opacity(0.08))
            logList
        }
        .background(colorScheme == .dark ? Color(white: 0.07) : Color(white: 0.97))
        .frame(minWidth: 860, minHeight: 500)
        .onAppear { logger.startMetricsPolling() }
        .onDisappear { logger.stopMetricsPolling() }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            metricPill(
                title: "CPU",
                value: String(format: "%.1f%%", logger.metrics.totalCPU),
                tint: logger.metrics.totalCPU >= 80 ? .red : (logger.metrics.totalCPU >= 40 ? .orange : .green)
            )
            metricPill(
                title: "Footprint",
                value: String(format: "%.1f MB", logger.metrics.footprintMB),
                tint: .blue
            )
            metricPill(
                title: "Resident",
                value: String(format: "%.1f MB", logger.metrics.residentMB),
                tint: .cyan
            )
            metricPill(
                title: "Threads",
                value: "\(logger.metrics.threadCount) (\(logger.metrics.hotThreadSummary))",
                tint: .secondary
            )

            Spacer()

            Toggle("Inspector", isOn: $showInspector)
                .toggleStyle(.button)

            Button("Refresh") {
                logger.sampleProcessMetrics()
            }
            Button("Reveal File") {
                NSWorkspace.shared.activateFileViewerSelecting([logger.logFileURL])
            }
            Button("Copy Report") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    logger.diagnosticReportText(for: filteredEntries),
                    forType: .string
                )
            }
            Button("Clear") {
                logger.clear()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var inspectorBar: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("MEMORY BREAKDOWN")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    inspectorStat("App Heap (malloc)", String(format: "%.1f MB", logger.metrics.appHeapMB))
                    inspectorStat("Frameworks / VM", String(format: "%.1f MB", max(0, logger.metrics.internalMB - logger.metrics.appHeapMB)))
                    inspectorStat("External (Shared/GPU)", String(format: "%.1f MB", logger.metrics.externalMB))
                    inspectorStat("Compressed", String(format: "%.1f MB", logger.metrics.compressedMB))
                    inspectorStat("Reusable", String(format: "%.1f MB", logger.metrics.reusableMB))
                }
            }

            Divider().frame(height: 30)

            VStack(alignment: .leading, spacing: 4) {
                Text("CORE STORAGE & STATE")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    inspectorStat("Notes", "\(logger.metrics.notesCount) (\(formatBytes(logger.metrics.totalNotesBytes)))")
                    inspectorStat("Trash", "\(logger.metrics.deletedNotesCount) (\(formatBytes(logger.metrics.trashBytes)))")
                    inspectorStat("Active Note", formatBytes(logger.metrics.activeNoteBytes))
                    inspectorStat("Log File", formatBytes(Int(logger.metrics.logFileBytes)))
                    inspectorStat("Autosave", logger.metrics.autosavePending ? "Pending" : "Idle")
                }
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.025))
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            TextField("Filter logs...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            Picker("Category", selection: $selectedCategory) {
                ForEach(availableCategories, id: \.self) { category in
                    Text(category).tag(category)
                }
            }
            .labelsHidden()
            .frame(width: 145)

            Picker("Level", selection: $selectedLevel) {
                ForEach(LevelFilter.allCases) { level in
                    Text(level.rawValue).tag(level)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            Toggle("Debug", isOn: $showDebug)
                .toggleStyle(.checkbox)

            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.checkbox)

            Text("\(filteredEntries.count)/\(logger.entries.count)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 48, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(filteredEntries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(Self.timeFormatter.string(from: entry.timestamp))
                                .foregroundStyle(.secondary)
                            Text(entry.level.rawValue)
                                .foregroundStyle(color(for: entry.level))
                                .frame(width: 44, alignment: .leading)
                            Text("[\(entry.category)]")
                                .foregroundStyle(.teal)
                            Text(entry.message)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(entry.id)
                    }
                }
                .padding(12)
            }
            .onChange(of: filteredEntries.last?.id) { lastID in
                if autoScroll, let lastID {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
        }
    }

    private func inspectorStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
        }
    }

    private func metricPill(title: String, value: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private func color(for level: NeatelleLogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}
