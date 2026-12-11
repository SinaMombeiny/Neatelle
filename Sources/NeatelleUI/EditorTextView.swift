import AppKit
import NeatelleCore
import SwiftUI

struct LinkRequest: Identifiable {
    let id = UUID()
    let location: Int
    let length: Int
    let selectedText: String
    let destination: String
}

struct LinkInsertion: Identifiable {
    let id = UUID()
    let location: Int
    let length: Int
    let selectedText: String
    let destination: String
    let removeLink: Bool
}

private extension NSAttributedString.Key {
    static let neatelleBold = NSAttributedString.Key("NeatelleBold")
    static let neatelleCodeLanguage = NSAttributedString.Key("NeatelleCodeLanguage")
}

private struct CoreMarkdownSpan: Codable {
    let start: Int
    let length: Int
    let kind: String
    var value: String = ""
}

private struct CoreMarkdownDocument: Decodable {
    let text: String
    let spans: [CoreMarkdownSpan]
}

private struct CoreMarkdownRange: Decodable {
    let start: Int
    let length: Int
}

/// Adapts C++ document spans to AppKit's attributed-text presentation.
/// Markdown parsing, serialization, and syntax classification are handled by NeatelleCore.
private enum MarkdownPresentationAdapter {
    static func parse(_ markdown: String) -> NSMutableAttributedString {
        guard let pointer = NeatelleCore.markdownParseJSON(markdown),
              let data = String(cString: pointer).data(using: .utf8),
              let parsed = try? JSONDecoder().decode(CoreMarkdownDocument.self, from: data) else {
            return NSMutableAttributedString(string: markdown)
        }
        return attributedText(for: parsed)
    }

    static func decodeDocument(_ json: String) -> CoreMarkdownDocument? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CoreMarkdownDocument.self, from: data)
    }

    static func attributedText(for parsed: CoreMarkdownDocument) -> NSMutableAttributedString {
        let output = NSMutableAttributedString(string: parsed.text)
        for span in parsed.spans {
            let range = NSRange(location: span.start, length: span.length)
            guard range.location >= 0, NSMaxRange(range) <= output.length else { continue }
            switch span.kind {
            case "bold": output.addAttribute(.neatelleBold, value: true, range: range)
            case "code": output.addAttribute(.neatelleCodeLanguage, value: span.value, range: range)
            case "link":
                if let normalized = NeatelleCore.markdownNormalizeURL(span.value),
                   let url = URL(string: String(cString: normalized)) {
                    output.addAttribute(.link, value: url, range: range)
                }
            default: break
            }
        }
        return output
    }

    static func spans(from text: NSAttributedString) -> [CoreMarkdownSpan] {
        guard text.length > 0 else { return [] }
        var spans: [CoreMarkdownSpan] = []
        let fullRange = NSRange(location: 0, length: text.length)
        for (key, kind) in [(NSAttributedString.Key.neatelleBold, "bold"),
                            (.neatelleCodeLanguage, "code"), (.link, "link")] {
            text.enumerateAttribute(key, in: fullRange) { value, range, _ in
                guard let value, range.length > 0 else { return }
                let spanValue: String
                if kind == "link" {
                    spanValue = (value as? URL)?.absoluteString ?? String(describing: value)
                } else if kind == "code" {
                    spanValue = value as? String ?? "text"
                } else {
                    guard (value as? Bool) == true else { return }
                    spanValue = ""
                }
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: kind, value: spanValue))
            }
        }
        return spans.sorted { $0.start == $1.start ? $0.kind < $1.kind : $0.start < $1.start }
    }

    static func spansJSON(_ spans: [CoreMarkdownSpan]) -> String {
        guard let data = try? JSONEncoder().encode(spans) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeSpans(_ json: String) -> [CoreMarkdownSpan] {
        guard let data = json.data(using: .utf8),
              let spans = try? JSONDecoder().decode([CoreMarkdownSpan].self, from: data) else { return [] }
        return spans
    }

    static func serialize(_ text: NSAttributedString) -> String {
        let json = spansJSON(spans(from: text))
        guard let serialized = NeatelleCore.markdownSerialize(text.string, json) else { return text.string }
        return String(cString: serialized)
    }
}
struct EditorTextView: NSViewRepresentable {
    @Binding var text: String
    let preferences: WritingPreferences
    @Binding var linkRequest: LinkRequest?
    @Binding var linkInsertion: LinkInsertion?
    let toggleNotes: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = .black

