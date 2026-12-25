import AppKit
import CxxStdlib
import Foundation
import NeatelleCore
import Observation
import os

enum NeatelleLogLevel: String, CaseIterable, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"

    /// Matches the C++ levels: 0 debug, 1 info, 2 warning, 3 error.
    var coreValue: Int32 {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    init(coreValue: Int32) {
        switch coreValue {
        case 0: self = .debug
        case 2: self = .warning
        case 3: self = .error
        default: self = .info
        }
    }
}

struct NeatelleLogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: String
    let level: NeatelleLogLevel
    let category: String
    let message: String
}

struct NeatelleProcessMetrics: Sendable, Equatable {
    var footprintMB: Double = 0
    var residentMB: Double = 0
    var appHeapMB: Double = 0
    var internalMB: Double = 0
    var externalMB: Double = 0
    var compressedMB: Double = 0
    var reusableMB: Double = 0
    var windowsGraphicsMB: Double = 0
    var appMemoryMB: Double = 0
    var frameworksMB: Double = 0
    var stacksMB: Double = 0
    var otherMemoryMB: Double = 0
    var totalCPU: Double = 0
    var threadCount: Int = 0
    var hotThreadSummary: String = "Normal"
    var notesCount: Int = 0
    var deletedNotesCount: Int = 0
    var pinnedCount: Int = 0
    var activeNoteBytes: Int = 0
    var totalNotesBytes: Int = 0
    var trashBytes: Int = 0
    var autosavePending: Bool = false
    var logFileBytes: UInt64 = 0

    var memoryMB: Double { footprintMB }

    init() {}

    init(snapshot: NeatelleCore.DiagnosticsSnapshot) {
        self.footprintMB = snapshot.footprintMB
        self.residentMB = snapshot.residentMB
        self.appHeapMB = snapshot.appHeapMB
        self.internalMB = snapshot.internalMB
        self.externalMB = snapshot.externalMB
        self.compressedMB = snapshot.compressedMB
        self.reusableMB = snapshot.reusableMB
        self.windowsGraphicsMB = snapshot.windowsGraphicsMB
        self.appMemoryMB = snapshot.appMemoryMB
        self.frameworksMB = snapshot.frameworksMB
        self.stacksMB = snapshot.stacksMB
        self.otherMemoryMB = snapshot.otherMemoryMB
        self.totalCPU = snapshot.totalCPU
        self.threadCount = Int(snapshot.threadCount)
        self.hotThreadSummary = String(snapshot.hotThreadSummary)
        self.notesCount = Int(snapshot.notesCount)
        self.deletedNotesCount = Int(snapshot.deletedNotesCount)
        self.pinnedCount = Int(snapshot.pinnedCount)
        self.activeNoteBytes = Int(snapshot.activeNoteBytes)
        self.totalNotesBytes = Int(snapshot.totalNotesBytes)
        self.trashBytes = Int(snapshot.trashBytes)
        self.autosavePending = snapshot.autosavePending
    }
}

/// Bridges the C++ logging core into SwiftUI: the core owns buffering, file
/// writing, rate tracking and formatting; this type mirrors the pending batch
/// into an observable array for the log inspector.
@MainActor
@Observable
final class NeatelleLogger {
    static let shared = NeatelleLogger()

    private(set) var entries: [NeatelleLogEntry] = []
    private(set) var metrics = NeatelleProcessMetrics()
    private(set) var readout = NeatelleCore.formatMemoryReadout(NeatelleCore.DiagnosticsSnapshot())

    @ObservationIgnored var logFileURL: URL { Self.logFileURL }

    nonisolated static let logFileURL: URL = {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Neatelle", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        return logsDir.appendingPathComponent("neatelle.log")
    }()

    private nonisolated static let osLogger = Logger(subsystem: "com.sinamombeiny.neatelle", category: "Neatelle")
    private nonisolated static let maxInMemoryEntries = 120

    nonisolated(unsafe) private static var exceptionHandlerInstalled = false

    @ObservationIgnored private var monitorTimer: Timer?
    @ObservationIgnored private var lastHighCPULogTime: Double = -1e300
    @ObservationIgnored private var lastLoggedFootprintMB: Double = -1
    @ObservationIgnored private var keepsEntriesInMemory = false
    @ObservationIgnored private var metricsPolling = false
    @ObservationIgnored private var metricsSampleInFlight = false
    @ObservationIgnored private var metricsTick = 0

