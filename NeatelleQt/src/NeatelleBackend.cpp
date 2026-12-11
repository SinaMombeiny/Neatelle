#include "NeatelleBackend.hpp"
#include "NeatelleCore.hpp"

#include <QDateTime>
#include <QDesktopServices>
#include <QFont>
#include <QFontDatabase>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QStyleHints>
#include <QTextBlock>
#include <QTextBlockFormat>
#include <QTextCharFormat>
#include <QTextCursor>
#include <QTextDocument>
#include <QTextFragment>
#include <QUrl>

#include <algorithm>

namespace {

constexpr int kCodeLangProperty = QTextFormat::UserProperty + 1;

QColor defaultInkColor(bool dark) {
    return dark ? QColor(209, 209, 209) : QColor(24, 24, 27);
}

QColor linkColor() {
    return QColor::fromRgbF(0.36, 0.70, 1.0);
}

QColor syntaxColor(const QString &kind) {
    if (kind == "keyword") return QColor::fromRgbF(0.78, 0.58, 1.0);
    if (kind == "builtin") return QColor::fromRgbF(0.50, 0.76, 1.0);
    if (kind == "string") return QColor::fromRgbF(0.88, 0.68, 0.48);
    if (kind == "comment") return QColor::fromRgbF(0.48, 0.48, 0.48);
    if (kind == "number") return QColor::fromRgbF(0.72, 0.82, 0.56);
    return {};
}

Qt::Alignment qtAlignmentFromString(const QString &value) {
    if (value == "center") return Qt::AlignHCenter;
    if (value == "right") return Qt::AlignRight;
    if (value == "justified") return Qt::AlignJustify;
    return Qt::AlignLeft;
}

} // namespace

NeatelleBackend::NeatelleBackend(QObject *parent)
    : QObject(parent) {
    m_fontFamilies = QFontDatabase::families();
    std::sort(m_fontFamilies.begin(), m_fontFamilies.end());

    m_refreshTimer.setSingleShot(true);
    m_refreshTimer.setInterval(250);
    connect(&m_refreshTimer, &QTimer::timeout, this, &NeatelleBackend::refreshNotes);

    if (auto *hints = QGuiApplication::styleHints()) {
        connect(hints, &QStyleHints::colorSchemeChanged, this, [this]() {
            if (m_appearance == "system") {
                applyDocumentVisualStyles();
                emit preferencesChanged();
            }
        });
    }

    loadPreferences();
    refreshNotes();
}

bool NeatelleBackend::darkMode() const {
    if (m_appearance == "light") return false;
    if (m_appearance == "dark") return true;
    if (auto *hints = QGuiApplication::styleHints()) {
        return hints->colorScheme() == Qt::ColorScheme::Dark;
    }
    return true;
}

void NeatelleBackend::loadPreferences() {
    if (const char *ff = NeatelleCore::fontFamily()) m_fontFamily = QString::fromUtf8(ff);
    m_fontSize = NeatelleCore::fontSize();
    m_lineSpacing = NeatelleCore::lineSpacing();
    m_paragraphSpacing = NeatelleCore::paragraphSpacing();
    m_editorMaxWidth = NeatelleCore::editorMaxWidth();
    if (const char *align = NeatelleCore::textAlignment()) m_textAlignment = QString::fromUtf8(align);
    if (const char *app = NeatelleCore::appearance()) m_appearance = QString::fromUtf8(app);

    if (!m_fontFamilies.contains(m_fontFamily) && !m_fontFamily.isEmpty()) {
        m_fontFamilies.prepend(m_fontFamily);
        std::sort(m_fontFamilies.begin(), m_fontFamilies.end());
    }
}