        let textView = MarkdownTextView(frame: .zero)
        textView.isRichText = true
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.usesFontPanel = false
        textView.drawsBackground = true
        textView.backgroundColor = .black
        textView.insertionPointColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Document text")

        let coordinator = context.coordinator
        textView.toggleBold = { [weak coordinator, weak textView] in
            guard let textView else { return }
            coordinator?.toggleBold(in: textView)
        }
        textView.requestLink = { [weak coordinator, weak textView] in
            guard let textView else { return }
            coordinator?.requestLink(in: textView)
        }
        textView.toggleNotes = { [weak coordinator] in
            coordinator?.parent.toggleNotes()
        }
        textView.linkTextAttributes = [
            .foregroundColor: NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        textView.window?.invalidateCursorRects(for: textView)

        scrollView.documentView = textView
        coordinator.loadMarkdown(text, into: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MarkdownTextView else { return }
        context.coordinator.parent = self

        if let insertion = linkInsertion {
            context.coordinator.applyLink(insertion, to: textView)
            linkInsertion = nil
        } else if context.coordinator.lastSerializedMarkdown != text {
            context.coordinator.loadMarkdown(text, into: textView)
        } else if context.coordinator.lastPreferences != preferences {
            context.coordinator.applyVisualStyles(to: textView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditorTextView
        var lastSerializedMarkdown: String?
        var lastPreferences: WritingPreferences?
        private var applyingMarkdown = false
        private var centeringScheduled = false
        private var pendingUserUndoRegistration = false
        private var pendingLinkSpansAfterEdit: [CoreMarkdownSpan]?
        private var undoCoalesceMode: UndoCoalesceMode = .none
        private var undoCoalescePoint = 0
        private var undoCoalesceTime = Date.distantPast
        private let undoCoalesceWindow: TimeInterval = 1.0

        private enum UndoCoalesceMode {
            case none
            case typing
            case deleting
        }

        init(parent: EditorTextView) {
            self.parent = parent
        }

        fileprivate func loadMarkdown(_ markdown: String, into textView: MarkdownTextView) {
            applyingMarkdown = true
            undoCoalesceMode = .none
            pendingUserUndoRegistration = false
            let parsed = MarkdownPresentationAdapter.parse(markdown)
            let undoManager = textView.undoManager
            undoManager?.disableUndoRegistration()
            textView.textStorage?.setAttributedString(parsed)
            textView.setSelectedRange(NSRange(location: parsed.length, length: 0))
            undoManager?.enableUndoRegistration()
            undoManager?.removeAllActions()
            lastSerializedMarkdown = markdown
            applyVisualStyles(to: textView)
            applyingMarkdown = false
        }

        func textDidChange(_ notification: Notification) {
            defer {
                if pendingUserUndoRegistration {
                    (notification.object as? NSTextView)?.undoManager?.enableUndoRegistration()
                    pendingUserUndoRegistration = false
                }
            }
            guard !applyingMarkdown,
                  let textView = notification.object as? MarkdownTextView,
                  let storage = textView.textStorage else { return }

            let parsed = MarkdownPresentationAdapter.parse(textView.string)
            if parsed.string != textView.string {
                applyingMarkdown = true
                let oldString = textView.string as NSString
                let oldSelection = textView.selectedRange()
                let safeSelectionStart = min(max(oldSelection.location, 0), oldString.length)
                let safeSelectionEnd = min(max(NSMaxRange(oldSelection), safeSelectionStart), oldString.length)
                let mappedStart = MarkdownPresentationAdapter.parse(oldString.substring(to: safeSelectionStart)).length
                let mappedEnd = MarkdownPresentationAdapter.parse(oldString.substring(to: safeSelectionEnd)).length
                storage.setAttributedString(parsed)
                let start = min(mappedStart, parsed.length)
                let end = min(max(mappedEnd, start), parsed.length)
                textView.setSelectedRange(NSRange(location: start, length: end - start))
                applyingMarkdown = false
            } else if let linkSpans = pendingLinkSpansAfterEdit {
                // NSTextView can extend a link attribute when text is deleted or replaced
                // at a link boundary. Rebuild link ranges from the pre-edit ranges instead
                // of trusting the attributes AppKit propagated during the edit.
                applyingMarkdown = true
                let fullRange = NSRange(location: 0, length: storage.length)
                if storage.length > 0 {
                    storage.removeAttribute(.link, range: fullRange)
                }
                for span in linkSpans where span.kind == "link" && span.length > 0 {
                    let range = NSRange(location: span.start, length: span.length)
                    guard range.location >= 0, NSMaxRange(range) <= storage.length,
                          let normalized = NeatelleCore.markdownNormalizeURL(span.value),
                          let url = URL(string: String(cString: normalized)) else { continue }
                    storage.addAttribute(.link, value: url, range: range)
                }
                applyingMarkdown = false
            }
            pendingLinkSpansAfterEdit = nil

            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            centerInsertionPoint(in: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? MarkdownTextView else { return }
            if !applyingMarkdown && !pendingUserUndoRegistration {
                undoCoalesceMode = .none
            }
            centerInsertionPoint(in: textView)
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                      replacementString: String?) -> Bool {
            guard !applyingMarkdown,
                  let storage = textView.textStorage,
                  affectedCharRange.location >= 0,
                  NSMaxRange(affectedCharRange) <= storage.length else { return true }
            let oldValue = (textView.string as NSString).substring(with: affectedCharRange)
            guard oldValue != (replacementString ?? "") else { return true }
            let replacementLength = ((replacementString ?? "") as NSString).length
            let changeStart = affectedCharRange.location
            let changeEnd = NSMaxRange(affectedCharRange)
            let delta = replacementLength - affectedCharRange.length
            pendingLinkSpansAfterEdit = MarkdownPresentationAdapter.spans(from: storage).flatMap { span -> [CoreMarkdownSpan] in
                guard span.kind == "link" else { return [] }
                let spanStart = span.start
                let spanEnd = span.start + span.length
                if spanEnd <= changeStart { return [span] }
                if spanStart >= changeEnd {
                    return [CoreMarkdownSpan(start: spanStart + delta, length: span.length,
                                             kind: span.kind, value: span.value)]
                }

                // When an edit stays inside a link, keep the replacement linked.
                // If the selection crosses a link boundary, preserve only the old
                // linked characters on each side; never extend the link to neighbors.
                if changeStart >= spanStart && changeEnd <= spanEnd {
                    let newLength = span.length + delta
                    return newLength > 0
                        ? [CoreMarkdownSpan(start: spanStart, length: newLength,
                                            kind: span.kind, value: span.value)]
                        : []
                }

                var mapped: [CoreMarkdownSpan] = []
                if spanStart < changeStart {
                    let leftEnd = min(spanEnd, changeStart)
                    if leftEnd > spanStart {
                        let includesReplacement = changeStart < spanEnd && replacementLength > 0
                        let leftLength = leftEnd - spanStart + (includesReplacement ? replacementLength : 0)
                        mapped.append(CoreMarkdownSpan(start: spanStart, length: leftLength,
                                                       kind: span.kind, value: span.value))
                    }
                } else if changeStart >= spanStart && changeStart < spanEnd && replacementLength > 0 {
                    mapped.append(CoreMarkdownSpan(start: spanStart,
                                                   length: changeStart - spanStart + replacementLength,
                                                   kind: span.kind, value: span.value))
                }
                if spanEnd > changeEnd {
                    let rightStart = changeStart + replacementLength
                    let rightEnd = spanEnd + delta
                    if rightEnd > rightStart {
                        mapped.append(CoreMarkdownSpan(start: rightStart, length: rightEnd - rightStart,
                                                       kind: span.kind, value: span.value))
                    }
                }
                return mapped
            }
            registerUserEditUndo(for: textView, affectedCharRange: affectedCharRange,
                                 replacementString: replacementString)
            return true
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let destination = (link as? URL)?.absoluteString ?? (link as? String)
            guard let destination, let url = URL(string: destination) else { return false }
            NSWorkspace.shared.open(url)
            return true
        }

        func toggleBold(in textView: NSTextView) {
            let selection = textView.selectedRange()
            let target: NSRange
            if selection.length > 0 {
                target = selection
            } else {
                guard let rangePointer = NeatelleCore.markdownWordRangeJSON(textView.string, Int64(selection.location)),
                      let rangeData = String(cString: rangePointer).data(using: .utf8),
                      let word = try? JSONDecoder().decode(CoreMarkdownRange.self, from: rangeData) else { return }
                target = NSRange(location: word.start, length: word.length)
            }
            guard target.length > 0, let storage = textView.textStorage else { return }

            let currentSpans = MarkdownPresentationAdapter.spansJSON(MarkdownPresentationAdapter.spans(from: storage))
            guard let updatedPointer = NeatelleCore.markdownToggleBold(currentSpans, Int64(target.location), Int64(target.length)) else { return }
            let updatedSpans = MarkdownPresentationAdapter.decodeSpans(String(cString: updatedPointer))

            prepareProgrammaticUndo(in: textView)
            defer { textView.undoManager?.enableUndoRegistration() }
            storage.removeAttribute(.neatelleBold, range: NSRange(location: 0, length: storage.length))
            for span in updatedSpans where span.kind == "bold" {
                let range = NSRange(location: span.start, length: span.length)
                if range.location >= 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.neatelleBold, value: true, range: range)
                }
            }
            textView.setSelectedRange(target)
            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
        }

        func requestLink(in textView: NSTextView) {
            let selection = textView.selectedRange()
            let source = textView.string as NSString
            let start = min(max(selection.location, 0), source.length)
            let length = min(selection.length, source.length - start)
            let selectionRange = NSRange(location: start, length: length)
            var target = selectionRange
            var existingDestination = ""
            if let storage = textView.textStorage, storage.length > 0 {
                var linkedRange: NSRange?
                var linkedValue: Any?
                if length > 0 {
                    storage.enumerateAttribute(.link, in: selectionRange) { value, range, stop in
                        guard let value else { return }
                        linkedRange = range
                        linkedValue = value
                        stop.pointee = true
                    }
                } else {
                    let probes = [start, start - 1].filter { $0 >= 0 && $0 < storage.length }
                    for probe in probes {
                        var range = NSRange(location: 0, length: 0)
                        if let value = storage.attribute(.link, at: probe, effectiveRange: &range) {
                            linkedRange = range
                            linkedValue = value
                            break
                        }
                    }
                }
                if let linkedRange, let linkedValue {
                    var completeRange = linkedRange
                    let completeValue = storage.attribute(.link, at: linkedRange.location,
                                                          effectiveRange: &completeRange) ?? linkedValue
                    target = completeRange
                    existingDestination = (completeValue as? URL)?.absoluteString
                        ?? (completeValue as? String)
                        ?? ""
                }
            }
            let selectedText = target.length > 0 ? source.substring(with: target) : ""
            parent.linkRequest = LinkRequest(location: target.location, length: target.length,
                                             selectedText: selectedText, destination: existingDestination)
        }

        fileprivate func applyLink(_ insertion: LinkInsertion, to textView: MarkdownTextView) {
            guard let storage = textView.textStorage else { return }
            let start = min(max(insertion.location, 0), storage.length)
            let length = min(max(insertion.length, 0), storage.length - start)
            let currentSpans = MarkdownPresentationAdapter.spansJSON(MarkdownPresentationAdapter.spans(from: storage))
            let documentPointer: UnsafePointer<CChar>?
            if insertion.removeLink {
                documentPointer = NeatelleCore.markdownRemoveLink(
                    textView.string, currentSpans, Int64(start), Int64(length)
                )
            } else {
                documentPointer = NeatelleCore.markdownInsertLink(
                    textView.string, currentSpans, Int64(start), Int64(length),
                    insertion.selectedText, insertion.destination
                )
            }
            guard let documentPointer else { return }
            let documentJSON = String(cString: documentPointer)
            guard let document = MarkdownPresentationAdapter.decodeDocument(documentJSON) else { return }

            prepareProgrammaticUndo(in: textView)
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true
            storage.setAttributedString(MarkdownPresentationAdapter.attributedText(for: document))
            let labelLength = (insertion.selectedText.isEmpty && length == 0
                               ? "link text" : insertion.selectedText) as NSString
            let insertedSelectionLength = length == 0 ? labelLength.length : length
            let resultingLength = (document.text as NSString).length
            let safeSelectionLength = min(insertedSelectionLength, max(0, resultingLength - start))
            textView.setSelectedRange(NSRange(location: start, length: safeSelectionLength))
            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false
        }

        func applyVisualStyles(to textView: NSTextView) {
            let fontSize = CGFloat(parent.preferences.fontSize)
            let baseFont = NSFont(name: parent.preferences.fontFamily, size: fontSize)
                ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let ink = NSColor(calibratedWhite: 0.82, alpha: 1)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = CGFloat(parent.preferences.lineSpacing)
            paragraphStyle.paragraphSpacing = CGFloat(parent.preferences.paragraphSpacing)
            switch parent.preferences.textAlignment {
            case "center": paragraphStyle.alignment = .center
            case "right": paragraphStyle.alignment = .right
            case "justified": paragraphStyle.alignment = .justified
            default: paragraphStyle.alignment = .left
            }

            textView.font = baseFont
            textView.textColor = ink
            textView.defaultParagraphStyle = paragraphStyle
            var nextTypingAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: paragraphStyle
            ]
            textView.linkTextAttributes = [
                .foregroundColor: NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1),
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand
            ]
            lastPreferences = parent.preferences

            guard let storage = textView.textStorage, storage.length > 0 else { return }
            let entire = NSRange(location: 0, length: storage.length)
            textView.undoManager?.disableUndoRegistration()
            storage.addAttributes([.font: baseFont, .foregroundColor: ink, .paragraphStyle: paragraphStyle], range: entire)

            applyInlineStyles(in: storage, baseFont: baseFont)
            applyCodeStyles(in: storage, baseFontSize: fontSize)
            updateTypingAttributes(for: textView, baseFont: baseFont, ink: ink, paragraphStyle: paragraphStyle,
                                   defaults: &nextTypingAttributes)
            textView.undoManager?.enableUndoRegistration()
            textView.window?.invalidateCursorRects(for: textView)
        }

        private func updateTypingAttributes(for textView: NSTextView, baseFont: NSFont, ink: NSColor,
                                            paragraphStyle: NSParagraphStyle,
                                            defaults: inout [NSAttributedString.Key: Any]) {
            guard let storage = textView.textStorage, storage.length > 0 else {
                textView.typingAttributes = defaults
                return
            }
            let selection = textView.selectedRange()
            let location = min(max(selection.location, 0), storage.length)
            let probe = location == storage.length ? location - 1 : location
            if let bold = storage.attribute(.neatelleBold, at: probe, effectiveRange: nil) as? Bool, bold {
                defaults[.font] = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
                defaults[.neatelleBold] = true
            }
            if selection.length == 0, location < storage.length {
                var linkRange = NSRange(location: 0, length: 0)
                if let link = storage.attribute(.link, at: location, effectiveRange: &linkRange),
                   location > linkRange.location, location < NSMaxRange(linkRange) {
                    defaults[.link] = link
                }
            }
            if location < storage.length,
               let language = storage.attribute(.neatelleCodeLanguage, at: location, effectiveRange: nil) as? String {
                defaults[.neatelleCodeLanguage] = language
                defaults[.font] = NSFont.monospacedSystemFont(ofSize: max(9, CGFloat(parent.preferences.fontSize) - 2),
                                                              weight: .regular)
                defaults[.foregroundColor] = ink
            }
            defaults[.paragraphStyle] = paragraphStyle
            textView.typingAttributes = defaults
        }

        private func applyInlineStyles(in storage: NSTextStorage, baseFont: NSFont) {
            let length = storage.length
            var cursor = 0
            while cursor < length {
                var range = NSRange(location: 0, length: 0)
                let bold = storage.attribute(.neatelleBold, at: cursor, effectiveRange: &range) as? Bool ?? false
                if bold {
                    storage.addAttribute(.font, value: NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask), range: range)
                }

                range = NSRange(location: 0, length: 0)
                if storage.attribute(.link, at: cursor, effectiveRange: &range) != nil {
                    storage.addAttributes([
                        .foregroundColor: NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1),
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ], range: range)
                }
                cursor = max(cursor + 1, NSMaxRange(range))
            }
        }

        private func applyCodeStyles(in storage: NSTextStorage, baseFontSize: CGFloat) {
            var cursor = 0
            while cursor < storage.length {
                var range = NSRange(location: 0, length: 0)
                guard let language = storage.attribute(.neatelleCodeLanguage, at: cursor, effectiveRange: &range) as? String else {
                    cursor = max(cursor + 1, NSMaxRange(range))
                    continue
                }
                let codeFont = NSFont.monospacedSystemFont(ofSize: max(9, baseFontSize - 2), weight: .regular)
                storage.addAttributes([
                    .font: codeFont,
                    .foregroundColor: NSColor(calibratedWhite: 0.80, alpha: 1)
                ], range: range)
                applySyntaxColors(in: storage, range: range, language: language)
                cursor = max(cursor + 1, NSMaxRange(range))
            }
        }

        private func applySyntaxColors(in storage: NSTextStorage, range: NSRange, language: String) {
            let source = storage.string as NSString
            guard range.location >= 0, NSMaxRange(range) <= source.length else { return }
            let code = source.substring(with: range)
            guard let result = NeatelleCore.markdownSyntaxSpansJSON(code, language) else { return }
            let spans = MarkdownPresentationAdapter.decodeSpans(String(cString: result))
            let palette: [String: NSColor] = [
                "keyword": NSColor(calibratedRed: 0.78, green: 0.58, blue: 1, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.50, green: 0.76, blue: 1, alpha: 1),
                "string": NSColor(calibratedRed: 0.88, green: 0.68, blue: 0.48, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.48, alpha: 1),
                "number": NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.56, alpha: 1)
            ]
            for span in spans {
                guard let color = palette[span.kind] else { continue }
                let tokenRange = NSRange(location: range.location + span.start, length: span.length)
                if tokenRange.location >= range.location, NSMaxRange(tokenRange) <= NSMaxRange(range) {
                    storage.addAttribute(.foregroundColor, value: color, range: tokenRange)
                }
            }
        }


        private func publishDocument(from textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let markdown = MarkdownPresentationAdapter.serialize(storage)
            lastSerializedMarkdown = markdown
            parent.text = markdown
        }

        private func registerUserEditUndo(for textView: NSTextView, affectedCharRange: NSRange,
                                          replacementString: String?) {
            let replacement = replacementString ?? ""
            let replacementLength = (replacement as NSString).length
            let hasNewline = replacement.contains { $0 == "\n" || $0 == "\r" }
            let isSingleInsert = affectedCharRange.length == 0 && replacementLength == 1 && !hasNewline
            let isSingleDelete = replacementLength == 0 && affectedCharRange.length == 1
            let mode: UndoCoalesceMode
            if isSingleInsert {
                mode = .typing
            } else if isSingleDelete {
                mode = .deleting
            } else {
                mode = .none
            }

            let now = Date()
            let withinWindow = now.timeIntervalSince(undoCoalesceTime) <= undoCoalesceWindow
            let canCoalesce: Bool
            switch mode {
            case .typing:
                canCoalesce = undoCoalesceMode == .typing
                    && withinWindow
                    && affectedCharRange.location == undoCoalescePoint
            case .deleting:
                canCoalesce = undoCoalesceMode == .deleting
                    && withinWindow
                    && (NSMaxRange(affectedCharRange) == undoCoalescePoint
                        || affectedCharRange.location == undoCoalescePoint)
            case .none:
                canCoalesce = false
            }

            if !canCoalesce {
                registerUndoSnapshot(textView.attributedString(),
                                     selectedRange: textView.selectedRange(),
                                     for: textView)
            }

            switch mode {
            case .typing:
                undoCoalescePoint = affectedCharRange.location + replacementLength
                undoCoalesceMode = .typing
            case .deleting:
                undoCoalescePoint = affectedCharRange.location
                undoCoalesceMode = .deleting
            case .none:
                undoCoalesceMode = .none
                undoCoalescePoint = affectedCharRange.location + replacementLength
            }
            undoCoalesceTime = now

            if !pendingUserUndoRegistration {
                textView.undoManager?.disableUndoRegistration()
                pendingUserUndoRegistration = true
            }
        }

        private func prepareProgrammaticUndo(in textView: NSTextView) {
            undoCoalesceMode = .none
            registerUndoSnapshot(textView.attributedString(),
                                 selectedRange: textView.selectedRange(),
                                 for: textView)
            textView.undoManager?.disableUndoRegistration()
        }

        private func registerUndoSnapshot(_ snapshot: NSAttributedString, selectedRange: NSRange,
                                          for textView: NSTextView) {
            guard let undoManager = textView.undoManager else { return }
            undoManager.registerUndo(withTarget: textView) { [weak self] target in
                guard let self, let storage = target.textStorage else { return }
                let current = target.attributedString()
                let currentRange = target.selectedRange()
                self.registerUndoSnapshot(current, selectedRange: currentRange, for: target)
                self.undoCoalesceMode = .none
                self.applyingMarkdown = true
                let manager = target.undoManager
                manager?.disableUndoRegistration()
                storage.setAttributedString(snapshot)
                let length = storage.length
                let location = min(max(selectedRange.location, 0), length)
                let selectionLength = min(max(selectedRange.length, 0), length - location)
                target.setSelectedRange(NSRange(location: location, length: selectionLength))
                self.publishDocument(from: target)
                self.applyVisualStyles(to: target)
                target.didChangeText()
                manager?.enableUndoRegistration()
                self.applyingMarkdown = false
            }
        }

        private func centerInsertionPoint(in textView: NSTextView) {
            guard let scrollView = textView.enclosingScrollView, !centeringScheduled else { return }
            centeringScheduled = true
            DispatchQueue.main.async { [weak self, weak textView, weak scrollView] in
                defer { self?.centeringScheduled = false }
                guard let textView, let scrollView,
                      let textContainer = textView.textContainer,
                      let layoutManager = textView.layoutManager else { return }

                let textLength = (textView.string as NSString).length
                let insertion = min(textView.selectedRange().location, textLength)
                let location = textLength == 0 ? 0 : min(insertion, textLength - 1)
                let range = NSRange(location: location, length: textLength == 0 ? 0 : 1)
                layoutManager.ensureLayout(for: textContainer)
                let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let glyphBounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                let caretY = textView.textContainerOrigin.y + glyphBounds.midY
                let clipView = scrollView.contentView
                let maximumY = max(0, textView.frame.height - clipView.bounds.height)
                let target = NSPoint(x: clipView.bounds.origin.x,
                                     y: min(max(0, caretY - clipView.bounds.height / 2), maximumY))
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    clipView.animator().setBoundsOrigin(target)
                }
            }
        }
    }
}

