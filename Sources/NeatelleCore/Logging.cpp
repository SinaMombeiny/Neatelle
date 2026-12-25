#include "NeatelleCore.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <ctime>
#include <deque>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>

namespace NeatelleCore {
namespace {

constexpr std::uintmax_t kMaxLogFileBytes = 128 * 1024;
constexpr std::uintmax_t kTrimmedLogFileBytes = 64 * 1024;
constexpr std::size_t kMaxPendingLogEntries = 120;

std::string timestampNow() {
    using namespace std::chrono;
    const auto now = system_clock::now();
    const auto millis = duration_cast<milliseconds>(now.time_since_epoch()) % 1000;
    const std::time_t seconds = system_clock::to_time_t(now);
    std::tm local{};
#ifdef _WIN32
    localtime_s(&local, &seconds);
#else
    localtime_r(&seconds, &local);
#endif
    char buffer[16];
    std::snprintf(buffer, sizeof(buffer), "%02d:%02d:%02d.%03d",
                  local.tm_hour, local.tm_min, local.tm_sec, static_cast<int>(millis.count()));
    return buffer;
}

const char *levelName(std::int32_t level) {
    switch (level) {
    case 0: return "DEBUG";
    case 2: return "WARN";
    case 3: return "ERROR";
    default: return "INFO";
    }
}

void writeFileAtomically(const std::string &path, const std::string &contents) {
    if (path.empty()) return;
    const std::string temporary = path + ".tmp";
    {
        std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
        if (!output) return;
        output.write(contents.data(), static_cast<std::streamsize>(contents.size()));
    }
    std::error_code error;
    std::filesystem::rename(temporary, path, error);
}

void trimLogFileIfNeeded(const std::string &path) {
    std::error_code error;
    const auto archive = std::filesystem::path(path).parent_path() / "neatelle.previous.log";
    if (std::filesystem::exists(archive, error)) {
        std::filesystem::remove(archive, error);
    }
    const auto size = std::filesystem::file_size(path, error);
    if (error || size <= kMaxLogFileBytes) return;
    std::ifstream input(path, std::ios::binary);
    if (!input) return;
    const std::uintmax_t keepStart = size > kTrimmedLogFileBytes ? size - kTrimmedLogFileBytes : 0;
    const std::size_t bytesToRead = static_cast<std::size_t>(size - keepStart);
    input.seekg(static_cast<std::streamoff>(keepStart), std::ios::beg);
    std::string slice(bytesToRead, '\0');
    input.read(slice.data(), static_cast<std::streamsize>(bytesToRead));
    slice.resize(static_cast<std::size_t>(std::max<std::streamsize>(0, input.gcount())));
    input.close();
    // Start on a whole line so the trimmed file does not open mid-entry.
    if (const auto newline = slice.find('\n'); newline != std::string::npos && newline + 1 < slice.size()) {
        slice.erase(0, newline + 1);
    }
    writeFileAtomically(path, slice);
}

struct RateState {
    int count{};
    double windowStart{};
    double lastWarned{};
};

struct WriterCommand {
    enum class Kind { append, truncate } kind{Kind::append};
    std::string line;
};

/// Shared logging state. The writer thread flushes queued lines to disk so
/// callers (including the UI) never block on file I/O.
struct LogState {
    std::mutex mutex;
    std::deque<LogEntry> pending;
    bool flushScheduled{false};

    std::mutex writerMutex;
    std::condition_variable writerCondition;
    std::deque<WriterCommand> writerQueue;
    bool writerActive{false};
    bool writerStop{false};
    std::thread writerThread;
    std::string filePath;
    std::uintmax_t currentFileBytes{0};

    std::mutex rateMutex;
    std::unordered_map<std::string, RateState> rateCounters;

    ~LogState() {
        {
            std::lock_guard lock(writerMutex);
            writerStop = true;
        }
        writerCondition.notify_all();
        if (writerThread.joinable()) writerThread.join();
    }

