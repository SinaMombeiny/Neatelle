#pragma once

#include <QObject>
#include <QPointer>
#include <QQuickTextDocument>
#include <QString>
#include <QStringList>
#include <QTimer>
#include <QVariantList>

class QTextDocument;

class NeatelleBackend : public QObject {
    Q_OBJECT

    Q_PROPERTY(QVariantList notes READ notes NOTIFY notesChanged)
    Q_PROPERTY(QString activeNoteId READ activeNoteId NOTIFY activeNoteIdChanged)
    Q_PROPERTY(QString fontFamily READ fontFamily WRITE setFontFamily NOTIFY preferencesChanged)
    Q_PROPERTY(double fontSize READ fontSize WRITE setFontSize NOTIFY preferencesChanged)
    Q_PROPERTY(double lineSpacing READ lineSpacing WRITE setLineSpacing NOTIFY preferencesChanged)
    Q_PROPERTY(double paragraphSpacing READ paragraphSpacing WRITE setParagraphSpacing NOTIFY preferencesChanged)
    Q_PROPERTY(double editorMaxWidth READ editorMaxWidth WRITE setEditorMaxWidth NOTIFY preferencesChanged)
    Q_PROPERTY(QString textAlignment READ textAlignment WRITE setTextAlignment NOTIFY preferencesChanged)
    Q_PROPERTY(QString appearance READ appearance WRITE setAppearance NOTIFY preferencesChanged)
    Q_PROPERTY(bool darkMode READ darkMode NOTIFY preferencesChanged)
    Q_PROPERTY(QStringList availableFontFamilies READ availableFontFamilies CONSTANT)

public:
    explicit NeatelleBackend(QObject *parent = nullptr);

    QVariantList notes() const { return m_notes; }
    QString activeNoteId() const { return m_activeNoteId; }
    QString fontFamily() const { return m_fontFamily; }
    double fontSize() const { return m_fontSize; }
    double lineSpacing() const { return m_lineSpacing; }
    double paragraphSpacing() const { return m_paragraphSpacing; }
    double editorMaxWidth() const { return m_editorMaxWidth; }
    QString textAlignment() const { return m_textAlignment; }
    QString appearance() const { return m_appearance; }
    bool darkMode() const;
    QStringList availableFontFamilies() const { return m_fontFamilies; }

    void setFontFamily(const QString &value);
    void setFontSize(double value);
    void setLineSpacing(double value);
    void setParagraphSpacing(double value);
    void setEditorMaxWidth(double value);
    void setTextAlignment(const QString &value);
    void setAppearance(const QString &value);

    Q_INVOKABLE void attachDocument(QQuickTextDocument *quickDoc);
    Q_INVOKABLE void createNote();
    Q_INVOKABLE void selectNote(const QString &identifier);
    Q_INVOKABLE void togglePin(const QString &identifier, bool pinned);
    Q_INVOKABLE void deleteNote(const QString &identifier);
    Q_INVOKABLE void toggleBold(int selectionStart, int selectionEnd);
    Q_INVOKABLE QVariantMap linkInfoAt(int selectionStart, int selectionEnd) const;
    Q_INVOKABLE void insertOrUpdateLink(int start, int end, const QString &label, const QString &url);
    Q_INVOKABLE void removeLink(int start, int end);
    Q_INVOKABLE void openUrl(const QString &url) const;
    Q_INVOKABLE void resetPreferences();

signals:
    void notesChanged();
    void activeNoteIdChanged();
    void preferencesChanged();
    void selectionRequested(int start, int end);

private slots:
    void onDocumentContentsChanged();

private:
    void loadPreferences();
    void refreshNotes();
    void loadMarkdownIntoDocument(const QString &markdown);
    void applyDocumentVisualStyles();
    QString serializeDocument() const;

    QPointer<QTextDocument> m_document;
    QTimer m_refreshTimer;
    QVariantList m_notes;
    QString m_activeNoteId;

    QString m_fontFamily = "Menlo";
    double m_fontSize = 15.0;
    double m_lineSpacing = 4.0;
    double m_paragraphSpacing = 8.0;
    double m_editorMaxWidth = 760.0;
    QString m_textAlignment = "left";
    QString m_appearance = "dark";
    QStringList m_fontFamilies;

    bool m_loadingDocument = false;
};