void NeatelleBackend::setFontFamily(const QString &value) {
    if (value.isEmpty() || m_fontFamily == value) return;
    m_fontFamily = value;
    NeatelleCore::setFontFamily(value.toUtf8().constData());
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::setFontSize(double value) {
    value = std::clamp(value, 9.0, 48.0);
    if (qFuzzyCompare(m_fontSize, value)) return;
    m_fontSize = value;
    NeatelleCore::setFontSize(value);
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::setLineSpacing(double value) {
    value = std::clamp(value, 0.0, 16.0);
    if (qFuzzyCompare(m_lineSpacing, value)) return;
    m_lineSpacing = value;
    NeatelleCore::setLineSpacing(value);
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::setParagraphSpacing(double value) {
    value = std::clamp(value, 0.0, 40.0);
    if (qFuzzyCompare(m_paragraphSpacing, value)) return;
    m_paragraphSpacing = value;
    NeatelleCore::setParagraphSpacing(value);
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::setEditorMaxWidth(double value) {
    value = std::clamp(value, 440.0, 1600.0);
    if (qFuzzyCompare(m_editorMaxWidth, value)) return;
    m_editorMaxWidth = value;
    NeatelleCore::setEditorMaxWidth(value);
    emit preferencesChanged();
}

void NeatelleBackend::setTextAlignment(const QString &value) {
    if (m_textAlignment == value) return;
    m_textAlignment = value;
    NeatelleCore::setTextAlignment(value.toUtf8().constData());
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::setAppearance(const QString &value) {
    if (m_appearance == value) return;
    m_appearance = value;
    NeatelleCore::setAppearance(value.toUtf8().constData());
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::resetPreferences() {
    NeatelleCore::resetWritingPreferences();
    loadPreferences();
    applyDocumentVisualStyles();
    emit preferencesChanged();
}

void NeatelleBackend::attachDocument(QQuickTextDocument *quickDoc) {
    if (!quickDoc || !quickDoc->textDocument()) return;
    if (m_document == quickDoc->textDocument()) return;

    m_document = quickDoc->textDocument();
    connect(m_document, &QTextDocument::contentsChanged,
            this, &NeatelleBackend::onDocumentContentsChanged, Qt::UniqueConnection);

    const char *bodyPtr = NeatelleCore::body();
    loadMarkdownIntoDocument(bodyPtr ? QString::fromUtf8(bodyPtr) : QString());
}

void NeatelleBackend::loadMarkdownIntoDocument(const QString &markdown) {
    if (!m_document) return;
    m_loadingDocument = true;

    const char *parsedPtr = NeatelleCore::markdownParseJSON(markdown.toUtf8().constData());
    const QJsonDocument jsonDoc = QJsonDocument::fromJson(parsedPtr ? QByteArray(parsedPtr) : QByteArray("{}"));
    const QJsonObject obj = jsonDoc.object();
    const QString plainText = obj.contains("text") ? obj.value("text").toString() : markdown;
    const QJsonArray spans = obj.value("spans").toArray();

    m_document->setUndoRedoEnabled(false);
    m_document->setPlainText(plainText);

    QTextCursor cursor(m_document);
    const int docLen = plainText.size();

    for (const QJsonValue &val : spans) {
        const QJsonObject span = val.toObject();
        const int start = span.value("start").toInt();
        const int length = span.value("length").toInt();
        const QString kind = span.value("kind").toString();
        const QString value = span.value("value").toString();
        if (start < 0 || length <= 0 || start + length > docLen) continue;

        cursor.setPosition(start);
        cursor.setPosition(start + length, QTextCursor::KeepAnchor);

        QTextCharFormat fmt;
        if (kind == "bold") {
            fmt.setFontWeight(QFont::Bold);
        } else if (kind == "code") {
            fmt.setProperty(kCodeLangProperty, value.isEmpty() ? QStringLiteral("text") : value);
        } else if (kind == "link") {
            const char *normPtr = NeatelleCore::markdownNormalizeURL(value.toUtf8().constData());
            const QString urlStr = normPtr ? QString::fromUtf8(normPtr) : value;
            fmt.setAnchor(true);
            fmt.setAnchorHref(urlStr);
            fmt.setForeground(linkColor());
            fmt.setFontUnderline(true);
        }
        cursor.mergeCharFormat(fmt);
    }

    applyDocumentVisualStyles();
    m_document->setUndoRedoEnabled(true);
    m_document->clearUndoRedoStacks();
    m_loadingDocument = false;

    emit selectionRequested(docLen, docLen);
}

void NeatelleBackend::applyDocumentVisualStyles() {
    if (!m_document) return;

    const bool wasLoading = m_loadingDocument;
    m_loadingDocument = true;
    const bool undoWasEnabled = m_document->isUndoRedoEnabled();
    m_document->setUndoRedoEnabled(false);

    QFont baseFont(m_fontFamily, static_cast<int>(m_fontSize));
    const QColor ink = defaultInkColor(darkMode());
    const Qt::Alignment alignment = qtAlignmentFromString(m_textAlignment);

    QTextCursor cursor(m_document);
    cursor.select(QTextCursor::Document);

    QTextBlockFormat blockFmt;
    blockFmt.setAlignment(alignment);
    blockFmt.setLineHeight(m_lineSpacing, QTextBlockFormat::LineDistanceHeight);
    blockFmt.setBottomMargin(m_paragraphSpacing);
    cursor.mergeBlockFormat(blockFmt);

    for (QTextBlock block = m_document->begin(); block.isValid(); block = block.next()) {
        for (auto it = block.begin(); !it.atEnd(); ++it) {
            const QTextFragment frag = it.fragment();
            if (!frag.isValid()) continue;

            QTextCharFormat fmt = frag.charFormat();
            const bool isBold = fmt.fontWeight() >= QFont::Bold;
            const bool isLink = fmt.isAnchor() && !fmt.anchorHref().isEmpty();
            const QString codeLang = fmt.property(kCodeLangProperty).toString();

            if (!codeLang.isEmpty()) {
                QFont codeFont = QFontDatabase::systemFont(QFontDatabase::FixedFont);
                codeFont.setPointSizeF(std::max(9.0, m_fontSize - 2.0));
                fmt.setFont(codeFont);
                fmt.setForeground(ink);
            } else {
                QFont f = baseFont;
                f.setBold(isBold);
                fmt.setFont(f);
                fmt.setForeground(isLink ? linkColor() : ink);
                fmt.setFontUnderline(isLink);
            }

            QTextCursor fragCursor(m_document);
            fragCursor.setPosition(frag.position());
            fragCursor.setPosition(frag.position() + frag.length(), QTextCursor::KeepAnchor);
            fragCursor.setCharFormat(fmt);

            if (!codeLang.isEmpty()) {
                const QString code = frag.text();
                const char *synPtr = NeatelleCore::markdownSyntaxSpansJSON(
                    code.toUtf8().constData(), codeLang.toUtf8().constData());
                const QJsonArray synSpans = QJsonDocument::fromJson(
                    synPtr ? QByteArray(synPtr) : QByteArray("[]")).array();
                for (const QJsonValue &sv : synSpans) {
                    const QJsonObject so = sv.toObject();
                    const int sStart = so.value("start").toInt();
                    const int sLen = so.value("length").toInt();
                    const QColor col = syntaxColor(so.value("kind").toString());
                    if (!col.isValid() || sLen <= 0 || sStart < 0 || sStart + sLen > code.size()) continue;
                    QTextCursor sc(m_document);
                    sc.setPosition(frag.position() + sStart);
                    sc.setPosition(frag.position() + sStart + sLen, QTextCursor::KeepAnchor);
                    QTextCharFormat cf;
                    cf.setForeground(col);
                    sc.mergeCharFormat(cf);
                }
            }
        }
    }

    m_document->setDefaultFont(baseFont);
    m_document->setUndoRedoEnabled(undoWasEnabled);
    m_loadingDocument = wasLoading;
}

QString NeatelleBackend::serializeDocument() const {
    if (!m_document) return {};

    QJsonArray spans;
    for (QTextBlock block = m_document->begin(); block.isValid(); block = block.next()) {
        for (auto it = block.begin(); !it.atEnd(); ++it) {
            const QTextFragment frag = it.fragment();
            if (!frag.isValid() || frag.length() <= 0) continue;

            const QTextCharFormat fmt = frag.charFormat();
            const int start = frag.position();
            const int length = frag.length();

            if (fmt.fontWeight() >= QFont::Bold) {
                QJsonObject s;
                s["start"] = start;
                s["length"] = length;
                s["kind"] = "bold";
                s["value"] = "";
                spans.append(s);
            }
            const QString codeLang = fmt.property(kCodeLangProperty).toString();
            if (!codeLang.isEmpty()) {
                QJsonObject s;
                s["start"] = start;
                s["length"] = length;
                s["kind"] = "code";
                s["value"] = codeLang;
                spans.append(s);
            }
            if (fmt.isAnchor() && !fmt.anchorHref().isEmpty()) {
                QJsonObject s;
                s["start"] = start;
                s["length"] = length;
                s["kind"] = "link";
                s["value"] = fmt.anchorHref();
                spans.append(s);
            }
        }
    }

    const QByteArray plainUtf8 = m_document->toPlainText().toUtf8();
    const QByteArray spansUtf8 = QJsonDocument(spans).toJson(QJsonDocument::Compact);
    const char *serialized = NeatelleCore::markdownSerialize(plainUtf8.constData(), spansUtf8.constData());
    return serialized ? QString::fromUtf8(serialized) : m_document->toPlainText();
}

void NeatelleBackend::onDocumentContentsChanged() {
    if (m_loadingDocument || !m_document) return;
    const QString markdown = serializeDocument();
    NeatelleCore::setBody(markdown.toUtf8().constData());
    m_refreshTimer.start();
}

void NeatelleBackend::refreshNotes() {
    const char *jsonPtr = NeatelleCore::notesJSON();
    const QJsonArray array = QJsonDocument::fromJson(jsonPtr ? QByteArray(jsonPtr) : QByteArray("[]")).array();

    QVariantList list;
    list.reserve(array.size());
    for (const QJsonValue &val : array) {
        const QJsonObject obj = val.toObject();
        QVariantMap item;
        item["id"] = obj.value("id").toString();
        item["title"] = obj.value("title").toString();
        item["active"] = obj.value("active").toBool();
        item["pinned"] = obj.value("pinned").toBool();
        const qint64 modified = obj.value("modifiedAt").toInteger();
        item["timeLabel"] = modified > 0
            ? QDateTime::fromSecsSinceEpoch(modified).toString("h:mm AP")
            : QString();
        list.append(item);
    }

    m_notes = list;
    if (const char *activePtr = NeatelleCore::activeNoteId()) {
        m_activeNoteId = QString::fromUtf8(activePtr);
    }
    emit notesChanged();
    emit activeNoteIdChanged();
}

void NeatelleBackend::createNote() {
    const char *id = NeatelleCore::createNote();
    if (!id || *id == '\0') return;
    loadMarkdownIntoDocument(QString());
    refreshNotes();
}

void NeatelleBackend::selectNote(const QString &identifier) {
    if (!NeatelleCore::selectNote(identifier.toUtf8().constData())) return;
    const char *bodyPtr = NeatelleCore::body();
    loadMarkdownIntoDocument(bodyPtr ? QString::fromUtf8(bodyPtr) : QString());
    refreshNotes();
}

void NeatelleBackend::togglePin(const QString &identifier, bool pinned) {
    if (NeatelleCore::setNotePinned(identifier.toUtf8().constData(), pinned)) {
        refreshNotes();
    }
}

void NeatelleBackend::deleteNote(const QString &identifier) {
    if (!NeatelleCore::deleteNote(identifier.toUtf8().constData())) return;
    const char *bodyPtr = NeatelleCore::body();
    loadMarkdownIntoDocument(bodyPtr ? QString::fromUtf8(bodyPtr) : QString());
    refreshNotes();
}

void NeatelleBackend::toggleBold(int selectionStart, int selectionEnd) {
    if (!m_document) return;
    QTextCursor cursor(m_document);
    if (selectionEnd > selectionStart) {
        cursor.setPosition(selectionStart);
        cursor.setPosition(selectionEnd, QTextCursor::KeepAnchor);
    } else {
        cursor.setPosition(selectionStart);
        cursor.select(QTextCursor::WordUnderCursor);
    }
    if (!cursor.hasSelection()) return;

    const bool currentlyBold = cursor.charFormat().fontWeight() >= QFont::Bold;
    QTextCharFormat fmt;
    fmt.setFontWeight(currentlyBold ? QFont::Normal : QFont::Bold);
    cursor.mergeCharFormat(fmt);
    emit selectionRequested(cursor.selectionStart(), cursor.selectionEnd());
}

QVariantMap NeatelleBackend::linkInfoAt(int selectionStart, int selectionEnd) const {
    QVariantMap info;
    info["start"] = selectionStart;
    info["end"] = selectionEnd;
    info["label"] = QString();
    info["url"] = QString();
    if (!m_document) return info;

    QTextCursor cursor(m_document);
    if (selectionEnd > selectionStart) {
        cursor.setPosition(selectionStart);
        cursor.setPosition(selectionEnd, QTextCursor::KeepAnchor);
        info["label"] = cursor.selectedText();
        if (cursor.charFormat().isAnchor()) {
            info["url"] = cursor.charFormat().anchorHref();
        }
    } else {
        cursor.setPosition(selectionStart);
        if (cursor.charFormat().isAnchor()) {
            info["url"] = cursor.charFormat().anchorHref();
        }
    }
    return info;
}

void NeatelleBackend::insertOrUpdateLink(int start, int end, const QString &label, const QString &url) {
    if (!m_document) return;
    const char *normPtr = NeatelleCore::markdownNormalizeURL(url.toUtf8().constData());
    const QString normalized = normPtr ? QString::fromUtf8(normPtr) : url.trimmed();
    if (normalized.isEmpty()) return;

    QTextCursor cursor(m_document);
    cursor.setPosition(std::max(0, start));
    cursor.setPosition(std::max(start, end), QTextCursor::KeepAnchor);

    const QString displayLabel = label.trimmed().isEmpty() ? QStringLiteral("link text") : label.trimmed();
    QTextCharFormat fmt;
    fmt.setAnchor(true);
    fmt.setAnchorHref(normalized);
    fmt.setForeground(linkColor());
    fmt.setFontUnderline(true);

    cursor.insertText(displayLabel, fmt);
    emit selectionRequested(start, start + displayLabel.size());
}

void NeatelleBackend::removeLink(int start, int end) {
    if (!m_document) return;
    QTextCursor cursor(m_document);
    cursor.setPosition(std::max(0, start));
    cursor.setPosition(std::max(start, end), QTextCursor::KeepAnchor);

    QTextCharFormat fmt;
    fmt.setAnchor(false);
    fmt.setAnchorHref(QString());
    fmt.setForeground(defaultInkColor(darkMode()));
    fmt.setFontUnderline(false);
    cursor.mergeCharFormat(fmt);
}

void NeatelleBackend::openUrl(const QString &url) const {
    const QUrl parsed = QUrl::fromUserInput(url);
    if (parsed.isValid()) {
        QDesktopServices::openUrl(parsed);
    }
}