    void writerLoop() {
        std::unique_lock lock(writerMutex);
        while (true) {
            writerCondition.wait(lock, [this] { return writerStop || !writerQueue.empty(); });
            if (writerQueue.empty() && writerStop) return;
            std::deque<WriterCommand> batch;
            batch.swap(writerQueue);
            writerActive = true;
            lock.unlock();
            std::ofstream output;
            for (const auto &command : batch) {
                if (command.kind == WriterCommand::Kind::truncate) {
                    if (output.is_open()) output.close();
                    writeFileAtomically(filePath, {});
                    currentFileBytes = 0;
                } else {
                    appendLineToFile(command.line, output);
                }
            }
            if (output.is_open()) output.close();
            lock.lock();
            writerActive = false;
            writerCondition.notify_all();
        }
    }

    void appendLineToFile(const std::string &line, std::ofstream &output) {
        if (currentFileBytes + line.size() > kMaxLogFileBytes) {
            if (output.is_open()) output.close();
            trimLogFileIfNeeded(filePath);
            std::error_code error;
            currentFileBytes = std::filesystem::file_size(filePath, error);
            if (error) currentFileBytes = 0;
        }
        if (!output.is_open()) {
            output.open(filePath, std::ios::binary | std::ios::app);
            if (!output) return;
        }
        output.write(line.data(), static_cast<std::streamsize>(line.size()));
        currentFileBytes += line.size();
    }

    void startWriter(const std::string &path) {
        std::lock_guard lock(writerMutex);
        filePath = path;
        std::error_code error;
        currentFileBytes = std::filesystem::file_size(filePath, error);
        if (error) currentFileBytes = 0;
    }

    bool isStarted() {
        std::lock_guard lock(writerMutex);
        return !filePath.empty();
    }

    void enqueue(WriterCommand command) {
        {
            std::lock_guard lock(writerMutex);
            if (filePath.empty()) return;
            writerQueue.push_back(std::move(command));
            // Start the writer thread lazily on the first disk log command so
            // sessions that only log debug lines never pay for an idle thread.
            if (!writerThread.joinable()) {
                writerStop = false;
                writerThread = std::thread([this] { writerLoop(); });
            }
        }
        writerCondition.notify_one();
    }

    void flush() {
        std::unique_lock lock(writerMutex);
        if (!writerThread.joinable()) return;
        writerCondition.wait(lock, [this] { return writerQueue.empty() && !writerActive; });
    }

