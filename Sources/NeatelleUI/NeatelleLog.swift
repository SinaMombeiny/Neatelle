import AppKit
import Foundation
import NeatelleCore
import os

enum NeatelleLogLevel: String, CaseIterable, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

struct NeatelleLogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: NeatelleLogLevel
    let category: String
    let message: String
}

struct NeatelleProcessMetrics: Decodable, Sendable, Equatable {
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

    private enum CodingKeys: String, CodingKey {
        case footprintMB, residentMB, appHeapMB, internalMB, externalMB, compressedMB, reusableMB
        case totalCPU, threadCount, hotThreadSummary
        case notesCount, deletedNotesCount, pinnedCount
        case activeNoteBytes, totalNotesBytes, trashBytes, autosavePending
    }
}

@MainActor
final class NeatelleLogger: ObservableObject {
    static let shared = NeatelleLogger()

    @Published private(set) var entries: [NeatelleLogEntry] = []
    @Published private(set) var metrics = NeatelleProcessMetrics()

    var logFileURL: URL { Self.logFileURL }

    nonisolated static let logFileURL: URL = {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Neatelle", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        return logsDir.appendingPathComponent("neatelle.log")
    }()

    private nonisolated static let osLogger = Logger(subsystem: "com.sinamombeiny.neatelle", category: "Neatelle")
    private nonisolated static let diagnosticsDecoder = JSONDecoder()
    private nonisolated static let maxInMemoryEntries = 200
    private nonisolated static let maxLogFileBytes: UInt64 = 128 * 1024
    private nonisolated static let trimmedLogFileBytes: Int = 64 * 1024
    private nonisolated static let fileQueue = DispatchQueue(label: "com.sinamombeiny.neatelle.logger.file", qos: .utility)

    private nonisolated static let pendingLock = NSLock()
    nonisolated(unsafe) private static var pendingEntries: [NeatelleLogEntry] = []
    nonisolated(unsafe) private static var flushScheduled = false

    private nonisolated static let rateLock = NSLock()
    nonisolated(unsafe) private static var rateCounters: [String: (count: Int, windowStart: CFAbsoluteTime, lastWarned: CFAbsoluteTime)] = [:]
    nonisolated(unsafe) private static var exceptionHandlerInstalled = false

    private nonisolated static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private var monitorTimer: Timer?
    private var lastHighCPULogTime: CFAbsoluteTime = 0

    private init() {}

    func startMonitoring() {
        Self.trimLogFileIfNeededAsync()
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
        var sampled = NeatelleProcessMetrics()
        if let pointer = NeatelleCore.diagnosticsJSON(),
           let data = String(cString: pointer).data(using: .utf8),
           let decoded = try? Self.diagnosticsDecoder.decode(NeatelleProcessMetrics.self, from: data) {
            sampled = decoded
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: Self.logFileURL.path),
           let size = attrs[.size] as? UInt64 {
            sampled.logFileBytes = size
        }
        if sampled != metrics {
            metrics = sampled
        }
        if sampled.totalCPU >= 60.0 {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastHighCPULogTime >= 3.0 {
                lastHighCPULogTime = now
                log(.warning, category: "CPU",
                    String(format: "High CPU usage: %.1f%% (%d threads, hot: %@)",
                           sampled.totalCPU, sampled.threadCount, sampled.hotThreadSummary))
            }
        }
    }

    func clear() {
        Self.pendingLock.lock()
        Self.pendingEntries.removeAll()
        Self.pendingLock.unlock()
        entries.removeAll()
        let url = Self.logFileURL
        Self.fileQueue.async {
            try? Data().write(to: url, options: .atomic)
        }
        log(.info, category: "Logger", "Logs cleared")
        sampleProcessMetrics()
    }

