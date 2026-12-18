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
std::string titleString();
std::string bodyString();
std::vector<NoteSummaryItem> notesList();
std::vector<DeletedNoteSummaryItem> deletedNotesList();
std::string deletedNoteBodyString(const std::string &identifier);
std::string activeNoteIdString();
std::string createNoteString();
bool selectNote(const std::string &identifier);
bool setNotePinned(const std::string &identifier, bool pinned);
bool renameNote(const std::string &identifier, const std::string &newTitle);
bool deleteNote(const std::string &identifier);
bool restoreNote(const std::string &identifier);
bool permanentlyDeleteNote(const std::string &identifier);
void setTitle(const std::string &value);
void setBody(const std::string &value);
double noteFontSize();
void setNoteFontSize(double value);
void save();
void shutdown();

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
std::string serializeMarkdownDoc(const std::string &plainText, const std::vector<Span> &spans);
std::vector<Span> toggleSpanList(std::vector<Span> spans, std::int64_t location, std::int64_t length,
                                 const std::string &kind);
WordRange wordRange(const std::string &plainText, std::int64_t cursor);
std::string normalizedURL(const std::string &value);
std::vector<Span> syntaxSpans(const std::string &code, const std::string &language);

DiagnosticsSnapshot diagnostics();

using UpdateMessageCallback = void (*)(const char *, const char *);
void setUpdateMessageCallback(UpdateMessageCallback callback);
using UpdatePromptCallback = bool (*)(const char *, const char *);
void setUpdatePromptCallback(UpdatePromptCallback callback);
using LogCallback = void (*)(int, const char *, const char *);
void setLogCallback(LogCallback callback);
void checkForUpdates();
void checkForUpdatesOnLaunch();
bool runInstallerIfNeeded();
bool runInstallerIfNeeded(int argc, char **argv);

} // namespace NeatelleCore

#endif