    std::string path() {
        std::lock_guard lock(writerMutex);
        return filePath;
    }
};

LogState &logState() {
    static LogState instance;
    return instance;
}

#ifdef DEBUG
double monotonicSeconds() {
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}
#endif

} // namespace

void initializeLogging(const std::string &filePath) {
    logState().startWriter(filePath);
}

bool logMessage(std::int32_t level, const std::string &category, const std::string &message) {
    auto &state = logState();
    const std::string timestamp = timestampNow();
    if (level != 0) {
        state.enqueue({WriterCommand::Kind::append,
                       "[" + timestamp + "] [" + levelName(level) + "] [" + category + "] " + message + "\n"});
    }
    std::lock_guard lock(state.mutex);
    state.pending.push_back({timestamp, level, category, message});
    if (state.pending.size() > kMaxPendingLogEntries) {
        state.pending.pop_front();
    }
    if (state.flushScheduled) return false;
    state.flushScheduled = true;
    return true;
}

void trackRate(const std::string &key, const std::string &category, std::int32_t threshold) {
#ifdef DEBUG
    const double now = monotonicSeconds();
    auto &state = logState();
    int hotCount = 0;
    {
        std::lock_guard lock(state.rateMutex);
        auto &counter = state.rateCounters[key];
        if (now - counter.windowStart >= 1.0) {
            counter.count = 1;
            counter.windowStart = now;
        } else {
            counter.count += 1;
        }
        if (counter.count >= threshold && now - counter.lastWarned >= 1.0) {
            hotCount = counter.count;
            counter.lastWarned = now;
        }
    }
    if (hotCount > 0) {
        logMessage(2, category, "Hot loop detected: '" + key + "' called " + std::to_string(hotCount) + "+ times in 1s");
    }
#else
    (void)key;
    (void)category;
    (void)threshold;
#endif
}

void flushLogs() {
    logState().flush();
}

void clearLogs() {
    auto &state = logState();
    {
        std::lock_guard lock(state.mutex);
        state.pending.clear();
    }
    if (state.isStarted()) {
        state.enqueue({WriterCommand::Kind::truncate, {}});
    }
}

LogEntryVector drainLogEntries() {
    auto &state = logState();
    std::lock_guard lock(state.mutex);
    LogEntryVector batch(state.pending.begin(), state.pending.end());
    state.pending.clear();
    state.flushScheduled = false;
    return batch;
}

std::string formattedLogText(const LogEntryVector &entries) {
    std::size_t estimated = 0;
    for (const auto &entry : entries) {
        estimated += entry.timestamp.size() + entry.category.size() + entry.message.size() + 16;
    }
    std::string result;
    result.reserve(estimated);
    for (const auto &entry : entries) {
        if (!result.empty()) result += '\n';
        result += '[';
        result += entry.timestamp;
        result += "] [";
        result += levelName(entry.level);
        result += "] [";
        result += entry.category;
        result += "] ";
        result += entry.message;
    }
    return result;
}

std::uint64_t logFileSize() {
    std::error_code error;
    const auto size = std::filesystem::file_size(logState().path(), error);
    return error ? 0 : static_cast<std::uint64_t>(size);
}

MetricsLogResult metricsLogEvents(const DiagnosticsSnapshot &snapshot, double lastFootprintMB,
                                  double lastHighCPUTime, double now) {
    MetricsLogResult result;
    result.lastFootprintMB = lastFootprintMB;
    result.lastHighCPUTime = lastHighCPUTime;

    char line[512];
    if (lastFootprintMB < 0.0) {
        std::snprintf(line, sizeof(line),
                      "Memory %.1f MB | CPU %.1f%% | Windows %.1f MB | App %.1f MB | Frameworks %.1f MB",
                      snapshot.footprintMB, snapshot.totalCPU, snapshot.windowsGraphicsMB, snapshot.appMemoryMB,
                      snapshot.frameworksMB);
        result.events.push_back({1, "Memory", line});
        result.lastFootprintMB = snapshot.footprintMB;
    } else {
        const double delta = snapshot.footprintMB - lastFootprintMB;
        if (std::abs(delta) >= 2.0) {
            std::snprintf(line, sizeof(line),
                          "Memory %.1f MB (%+.1f MB) | CPU %.1f%% | Windows %.1f MB | App %.1f MB | Frameworks %.1f MB",
                          snapshot.footprintMB, delta, snapshot.totalCPU, snapshot.windowsGraphicsMB, snapshot.appMemoryMB,
                          snapshot.frameworksMB);
            result.events.push_back({1, "Memory", line});
            result.lastFootprintMB = snapshot.footprintMB;
        }
    }
    if (snapshot.totalCPU >= 60.0 && now - lastHighCPUTime >= 3.0) {
        std::snprintf(line, sizeof(line), "High CPU usage: %.1f%% (%d threads, hot: %s)",
                      snapshot.totalCPU, snapshot.threadCount, snapshot.hotThreadSummary.c_str());
        result.events.push_back({2, "CPU", line});
        result.lastHighCPUTime = now;
    }
    return result;
}

std::string formatMegabytes(double megabytes) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.1f MB", megabytes);
    return buffer;
}

std::string formatPercent(double value) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.1f %%", value);
    return buffer;
}