    private init() {}

    func startMonitoring() {
        installCrashCaptureIfNeeded()
        log(.info, category: "Lifecycle", "\(Self.environmentSummary()) | log=\(Self.logFileURL.path)")
    }

    func startMetricsPolling() {
        keepsEntriesInMemory = true
        metricsPolling = true
        drainPendingEntries()
        if entries.isEmpty {
            loadRecentEntriesFromDisk()
        }
        refreshMetricsInBackground(fullBreakdown: true, logEvents: true)
        guard monitorTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshMetricsInBackground()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        monitorTimer = timer
    }

    func stopMetricsPolling() {
        metricsPolling = false
        monitorTimer?.invalidate()
        monitorTimer = nil
        keepsEntriesInMemory = false
        entries.removeAll(keepingCapacity: false)
    }

    func sampleProcessMetrics(logEvents: Bool = true) {
        applySnapshot(NeatelleCore.diagnostics(), logEvents: logEvents)
    }

    func refreshMetricsInBackground(fullBreakdown: Bool? = nil, logEvents: Bool = true) {
        guard metricsPolling, !metricsSampleInFlight else { return }
        metricsSampleInFlight = true
        metricsTick += 1
        let walkRegions = fullBreakdown ?? (metricsTick % 3 == 0)
        Task.detached(priority: .utility) {
            let snapshot = walkRegions ? NeatelleCore.diagnostics() : NeatelleCore.diagnosticsSummary()
            await MainActor.run {
                defer { self.metricsSampleInFlight = false }
                guard self.metricsPolling else { return }
                self.applySnapshot(snapshot, logEvents: logEvents)
            }
        }
    }

    private func applySnapshot(_ snapshot: NeatelleCore.DiagnosticsSnapshot, logEvents: Bool) {
        var sampled = NeatelleProcessMetrics(snapshot: snapshot)
        sampled.logFileBytes = NeatelleCore.logFileSize()
        if sampled != metrics {
            metrics = sampled
        }
        let nextReadout = NeatelleCore.formatMemoryReadout(snapshot)
        if String(nextReadout.memoryValue) != String(readout.memoryValue)
            || String(nextReadout.cpuValue) != String(readout.cpuValue)
            || String(nextReadout.cpuNote) != String(readout.cpuNote)
            || String(nextReadout.heapNote) != String(readout.heapNote)
            || String(nextReadout.excludedLine) != String(readout.excludedLine)
            || nextReadout.rows.count != readout.rows.count
            || zip(nextReadout.rows, readout.rows).contains(where: { String($0.line) != String($1.line) }) {
            readout = nextReadout
        }
        guard logEvents else { return }
        let result = NeatelleCore.metricsLogEvents(
            snapshot,
            lastLoggedFootprintMB,
            lastHighCPULogTime,
            CFAbsoluteTimeGetCurrent()
        )
        lastLoggedFootprintMB = result.lastFootprintMB
        lastHighCPULogTime = result.lastHighCPUTime
        for event in result.events {
            log(
                NeatelleLogLevel(coreValue: event.level),
                category: String(event.category),
                String(event.message)
            )
        }
    }

    func clear() {
        NeatelleCore.clearLogs()
        entries.removeAll()
        log(.info, category: "Logger", "Logs cleared")
        sampleProcessMetrics()
    }

