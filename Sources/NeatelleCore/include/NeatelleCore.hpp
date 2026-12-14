#ifndef NEATELLE_CORE_HPP
#define NEATELLE_CORE_HPP

#include <string>
#include <cstdint>

namespace NeatelleCore {

void initialize();
const char *title();
const char *body();
const char *notesJSON();
const char *deletedNotesJSON();
const char *deletedNoteBody(const char *identifier);
const char *activeNoteId();
const char *createNote();
bool selectNote(const char *identifier);
bool setNotePinned(const char *identifier, bool pinned);
bool renameNote(const char *identifier, const char *newTitle);
bool deleteNote(const char *identifier);
bool restoreNote(const char *identifier);
bool permanentlyDeleteNote(const char *identifier);
void setTitle(const char *value);
void setBody(const char *value);
double noteFontSize();
void setNoteFontSize(double value);
void save();
void shutdown();
const char *fontFamily();
double fontSize();
double lineSpacing();
double paragraphSpacing();
double editorMaxWidth();
const char *textAlignment();
const char *appearance();
void setFontFamily(const char *value);
void setFontSize(double value);
void setLineSpacing(double value);
void setParagraphSpacing(double value);
void setEditorMaxWidth(double value);
void setTextAlignment(const char *value);
void setAppearance(const char *value);
void resetWritingPreferences();
const char *markdownParseJSON(const char *markdown);
const char *markdownSerialize(const char *plainText, const char *spansJSON);
const char *markdownToggleBold(const char *spansJSON, std::int64_t location, std::int64_t length);
const char *markdownToggleSpan(const char *spansJSON, std::int64_t location, std::int64_t length,
                               const char *kind);
const char *markdownSetLink(const char *spansJSON, std::int64_t location, std::int64_t length,
                            const char *destination);
const char *markdownInsertLink(const char *plainText, const char *spansJSON,
                              std::int64_t location, std::int64_t length,
                              const char *label, const char *destination);
const char *markdownRemoveLink(const char *plainText, const char *spansJSON,
                               std::int64_t location, std::int64_t length);
const char *markdownLinkAt(const char *spansJSON, std::int64_t location, std::int64_t length);
const char *markdownWordRangeJSON(const char *plainText, std::int64_t cursor);
const char *markdownNormalizeURL(const char *value);
const char *markdownSyntaxSpansJSON(const char *code, const char *language);
const char *diagnosticsJSON();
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

}

#endif