std::string memoryBar(double value, double total, std::int32_t width) {
    if (width < 1) width = 1;
    const double fraction = total > 0.0 ? std::min(1.0, std::max(0.0, value / total)) : 0.0;
    int filled = static_cast<int>(std::lround(fraction * static_cast<double>(width)));
    if (value > 0.05 && filled == 0) filled = 1;
    filled = std::min(static_cast<int>(width), std::max(0, filled));
    std::string bar;
    bar.reserve(static_cast<std::size_t>(width) * 3);
    for (int i = 0; i < filled; ++i) bar += "█";
    for (int i = filled; i < width; ++i) bar += "░";
    return bar;
}

std::string padText(const std::string &text, std::int32_t width, bool rightAlign) {
    if (width < 0) width = 0;
    if (static_cast<std::int32_t>(text.size()) >= width) {
        return text.substr(0, static_cast<std::size_t>(width));
    }
    const std::string spaces(static_cast<std::size_t>(width) - text.size(), ' ');
    return rightAlign ? spaces + text : text + spaces;
}

namespace {

std::string readoutRow(const std::string &label, const std::string &value, const std::string &bar) {
    std::string line = padText(label, 22) + padText(value, 10, true);
    if (!bar.empty()) {
        line += "  ";
        line += bar;
    }
    return line;
}

} // namespace

MemoryReadout formatMemoryReadout(const DiagnosticsSnapshot &snapshot) {
    MemoryReadout readout;
    readout.memoryValue = formatMegabytes(snapshot.footprintMB);
    readout.memoryNote = "Same number as Activity Monitor";
    readout.cpuValue = formatPercent(snapshot.totalCPU);
    readout.cpuTone = snapshot.totalCPU >= 80.0 ? 2 : (snapshot.totalCPU >= 40.0 ? 1 : 0);
    readout.cpuNote = std::to_string(snapshot.threadCount) + " threads";
    if (snapshot.hotThreadSummary != "Normal" && !snapshot.hotThreadSummary.empty()) {
        readout.cpuNote += "    ";
        readout.cpuNote += snapshot.hotThreadSummary;
    }

    const double total = std::max(snapshot.footprintMB, 0.1);
    readout.rows.push_back({"Windows & graphics",
                            readoutRow("Windows & graphics", formatMegabytes(snapshot.windowsGraphicsMB),
                                       memoryBar(snapshot.windowsGraphicsMB, total))});
    readout.rows.push_back({"App memory",
                            readoutRow("App memory", formatMegabytes(snapshot.appMemoryMB),
                                       memoryBar(snapshot.appMemoryMB, total))});
    readout.rows.push_back({"Editor & drafts",
                            readoutRow("Editor & drafts", formatBytes(static_cast<std::int64_t>(snapshot.totalNotesBytes)), "")});
    readout.rows.push_back({"Frameworks",
                            readoutRow("Frameworks", formatMegabytes(snapshot.frameworksMB),
                                       memoryBar(snapshot.frameworksMB, total))});
    readout.rows.push_back({"Stacks",
                            readoutRow("Stacks", formatMegabytes(snapshot.stacksMB),
                                       memoryBar(snapshot.stacksMB, total))});
    readout.rows.push_back({"Other",
                            readoutRow("Other", formatMegabytes(snapshot.otherMemoryMB),
                                       memoryBar(snapshot.otherMemoryMB, total))});

    const double slack = std::max(0.0, snapshot.appMemoryMB - snapshot.appHeapMB);
    readout.heapNote = readoutRow("  live heap", formatMegabytes(snapshot.appHeapMB), "");
    if (slack >= 0.05) {
        readout.heapNote += "      ";
        readout.heapNote += formatMegabytes(slack);
        readout.heapNote += " unused in malloc";
    }

    readout.excludedLine = "Reusable / shared      " + formatMegabytes(snapshot.reusableMB) + " / " +
                           formatMegabytes(snapshot.externalMB) +
                           "      shown separately, not added into Memory";
    if (snapshot.compressedMB >= 0.05) {
        readout.excludedLine += "\nCompressed             " + formatMegabytes(snapshot.compressedMB) +
                                "      held by macOS, already inside Memory";
    }
    return readout;
}

