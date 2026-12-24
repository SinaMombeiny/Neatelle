import AppKit
import CxxStdlib
import NeatelleCore
import SwiftUI

struct NeatelleLogsView: View {
    private var logger = NeatelleLogger.shared
    @State private var searchText = ""
    @State private var selectedLevel: LevelFilter = .all
    @State private var selectedCategory = "All Categories"
    @State private var showDebug = false
    @State private var autoScroll = true

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case info = "Info"
        case warning = "Warnings"
        case error = "Errors"

        var id: String { rawValue }

        var coreValue: Int32 {
            switch self {
            case .all: return 0
            case .info: return 1
            case .warning: return 2
            case .error: return 3
            }
        }
    }

    private var availableCategories: NeatelleCore.StringVector {
        NeatelleCore.logCategories(logger.cppEntries())
    }

    private var displayLines: [InspectorDisplayLine] {
        logger.entries.compactMap { entry in
            guard NeatelleCore.logEntryMatchesFilter(
                entry.level.coreValue,
                std.string(entry.category),
                std.string(entry.message),
                showDebug,
                selectedLevel.coreValue,
                std.string(selectedCategory),
                std.string(searchText)
            ) else { return nil }
            let formatted = NeatelleCore.formatInspectorLogLine(
                NeatelleCore.LogEntry(
                    timestamp: std.string(entry.timestamp),
                    level: entry.level.coreValue,
                    category: std.string(entry.category),
                    message: std.string(entry.message)
                )
            )
            return InspectorDisplayLine(
                id: entry.id,
                text: String(formatted.text),
                level: formatted.level
            )
        }
    }

    var body: some View {
        let lines = displayLines
        VStack(spacing: 0) {
            Color.clear.frame(height: 28)
            MemoryReadoutHost()
            LogsTerminalPane(
                searchText: $searchText,
                selectedCategory: $selectedCategory,
                selectedLevel: $selectedLevel,
                showDebug: $showDebug,
                autoScroll: $autoScroll,
                categories: availableCategories,
                lines: lines,
                shownCount: lines.count,
                totalCount: logger.entries.count,
                onRefresh: refreshMetrics,
                onCopy: copyReport,
                onReveal: revealLogFile,
                onClear: clearLogs
            )
        }
        .background(MemoryTerminalStyle.background)
        .background(TerminalWindowChrome())
        .preferredColorScheme(.dark)
        .frame(minWidth: 760, minHeight: 620)
        .onAppear {
            logger.startMetricsPolling()
        }
        .onDisappear {
            logger.stopMetricsPolling()
            CodeBlockContainerView.clearSyntaxPaletteCache()
            URLCache.shared.removeAllCachedResponses()
            NeatelleCore.releaseIdleMemory()
        }
    }

    private func refreshMetrics() {
        logger.refreshMetricsInBackground(fullBreakdown: true)
    }

    private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            logger.diagnosticReportText(for: logger.entries.filter { entry in
                displayLines.contains(where: { $0.id == entry.id })
            }),
            forType: .string
        )
    }

    private func revealLogFile() {
        NSWorkspace.shared.activateFileViewerSelecting([logger.logFileURL])
    }

    private func clearLogs() {
        logger.clear()
    }
}

private struct MemoryReadoutHost: View {
    private var logger = NeatelleLogger.shared

    var body: some View {
        MemoryTerminalPane(readout: logger.readout)
    }
}

private struct TerminalWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            Self.apply(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            Self.apply(to: nsView.window)
        }
    }

    private static func apply(to window: NSWindow?) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        window.isMovableByWindowBackground = false
        window.styleMask.insert(.fullSizeContentView)
    }
}
