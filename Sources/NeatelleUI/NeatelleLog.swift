import AppKit
import Darwin
import Foundation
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

struct NeatelleProcessMetrics: Sendable, Equatable {
    var totalCPU: Double = 0
    var memoryMB: Double = 0
    var threadCount: Int = 0
    var hotThreadSummary: String = "Idle"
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

    private nonisolated static let osLogger = Logger(subsystem: "com.sinamombeiny.snote", category: "Neatelle")
    private nonisolated static let maxInMemoryEntries = 400
    private nonisolated static let maxLogFileBytes: UInt64 = 2 * 1024 * 1024
    private nonisolated static let fileQueue = DispatchQueue(label: "com.sinamombeiny.snote.logger.file", qos: .utility)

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
        guard monitorTimer == nil else { return }
        installCrashCaptureIfNeeded()
        log(.info, category: "Lifecycle", "\(Self.environmentSummary()) | log=\(Self.logFileURL.path)")
        sampleProcessMetrics()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleProcessMetrics()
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
    }

    func formattedExportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        (targetEntries ?? entries).map { entry in
            "[\(Self.timestampFormatter.string(from: entry.timestamp))] [\(entry.level.rawValue)] [\(entry.category)] \(entry.message)"
        }.joined(separator: "\n")
    }

    func diagnosticReportText(for targetEntries: [NeatelleLogEntry]? = nil) -> String {
        let header = [
            "=== Neatelle Diagnostic Report ===",
            Self.environmentSummary(),
            String(format: "Metrics: CPU %.1f%% | Memory %.1f MB | Threads %d (%@)",
                   metrics.totalCPU, metrics.memoryMB, metrics.threadCount, metrics.hotThreadSummary),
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

        let line = "[\(timestampFormatter.string(from: entry.timestamp))] [\(level.rawValue)] [\(category)] \(message)\n"
        writeLineToDiskAsync(line)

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

    private nonisolated static func writeLineToDiskAsync(_ line: String) {
        let url = logFileURL
        let maxBytes = maxLogFileBytes
        fileQueue.async {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size > maxBytes {
                let archiveURL = url.deletingLastPathComponent().appendingPathComponent("neatelle.previous.log")
                try? FileManager.default.removeItem(at: archiveURL)
                try? FileManager.default.moveItem(at: url, to: archiveURL)
            }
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

    private func sampleProcessMetrics() {
        let sampled = Self.readMachMetrics()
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

    private nonisolated static func readMachMetrics() -> NeatelleProcessMetrics {
        var result = NeatelleProcessMetrics()
        let task = mach_task_self_

        var vmInfo = task_vm_info_data_t()
        var vmInfoCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmInfoCount)) {
                task_info(task, task_flavor_t(TASK_VM_INFO), $0, &vmInfoCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            result.memoryMB = Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        }

        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(task, &threadList, &threadCount) == KERN_SUCCESS, let threads = threadList else {
            return result
        }
        defer {
            let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride)
            vm_deallocate(task, vm_address_t(bitPattern: threads), size)
        }

        result.threadCount = Int(threadCount)
        var totalCPU = 0.0
        var hottestIndex = -1
        var hottestCPU = 0.0

        for index in 0..<Int(threadCount) {
            var basicInfo = thread_basic_info()
            var count = mach_msg_type_number_t(THREAD_INFO_MAX)
            let kr = withUnsafeMutablePointer(to: &basicInfo) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(threads[index], thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard kr == KERN_SUCCESS else { continue }
            if (basicInfo.flags & TH_FLAGS_IDLE) == 0 {
                let cpu = (Double(basicInfo.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
                totalCPU += cpu
                if cpu > hottestCPU {
                    hottestCPU = cpu
                    hottestIndex = index
                }
            }
        }

        result.totalCPU = totalCPU
        if hottestCPU >= 25.0 && hottestIndex >= 0 {
            let label = hottestIndex == 0 ? "Main thread" : "Thread #\(hottestIndex)"
            result.hotThreadSummary = String(format: "%@ (%.1f%%)", label, hottestCPU)
        } else {
            result.hotThreadSummary = "Normal"
        }
        return result
    }
}