InspectorLogLine formatInspectorLogLine(const LogEntry &entry) {
    InspectorLogLine line;
    line.level = entry.level;
    line.text = padText(entry.timestamp, 14) + padText(levelName(entry.level), 7) +
                padText(entry.category, 12) + entry.message;
    return line;
}

LogEntryVector filterLogEntries(const LogEntryVector &entries, bool showDebug, std::int32_t levelFilter,
                                const std::string &selectedCategory, const std::string &searchQuery) {
    LogEntryVector filtered;
    filtered.reserve(entries.size());
    for (const auto &entry : entries) {
        if (logEntryMatchesFilter(entry.level, entry.category, entry.message, showDebug, levelFilter,
                                  selectedCategory, searchQuery)) {
            filtered.push_back(entry);
        }
    }
    return filtered;
}

StringVector logCategories(const LogEntryVector &entries) {
    StringVector categories;
    categories.push_back("All Categories");
    for (const auto &entry : entries) {
        if (std::find(categories.begin(), categories.end(), entry.category) == categories.end()) {
            categories.push_back(entry.category);
        }
    }
    std::sort(categories.begin() + 1, categories.end());
    return categories;
}

std::string nextLogCategory(const StringVector &categories, const std::string &current) {
    if (categories.empty()) return "All Categories";
    const auto it = std::find(categories.begin(), categories.end(), current);
    if (it == categories.end()) return categories.front();
    const auto next = std::next(it);
    return next == categories.end() ? categories.front() : *next;
}

std::string diagnosticReportText(const LogEntryVector &entries, const std::string &environmentSummary,
                                 const std::string &logFilePath, const DiagnosticsSnapshot &snapshot,
                                 std::uint64_t logFileBytes) {
    char line[512];
    std::string report = "=== Neatelle Diagnostic Report ===";
    report += '\n';
    report += environmentSummary;

    std::snprintf(line, sizeof(line), "CPU: %.1f%% | Threads: %d (%s)", snapshot.totalCPU,
                  snapshot.threadCount, snapshot.hotThreadSummary.c_str());
    report += '\n';
    report += line;

    std::snprintf(line, sizeof(line),
                  "Memory: %.1f MB | Windows/Graphics %.1f MB | App %.1f MB | Live heap %.1f MB | "
                  "Frameworks %.1f MB | Stacks %.1f MB | Other %.1f MB",
                  snapshot.footprintMB, snapshot.windowsGraphicsMB, snapshot.appMemoryMB, snapshot.appHeapMB,
                  snapshot.frameworksMB, snapshot.stacksMB, snapshot.otherMemoryMB);
    report += '\n';
    report += line;

    std::snprintf(line, sizeof(line),
                  "Support: Heap %.1f MB | Resident %.1f MB | Shared %.1f MB | Compressed %.1f MB | "
                  "Reusable %.1f MB",
                  snapshot.appHeapMB, snapshot.residentMB, snapshot.externalMB, snapshot.compressedMB,
                  snapshot.reusableMB);
    report += '\n';
    report += line;

    std::snprintf(line, sizeof(line),
                  "Storage: Notes %zu (%zu B) | Trash %zu (%zu B) | Active %zu B | Pinned %zu | Log %llu B",
                  snapshot.notesCount, snapshot.totalNotesBytes, snapshot.deletedNotesCount,
                  snapshot.trashBytes, snapshot.activeNoteBytes, snapshot.pinnedCount,
                  static_cast<unsigned long long>(logFileBytes));
    report += '\n';
    report += line;

    report += "\nLog File: ";
    report += logFilePath;
    report += "\n==================================";

    const std::string body = formattedLogText(entries);
    if (!body.empty()) {
        report += '\n';
        report += body;
    }
    return report;
}

} // namespace NeatelleCore
