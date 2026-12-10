import AppKit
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
}

private extension NSAttributedString.Key {
    static let neatelleBold = NSAttributedString.Key("NeatelleBold")
    static let neatelleCodeLanguage = NSAttributedString.Key("NeatelleCodeLanguage")
}

private enum MarkdownCodec {
    private static let fencedCode = try? NSRegularExpression(
        pattern: "(?m)^```([^\\n]*)\\n([\\s\\S]*?)^```[ \\t]*(?=\\n|$)"
    )
    private static let inline = try? NSRegularExpression(
        pattern: "\\*\\*(.+?)\\*\\*|\\[([^\\]]+)\\]\\(([^)]+)\\)"
    )

    static func parse(_ markdown: String) -> NSMutableAttributedString {
        let output = NSMutableAttributedString(string: "")
        let source = markdown as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        let blocks = fencedCode?.matches(in: markdown, range: fullRange) ?? []
        var cursor = 0

        for block in blocks {
            appendInline(source.substring(with: NSRange(location: cursor, length: block.range.location - cursor)), to: output)
            let language = source.substring(with: block.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let code = source.substring(with: block.range(at: 2))
            let codeStart = output.length
            output.append(NSAttributedString(string: code))
            if !code.isEmpty {
                output.addAttribute(.neatelleCodeLanguage, value: language.isEmpty ? "text" : language,
                                    range: NSRange(location: codeStart, length: (code as NSString).length))
            }
            cursor = NSMaxRange(block.range)
        }

        appendInline(source.substring(from: cursor), to: output)
        return output
    }

    private static func appendInline(_ text: String, to output: NSMutableAttributedString) {
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        let matches = inline?.matches(in: text, range: fullRange) ?? []
        var cursor = 0

        for match in matches {
            output.append(NSAttributedString(string: source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            if match.range(at: 1).location != NSNotFound {
                let value = source.substring(with: match.range(at: 1))
                let start = output.length
                output.append(NSAttributedString(string: value))
                if !value.isEmpty {
                    output.addAttribute(.neatelleBold, value: true,
                                        range: NSRange(location: start, length: (value as NSString).length))
                }
            } else if match.numberOfRanges > 3 {
                let label = source.substring(with: match.range(at: 2))
                let destination = source.substring(with: match.range(at: 3))
                let start = output.length
                output.append(NSAttributedString(string: label))
                if !label.isEmpty, let url = normalizedURL(destination) {
                    output.addAttribute(.link, value: url,
                                        range: NSRange(location: start, length: (label as NSString).length))
                }
            }
            cursor = NSMaxRange(match.range)
        }
        output.append(NSAttributedString(string: source.substring(from: cursor)))
    }

    static func serialize(_ text: NSAttributedString) -> String {
        let source = text.string as NSString
        var result = ""
        var cursor = 0

        while cursor < source.length {
            var range = NSRange(location: 0, length: 0)
            if let language = text.attribute(.neatelleCodeLanguage, at: cursor, effectiveRange: &range) as? String {
                let code = source.substring(with: range)
                result += "```\(language == "text" ? "" : language)\n\(code)"
                if !code.hasSuffix("\n") { result += "\n" }
                result += "```"
                cursor = NSMaxRange(range)
                continue
            }

            range = NSRange(location: 0, length: 0)
            if let link = text.attribute(.link, at: cursor, effectiveRange: &range) {
                let destination = (link as? URL)?.absoluteString ?? String(describing: link)
                let label = source.substring(with: range)
                result += "[\(label)](\(destination))"
                cursor = NSMaxRange(range)
                continue
            }

            range = NSRange(location: 0, length: 0)
            if let isBold = text.attribute(.neatelleBold, at: cursor, effectiveRange: &range) as? Bool, isBold {
                result += "**\(source.substring(with: range))**"
                cursor = NSMaxRange(range)
                continue
            }

            let start = cursor
            var end = cursor + 1
            while end < source.length {
                var codeRange = NSRange(location: 0, length: 0)
                let codeLanguage = text.attribute(.neatelleCodeLanguage, at: end, effectiveRange: &codeRange)
                var linkRange = NSRange(location: 0, length: 0)
                let link = text.attribute(.link, at: end, effectiveRange: &linkRange)
                var boldRange = NSRange(location: 0, length: 0)
                let bold = text.attribute(.neatelleBold, at: end, effectiveRange: &boldRange) as? Bool ?? false
                if codeLanguage != nil || link != nil || bold { break }
                end += 1
            }
            result += source.substring(with: NSRange(location: start, length: end - start))
            cursor = end
        }

        return result
    }

    fileprivate static func normalizedURL(_ value: String) -> URL? {
        if let components = URLComponents(string: value), components.scheme != nil {
            return components.url
        }
        return URL(string: "https://" + value)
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
            .underlineStyle: NSUnderlineStyle.single.rawValue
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

        init(parent: EditorTextView) {
            self.parent = parent
        }

        fileprivate func loadMarkdown(_ markdown: String, into textView: MarkdownTextView) {
            applyingMarkdown = true
            let parsed = MarkdownCodec.parse(markdown)
            textView.textStorage?.setAttributedString(parsed)
            textView.setSelectedRange(NSRange(location: parsed.length, length: 0))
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

            let parsed = MarkdownCodec.parse(textView.string)
            if parsed.string != textView.string {
                applyingMarkdown = true
                let oldString = textView.string as NSString
                let oldSelection = textView.selectedRange()
                let safeSelectionStart = min(max(oldSelection.location, 0), oldString.length)
                let safeSelectionEnd = min(max(NSMaxRange(oldSelection), safeSelectionStart), oldString.length)
                let mappedStart = MarkdownCodec.parse(oldString.substring(to: safeSelectionStart)).length
                let mappedEnd = MarkdownCodec.parse(oldString.substring(to: safeSelectionEnd)).length
                storage.setAttributedString(parsed)
                let start = min(mappedStart, parsed.length)
                let end = min(max(mappedEnd, start), parsed.length)
                textView.setSelectedRange(NSRange(location: start, length: end - start))
                applyingMarkdown = false
            }

            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            centerInsertionPoint(in: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? MarkdownTextView else { return }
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
            if !pendingUserUndoRegistration {
                registerUndoSnapshot(textView.attributedString(), for: textView)
                textView.undoManager?.disableUndoRegistration()
                pendingUserUndoRegistration = true
            }
            return true
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let destination = (link as? URL)?.absoluteString ?? (link as? String)
            guard let destination, let url = URL(string: destination) else { return false }
            NSWorkspace.shared.open(url)
            return true
        }

        func toggleBold(in textView: NSTextView) {
            let source = textView.string as NSString
            let selection = textView.selectedRange()
            let target = selection.length > 0 ? selection : wordRange(in: source, at: selection.location)
            guard target.length > 0, let storage = textView.textStorage else { return }

            var allBold = true
            storage.enumerateAttribute(.neatelleBold, in: target) { value, _, stop in
                if (value as? Bool) != true {
                    allBold = false
                    stop.pointee = true
                }
            }

            registerUndoSnapshot(textView.attributedString(), for: textView)
            if allBold {
                storage.removeAttribute(.neatelleBold, range: target)
            } else {
                storage.addAttribute(.neatelleBold, value: true, range: target)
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
            let storage = textView.textStorage
            let probe = length > 0 ? start : (start == source.length ? max(0, start - 1) : start)
            var existingDestination = ""
            if source.length > 0, let storage {
                var existingRange = NSRange(location: 0, length: 0)
                if let value = storage.attribute(.link, at: probe, effectiveRange: &existingRange) {
                    existingDestination = (value as? URL)?.absoluteString ?? String(describing: value)
                    target = length > 0 ? NSIntersectionRange(existingRange, selectionRange) : existingRange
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
            guard let url = MarkdownCodec.normalizedURL(insertion.destination) else { return }
            let linkRange = NSRange(location: start, length: length)

            if length == 0 {
                let label = insertion.selectedText.isEmpty ? "link text" : insertion.selectedText
                let attributedLabel = NSMutableAttributedString(string: label, attributes: [
                    .link: url,
                    .font: textView.font ?? NSFont.monospacedSystemFont(ofSize: 15, weight: .regular),
                    .foregroundColor: NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1),
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ])
                textView.insertText(attributedLabel, replacementRange: linkRange)
                textView.setSelectedRange(NSRange(location: start, length: (label as NSString).length))
            } else {
                registerUndoSnapshot(textView.attributedString(), for: textView)
                storage.removeAttribute(.link, range: linkRange)
                storage.addAttribute(.link, value: url, range: linkRange)
                textView.setSelectedRange(linkRange)
                publishDocument(from: textView)
                applyVisualStyles(to: textView)
                textView.didChangeText()
            }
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
                .underlineStyle: NSUnderlineStyle.single.rawValue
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
            if location < storage.length, let link = storage.attribute(.link, at: location, effectiveRange: nil) {
                defaults[.link] = link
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
            let normalized = language.lowercased()
            let keywords: String
            let builtins: String
            if ["py", "python", "python3"].contains(normalized) {
                keywords = "\\b(?:and|as|assert|async|await|break|class|continue|def|del|elif|else|except|False|finally|for|from|global|if|import|in|is|lambda|None|nonlocal|not|or|pass|raise|return|True|try|while|with|yield)\\b"
                builtins = "\\b(?:abs|all|any|bool|dict|enumerate|float|int|len|list|map|max|min|open|print|range|set|str|sum|tuple|type|zip)\\b"
            } else if ["swift"].contains(normalized) {
                keywords = "\\b(?:actor|async|await|class|defer|enum|extension|func|guard|if|import|let|nil|private|protocol|public|return|self|static|struct|switch|throw|try|var)\\b"
                builtins = "\\b(?:print|String|Int|Bool|Array|Dictionary|Set|Optional)\\b"
            } else if ["c", "h", "cc", "cpp", "cxx", "hpp"].contains(normalized) {
                keywords = "\\b(?:auto|bool|break|case|char|class|const|continue|double|else|enum|false|float|for|if|int|long|namespace|new|nullptr|private|public|return|short|signed|sizeof|static|std|string|struct|switch|template|this|throw|true|try|using|void|while)\\b"
                builtins = "\\b(?:cout|cin|printf|fprintf|size_t|vector|string)\\b"
            } else {
                keywords = ""
                builtins = ""
            }

            if !keywords.isEmpty {
                colorMatches(in: storage, pattern: keywords, color: NSColor(calibratedRed: 0.78, green: 0.58, blue: 1, alpha: 1), range: range)
            }
            if !builtins.isEmpty {
                colorMatches(in: storage, pattern: builtins, color: NSColor(calibratedRed: 0.50, green: 0.76, blue: 1, alpha: 1), range: range)
            }
            colorMatches(in: storage, pattern: "(?s)(?:\"\"\".*?\"\"\"|'''.*?'''|\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*')",
                         color: NSColor(calibratedRed: 0.88, green: 0.68, blue: 0.48, alpha: 1), range: range)
            colorMatches(in: storage, pattern: "(?m)#.*$|//.*$", color: NSColor(calibratedWhite: 0.48, alpha: 1), range: range)
            colorMatches(in: storage, pattern: "\\b[0-9]+(?:\\.[0-9]+)?\\b",
                         color: NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.56, alpha: 1), range: range)
        }

        private func colorMatches(in storage: NSTextStorage, pattern: String, color: NSColor, range: NSRange) {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return }
            let matches = expression.matches(in: storage.string, range: range)
            for match in matches {
                storage.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }

        private func wordRange(in source: NSString, at cursor: Int) -> NSRange {
            guard source.length > 0 else { return NSRange(location: cursor, length: 0) }
            let location = min(max(0, cursor), source.length - 1)
            let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let left = NSRange(location: 0, length: location)
            let previous = left.length > 0
                ? source.rangeOfCharacter(from: separators, options: .backwards, range: left)
                : NSRange(location: NSNotFound, length: 0)
            let start = previous.location == NSNotFound ? 0 : NSMaxRange(previous)
            let right = NSRange(location: location, length: source.length - location)
            let next = source.rangeOfCharacter(from: separators, options: [], range: right)
            let end = next.location == NSNotFound ? source.length : next.location
            return NSRange(location: start, length: max(0, end - start))
        }

        private func publishDocument(from textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let markdown = MarkdownCodec.serialize(storage)
            lastSerializedMarkdown = markdown
            parent.text = markdown
        }

        private func registerUndoSnapshot(_ snapshot: NSAttributedString, for textView: NSTextView) {
            guard let undoManager = textView.undoManager else { return }
            undoManager.registerUndo(withTarget: textView) { [weak self] target in
                guard let self, let storage = target.textStorage else { return }
                let current = target.attributedString()
                self.registerUndoSnapshot(current, for: target)
                self.applyingMarkdown = true
                storage.setAttributedString(snapshot)
                self.applyingMarkdown = false
                self.publishDocument(from: target)
                self.applyVisualStyles(to: target)
                target.didChangeText()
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

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || (modifiers.contains(.control) && event.keyCode == 6) {
            if event.keyCode == 11 {
                guard modifiers.contains(.command) else { return super.keyDown(with: event) }
                toggleBold?()
                return
            }
            if event.keyCode == 37 {
                guard modifiers.contains(.command) else { return super.keyDown(with: event) }
                requestLink?()
                return
            }
            if event.keyCode == 35 {
                guard modifiers.contains(.command) else { return super.keyDown(with: event) }
                toggleNotes?()
                return
            }
            if event.keyCode == 6 {
                if modifiers.contains(.shift) {
                    undoManager?.redo()
                } else {
                    undoManager?.undo()
                }
                return
            }
            if event.keyCode == 16 {
                undoManager?.redo()
                return
            }
        }
        super.keyDown(with: event)
    }
}
