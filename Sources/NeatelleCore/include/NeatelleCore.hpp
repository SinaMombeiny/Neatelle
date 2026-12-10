#ifndef NEATELLE_CORE_HPP
#define NEATELLE_CORE_HPP

#include <string>

namespace NeatelleCore {

void initialize();
const char *title();
const char *body();
const char *notesJSON();
const char *activeNoteId();
const char *createNote();
bool selectNote(const char *identifier);
void setTitle(const char *value);
void setBody(const char *value);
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
using UpdateMessageCallback = void (*)(const char *, const char *);
void setUpdateMessageCallback(UpdateMessageCallback callback);
void checkForUpdates();
bool runInstallerIfNeeded();
bool runInstallerIfNeeded(int argc, char **argv);

}

#endif
