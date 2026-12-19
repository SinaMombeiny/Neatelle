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

    private init() {}

    func startMonitoring() {
        installCrashCaptureIfNeeded()
        log(.info, category: "Lifecycle", "\(Self.environmentSummary()) | log=\(Self.logFileURL.path)")
    }

    func startMetricsPolling() {
        sampleProcessMetrics()
        guard monitorTimer == nil else { return }
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleProcessMetrics()
            }
        }
    }

    func stopMetricsPolling() {
        monitorTimer?.invalidate()
        monitorTimer = nil
    }

    func sampleProcessMetrics() {
        let snapshot = NeatelleCore.diagnostics()
        var sampled = NeatelleProcessMetrics(snapshot: snapshot)
        sampled.logFileBytes = NeatelleCore.logFileSize()
        if sampled != metrics {
            metrics = sampled
        }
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