    func formattedExportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        (targetEntries ?? entries).map { entry in
            "[\(Self.timestampFormatter.string(from: entry.timestamp))] [\(entry.level.rawValue)] [\(entry.category)] \(entry.message)"
        }.joined(separator: "\n")
    }

    func diagnosticReportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        sampleProcessMetrics()
        let header = [
            "=== Neatelle Diagnostic Report ===",
            Self.environmentSummary(),
            String(format: "CPU: %.1f%% | Threads: %d (%@)",
                   metrics.totalCPU, metrics.threadCount, metrics.hotThreadSummary),
            String(format: "Memory: App Heap %.1f MB | Footprint %.1f MB | Resident %.1f MB | Anonymous VM %.1f MB | External/GPU %.1f MB | Compressed %.1f MB | Reusable %.1f MB",
                   metrics.appHeapMB, metrics.footprintMB, metrics.residentMB, metrics.internalMB,
                   metrics.externalMB, metrics.compressedMB, metrics.reusableMB),
            "Storage: Notes \(metrics.notesCount) (\(metrics.totalNotesBytes) B) | Trash \(metrics.deletedNotesCount) (\(metrics.trashBytes) B) | Active \(metrics.activeNoteBytes) B | Pinned \(metrics.pinnedCount) | Log \(metrics.logFileBytes) B",
            "Log File: \(Self.logFileURL.path)",
            "=================================="
        ].joined(separator: "\n")
        let body = formattedExportText(for: targetEntries)
        return body.isEmpty ? header : "\(header)\n\(body)"
    }

    nonisolated static func log(_ level: NeatelleLogLevel, category: String, _ message: String) {
        let entry = NeatelleLogEntry(timestamp: Date(), level: level, category: category, message: message)
        switch level {
        case .debug: osLogger.debug("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .info: osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warning: osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error: osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }

        if level != .debug {
            let line = "[\(timestampFormatter.string(from: entry.timestamp))] [\(level.rawValue)] [\(category)] \(message)\n"
            writeLineToDiskAsync(line)
        }

        pendingLock.lock()
        pendingEntries.append(entry)
        let shouldSchedule = !flushScheduled
        if shouldSchedule {
            flushScheduled = true
        }
        pendingLock.unlock()

        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                Task { @MainActor in
                    NeatelleLogger.shared.drainPendingEntries()
                }
            }
        }
    }

    nonisolated static func trackRate(_ key: String, category: String = "Performance", threshold: Int = 30) {
        let now = CFAbsoluteTimeGetCurrent()
        var hotCount: Int?
        rateLock.lock()
        var state = rateCounters[key] ?? (count: 0, windowStart: now, lastWarned: 0)
        if now - state.windowStart >= 1.0 {
            state.count = 1
            state.windowStart = now
        } else {
            state.count += 1
        }
        if state.count >= threshold && now - state.lastWarned >= 1.0 {
            hotCount = state.count
            state.lastWarned = now
        }
        rateCounters[key] = state
        rateLock.unlock()

        if let hotCount {
            log(.warning, category: category, "Hot loop detected: '\(key)' called \(hotCount)+ times in 1s")
        }
    }

    nonisolated static func flushSync() {
        fileQueue.sync {}
    }

    func log(_ level: NeatelleLogLevel, category: String, _ message: String) {
        Self.log(level, category: category, message)
    }

    private func drainPendingEntries() {
        Self.pendingLock.lock()
        let batch = Self.pendingEntries
        Self.pendingEntries.removeAll(keepingCapacity: true)
        Self.flushScheduled = false
        Self.pendingLock.unlock()

        guard !batch.isEmpty else { return }
        entries.append(contentsOf: batch)
        if entries.count > Self.maxInMemoryEntries {
            entries.removeFirst(entries.count - Self.maxInMemoryEntries)
        }
    }

    private nonisolated static func trimLogFileIfNeededLocked(at url: URL) {
        let archiveURL = url.deletingLastPathComponent().appendingPathComponent("neatelle.previous.log")
        if FileManager.default.fileExists(atPath: archiveURL.path) {
            try? FileManager.default.removeItem(at: archiveURL)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              size > maxLogFileBytes,
              let data = try? Data(contentsOf: url) else { return }
        let keepStart = max(0, data.count - trimmedLogFileBytes)
        var slice = data[keepStart...]
        if let newlineIndex = slice.firstIndex(of: 0x0A), newlineIndex + 1 < slice.endIndex {
            slice = slice[(newlineIndex + 1)...]
        }
        try? Data(slice).write(to: url, options: .atomic)
    }

    private nonisolated static func trimLogFileIfNeededAsync() {
        let url = logFileURL
        fileQueue.async {
            trimLogFileIfNeededLocked(at: url)
        }
    }

    private nonisolated static func writeLineToDiskAsync(_ line: String) {
        let url = logFileURL
        fileQueue.async {
            trimLogFileIfNeededLocked(at: url)
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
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