private final class MarkdownTextView: NSTextView {
    var toggleBold: (() -> Void)?
    var requestLink: (() -> Void)?
    var toggleNotes: (() -> Void)?
    private let editorUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 100
        return manager
    }()

    override var undoManager: UndoManager? { editorUndoManager }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.link, in: fullRange) { value, characterRange, _ in
            guard value != nil, characterRange.length > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, lineRange, _ in
                let visibleGlyphs = NSIntersectionRange(glyphRange, lineRange)
                guard visibleGlyphs.length > 0 else { return }
                let linkRect = layoutManager.boundingRect(forGlyphRange: visibleGlyphs, in: textContainer)
                    .offsetBy(dx: origin.x, dy: origin.y)
                self.addCursorRect(linkRect, cursor: .pointingHand)
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleUndoRedoShortcut(event, allowCommand: false) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleUndoRedoShortcut(event, allowCommand: true) { return }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "b":
                toggleBold?()
                return
            case "l":
                requestLink?()
                return
            case "p":
                toggleNotes?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    private func handleUndoRedoShortcut(_ event: NSEvent, allowCommand: Bool) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let usesUndoModifier = modifiers.contains(.control) || (allowCommand && modifiers.contains(.command))
        guard usesUndoModifier, !modifiers.contains(.option) else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z":
            if modifiers.contains(.shift) {
                if editorUndoManager.canRedo { editorUndoManager.redo() }
            } else if editorUndoManager.canUndo {
                editorUndoManager.undo()
            }
            return true
        case "y" where !modifiers.contains(.shift):
            if editorUndoManager.canRedo { editorUndoManager.redo() }
            return true
        default:
            return false
        }
    }
}