    func formattedExportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        String(NeatelleCore.formattedLogText(Self.cppEntries(targetEntries ?? entries)))
    }

    func diagnosticReportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        sampleProcessMetrics()
        return String(NeatelleCore.diagnosticReportText(
            Self.cppEntries(targetEntries ?? entries),
            std.string(Self.environmentSummary()),
            std.string(Self.logFileURL.path),
            NeatelleCore.diagnostics(),
            NeatelleCore.logFileSize()
        ))
    }

    func cppEntries() -> NeatelleCore.LogEntryVector {
        Self.cppEntries(entries)
    }

    private static func cppEntries(_ entries: [NeatelleLogEntry]) -> NeatelleCore.LogEntryVector {
        var vector = NeatelleCore.LogEntryVector()
        for entry in entries {
            vector.push_back(NeatelleCore.LogEntry(
                timestamp: std.string(entry.timestamp),
                level: entry.level.coreValue,
                category: std.string(entry.category),
                message: std.string(entry.message)
            ))
        }
        return vector
    }

    /// Platform log output plus the portable log core (buffering, file, rate).
    nonisolated static func log(_ level: NeatelleLogLevel, category: String, _ message: String) {
        switch level {
        case .debug: osLogger.debug("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .info: osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warning: osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error: osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }

        let shouldSchedule = NeatelleCore.logMessage(level.coreValue, std.string(category), std.string(message))
        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Task { @MainActor in
                    NeatelleLogger.shared.drainPendingEntries()
                }
            }
        }
    }

    nonisolated static func trackRate(_ key: String, category: String = "Performance", threshold: Int = 30) {
        NeatelleCore.trackRate(std.string(key), std.string(category), Int32(threshold))
    }

    nonisolated static func flushSync() {
        NeatelleCore.flushLogs()
    }

    func log(_ level: NeatelleLogLevel, category: String, _ message: String) {
        Self.log(level, category: category, message)
    }

    private func drainPendingEntries() {
        // Keep pending entries bounded in NeatelleCore until the inspector opens
        // instead of draining and discarding them while the window is closed.
        guard keepsEntriesInMemory else { return }
        let batch = NeatelleCore.drainLogEntries()
        guard !batch.isEmpty else { return }
        entries.append(contentsOf: batch.map {
            NeatelleLogEntry(
                timestamp: String($0.timestamp),
                level: NeatelleLogLevel(coreValue: $0.level),
                category: String($0.category),
                message: String($0.message)
            )
        })
        if entries.count > Self.maxInMemoryEntries {
            entries.removeFirst(entries.count - Self.maxInMemoryEntries)
        }
    }

    private func loadRecentEntriesFromDisk() {
        NeatelleCore.flushLogs()
        guard let contents = try? String(contentsOf: Self.logFileURL, encoding: .utf8),
              !contents.isEmpty else { return }
        let lines = contents.split(whereSeparator: \.isNewline).suffix(Self.maxInMemoryEntries)
        var parsed: [NeatelleLogEntry] = []
        parsed.reserveCapacity(lines.count)
        for line in lines {
            if let entry = Self.parseLogLine(line) {
                parsed.append(entry)
            }
        }
        if !parsed.isEmpty {
            entries = parsed
        }
    }

    private static func parseLogLine(_ line: Substring) -> NeatelleLogEntry? {
        // Format: [HH:MM:SS.mmm] [LEVEL] [category] message
        var rest = line
        guard rest.first == "[", let tsEnd = rest.firstIndex(of: "]") else { return nil }
        let timestamp = String(rest[rest.index(after: rest.startIndex)..<tsEnd])
        rest = rest[rest.index(after: tsEnd)...].drop(while: { $0 == " " })
        guard rest.first == "[", let lvlEnd = rest.firstIndex(of: "]") else { return nil }
        let levelStr = String(rest[rest.index(after: rest.startIndex)..<lvlEnd])
        rest = rest[rest.index(after: lvlEnd)...].drop(while: { $0 == " " })
        guard rest.first == "[", let catEnd = rest.firstIndex(of: "]") else { return nil }
        let category = String(rest[rest.index(after: rest.startIndex)..<catEnd])
        rest = rest[rest.index(after: catEnd)...].drop(while: { $0 == " " })
        let level = NeatelleLogLevel(rawValue: levelStr) ?? .info
        return NeatelleLogEntry(timestamp: timestamp, level: level, category: category, message: String(rest))
    }

    private func installCrashCaptureIfNeeded() {
        guard !Self.exceptionHandlerInstalled else { return }
        Self.exceptionHandlerInstalled = true
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(12).joined(separator: " | ")
            NeatelleLogger.log(
                .error,
                category: "Crash",
                "Uncaught NSException \(exception.name.rawValue): \(exception.reason ?? "none") | Stack: \(stack)"
            )
            NeatelleLogger.flushSync()
        }
    }

    private nonisolated static func environmentSummary() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let pid = ProcessInfo.processInfo.processIdentifier
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return "Neatelle \(version) (\(build)) | \(arch) | macOS \(osVersion) | PID \(pid)"
    }
}
