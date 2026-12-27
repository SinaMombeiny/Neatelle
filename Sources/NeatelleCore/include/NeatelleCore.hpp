#ifndef NEATELLE_CORE_HPP
#define NEATELLE_CORE_HPP

#include <cstdint>
#include <string>
#include <vector>

namespace NeatelleCore {

struct Span {
    std::int64_t start{};
    std::int64_t length{};
    std::string kind;
    std::string value;
};

using SpanVector = std::vector<Span>;

struct ParsedMarkdown {
    std::string text;
    std::vector<Span> spans;
};

struct WordRange {
    std::int64_t start{};
    std::int64_t length{};
};

struct LineRange {
    std::int64_t start{};
    std::int64_t length{};
};

/// A replacement of `length` UTF-16 units at `location` with `replacement`.
struct TextEdit {
    std::int64_t location{};
    std::int64_t length{};
    std::string replacement;
};

struct ListNewlineEdit {
    bool handled{};
    std::int64_t location{};
    std::int64_t length{};
    std::string replacement;
};

struct ListToggleResult {
    /// Edits in application order (descending location) so ranges stay valid.
    std::vector<TextEdit> edits;
    std::int64_t cursor{};
};

struct LineIndentation {
    std::int64_t start{};
    std::int64_t length{};
    std::int32_t columns{};
};

struct CodeBlockSpan {
    std::int64_t start{};
    std::int64_t length{};
    std::string code;
    std::string language;
};

struct CodeLanguageItem {
    std::string id;
    std::string name;
};

/// One log line. `level` is 0 debug, 1 info, 2 warning, 3 error.
struct LogEntry {
    std::string timestamp;
    std::int32_t level{};
    std::string category;
    std::string message;
};

/// One line produced by a metrics poll.
struct MetricsLogEvent {
    std::int32_t level{};
    std::string category;
    std::string message;
};

struct MetricsLogResult {
    std::vector<MetricsLogEvent> events;
    double lastFootprintMB{};
    double lastHighCPUTime{};
};

/// How the code-block editor should schedule its next syntax pass.
struct HighlightDecision {
    bool shouldDefer{};
    bool fullRecolor{};
    std::int32_t debounceMilliseconds{};
};

enum class UndoCoalesceMode : std::int32_t {
    none,
    typing,
    deleting,
};

struct UndoCoalesceState {
    UndoCoalesceMode mode{UndoCoalesceMode::none};
    std::int64_t point{};
    double timestamp{-1e300};
};

struct UndoCoalesceDecision {
    bool registerSnapshot{};
    std::string actionName;
    UndoCoalesceState state;
};

struct RgbColor {
    double r{};
    double g{};
    double b{};
};

struct SyntaxPalette {
    RgbColor keyword;
    RgbColor control;
    RgbColor function;
    RgbColor type;
    RgbColor variable;
    RgbColor builtin;
    RgbColor string;
    RgbColor comment;
    RgbColor number;
    RgbColor punctuation;
};

enum class ShortcutAction : std::int32_t {
    none,
    toggleBold,
    toggleItalic,
    toggleUnderline,
    toggleStrike,
    toggleInlineCode,
    requestLink,
    heading0,
    heading1,
    heading2,
    heading3,
    toggleBulletList,
    toggleNumberedList,
    toggleNotes,
    undo,
    redo,
};

using LineIndentationVector = std::vector<LineIndentation>;
using CodeBlockSpanVector = std::vector<CodeBlockSpan>;
using CodeLanguageVector = std::vector<CodeLanguageItem>;
using LogEntryVector = std::vector<LogEntry>;

struct NoteSummaryItem {
    std::string id;
    std::string title;
    std::string preview;
    std::int64_t modifiedAt{};
    bool active{};
    bool pinned{};
};

struct DeletedNoteSummaryItem {
    std::string id;
    std::string title;
    std::string preview;
    std::int64_t modifiedAt{};
    std::int64_t deletedAt{};
};

struct DiagnosticsSnapshot {
    double footprintMB{};
    double residentMB{};
    double appHeapMB{};
    double internalMB{};
    double externalMB{};
    double compressedMB{};
    double reusableMB{};
    /// Window surfaces, Core Graphics, IOSurface, and GPU, including swapped pages.
    double windowsGraphicsMB{};
    /// Malloc pages used by the app heap, including swapped pages.
    double appMemoryMB{};
    /// AppKit, Foundation, Swift, and similar frameworks, including swapped pages.
    double frameworksMB{};
    double stacksMB{};
    /// Remaining footprint not covered by the tagged page buckets.
    double otherMemoryMB{};
    double totalCPU{};
    int threadCount{};
    std::string hotThreadSummary;
    std::size_t notesCount{};
    std::size_t deletedNotesCount{};
    std::size_t pinnedCount{};
    std::size_t activeNoteBytes{};
    std::size_t totalNotesBytes{};
    std::size_t trashBytes{};
    bool autosavePending{};
};

void initialize();
/// Starts the background scan that populates the notes sidebar summaries and
/// Recently Deleted cache after the first window frame. Idempotent.
void startLibraryLoad();
/// Whether the background library scan has completed for this session.
bool isLibraryLoaded();
/// Starts the library scan if needed and blocks until it completes. Intended
/// for tests and non-UI callers.
void waitForLibraryLoad();
std::string bodyString();
std::string noteBodyString(const std::string &identifier);
std::size_t activeNoteByteCount();
std::vector<NoteSummaryItem> notesList();
/// The active note's cached sidebar summary, for targeted refreshes while
/// typing. Empty id when there is no active note.
NoteSummaryItem activeNoteSummary();
std::vector<DeletedNoteSummaryItem> deletedNotesList();
std::string deletedNoteBodyString(const std::string &identifier);
std::string activeNoteIdString();
std::string createNoteString();
bool selectNote(const std::string &identifier);
bool setNotePinned(const std::string &identifier, bool pinned);
std::int32_t setNotesPinned(const std::vector<std::string> &identifiers, bool pinned);
bool renameNote(const std::string &identifier, const std::string &newTitle);
bool isNoteBodyEmpty(const std::string &body);
bool isActiveNoteEmpty();
bool isNoteEmpty(const std::string &identifier);
bool discardEmptyDraft(const std::string &identifier);
bool deleteNote(const std::string &identifier);
std::int32_t deleteNotes(const std::vector<std::string> &identifiers);
bool restoreNote(const std::string &identifier);
std::int32_t restoreNotes(const std::vector<std::string> &identifiers);
bool permanentlyDeleteNote(const std::string &identifier);
std::int32_t permanentlyDeleteNotes(const std::vector<std::string> &identifiers);
/// Days left before a trashed note expires (30-day retention), 1...30.
std::int32_t trashDaysRemaining(std::int64_t deletedAt, std::int64_t now);
void setTitle(const std::string &value);
void setBody(const std::string &value);
double noteFontSize();
void setNoteFontSize(double value);
void save();
void shutdown();
void releaseIdleMemory();
/// Restarts once with malloc set to return freed pages. macOS otherwise keeps
/// those pages in the process footprint, which Activity Monitor reports as Memory.
void ensureFreedMemoryIsReturned();

std::string fontFamilyString();
double fontSize();
double lineSpacing();
double paragraphSpacing();
double editorMaxWidth();
std::string textAlignmentString();
std::string appearanceString();
bool edgeRevealNotesEnabled();
bool codeWordWrapEnabled();
void setFontFamily(const std::string &value);
void setFontSize(double value);
void setLineSpacing(double value);
void setParagraphSpacing(double value);
void setEditorMaxWidth(double value);
void setTextAlignment(const std::string &value);
void setAppearance(const std::string &value);
void setEdgeRevealNotes(bool value);
void setCodeWordWrap(bool value);
void resetWritingPreferences();

ParsedMarkdown parseMarkdownDoc(const std::string &markdown);
/// True when visible editor text still contains raw Markdown that a live parse
/// could turn into formatting. Already-rendered notes return false.
bool markdownNeedsLiveParse(const std::string &visibleText);
/// UTF-16 length of the editor string `parseMarkdownDoc` would produce,
/// including object-replacement placeholders for code blocks.
std::int64_t parsedMarkdownDisplayLength(const std::string &markdown);
std::string serializeMarkdownDoc(const std::string &plainText, const std::vector<Span> &spans);
std::string serializeMarkdownDocWithCodeBlocks(const std::string &plainText, const std::vector<Span> &spans,
                                               const std::vector<CodeBlockSpan> &codeBlocks);
std::vector<Span> toggleSpanList(std::vector<Span> spans, std::int64_t location, std::int64_t length,
                                 const std::string &kind);
WordRange wordRange(const std::string &plainText, std::int64_t cursor);
std::string normalizedURL(const std::string &value);
std::vector<Span> syntaxSpans(const std::string &code, const std::string &language);
/// Syntax spans intersected with the UTF-16 range `[start, start + length)`.
/// The scanner still walks the whole block so multi-line state stays correct,
/// but only overlapping spans are returned (and clipped to the range).
std::vector<Span> syntaxSpansInRange(const std::string &code, const std::string &language,
                                     std::int64_t start, std::int64_t length);

LineRange lineRange(const std::string &text, std::int64_t location, std::int64_t length);
LineRange lineContentRange(const std::string &text, std::int64_t location, std::int64_t length);
bool slashCodeTrigger(const std::string &text, std::int64_t cursor);
std::string withWrapOpportunities(const std::string &text, const std::string &following);
std::string strippingWrapOpportunities(const std::string &text);
/// Whether the UTF-16 offset points at an invisible wrap opportunity (U+200B).
bool isWrapOpportunityAt(const std::string &text, std::int64_t utf16Offset);
/// UTF-16 range a backspace at `cursor` should delete: the run of wrap
/// opportunities before it plus the character before that run. Empty when
/// there is no wrap opportunity.
LineRange backspaceWrapRange(const std::string &text, std::int64_t cursor);
/// Forward-delete counterpart of `backspaceWrapRange`.
LineRange deleteForwardWrapRange(const std::string &text, std::int64_t cursor);
bool containsQuoteDelimiter(const std::string &text);
bool containsTokenDelimiter(const std::string &text);
/// Whether an edit can change a token that affects colours beyond the edited
/// paragraph (string delimiters, escapes, block comments).
bool editAffectsTokenState(const std::string &beforeContext, const std::string &afterContext);
/// Whether to defer syntax highlighting for a large block and whether the
/// pending pass must recolour the whole block.
HighlightDecision syntaxHighlightDecision(std::int64_t lineCountValue, std::int64_t textLength,
                                          std::int32_t pendingRangeCount, bool tokenStateDirty);
/// Lines a single code block may hold.
std::int64_t codeBlockLineLimit();
/// Whether replacing `length` units at `location` with `replacement` would
/// push the text past `limit` lines. Edits that do not increase the line count
/// of an already oversized block stay allowed so it can be cleaned up.
bool exceedsLineLimit(const std::string &text, std::int64_t location, std::int64_t length,
                      const std::string &replacement, std::int64_t limit);
/// Number of logical lines in the text (newline count + 1).
std::int64_t lineCount(const std::string &text);
/// 1-based logical line number containing the UTF-16 offset.
std::int64_t lineNumberAt(const std::string &text, std::int64_t utf16Offset);
CodeLanguageVector codeLanguageItems();
std::string codeLanguageDisplayName(const std::string &raw);
std::string codeLanguageCanonicalId(const std::string &raw);

/// Starts the log file and its writer thread. Idempotent.
void initializeLogging(const std::string &filePath);
/// Queues an entry for the UI and (non-debug) the log file. Returns true when
/// the caller should schedule a drain of the pending batch.
bool logMessage(std::int32_t level, const std::string &category, const std::string &message);
/// DEBUG builds only: warns when `key` is hit `threshold` times within a second.
void trackRate(const std::string &key, const std::string &category, std::int32_t threshold);
/// Blocks until queued log lines are on disk.
void flushLogs();
void clearLogs();
/// Moves the pending batch out for display and resets the drain flag.
LogEntryVector drainLogEntries();
std::string formattedLogText(const LogEntryVector &entries);
std::uint64_t logFileSize();
/// Decides which memory/CPU lines a metrics poll should log. `lastFootprintMB`
/// is negative before the first sample; `now` is a monotonic timestamp in
/// seconds. The returned state replaces the previous one.
MetricsLogResult metricsLogEvents(const DiagnosticsSnapshot &snapshot, double lastFootprintMB,
                                  double lastHighCPUTime, double now);
/// Report header (environment, CPU, memory, storage) plus the formatted entries.
std::string diagnosticReportText(const LogEntryVector &entries, const std::string &environmentSummary,
                                 const std::string &logFilePath, const DiagnosticsSnapshot &snapshot,
                                 std::uint64_t logFileBytes);
ListNewlineEdit listNewlineEdit(const std::string &lineText, std::int64_t cursorOffsetInLine);
ListToggleResult toggleListEdits(const std::string &text, std::int64_t location, std::int64_t length,
                                 bool numbered);
SpanVector remapSpansAfterEdit(const std::vector<Span> &spans, std::int64_t location, std::int64_t length,
                               std::int64_t replacementLength);
bool linkSpansMatch(std::vector<Span> expected, const std::vector<Span> &actual);
LineIndentationVector lineIndentationColumns(const std::string &text, std::int32_t tabWidth);
UndoCoalesceDecision undoCoalesceDecision(const UndoCoalesceState &previous, std::int64_t location,
                                          std::int64_t length, std::int64_t replacementLength,
                                          bool replacementHasNewline, double now, double window = 1.0);
struct CodeBlockChromeColors {
    RgbColor background;
    RgbColor text;
    RgbColor insertionPoint;
    RgbColor headerPrimary;
    RgbColor control;
    RgbColor copiedGreen;
    RgbColor gutterText;
    RgbColor warningText;
    RgbColor warningBackground;
    RgbColor warningBorder;
};

struct WritingPreferencesDefaults {
    std::string fontFamily;
    double fontSize{};
    double lineSpacing{};
    double paragraphSpacing{};
    double editorMaxWidth{};
    std::string textAlignment;
    std::string appearance;
    bool edgeRevealNotes{};
    bool codeWordWrap{};
};

struct TextUndoResult {
    bool applied{};
    std::string text;
    std::int64_t selectionStart{};
    std::int64_t selectionLength{};
    std::string actionName;
};

struct RangeSpan {
    std::int64_t start{};
    std::int64_t length{};
};

using RangeSpanVector = std::vector<RangeSpan>;

struct BandSpan {
    double minY{};
    double maxY{};
};

using BandSpanVector = std::vector<BandSpan>;

struct RawPastedSpan {
    std::int64_t start{};
    std::int64_t length{};
    bool isBold{};
    bool isItalic{};
    bool isUnderline{};
    bool isStrike{};
    std::string link;
};

using RawPastedSpanVector = std::vector<RawPastedSpan>;

struct EditorThemeColors {
    RgbColor background;
    RgbColor ink;
    RgbColor inlineCodeBackground;
    RgbColor link;
};

SyntaxPalette syntaxPalette(const std::string &language, bool dark);
CodeBlockChromeColors codeBlockChromeColors(bool dark);
EditorThemeColors editorThemeColors(bool dark);
CodeLanguageVector filterCodeLanguages(const std::string &query);
std::string codeBlockLineLimitWarningText();
bool logEntryMatchesFilter(std::int32_t entryLevel, const std::string &entryCategory,
                           const std::string &entryMessage, bool showDebug,
                           std::int32_t levelFilter, const std::string &selectedCategory,
                           const std::string &searchQuery);
WritingPreferencesDefaults defaultWritingPreferences();
std::string formatBytes(std::int64_t bytes);
LineIndentationVector lineIndentationColumnsInRange(const std::string &text, std::int64_t startUtf16,
                                                    std::int64_t lengthUtf16, std::int32_t tabWidth);
double estimateCodeBlockHeight(const std::string &code, double width, double fontLineHeight,
                               double spaceWidth, double digitWidth);
RangeSpanVector mergeRangeSpan(RangeSpanVector ranges, RangeSpan incoming);
BandSpanVector subtractVerticalBands(const BandSpanVector &excluded, double minY, double maxY);
SpanVector normalizePastedSpans(const RawPastedSpanVector &rawSpans);

void clearTextUndoHistory(const std::string &noteId);
void recordTextUndo(const std::string &noteId, const std::string &beforeText,
                    const std::string &afterText, std::int64_t beforeSelectionStart,
                    std::int64_t beforeSelectionLength, std::int64_t afterSelectionStart,
                    std::int64_t afterSelectionLength, const std::string &actionName);
bool canUndoText(const std::string &noteId);
bool canRedoText(const std::string &noteId);
std::string textUndoActionName(const std::string &noteId);
std::string textRedoActionName(const std::string &noteId);
TextUndoResult undoText(const std::string &noteId, const std::string &currentText);
TextUndoResult redoText(const std::string &noteId, const std::string &currentText);

enum class WritingDirection : std::int32_t {
    unspecified,
    leftToRight,
    rightToLeft,
};

/// Returns leftToRight or rightToLeft for a BCP-47 language tag (e.g. "fa", "fa-IR", "ar", "he", "en").
WritingDirection writingDirectionForLanguage(const std::string &languageCode);
/// Returns the first strong directional writing direction found in UTF-8 `text`,
/// or `unspecified` when no strong directional character is present.
WritingDirection naturalWritingDirection(const std::string &text);
/// True when `text` is empty or contains only newline characters (`\n`, `\r`).
bool isParagraphEmpty(const std::string &text);

/// Maps macOS ANSI virtual key codes to lowercase ASCII shortcut keys so
/// editing shortcuts keep working on non-Latin layouts (e.g. Persian, Arabic).
std::string shortcutKeyForKeyCode(std::uint16_t keyCode);
ShortcutAction formattingShortcutAction(const std::string &key, bool primary, bool shift, bool option,
                                        bool control);
ShortcutAction undoRedoShortcutAction(const std::string &key, bool primary, bool shift, bool option,
                                      bool control);

using StringVector = std::vector<std::string>;

enum class SwipeDirection : std::int32_t {
    none,
    horizontal,
    vertical,
};

struct NotesSwipeState {
    double deltaX{};
    double deltaY{};
    SwipeDirection direction{SwipeDirection::none};
    bool handled{};
};

struct NotesSwipeDecision {
    bool consumeEvent{};
    bool shouldTogglePanel{};
    bool openPanel{};
    NotesSwipeState state;
};

/// Updates the two-finger horizontal trackpad swipe state machine.
/// `phase`: 0 = changed/other, 1 = began, 2 = ended/cancelled.
NotesSwipeDecision updateNotesSwipe(const NotesSwipeState &previous,
                                    bool hasPreciseDeltas,
                                    bool isMomentum,
                                    std::int32_t phase,
                                    double scrollingDeltaX,
                                    double scrollingDeltaY,
                                    bool directionInvertedFromDevice);

enum class NotesPanelKeyAction : std::int32_t {
    none,
    selectPrevious,
    selectNext,
    deleteSelected,
    selectAll,
};

struct NoteSelectionState {
    StringVector selectedIds;
    std::string primaryId;
    std::string anchorId;
};

struct NoteSelectionUpdate {
    NoteSelectionState state;
    bool selectionChanged{};
    bool primaryChanged{};
};

struct NoteRowSelectionCorners {
    bool isSelected{};
    bool connectTop{};
    bool connectBottom{};
};

/// Maps macOS virtual key codes for the left notes panel.
NotesPanelKeyAction notesPanelKeyAction(std::uint16_t keyCode, bool command,
                                        bool shift, bool option, bool control,
                                        bool isRenaming);

/// Returns the adjacent note ID when stepping by `delta` (-1 up, +1 down),
/// clamped to `orderedIds`. Empty when unchanged or empty.
std::string adjacentNoteId(const StringVector &orderedIds,
                           const std::string &currentId,
                           std::int32_t delta);

/// Returns the nearest surviving note ID after deleting `deletedIds` from
/// `orderedIds`: prefers the first surviving note below the first deleted
/// item, falling back to the nearest surviving note above it.
std::string nextNoteIdAfterDeletion(const StringVector &orderedIds,
                                    const StringVector &deletedIds);

/// Applies a left-click selection gesture following macOS Finder/Notes rules.
NoteSelectionUpdate applyNoteSelectionClick(const NoteSelectionState &previous,
                                            const StringVector &orderedIds,
                                            const std::string &clickedId,
                                            bool shift,
                                            bool command);

/// Selects all notes in `orderedIds`.
NoteSelectionUpdate applyNoteSelectAll(const NoteSelectionState &previous,
                                       const StringVector &orderedIds);

/// Preserves multi-selection when right-clicking a selected note; otherwise
/// switches to a single selection on `clickedId`.
NoteSelectionUpdate applyNoteRightClick(const NoteSelectionState &previous,
                                        const StringVector &orderedIds,
                                        const std::string &clickedId);

/// Filters and orders selection state against the current `orderedIds`.
NoteSelectionUpdate reconcileNoteSelection(const NoteSelectionState &previous,
                                           const StringVector &orderedIds,
                                           const std::string &fallbackPrimaryId = {});

/// Computes whether `noteId` is selected and connects seamlessly to its
/// immediate previous/next neighbor in `orderedIds`.
NoteRowSelectionCorners noteRowSelectionCorners(const StringVector &orderedIds,
                                                const StringVector &selectedIds,
                                                const std::string &noteId);

/// True when `selectedIds` is non-empty and every selected ID is pinned.
bool allSelectedNotesPinned(const StringVector &selectedIds,
                            const StringVector &pinnedIds);

DiagnosticsSnapshot diagnostics();
/// Same Memory and CPU numbers as `diagnostics()`, without walking every VM
/// region. Reuses the last category breakdown and keeps the buckets inside Memory.
DiagnosticsSnapshot diagnosticsSummary();

std::string formatMegabytes(double megabytes);
std::string formatPercent(double value);
std::string memoryBar(double value, double total, std::int32_t width = 16);
std::string padText(const std::string &text, std::int32_t width, bool rightAlign = false);

struct MemoryReadoutRow {
    std::string label;
    std::string line;
};

using MemoryReadoutRowVector = std::vector<MemoryReadoutRow>;

struct MemoryReadout {
    std::string memoryValue;
    std::string memoryNote;
    std::string cpuValue;
    std::string cpuNote;
    std::int32_t cpuTone{};
    MemoryReadoutRowVector rows;
    std::string heapNote;
    std::string excludedLine;
};

MemoryReadout formatMemoryReadout(const DiagnosticsSnapshot &snapshot);

struct InspectorLogLine {
    std::string text;
    std::int32_t level{};
};

using InspectorLogLineVector = std::vector<InspectorLogLine>;

InspectorLogLine formatInspectorLogLine(const LogEntry &entry);
LogEntryVector filterLogEntries(const LogEntryVector &entries, bool showDebug, std::int32_t levelFilter,
                                const std::string &selectedCategory, const std::string &searchQuery);
StringVector logCategories(const LogEntryVector &entries);
std::string nextLogCategory(const StringVector &categories, const std::string &current);

using UpdateMessageCallback = void (*)(const char *, const char *);
void setUpdateMessageCallback(UpdateMessageCallback callback);
using UpdatePromptCallback = bool (*)(const char *, const char *);
void setUpdatePromptCallback(UpdatePromptCallback callback);
using UpdateAvailableCallback = void (*)(const char *);
void setUpdateAvailableCallback(UpdateAvailableCallback callback);
using UpdateQuitCallback = void (*)();
void setUpdateQuitCallback(UpdateQuitCallback callback);
std::string availableUpdateVersionString();
using LogCallback = void (*)(int, const char *, const char *);
void setLogCallback(LogCallback callback);
void checkForUpdates();
void checkForUpdatesOnLaunch();
bool runInstallerIfNeeded();
bool runInstallerIfNeeded(int argc, char **argv);

} // namespace NeatelleCore

#endif
