import AppKit
import CxxStdlib
import NeatelleCore
import Observation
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

@MainActor
@Observable
final class EditorCommandRelay {
    weak var coordinator: EditorTextView.Coordinator?
    weak var textView: MarkdownTextView?

    func toggleBold() { guard let textView else { return }; coordinator?.toggleSpan("bold", in: textView) }
    func toggleItalic() { guard let textView else { return }; coordinator?.toggleSpan("italic", in: textView) }
    func toggleUnderline() { guard let textView else { return }; coordinator?.toggleSpan("underline", in: textView) }
    func toggleStrike() { guard let textView else { return }; coordinator?.toggleSpan("strike", in: textView) }
    func toggleInlineCode() { guard let textView else { return }; coordinator?.toggleSpan("inlineCode", in: textView) }
    func setHeading(_ level: Int) { guard let textView else { return }; coordinator?.setHeading(level, in: textView) }
    func toggleBulletList() { guard let textView else { return }; coordinator?.toggleList(numbered: false, in: textView) }
    func toggleNumberedList() { guard let textView else { return }; coordinator?.toggleList(numbered: true, in: textView) }
    func requestLink() { guard let textView else { return }; coordinator?.requestLink(in: textView) }
    func applyLink(_ insertion: LinkInsertion) { guard let textView else { return }; coordinator?.applyLink(insertion, to: textView) }
}

private extension NSAttributedString.Key {
    static let neatelleBold = NSAttributedString.Key("NeatelleBold")
    static let neatelleItalic = NSAttributedString.Key("NeatelleItalic")
    static let neatelleUnderline = NSAttributedString.Key("NeatelleUnderline")
    static let neatelleStrike = NSAttributedString.Key("NeatelleStrike")
    static let neatelleInlineCode = NSAttributedString.Key("NeatelleInlineCode")
    static let neatelleHeading = NSAttributedString.Key("NeatelleHeading")
    static let neatelleCodeLanguage = NSAttributedString.Key("NeatelleCodeLanguage")
}

private struct CoreMarkdownSpan: Equatable {
    let start: Int
    let length: Int
    let kind: String
    var value: String = ""
}

/// Adapts C++ document spans to AppKit's attributed-text presentation.
/// Markdown parsing, serialization, and syntax classification are handled by NeatelleCore.
private enum MarkdownPresentationAdapter {
    static func makeURL(from raw: String) -> URL? {
        let str = String(NeatelleCore.normalizedURL(std.string(raw)))
        guard !str.isEmpty else { return nil }
        if let url = URL(string: str) { return url }
        if let encoded = str.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            return URL(string: encoded)
        }
        return nil
    }

    static func parse(_ markdown: String) -> NSMutableAttributedString {
        let parsed = NeatelleCore.parseMarkdownDoc(std.string(markdown))
        return attributedText(for: parsed)
    }

    static func attributedText(for parsed: NeatelleCore.ParsedMarkdown) -> NSMutableAttributedString {
        let output = NSMutableAttributedString(string: String(parsed.text))
        var codeSpans: [CoreMarkdownSpan] = []
        for cppSpan in parsed.spans {
            let span = CoreMarkdownSpan(
                start: Int(cppSpan.start),
                length: Int(cppSpan.length),
                kind: String(cppSpan.kind),
                value: String(cppSpan.value)
            )
            let range = NSRange(location: span.start, length: span.length)
            guard range.location >= 0, NSMaxRange(range) <= output.length else { continue }
            switch span.kind {
            case "bold": output.addAttribute(.neatelleBold, value: true, range: range)
            case "italic": output.addAttribute(.neatelleItalic, value: true, range: range)
            case "underline": output.addAttribute(.neatelleUnderline, value: true, range: range)
            case "strike": output.addAttribute(.neatelleStrike, value: true, range: range)
            case "inlineCode": output.addAttribute(.neatelleInlineCode, value: true, range: range)
            case "h1": output.addAttribute(.neatelleHeading, value: 1, range: range)
            case "h2": output.addAttribute(.neatelleHeading, value: 2, range: range)
            case "h3": output.addAttribute(.neatelleHeading, value: 3, range: range)
            case "code": codeSpans.append(span)
            case "link":
                if let url = makeURL(from: span.value) {
                    output.addAttribute(.link, value: url, range: range)
                }
            default: break
            }
        }
        for span in codeSpans.sorted(by: { $0.start > $1.start }) {
            let range = NSRange(location: span.start, length: span.length)
            guard range.location >= 0, NSMaxRange(range) <= output.length else { continue }
            var rawCode = (output.string as NSString).substring(with: range)
            if rawCode.hasSuffix("\n") {
                rawCode.removeLast()
            }
            let attachment = CodeBlockAttachment(code: rawCode, language: span.value)
            output.replaceCharacters(in: range, with: NSAttributedString(attachment: attachment))
        }
        if output.length > 0,
           output.attribute(.attachment, at: output.length - 1, effectiveRange: nil) is CodeBlockAttachment {
            output.append(NSAttributedString(string: "\n"))
        }
        return output
    }

    static func spans(from text: NSAttributedString) -> [CoreMarkdownSpan] {
        guard text.length > 0 else { return [] }
        var spans: [CoreMarkdownSpan] = []
        let fullRange = NSRange(location: 0, length: text.length)
        let boolKeys: [(NSAttributedString.Key, String)] = [
            (.neatelleBold, "bold"),
            (.neatelleItalic, "italic"),
            (.neatelleUnderline, "underline"),
            (.neatelleStrike, "strike"),
            (.neatelleInlineCode, "inlineCode")
        ]
        for (key, kind) in boolKeys {
            text.enumerateAttribute(key, in: fullRange) { value, range, _ in
                guard (value as? Bool) == true, range.length > 0 else { return }
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: kind, value: ""))
            }
        }
        text.enumerateAttribute(.neatelleHeading, in: fullRange) { value, range, _ in
            guard let level = value as? Int, (1...3).contains(level), range.length > 0 else { return }
            spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "h\(level)", value: ""))
        }
        text.enumerateAttribute(.neatelleCodeLanguage, in: fullRange) { value, range, _ in
            guard let value, range.length > 0 else { return }
            let lang = value as? String ?? "text"
            spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "code", value: lang))
        }
        spans += linkSpans(from: text)
        return spans.sorted { $0.start == $1.start ? $0.kind < $1.kind : $0.start < $1.start }
    }

    static func linkSpans(from text: NSAttributedString) -> [CoreMarkdownSpan] {
        var spans: [CoreMarkdownSpan] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value, range.length > 0 else { return }
            let dest = (value as? URL)?.absoluteString ?? String(describing: value)
            spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "link", value: dest))
        }
        return spans
    }

    static func toCppSpans(_ spans: [CoreMarkdownSpan]) -> NeatelleCore.SpanVector {
        var vector = NeatelleCore.SpanVector()
        for span in spans {
            vector.push_back(NeatelleCore.Span(
                start: Int64(span.start),
                length: Int64(span.length),
                kind: std.string(span.kind),
                value: std.string(span.value)
            ))
        }
        return vector
    }

    static func fromCppSpans(_ vector: NeatelleCore.SpanVector) -> [CoreMarkdownSpan] {
        vector.map {
            CoreMarkdownSpan(start: Int($0.start), length: Int($0.length), kind: String($0.kind), value: String($0.value))
        }
    }

    static func serialize(_ text: NSAttributedString) -> String {
        guard text.length > 0 else { return "" }
        var hasCodeAttachment = false
        let fullRange = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.attachment, in: fullRange) { value, _, stop in
            if value is CodeBlockAttachment {
                hasCodeAttachment = true
                stop.pointee = true
            }
        }
        if !hasCodeAttachment {
            let cppSpans = toCppSpans(spans(from: text))
            return String(NeatelleCore.serializeMarkdownDoc(std.string(text.string), cppSpans))
        }

        var result = ""
        var cursor = 0
        text.enumerateAttribute(.attachment, in: fullRange) { value, range, _ in
            guard let codeAttachment = value as? CodeBlockAttachment else { return }
            if range.location > cursor {
                let sub = text.attributedSubstring(from: NSRange(location: cursor, length: range.location - cursor))
                let cppSpans = toCppSpans(spans(from: sub))
                result += String(NeatelleCore.serializeMarkdownDoc(std.string(sub.string), cppSpans))
            }
            if !result.isEmpty && !result.hasSuffix("\n") {
                result += "\n"
            }
            let lang = codeAttachment.language == "text" ? "" : codeAttachment.language
            result += "```\(lang)\n\(codeAttachment.code)"
            if !codeAttachment.code.hasSuffix("\n") {
                result += "\n"
            }
            result += "```"
            cursor = NSMaxRange(range)
        }
        if cursor < text.length {
            let sub = text.attributedSubstring(from: NSRange(location: cursor, length: text.length - cursor))
            let cppSpans = toCppSpans(spans(from: sub))
            let tail = String(NeatelleCore.serializeMarkdownDoc(std.string(sub.string), cppSpans))
            if !tail.isEmpty && !tail.hasPrefix("\n") && !result.hasSuffix("\n") {
                result += "\n"
            }
            result += tail
        }
        return result
    }
}

final class EditorScrollView: NSScrollView {
    var editorMaxWidth: CGFloat = 760 {
        didSet {
            if abs(oldValue - editorMaxWidth) > 0.5 {
                captureScrollOriginForPendingLayout()
                needsLayout = true
            }
        }
    }

    var verticalInset: CGFloat = 104 {
        didSet {
            if abs(oldValue - verticalInset) > 0.5 {
                captureScrollOriginForPendingLayout()
                needsLayout = true
            }
        }
    }

    private var lastLayoutBoundsWidth: CGFloat = -1
    private var lastAppliedMaxWidth: CGFloat = -1
    private var lastAppliedVerticalInset: CGFloat = -1
    private var isSuppressingAutoScroll = false
    private var pendingScrollOrigin: NSPoint?

    /// NSTextView reveals its insertion point as soon as its width changes, which
    /// can move the clip view before `layout()` runs. Capture the pre-resize
    /// origin in `setFrameSize` so layout can restore the user's actual position.
    private func captureScrollOriginForPendingLayout() {
        guard pendingScrollOrigin == nil else { return }
        pendingScrollOrigin = contentView.bounds.origin
    }

    override func setFrameSize(_ newSize: NSSize) {
        if abs(newSize.width - frame.width) > 0.5 {
            captureScrollOriginForPendingLayout()
        }
        super.setFrameSize(newSize)
    }

    override func scroll(_ clipView: NSClipView, to point: NSPoint) {
        if isSuppressingAutoScroll {
            return
        }
        super.scroll(clipView, to: point)
    }

    override func layout() {
        NeatelleLogger.trackRate("EditorScrollView.layout", category: "Layout", threshold: 150)
        guard let textView = documentView as? NSTextView else {
            super.layout()
            return
        }
        let width = bounds.width
        let needsResizeUpdate = width > 0 && (
            abs(width - lastLayoutBoundsWidth) > 0.5
            || abs(editorMaxWidth - lastAppliedMaxWidth) > 0.5
            || abs(verticalInset - lastAppliedVerticalInset) > 0.5
        )
        guard needsResizeUpdate else {
            super.layout()
            return
        }

        let clipView = contentView
        let savedOrigin = pendingScrollOrigin ?? clipView.bounds.origin
        let markdownTextView = textView as? MarkdownTextView
        isSuppressingAutoScroll = true
        markdownTextView?.isSuppressingAutoScroll = true
        defer {
            isSuppressingAutoScroll = false
            markdownTextView?.isSuppressingAutoScroll = false
        }

        super.layout()

        lastLayoutBoundsWidth = width
        lastAppliedMaxWidth = editorMaxWidth
        lastAppliedVerticalInset = verticalInset

        let targetWidth = min(max(0, width - 96), editorMaxWidth)
        let horizontalInset = max(48, (width - targetWidth) / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if abs(textView.textContainerInset.width - horizontalInset) > 0.5
            || abs(textView.textContainerInset.height - verticalInset) > 0.5 {
            textView.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)
            markdownTextView?.syncCodeBlockViews()
        }
        let maxY = max(0, textView.bounds.height - clipView.bounds.height)
        let clampedY = savedOrigin.y <= 1 ? 0 : min(savedOrigin.y, maxY)
        clipView.setBoundsOrigin(NSPoint(x: savedOrigin.x, y: clampedY))
        reflectScrolledClipView(clipView)
        pendingScrollOrigin = nil
        CATransaction.commit()
    }
}

final class EditorScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Keep the overlay slot completely transparent.
    }

    override func drawKnob() {
        let knobRect = rect(for: .knob)
        guard knobRect.width > 0, knobRect.height > 0 else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = min(knobRect.width, knobRect.height) / 2
        let path = NSBezierPath(roundedRect: knobRect, xRadius: radius, yRadius: radius)
        let color: NSColor = isDark
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor.black.withAlphaComponent(0.24)
        color.setFill()
        path.fill()
    }
}

struct EditorTextView: NSViewRepresentable {
    @Binding var text: String
    let noteId: String
    let preferences: WritingPreferences
    let noteFontSize: Double
    let isDark: Bool
    var topContentInset: CGFloat = 104
    var topSafeZoneHeight: CGFloat = 58
    var bottomContentInset: CGFloat = 56
    var isEditorHidden: Bool = false
    @Binding var linkRequest: LinkRequest?
    let undoManager: UndoManager
    let commandRelay: EditorCommandRelay
    let onSelectNote: (String) -> Void
    let toggleNotes: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> EditorScrollView {
        let scrollView = EditorScrollView()
        scrollView.editorMaxWidth = CGFloat(preferences.editorMaxWidth)
        scrollView.verticalInset = topContentInset
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller = EditorScroller()
        scrollView.borderType = .noBorder
        scrollView.appearance = isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        scrollView.backgroundColor = isDark ? .black : .white

        let textView = MarkdownTextView(frame: .zero)
        textView.sharedUndoManager = undoManager
        textView.topSafeZoneHeight = topSafeZoneHeight
        textView.isRichText = true
        // Custom snapshot undo (registered on the shared manager) is the sole
        // mechanism; automatic text undo registrations on that app-lifetime
        // manager can outlive this text view and crash when popped.
        textView.allowsUndo = false
        textView.importsGraphics = false
        textView.usesFontPanel = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        if #available(macOS 14.0, *) {
            textView.inlinePredictionType = .no
        }
        if #available(macOS 15.0, *) {
            textView.writingToolsBehavior = .none
        }
        textView.drawsBackground = true
        textView.backgroundColor = isDark ? .black : .white
        textView.insertionPointColor = isDark
            ? NSColor(calibratedWhite: 0.82, alpha: 1)
            : NSColor(calibratedWhite: 0.14, alpha: 1)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.layoutManager?.backgroundLayoutEnabled = false
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.displaysLinkToolTips = false
        textView.isIncrementalSearchingEnabled = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Document text")

        let coordinator = context.coordinator
        commandRelay.coordinator = coordinator
        commandRelay.textView = textView

        textView.toggleSpanAction = { [weak coordinator, weak textView] kind in
            guard let textView else { return }
            coordinator?.toggleSpan(kind, in: textView)
        }
        textView.setHeadingAction = { [weak coordinator, weak textView] level in
            guard let textView else { return }
            coordinator?.setHeading(level, in: textView)
        }
        textView.toggleListAction = { [weak coordinator, weak textView] numbered in
            guard let textView else { return }
            coordinator?.toggleList(numbered: numbered, in: textView)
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
        coordinator.loadMarkdown(text, into: textView, noteId: noteId)
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            if window.firstResponder == nil || window.firstResponder === window {
                window.makeFirstResponder(textView)
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: EditorScrollView, context: Context) {
        NeatelleLogger.trackRate("EditorTextView.updateNSView", category: "Editor")
        guard let textView = scrollView.documentView as? MarkdownTextView else { return }
        context.coordinator.parent = self
        commandRelay.coordinator = context.coordinator
        commandRelay.textView = textView
        textView.sharedUndoManager = undoManager
        textView.topSafeZoneHeight = topSafeZoneHeight
        scrollView.editorMaxWidth = CGFloat(preferences.editorMaxWidth)
        scrollView.verticalInset = topContentInset

        let targetAppearance = isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        if scrollView.appearance != targetAppearance {
            scrollView.appearance = targetAppearance
        }

        if scrollView.isHidden != isEditorHidden || textView.isHidden != isEditorHidden {
            scrollView.isHidden = isEditorHidden
            textView.isHidden = isEditorHidden
            if isEditorHidden {
                if let window = textView.window, window.firstResponder === textView {
                    window.makeFirstResponder(nil)
                }
                textView.window?.invalidateCursorRects(for: textView)
                NSCursor.arrow.set()
            } else {
                textView.window?.invalidateCursorRects(for: textView)
            }
        }

        if context.coordinator.currentNoteId != noteId || context.coordinator.lastSerializedMarkdown != text {
            context.coordinator.loadMarkdown(text, into: textView, noteId: noteId)
        } else if context.coordinator.lastPreferences != preferences || context.coordinator.lastNoteFontSize != noteFontSize || context.coordinator.lastIsDark != isDark {
            context.coordinator.attachCodeBlockDelegates(in: textView)
            context.coordinator.applyVisualStyles(to: textView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditorTextView
        var currentNoteId: String = ""
        var lastSerializedMarkdown: String?
        var lastPreferences: WritingPreferences?
        var lastNoteFontSize: Double?
        var lastIsDark: Bool?

        private var effectiveFontSize: CGFloat {
            CGFloat(parent.noteFontSize > 0 ? parent.noteFontSize : parent.preferences.fontSize)
        }
        private var applyingMarkdown = false
        private var pendingUserUndoRegistration = false
        private var pendingLinkSpansAfterEdit: [CoreMarkdownSpan]?
        private var pastedLinkSpans: [CoreMarkdownSpan] = []
        private var pendingTypingAttributes: [NSAttributedString.Key: Any]?
        fileprivate var needsFullStylePass = false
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

        fileprivate func loadMarkdown(_ markdown: String, into textView: MarkdownTextView, noteId: String) {
            applyingMarkdown = true
            undoCoalesceMode = .none
            pendingUserUndoRegistration = false
            pendingLinkSpansAfterEdit = nil
            pendingTypingAttributes = nil
            currentNoteId = noteId
            let parsed = MarkdownPresentationAdapter.parse(markdown)
            let undoManager = textView.undoManager
            undoManager?.disableUndoRegistration()
            textView.textStorage?.setAttributedString(parsed)
            attachCodeBlockDelegates(in: textView)
            textView.setSelectedRange(NSRange(location: parsed.length, length: 0))
            undoManager?.enableUndoRegistration()
            lastSerializedMarkdown = markdown
            applyVisualStyles(to: textView)
            applyingMarkdown = false
        }

        fileprivate func attachCodeBlockDelegates(in textView: MarkdownTextView) {
            let wrapLines = parent.preferences.codeWordWrap
            if let storage = textView.textStorage, storage.length > 0 {
                let fullRange = NSRange(location: 0, length: storage.length)
                storage.enumerateAttribute(.attachment, in: fullRange) { value, _, _ in
                    guard let attachment = value as? CodeBlockAttachment else { return }
                    attachment.hostTextView = textView
                    attachment.coordinator = self
                    if attachment.wrapLines != wrapLines {
                        attachment.wrapLines = wrapLines
                        attachment.activeView?.updateWrapMode()
                    }
                }
            }
            textView.syncCodeBlockViews()
        }

        func codeBlockDidChange(_ attachment: CodeBlockAttachment) {
            guard let textView = attachment.hostTextView else { return }
            publishDocument(from: textView)
        }

        func invalidateAttachmentLayout(for attachment: CodeBlockAttachment) {
            guard let textView = attachment.hostTextView,
                  let storage = textView.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: fullRange) { value, range, stop in
                guard let found = value as? CodeBlockAttachment, found === attachment else { return }
                // Invalidate only this block's range; boundingRect in syncCodeBlockViews
                // re-lays out just what it needs instead of the whole document.
                textView.layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                textView.needsLayout = true
                textView.syncCodeBlockViews()
                stop.pointee = true
            }
        }

        func exitCodeBlock(_ attachment: CodeBlockAttachment, direction: Int) {
            guard let textView = attachment.hostTextView,
                  let storage = textView.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: fullRange) { value, range, stop in
                guard let found = value as? CodeBlockAttachment, found === attachment else { return }
                let targetLoc = direction < 0
                    ? range.location
                    : min(storage.length, NSMaxRange(range) + (NSMaxRange(range) < storage.length ? 1 : 0))
                textView.window?.makeFirstResponder(textView)
                textView.setSelectedRange(NSRange(location: targetLoc, length: 0))
                textView.scrollRangeToVisible(NSRange(location: targetLoc, length: 0))
                stop.pointee = true
            }
        }

        private func checkAndInsertSlashCode(in textView: MarkdownTextView) -> Bool {
            guard let storage = textView.textStorage else { return false }
            let selection = textView.selectedRange()
            guard selection.length == 0, selection.location >= 5 else { return false }
            let nsString = storage.string as NSString
            let probeRange = NSRange(location: selection.location - 5, length: 5)
            guard nsString.substring(with: probeRange) == "/code" else { return false }
            if probeRange.location > 0 {
                let prevChar = nsString.character(at: probeRange.location - 1)
                let isBoundary = prevChar == 10 || prevChar == 13 || prevChar == 32 || prevChar == 9 || prevChar == 0xFFFC
                guard isBoundary else { return false }
            }
            if selection.location < nsString.length {
                let nextChar = nsString.character(at: selection.location)
                if let scalar = UnicodeScalar(nextChar), CharacterSet.alphanumerics.contains(scalar) {
                    return false
                }
            }

            prepareProgrammaticUndo(in: textView, actionName: "Code Block")
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true

            let attachment = CodeBlockAttachment(code: "", language: "text", wrapLines: parent.preferences.codeWordWrap)
            attachment.hostTextView = textView
            attachment.coordinator = self

            let replacement = NSMutableAttributedString()
            if probeRange.location > 0 {
                let prevChar = nsString.character(at: probeRange.location - 1)
                if prevChar != 10 && prevChar != 13 {
                    replacement.append(NSAttributedString(string: "\n"))
                }
            }
            replacement.append(NSAttributedString(attachment: attachment))
            let afterRangeEnd = NSMaxRange(probeRange)
            if afterRangeEnd == nsString.length {
                replacement.append(NSAttributedString(string: "\n"))
            } else {
                let nextChar = nsString.character(at: afterRangeEnd)
                if nextChar != 10 && nextChar != 13 {
                    replacement.append(NSAttributedString(string: "\n"))
                }
            }

            storage.replaceCharacters(in: probeRange, with: replacement)
            let cursorAfter = min(storage.length, probeRange.location + replacement.length)
            textView.setSelectedRange(NSRange(location: cursorAfter, length: 0))
            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false

            DispatchQueue.main.async { [weak attachment] in
                attachment?.activeView?.focusEditor()
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            NeatelleLogger.trackRate("Coordinator.textDidChange", category: "Editor")
            defer {
                if pendingUserUndoRegistration {
                    (notification.object as? NSTextView)?.undoManager?.enableUndoRegistration()
                    pendingUserUndoRegistration = false
                }
            }
            guard !applyingMarkdown,
                  let textView = notification.object as? MarkdownTextView,
                  let storage = textView.textStorage else { return }

            if let linkSpans = pendingLinkSpansAfterEdit {
                // Rebuild link ranges from pre-edit boundaries before serializing so
                // NSTextView cannot accidentally extend a link onto adjacent text,
                // while preserving any links introduced by rich-text paste.
                var expectedLinks: [(range: NSRange, url: URL)] = []
                for span in linkSpans + pastedLinkSpans where span.kind == "link" && span.length > 0 {
                    let range = NSRange(location: span.start, length: span.length)
                    guard range.location >= 0, NSMaxRange(range) <= storage.length,
                          let url = MarkdownPresentationAdapter.makeURL(from: span.value) else { continue }
                    expectedLinks.append((range, url))
                }
                // Rewriting links marks the whole note edited and forces a full
                // relayout, so skip it for the usual keystroke that keeps them.
                if !hasExactLinks(expectedLinks, in: storage) {
                    applyingMarkdown = true
                    // One edit transaction: per-call edits re-ran layout and
                    // scrolling once per link.
                    storage.beginEditing()
                    if storage.length > 0 {
                        storage.removeAttribute(.link, range: NSRange(location: 0, length: storage.length))
                    }
                    for link in expectedLinks {
                        storage.addAttribute(.link, value: link.url, range: link.range)
                    }
                    storage.endEditing()
                    applyingMarkdown = false
                }
            }
            pendingLinkSpansAfterEdit = nil
            pastedLinkSpans = []

            pendingTypingAttributes = nil

            if checkAndInsertSlashCode(in: textView) {
                return
            }

            // Serialize existing attributed storage first so existing links/formatting
            // are preserved when live markdown syntax is parsed.
            let serialized = MarkdownPresentationAdapter.serialize(storage)
            let reparsed = MarkdownPresentationAdapter.parse(serialized)

            let didReparseText = reparsed.string != storage.string
            if didReparseText {
                applyingMarkdown = true
                var existingAttachments: [CodeBlockAttachment] = []
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                    if let att = value as? CodeBlockAttachment { existingAttachments.append(att) }
                }
                var newAttachmentRanges: [(NSRange, CodeBlockAttachment)] = []
                reparsed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: reparsed.length)) { value, range, _ in
                    if let att = value as? CodeBlockAttachment { newAttachmentRanges.append((range, att)) }
                }
                if existingAttachments.count == newAttachmentRanges.count {
                    for (index, (range, newAtt)) in newAttachmentRanges.enumerated() {
                        let oldAtt = existingAttachments[index]
                        if oldAtt.code == newAtt.code && oldAtt.language == newAtt.language {
                            reparsed.addAttribute(.attachment, value: oldAtt, range: range)
                        }
                    }
                }

                let oldSelection = textView.selectedRange()
                let safeStart = min(max(oldSelection.location, 0), storage.length)
                let safeEnd = min(max(NSMaxRange(oldSelection), safeStart), storage.length)

                let prefixAttributed = storage.attributedSubstring(from: NSRange(location: 0, length: safeStart))
                let mappedStart = MarkdownPresentationAdapter.parse(
                    MarkdownPresentationAdapter.serialize(prefixAttributed)
                ).length

                let endPrefixAttributed = storage.attributedSubstring(from: NSRange(location: 0, length: safeEnd))
                let mappedEnd = MarkdownPresentationAdapter.parse(
                    MarkdownPresentationAdapter.serialize(endPrefixAttributed)
                ).length

                storage.setAttributedString(reparsed)
                attachCodeBlockDelegates(in: textView)
                let start = min(mappedStart, reparsed.length)
                let end = min(max(mappedEnd, start), reparsed.length)
                textView.setSelectedRange(NSRange(location: start, length: end - start))
                applyingMarkdown = false
            }

            // `serialized` is already the canonical document value used for the
            // live-markdown parse above. Re-serializing here repeats a full
            // document walk and C++ conversion for every keystroke.
            publishDocument(from: textView, markdown: serialized)
            let styleScope: NSRange? = (didReparseText || needsFullStylePass)
                ? nil
                : (storage.string as NSString).paragraphRange(for: textView.selectedRange())
            needsFullStylePass = false
            applyVisualStyles(to: textView, scope: styleScope)
            textView.scrollRangeToVisible(textView.selectedRange())
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            if !applyingMarkdown && !pendingUserUndoRegistration {
                undoCoalesceMode = .none
                pendingTypingAttributes = nil
            }
            guard !applyingMarkdown,
                  let textView = notification.object as? MarkdownTextView,
                  let storage = textView.textStorage else { return }
            let selection = textView.selectedRange()
            guard selection.length == 0, selection.location > 0 else { return }
            let previousIndex = selection.location - 1
            let isAfterCodeBlock = storage.attribute(.attachment, at: previousIndex, effectiveRange: nil) is CodeBlockAttachment
            let isAfterCodeBlockNewline = previousIndex > 0
                && (storage.string as NSString).character(at: previousIndex) == 10
                && storage.attribute(.attachment, at: previousIndex - 1, effectiveRange: nil) is CodeBlockAttachment
            guard isAfterCodeBlock || isAfterCodeBlockNewline else { return }

            // AppKit otherwise carries the attachment's compact code font into
            // the empty body paragraph immediately after the block, shrinking
            // the insertion caret (and the next text typed there).
            let fontSize = effectiveFontSize
            let font = NSFont(name: parent.preferences.fontFamily, size: fontSize)
                ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = CGFloat(parent.preferences.lineSpacing)
            paragraphStyle.paragraphSpacing = CGFloat(parent.preferences.paragraphSpacing)
            switch parent.preferences.textAlignment {
            case "center": paragraphStyle.alignment = .center
            case "right": paragraphStyle.alignment = .right
            case "justified": paragraphStyle.alignment = .justified
            default: paragraphStyle.alignment = .left
            }
            textView.typingAttributes = [
                .font: font,
                .foregroundColor: editorInkColor(),
                .paragraphStyle: paragraphStyle
            ]
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                return handleSmartListNewline(in: textView)
            }
            return false
        }

        private func handleSmartListNewline(in textView: NSTextView) -> Bool {
            guard let storage = textView.textStorage else { return false }
            let selection = textView.selectedRange()
            guard selection.length == 0 else { return false }
            let nsString = storage.string as NSString
            let lineRange = nsString.lineRange(for: selection)
            let line = nsString.substring(with: lineRange)
            let lineWithoutNewline = line.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")

            // Only continue list if cursor is at the end of the line content
            let lineContentEnd = lineRange.location + (lineWithoutNewline as NSString).length
            guard selection.location == lineContentEnd else { return false }

            if lineWithoutNewline == "- " || lineWithoutNewline == "* " {
                textView.insertText("", replacementRange: NSRange(location: lineRange.location, length: (lineWithoutNewline as NSString).length))
                return true
            }
            if let regex = try? NSRegularExpression(pattern: #"^(\d+)\.\s$"#),
               regex.firstMatch(in: lineWithoutNewline, range: NSRange(location: 0, length: (lineWithoutNewline as NSString).length)) != nil {
                textView.insertText("", replacementRange: NSRange(location: lineRange.location, length: (lineWithoutNewline as NSString).length))
                return true
            }
            if lineWithoutNewline.hasPrefix("- ") {
                textView.insertText("\n- ", replacementRange: selection)
                return true
            }
            if lineWithoutNewline.hasPrefix("* ") {
                textView.insertText("\n* ", replacementRange: selection)
                return true
            }
            if let regex = try? NSRegularExpression(pattern: #"^(\d+)\.\s.+$"#),
               let match = regex.firstMatch(in: lineWithoutNewline, range: NSRange(location: 0, length: (lineWithoutNewline as NSString).length)),
               let numRange = Range(match.range(at: 1), in: lineWithoutNewline),
               let num = Int(lineWithoutNewline[numRange]) {
                textView.insertText("\n\(num + 1). ", replacementRange: selection)
                return true
            }
            return false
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
            pendingLinkSpansAfterEdit = MarkdownPresentationAdapter.linkSpans(from: storage).flatMap { span -> [CoreMarkdownSpan] in
                let spanStart = span.start
                let spanEnd = span.start + span.length
                if spanEnd <= changeStart { return [span] }
                if spanStart >= changeEnd {
                    return [CoreMarkdownSpan(start: spanStart + delta, length: span.length,
                                             kind: span.kind, value: span.value)]
                }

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
            if affectedCharRange.length > 0 || replacementLength > 1 || (replacementString?.contains(where: { $0 == "\n" || $0 == "\r" }) == true) {
                needsFullStylePass = true
            }
            registerUserEditUndo(for: textView, affectedCharRange: affectedCharRange,
                                 replacementString: replacementString)
            return true
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let destination = (link as? URL)?.absoluteString ?? (link as? String)
            guard let destination, let url = MarkdownPresentationAdapter.makeURL(from: destination) else { return false }
            NSWorkspace.shared.open(url)
            return true
        }

        private func attributeKey(for kind: String) -> NSAttributedString.Key? {
            switch kind {
            case "bold": return .neatelleBold
            case "italic": return .neatelleItalic
            case "underline": return .neatelleUnderline
            case "strike": return .neatelleStrike
            case "inlineCode": return .neatelleInlineCode
            default: return nil
            }
        }

        func toggleSpan(_ kind: String, in textView: NSTextView) {
            guard let attrKey = attributeKey(for: kind), let storage = textView.textStorage else { return }
            let selection = textView.selectedRange()
            let target: NSRange
            if selection.length > 0 {
                target = selection
            } else {
                let word = NeatelleCore.wordRange(std.string(textView.string), Int64(selection.location))
                target = NSRange(location: Int(word.start), length: Int(word.length))
            }

            guard target.length > 0 else {
                // Toggle typing attribute when cursor is not inside a word
                let current = (textView.typingAttributes[attrKey] as? Bool) ?? false
                var next = textView.typingAttributes
                next[attrKey] = !current ? true : nil
                switch kind {
                case "underline":
                    next[.underlineStyle] = !current ? NSUnderlineStyle.single.rawValue : nil
                case "strike":
                    next[.strikethroughStyle] = !current ? NSUnderlineStyle.single.rawValue : nil
                case "inlineCode":
                    next[.backgroundColor] = !current ? inlineCodeBackgroundColor() : nil
                default: break
                }
                let fontSize = effectiveFontSize
                let baseFont = NSFont(name: parent.preferences.fontFamily, size: fontSize)
                    ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
                next[.font] = fontFor(
                    baseFont: baseFont,
                    baseFontSize: fontSize,
                    heading: (next[.neatelleHeading] as? Int) ?? 0,
                    bold: (next[.neatelleBold] as? Bool) ?? false,
                    italic: (next[.neatelleItalic] as? Bool) ?? false,
                    inlineCode: (next[.neatelleInlineCode] as? Bool) ?? false
                )
                pendingTypingAttributes = next
                textView.typingAttributes = next
                return
            }

            let currentSpans = MarkdownPresentationAdapter.toCppSpans(MarkdownPresentationAdapter.spans(from: storage))
            let updatedSpans = MarkdownPresentationAdapter.fromCppSpans(
                NeatelleCore.toggleSpanList(currentSpans, Int64(target.location), Int64(target.length), std.string(kind))
            )

            prepareProgrammaticUndo(in: textView, actionName: kind.capitalized)
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true
            storage.beginEditing()
            storage.removeAttribute(attrKey, range: NSRange(location: 0, length: storage.length))
            for span in updatedSpans where span.kind == kind {
                let range = NSRange(location: span.start, length: span.length)
                if range.location >= 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(attrKey, value: true, range: range)
                }
            }
            storage.endEditing()
            textView.setSelectedRange(target)
            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false
        }

        func setHeading(_ level: Int, in textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let nsString = storage.string as NSString
            let selection = textView.selectedRange()
            let safeLoc = min(max(selection.location, 0), nsString.length)
            let safeLen = min(max(selection.length, 0), nsString.length - safeLoc)
            let lineRange = nsString.lineRange(for: NSRange(location: safeLoc, length: safeLen))

            var contentLength = lineRange.length
            while contentLength > 0 {
                let ch = nsString.character(at: lineRange.location + contentLength - 1)
                if ch == 10 || ch == 13 { contentLength -= 1 } else { break }
            }
            let target = NSRange(location: lineRange.location, length: contentLength)
            guard target.length > 0 else { return }

            prepareProgrammaticUndo(in: textView, actionName: level == 0 ? "Body" : "Heading \(level)")
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true

            if level == 0 {
                storage.removeAttribute(.neatelleHeading, range: target)
            } else {
                let currentSpans = MarkdownPresentationAdapter.toCppSpans(MarkdownPresentationAdapter.spans(from: storage))
                let kind = "h\(level)"
                let updatedSpans = MarkdownPresentationAdapter.fromCppSpans(
                    NeatelleCore.toggleSpanList(currentSpans, Int64(target.location), Int64(target.length), std.string(kind))
                )
                storage.beginEditing()
                storage.removeAttribute(.neatelleHeading, range: NSRange(location: 0, length: storage.length))
                for span in updatedSpans where span.kind == "h1" || span.kind == "h2" || span.kind == "h3" {
                    let lvl = Int(String(span.kind.dropFirst())) ?? 1
                    let range = NSRange(location: span.start, length: span.length)
                    if range.location >= 0, NSMaxRange(range) <= storage.length {
                        storage.addAttribute(.neatelleHeading, value: lvl, range: range)
                    }
                }
                storage.endEditing()
            }

            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false
        }

        func toggleList(numbered: Bool, in textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let nsString = storage.string as NSString
            let selection = textView.selectedRange()
            let safeLoc = min(max(selection.location, 0), nsString.length)
            let safeLen = min(max(selection.length, 0), nsString.length - safeLoc)
            let lineRange = nsString.lineRange(for: NSRange(location: safeLoc, length: safeLen))

            let blockText = nsString.substring(with: lineRange)
            let hasTrailingNewline = blockText.hasSuffix("\n")
            var lineInfos: [(start: Int, text: String)] = []
            var cursorOffset = lineRange.location
            var lines = blockText.components(separatedBy: "\n")
            if hasTrailingNewline && lines.last == "" {
                lines.removeLast()
            }
            if lines.isEmpty { lines = [""] }
            for line in lines {
                lineInfos.append((start: cursorOffset, text: line))
                cursorOffset += (line as NSString).length + 1
            }

            let bulletRegex = try? NSRegularExpression(pattern: #"^([-*])\s+"#)
            let numberRegex = try? NSRegularExpression(pattern: #"^\d+\.\s+"#)

            let allAlreadyTarget = lineInfos.allSatisfy { info in
                let full = NSRange(location: 0, length: (info.text as NSString).length)
                if numbered {
                    return numberRegex?.firstMatch(in: info.text, range: full) != nil
                } else {
                    return bulletRegex?.firstMatch(in: info.text, range: full) != nil
                }
            }

            prepareProgrammaticUndo(in: textView, actionName: numbered ? "Numbered List" : "Bulleted List")
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true
            storage.beginEditing()

            let inlineKeys: [NSAttributedString.Key] = [
                .neatelleBold, .neatelleItalic, .neatelleUnderline,
                .neatelleStrike, .neatelleInlineCode, .link
            ]
            var cursorDelta = 0
            for (index, info) in lineInfos.enumerated().reversed() {
                let nsLine = info.text as NSString
                let full = NSRange(location: 0, length: nsLine.length)
                var existingPrefixLen = 0
                if let bulletRegex, let match = bulletRegex.firstMatch(in: info.text, range: full) {
                    existingPrefixLen = match.range.length
                } else if let numberRegex, let match = numberRegex.firstMatch(in: info.text, range: full) {
                    existingPrefixLen = match.range.length
                }

                let newPrefix = allAlreadyTarget ? "" : (numbered ? "\(index + 1). " : "- ")
                let prefixRange = NSRange(location: info.start, length: existingPrefixLen)
                storage.replaceCharacters(in: prefixRange, with: newPrefix)
                let newPrefixLen = (newPrefix as NSString).length
                if newPrefixLen > 0 {
                    let insertedRange = NSRange(location: info.start, length: newPrefixLen)
                    for key in inlineKeys {
                        storage.removeAttribute(key, range: insertedRange)
                    }
                }
                if info.start <= safeLoc {
                    cursorDelta += newPrefixLen - existingPrefixLen
                }
            }

            storage.endEditing()
            let newCursor = min(max(safeLoc + cursorDelta, lineRange.location), storage.length)
            textView.setSelectedRange(NSRange(location: newCursor, length: 0))

            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false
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
            NeatelleLogger.log(.info, category: "Links", "applyLink remove=\(insertion.removeLink) loc=\(insertion.location) len=\(insertion.length) dest=\(insertion.destination)")
            guard let storage = textView.textStorage else { return }
            let start = min(max(insertion.location, 0), storage.length)
            let length = min(max(insertion.length, 0), storage.length - start)

            prepareProgrammaticUndo(in: textView, actionName: insertion.removeLink ? "Remove Link" : "Insert Link")
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true
            storage.beginEditing()
            if insertion.removeLink {
                let targetRange = NSRange(location: start, length: length)
                if targetRange.length > 0 {
                    storage.removeAttribute(.link, range: targetRange)
                }
                storage.endEditing()
                textView.setSelectedRange(targetRange)
            } else if let url = MarkdownPresentationAdapter.makeURL(from: insertion.destination) {
                if length == 0 {
                    let label = insertion.selectedText.isEmpty ? "link text" : insertion.selectedText
                    storage.replaceCharacters(in: NSRange(location: start, length: 0), with: label)
                    let insertedLength = (label as NSString).length
                    let linkRange = NSRange(location: start, length: insertedLength)
                    storage.addAttribute(.link, value: url, range: linkRange)
                    storage.endEditing()
                    textView.setSelectedRange(linkRange)
                } else {
                    let linkRange = NSRange(location: start, length: length)
                    storage.addAttribute(.link, value: url, range: linkRange)
                    storage.endEditing()
                    textView.setSelectedRange(linkRange)
                }
            } else {
                storage.endEditing()
            }
            publishDocument(from: textView)
            applyVisualStyles(to: textView)
            textView.didChangeText()
            applyingMarkdown = false
        }

        fileprivate func registerPastedLinks(from attributed: NSAttributedString, at location: Int) {
            let full = NSRange(location: 0, length: attributed.length)
            var links: [CoreMarkdownSpan] = []
            attributed.enumerateAttribute(.link, in: full) { value, range, _ in
                guard let value, range.length > 0 else { return }
                let dest = (value as? URL)?.absoluteString ?? String(describing: value)
                links.append(CoreMarkdownSpan(start: location + range.location, length: range.length,
                                              kind: "link", value: dest))
            }
            pastedLinkSpans = links
        }

        private var isDarkAppearance: Bool {
            parent.isDark
        }

        private func editorBackgroundColor() -> NSColor {
            isDarkAppearance ? .black : .white
        }

        private func editorInkColor() -> NSColor {
            isDarkAppearance
                ? NSColor(calibratedWhite: 0.82, alpha: 1)
                : NSColor(calibratedWhite: 0.14, alpha: 1)
        }

        private func inlineCodeBackgroundColor() -> NSColor {
            isDarkAppearance
                ? NSColor(calibratedWhite: 0.16, alpha: 1)
                : NSColor(calibratedWhite: 0.92, alpha: 1)
        }

        private func linkColor() -> NSColor {
            isDarkAppearance
                ? NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1)
                : NSColor(calibratedRed: 0.08, green: 0.44, blue: 0.88, alpha: 1)
        }

        func applyVisualStyles(to textView: NSTextView, scope: NSRange? = nil) {
            NeatelleLogger.trackRate("Coordinator.applyVisualStyles", category: "Editor")
            let styleSettingsChanged = lastPreferences != parent.preferences
                || lastNoteFontSize != parent.noteFontSize
                || lastIsDark != parent.isDark
            let fontSize = effectiveFontSize
            let baseFont = NSFont(name: parent.preferences.fontFamily, size: fontSize)
                ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let ink = editorInkColor()
            let background = editorBackgroundColor()
            let link = linkColor()
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = CGFloat(parent.preferences.lineSpacing)
            paragraphStyle.paragraphSpacing = CGFloat(parent.preferences.paragraphSpacing)
            switch parent.preferences.textAlignment {
            case "center": paragraphStyle.alignment = .center
            case "right": paragraphStyle.alignment = .right
            case "justified": paragraphStyle.alignment = .justified
            default: paragraphStyle.alignment = .left
            }

            if styleSettingsChanged {
                textView.backgroundColor = background
                textView.enclosingScrollView?.backgroundColor = background
                textView.insertionPointColor = ink
                textView.font = baseFont
                textView.textColor = ink
                textView.defaultParagraphStyle = paragraphStyle
                textView.linkTextAttributes = [
                    .foregroundColor: link,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .cursor: NSCursor.pointingHand
                ]
            }
            var nextTypingAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: paragraphStyle
            ]
            lastPreferences = parent.preferences
            lastNoteFontSize = parent.noteFontSize
            lastIsDark = parent.isDark

            guard let storage = textView.textStorage, storage.length > 0 else {
                textView.typingAttributes = pendingTypingAttributes ?? nextTypingAttributes
                return
            }
            let entire = NSRange(location: 0, length: storage.length)
            let targetRange = scope.map { NSIntersectionRange($0, entire) } ?? entire
            if targetRange.length > 0 {
                textView.undoManager?.disableUndoRegistration()
                storage.beginEditing()
                storage.removeAttribute(.backgroundColor, range: targetRange)
                storage.removeAttribute(.underlineStyle, range: targetRange)
                storage.removeAttribute(.strikethroughStyle, range: targetRange)
                storage.addAttributes([.font: baseFont, .foregroundColor: ink, .paragraphStyle: paragraphStyle], range: targetRange)

                applyInlineStyles(in: storage, range: targetRange, baseFont: baseFont, baseFontSize: fontSize)
                if scope == nil || storage.containsAttachments(in: targetRange) {
                    applyCodeStyles(in: storage, baseFontSize: fontSize)
                }
                storage.endEditing()
                textView.undoManager?.enableUndoRegistration()
            }
            if let pending = pendingTypingAttributes {
                textView.typingAttributes = pending
            } else {
                updateTypingAttributes(for: textView, baseFont: baseFont, ink: ink, paragraphStyle: paragraphStyle,
                                       defaults: &nextTypingAttributes)
            }
            if let markdownTextView = textView as? MarkdownTextView,
               !markdownTextView.subviews.isEmpty || storage.containsAttachments(in: entire) {
                markdownTextView.syncCodeBlockViews()
            }
            var hasLinks = styleSettingsChanged
            if !hasLinks && targetRange.length > 0 {
                storage.enumerateAttribute(.link, in: targetRange) { value, _, stop in
                    if value != nil {
                        hasLinks = true
                        stop.pointee = true
                    }
                }
            }
            if hasLinks {
                textView.window?.invalidateCursorRects(for: textView)
            }
        }

        private func fontFor(baseFont: NSFont, baseFontSize: CGFloat, heading: Int,
                             bold: Bool, italic: Bool, inlineCode: Bool) -> NSFont {
            let scale: CGFloat
            switch heading {
            case 1: scale = 1.65
            case 2: scale = 1.35
            case 3: scale = 1.15
            default: scale = 1.0
            }
            let targetSize = inlineCode ? max(9, round(baseFontSize * 0.84)) : baseFontSize * scale
            var font = inlineCode
                ? NSFont.monospacedSystemFont(ofSize: targetSize, weight: .regular)
                : (NSFontManager.shared.convert(baseFont, toSize: targetSize))
            if bold || heading > 0 {
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            if italic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            return font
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

            let bold = storage.attribute(.neatelleBold, at: probe, effectiveRange: nil) as? Bool ?? false
            let italic = storage.attribute(.neatelleItalic, at: probe, effectiveRange: nil) as? Bool ?? false
            let underline = storage.attribute(.neatelleUnderline, at: probe, effectiveRange: nil) as? Bool ?? false
            let strike = storage.attribute(.neatelleStrike, at: probe, effectiveRange: nil) as? Bool ?? false
            let inlineCode = storage.attribute(.neatelleInlineCode, at: probe, effectiveRange: nil) as? Bool ?? false
            let heading = storage.attribute(.neatelleHeading, at: probe, effectiveRange: nil) as? Int ?? 0

            if bold { defaults[.neatelleBold] = true }
            if italic { defaults[.neatelleItalic] = true }
            if underline { defaults[.neatelleUnderline] = true; defaults[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if strike { defaults[.neatelleStrike] = true; defaults[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if inlineCode { defaults[.neatelleInlineCode] = true; defaults[.backgroundColor] = inlineCodeBackgroundColor() }
            if heading > 0 { defaults[.neatelleHeading] = heading }

            defaults[.font] = fontFor(baseFont: baseFont, baseFontSize: effectiveFontSize,
                                      heading: heading, bold: bold, italic: italic, inlineCode: inlineCode)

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
                defaults[.font] = NSFont.monospacedSystemFont(ofSize: max(9, effectiveFontSize - 2),
                                                              weight: .regular)
                defaults[.foregroundColor] = ink
            }
            defaults[.paragraphStyle] = paragraphStyle
            textView.typingAttributes = defaults
        }

        private func applyInlineStyles(in storage: NSTextStorage, range targetRange: NSRange, baseFont: NSFont, baseFontSize: CGFloat) {
            var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
            storage.enumerateAttributes(in: targetRange, options: []) { attrs, range, _ in
                let bold = attrs[.neatelleBold] as? Bool ?? false
                let italic = attrs[.neatelleItalic] as? Bool ?? false
                let underline = attrs[.neatelleUnderline] as? Bool ?? false
                let strike = attrs[.neatelleStrike] as? Bool ?? false
                let inlineCode = attrs[.neatelleInlineCode] as? Bool ?? false
                let heading = attrs[.neatelleHeading] as? Int ?? 0
                let hasLink = attrs[.link] != nil

                var runUpdates: [NSAttributedString.Key: Any] = [:]
                if bold || italic || heading > 0 || inlineCode {
                    runUpdates[.font] = fontFor(baseFont: baseFont, baseFontSize: baseFontSize,
                                                heading: heading, bold: bold, italic: italic, inlineCode: inlineCode)
                }
                if inlineCode {
                    runUpdates[.foregroundColor] = isDarkAppearance
                        ? NSColor(calibratedWhite: 0.92, alpha: 1)
                        : NSColor(calibratedWhite: 0.16, alpha: 1)
                }
                if underline {
                    runUpdates[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                if strike {
                    runUpdates[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                if hasLink {
                    runUpdates[.foregroundColor] = linkColor()
                    runUpdates[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                if !runUpdates.isEmpty {
                    updates.append((range, runUpdates))
                }
            }
            for (range, runUpdates) in updates {
                storage.addAttributes(runUpdates, range: range)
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
            let spans = NeatelleCore.syntaxSpans(std.string(code), std.string(language))
            let palette: [String: NSColor] = [
                "keyword": NSColor(calibratedRed: 0.78, green: 0.58, blue: 1, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.50, green: 0.76, blue: 1, alpha: 1),
                "string": NSColor(calibratedRed: 0.88, green: 0.68, blue: 0.48, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.48, alpha: 1),
                "number": NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.56, alpha: 1)
            ]
            for span in spans {
                guard let color = palette[String(span.kind)] else { continue }
                let tokenRange = NSRange(location: range.location + Int(span.start), length: Int(span.length))
                if tokenRange.location >= range.location, NSMaxRange(tokenRange) <= NSMaxRange(range) {
                    storage.addAttribute(.foregroundColor, value: color, range: tokenRange)
                }
            }
        }

        /// Whether `storage` already carries exactly `links`, as laying them over
        /// a link-free copy would leave it. Overlapping links return false so the
        /// caller rebuilds them in order.
        private func hasExactLinks(_ links: [(range: NSRange, url: URL)], in storage: NSTextStorage) -> Bool {
            var expected: [(range: NSRange, url: URL)] = []
            for link in links.sorted(by: { $0.range.location < $1.range.location }) {
                if let last = expected.last {
                    if link.range.location < NSMaxRange(last.range) { return false }
                    // Attribute runs coalesce equal neighbours, so merge them here too.
                    if link.range.location == NSMaxRange(last.range), link.url == last.url {
                        expected[expected.count - 1].range.length += link.range.length
                        continue
                    }
                }
                expected.append(link)
            }
            var index = 0
            var matches = true
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                guard let value else { return }
                guard index < expected.count, expected[index].range == range,
                      (value as? URL) == expected[index].url else {
                    matches = false
                    stop.pointee = true
                    return
                }
                index += 1
            }
            return matches && index == expected.count
        }

        private func publishDocument(from textView: NSTextView, markdown serializedMarkdown: String? = nil) {
            guard let storage = textView.textStorage else { return }
            let markdown = serializedMarkdown ?? MarkdownPresentationAdapter.serialize(storage)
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
                let snapshot = lastSerializedMarkdown ?? textView.textStorage.map(MarkdownPresentationAdapter.serialize) ?? textView.string
                registerUndoSnapshot(snapshot,
                                     selectedRange: textView.selectedRange(),
                                     noteId: currentNoteId,
                                     actionName: mode == .deleting ? "Delete" : "Typing",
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

        private func prepareProgrammaticUndo(in textView: NSTextView, actionName: String) {
            undoCoalesceMode = .none
            let snapshot = lastSerializedMarkdown ?? textView.textStorage.map(MarkdownPresentationAdapter.serialize) ?? textView.string
            registerUndoSnapshot(snapshot,
                                 selectedRange: textView.selectedRange(),
                                 noteId: currentNoteId,
                                 actionName: actionName,
                                 for: textView)
            textView.undoManager?.disableUndoRegistration()
        }

        private func registerUndoSnapshot(_ markdownSnapshot: String, selectedRange: NSRange,
                                          noteId: String, actionName: String,
                                          for textView: NSTextView) {
            guard let undoManager = textView.undoManager else { return }
            undoManager.setActionName(actionName)
            undoManager.registerUndo(withTarget: undoManager) { [weak self, weak textView] _ in
                MainActor.assumeIsolated {
                    guard let self, let target = textView, let storage = target.textStorage else { return }
                    if self.currentNoteId != noteId {
                        self.parent.onSelectNote(noteId)
                        self.currentNoteId = noteId
                    }
                    let current = self.lastSerializedMarkdown ?? MarkdownPresentationAdapter.serialize(storage)
                    let currentRange = target.selectedRange()
                    self.registerUndoSnapshot(current, selectedRange: currentRange,
                                              noteId: noteId, actionName: actionName, for: target)
                    self.undoCoalesceMode = .none
                    self.applyingMarkdown = true
                    let scrollView = target.enclosingScrollView
                    let savedOrigin = scrollView?.contentView.bounds.origin
                    let manager = target.undoManager
                    manager?.disableUndoRegistration()
                    storage.setAttributedString(MarkdownPresentationAdapter.parse(markdownSnapshot))
                    if let markdownTarget = target as? MarkdownTextView {
                        self.attachCodeBlockDelegates(in: markdownTarget)
                    }
                    let length = storage.length
                    let location = min(max(selectedRange.location, 0), length)
                    let selectionLength = min(max(selectedRange.length, 0), length - location)
                    let restoredRange = NSRange(location: location, length: selectionLength)
                    target.setSelectedRange(restoredRange)
                    self.lastSerializedMarkdown = markdownSnapshot
                    self.parent.text = markdownSnapshot
                    self.applyVisualStyles(to: target)
                    target.didChangeText()
                    if let container = target.textContainer {
                        target.layoutManager?.ensureLayout(for: container)
                    }
                    if let scrollView, let savedOrigin, let docView = scrollView.documentView {
                        let clipView = scrollView.contentView
                        let maxY = max(0, docView.bounds.height - clipView.bounds.height)
                        let clampedOrigin = NSPoint(x: savedOrigin.x, y: min(max(0, savedOrigin.y), maxY))
                        clipView.setBoundsOrigin(clampedOrigin)
                        scrollView.reflectScrolledClipView(clipView)
                    }
                    target.scrollRangeToVisible(restoredRange)
                    manager?.enableUndoRegistration()
                    self.applyingMarkdown = false
                }
            }
        }

    }
}

final class MarkdownTextView: NSTextView {
    var sharedUndoManager: UndoManager?
    var toggleSpanAction: ((String) -> Void)?
    var setHeadingAction: ((Int) -> Void)?
    var toggleListAction: ((Bool) -> Void)?
    var requestLink: (() -> Void)?
    var toggleNotes: (() -> Void)?
    var topSafeZoneHeight: CGFloat = 58
    var isSuppressingAutoScroll = false

    private let fallbackUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 20
        return manager
    }()

    override var undoManager: UndoManager? { sharedUndoManager ?? fallbackUndoManager }

    override func scrollRangeToVisible(_ range: NSRange) {
        if isSuppressingAutoScroll {
            return
        }
        super.scrollRangeToVisible(range)
    }

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        if isSuppressingAutoScroll {
            return false
        }
        return super.scrollToVisible(rect)
    }

    /// Resizing the text view (window resize, toggling the notes sidebar, etc.)
    /// makes AppKit reveal the insertion point, which yanks the viewport away
    /// from wherever the reader actually is. Suppress that reveal while the
    /// frame is being adjusted; explicit reveal calls from editing still work.
    override func setFrameSize(_ newSize: NSSize) {
        let wasSuppressing = isSuppressingAutoScroll
        isSuppressingAutoScroll = true
        super.setFrameSize(newSize)
        isSuppressingAutoScroll = wasSuppressing
    }

    override func setConstrainedFrameSize(_ targetSize: NSSize) {
        let wasSuppressing = isSuppressingAutoScroll
        isSuppressingAutoScroll = true
        super.setConstrainedFrameSize(targetSize)
        isSuppressingAutoScroll = wasSuppressing
    }

    override func layout() {
        super.layout()
        syncCodeBlockViews()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let pillFill = isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.055)
        let origin = textContainerOrigin
        let containerRect = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        let visibleRange = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        guard visibleRange.length > 0 else { return }

        storage.enumerateAttribute(.neatelleInlineCode, in: visibleRange) { value, charRange, _ in
            guard (value as? Bool) == true, charRange.length > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, lineGlyphRange, _ in
                let segmentGlyphs = NSIntersectionRange(glyphRange, lineGlyphRange)
                guard segmentGlyphs.length > 0 else { return }
                var pillRect = layoutManager.boundingRect(forGlyphRange: segmentGlyphs, in: textContainer)
                    .offsetBy(dx: origin.x, dy: origin.y)
                pillRect = pillRect.insetBy(dx: -2.5, dy: 0.5)
                guard pillRect.intersects(rect) else { return }
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
                pillFill.setFill()
                path.fill()
            }
        }
    }

    override func didChangeText() {
        super.didChangeText()
        syncCodeBlockViews()
    }

    func syncCodeBlockViews() {
        guard let storage = textStorage, let layoutManager, let textContainer else { return }
        var attachments: [(CodeBlockAttachment, NSRange)] = []
        if storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: fullRange) { value, range, _ in
                if let attachment = value as? CodeBlockAttachment {
                    attachments.append((attachment, range))
                }
            }
        }

        var activeContainers = Set<ObjectIdentifier>()
        for (attachment, _) in attachments {
            activeContainers.insert(ObjectIdentifier(attachment.ensureContainerView()))
        }

        for subview in subviews {
            if let codeView = subview as? CodeBlockContainerView,
               !activeContainers.contains(ObjectIdentifier(codeView)) {
                codeView.removeFromSuperview()
            }
        }

        guard !attachments.isEmpty else { return }
        // `boundingRect` below lays out exactly the attachment's range on demand.
        // Forcing layout of the whole container here defeated non-contiguous
        // layout and allocated glyph storage for the entire note.
        let origin = textContainerOrigin
        for (attachment, range) in attachments {
            let containerView = attachment.ensureContainerView()
            if containerView.superview !== self {
                addSubview(containerView)
            }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                .offsetBy(dx: origin.x, dy: origin.y)
            if !rect.isEmpty, abs(containerView.frame.origin.x - rect.origin.x) > 0.5
                || abs(containerView.frame.origin.y - rect.origin.y) > 0.5
                || abs(containerView.frame.width - rect.width) > 0.5
                || abs(containerView.frame.height - rect.height) > 0.5 {
                containerView.frame = rect
                containerView.needsLayout = true
            }
        }
    }

    private var cursorTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea {
            removeTrackingArea(cursorTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .cursorUpdate, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    private func updateCursor(at windowPoint: NSPoint) {
        guard !isHidden, enclosingScrollView?.isHidden != true else {
            NSCursor.arrow.set()
            return
        }
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else {
            NSCursor.arrow.set()
            return
        }
        for subview in subviews {
            guard let codeView = subview as? CodeBlockContainerView else { continue }
            if codeView.frame.contains(point) {
                (codeView.cursor(at: windowPoint) ?? .arrow).set()
                return
            }
        }
        if isInTextColumn(point) {
            if isOverLink(at: point) {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.iBeam.set()
            }
            return
        }
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateCursor(at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        // Do NOT call super.mouseMoved(with:): NSTextView unconditionally sets
        // the I-beam across its entire bounds (margins and titlebar included),
        // which forced the user to click to restore the arrow cursor.
        updateCursor(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        NSCursor.arrow.set()
    }

    private func minEditableY(for origin: NSPoint) -> CGFloat {
        max(origin.y, visibleRect.minY + topSafeZoneHeight)
    }

    private func textColumnRect(for origin: NSPoint, topBoundary: CGFloat) -> NSRect {
        guard let textContainer else { return .zero }
        let slop: CGFloat = 24
        let minX = max(24, origin.x - slop)
        let maxX = min(bounds.width - 24, origin.x + textContainer.size.width + slop)
        return NSRect(
            x: minX,
            y: topBoundary,
            width: max(0, maxX - minX),
            height: max(0, bounds.height - topBoundary)
        )
    }

    private func isInTextColumn(_ point: NSPoint) -> Bool {
        let origin = textContainerOrigin
        let topBoundary = minEditableY(for: origin)
        return textColumnRect(for: origin, topBoundary: topBoundary).contains(point)
    }

    private func isOverLink(at point: NSPoint) -> Bool {
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else {
            return false
        }
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return false }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length,
              storage.attribute(.link, at: charIndex, effectiveRange: nil) != nil else {
            return false
        }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        return glyphRect.contains(containerPoint)
    }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let topBoundary = minEditableY(for: origin)
        let insideCodeBlock = subviews.contains { $0 is CodeBlockContainerView && $0.frame.contains(localPoint) }
        if !insideCodeBlock, localPoint.y < topBoundary {
            // Only the top titlebar strip drags the window.
            NSCursor.arrow.set()
            window?.performDrag(with: event)
            return
        }
        if !insideCodeBlock, !isInTextColumn(localPoint) {
            // Side margins and corners should not move the window.
            NSCursor.arrow.set()
            return
        }
        if !insideCodeBlock, let storage = textStorage, let layoutManager, let textContainer {
            let pointInContainer = NSPoint(x: localPoint.x - textContainerOrigin.x,
                                           y: localPoint.y - textContainerOrigin.y)
            let glyphCount = layoutManager.numberOfGlyphs
            let glyphIndex = layoutManager.glyphIndex(for: pointInContainer, in: textContainer)
            let probe = min(glyphIndex, max(0, glyphCount - 1))
            let line = glyphCount > 0
                ? layoutManager.lineFragmentRect(forGlyphAt: probe, effectiveRange: nil)
                : .zero
            if localPoint.y > line.maxY + textContainerOrigin.y {
                if storage.length > 0,
                   storage.attribute(.attachment, at: storage.length - 1, effectiveRange: nil) is CodeBlockAttachment {
                    storage.append(NSAttributedString(string: "\n"))
                    didChangeText()
                }
                window?.makeFirstResponder(self)
                setSelectedRange(NSRange(location: storage.length, length: 0))
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        if isHidden || enclosingScrollView?.isHidden == true {
            return
        }
        discardCursorRects()
        guard let storage = textStorage, let layoutManager, let textContainer else { return }
        let origin = textContainerOrigin
        let topBoundary = minEditableY(for: origin)
        let textRect = textColumnRect(for: origin, topBoundary: topBoundary)
        if !textRect.isEmpty {
            // Code block chrome (header, gutter, buttons) manages its own
            // cursors, so carve those rects out of the I-beam zone instead of
            // hoping subview rects win the overlap.
            let codeBlockRects = subviews.filter { $0 is CodeBlockContainerView }.map(\.frame)
            for band in Self.subtract(codeBlockRects, from: textRect) {
                addCursorRect(band, cursor: .iBeam)
            }
        }
        // Without an explicit rect the last cursor simply lingers in the
        // margins (e.g. an I-beam left over near the titlebar), so cover the
        // rest of the view with the arrow.
        let topRect = NSRect(x: 0, y: 0, width: bounds.width, height: topBoundary)
        let leftRect = NSRect(x: 0, y: topBoundary, width: textRect.minX, height: max(0, bounds.height - topBoundary))
        let rightRect = NSRect(x: textRect.maxX, y: topBoundary,
                               width: max(0, bounds.width - textRect.maxX),
                               height: max(0, bounds.height - topBoundary))
        for rect in [topRect, leftRect, rightRect] where !rect.isEmpty {
            addCursorRect(rect, cursor: .arrow)
        }
        guard storage.length > 0 else { return }
        let containerRect = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        let visibleRange = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        guard visibleRange.length > 0 else { return }
        storage.enumerateAttribute(.link, in: visibleRange) { value, characterRange, _ in
            guard value != nil, characterRange.length > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, lineRange, _ in
                let visibleGlyphs = NSIntersectionRange(glyphRange, lineRange)
                guard visibleGlyphs.length > 0 else { return }
                let linkRect = layoutManager.boundingRect(forGlyphRange: visibleGlyphs, in: textContainer)
                    .offsetBy(dx: origin.x, dy: origin.y)
                let clippedLinkRect = NSIntersectionRect(linkRect, textRect)
                if !clippedLinkRect.isEmpty {
                    self.addCursorRect(clippedLinkRect, cursor: .pointingHand)
                }
            }
        }
    }

    /// Splits `rect` into vertical bands, skipping everything covered by
    /// `excluded`. Rect coordinates are flipped, so minY is the top edge.
    private static func subtract(_ excluded: [NSRect], from rect: NSRect) -> [NSRect] {
        let clipped = excluded
            .map { NSIntersectionRect($0, rect) }
            .filter { $0.height > 0.5 }
            .sorted { $0.minY < $1.minY }
        guard !clipped.isEmpty else { return [rect] }
        var bands: [NSRect] = []
        var cursorY = rect.minY
        for exclusion in clipped {
            if exclusion.minY > cursorY {
                bands.append(NSRect(x: rect.minX, y: cursorY, width: rect.width, height: exclusion.minY - cursorY))
            }
            cursorY = max(cursorY, exclusion.maxY)
        }
        if cursorY < rect.maxY {
            bands.append(NSRect(x: rect.minX, y: cursorY, width: rect.width, height: rect.maxY - cursorY))
        }
        return bands
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        guard let rawAttributed = Self.readRichPasteboardString(from: pasteboard), rawAttributed.length > 0 else {
            super.paste(sender)
            return
        }
        let normalized = Self.normalizePastedAttributedString(rawAttributed)
        let selection = selectedRange()
        guard shouldChangeText(in: selection, replacementString: normalized.string) else { return }
        let coordinator = delegate as? EditorTextView.Coordinator
        coordinator?.registerPastedLinks(from: normalized, at: selection.location)
        coordinator?.needsFullStylePass = true
        if let storage = textStorage {
            storage.beginEditing()
            storage.replaceCharacters(in: selection, with: normalized)
            storage.endEditing()
        }
        let endLocation = selection.location + (normalized.string as NSString).length
        setSelectedRange(NSRange(location: endLocation, length: 0))
        didChangeText()
        needsDisplay = true
    }

    private static func readRichPasteboardString(from pasteboard: NSPasteboard) -> NSAttributedString? {
        if let data = pasteboard.data(forType: .rtfd),
           let attr = NSAttributedString(rtfd: data, documentAttributes: nil) {
            return attr
        }
        if let data = pasteboard.data(forType: .rtf),
           let attr = NSAttributedString(rtf: data, documentAttributes: nil) {
            return attr
        }
        if let data = pasteboard.data(forType: .html),
           let attr = NSAttributedString(html: data, options: [.characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil) {
            return attr
        }
        return nil
    }

    private static func normalizePastedAttributedString(_ source: NSAttributedString) -> NSAttributedString {
        let output = NSMutableAttributedString(string: source.string)
        let fullRange = NSRange(location: 0, length: source.length)
        source.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > 0 else { return }
            var hasLink = false
            if let linkValue = attrs[.link] {
                let raw = (linkValue as? URL)?.absoluteString ?? String(describing: linkValue)
                if let url = MarkdownPresentationAdapter.makeURL(from: raw) {
                    output.addAttribute(.link, value: url, range: range)
                    hasLink = true
                }
            }
            if let font = attrs[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) {
                    output.addAttribute(.neatelleBold, value: true, range: range)
                }
                if traits.contains(.italic) {
                    output.addAttribute(.neatelleItalic, value: true, range: range)
                }
            }
            if !hasLink, let underline = attrs[.underlineStyle] as? Int, underline != 0 {
                output.addAttribute(.neatelleUnderline, value: true, range: range)
            }
            if let strike = attrs[.strikethroughStyle] as? Int, strike != 0 {
                output.addAttribute(.neatelleStrike, value: true, range: range)
            }
        }
        return output
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleUndoRedoShortcut(event, allowCommand: true) { return true }
        if handleFormattingShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleUndoRedoShortcut(event, allowCommand: true) { return }
        super.keyDown(with: event)
    }

    private func handleFormattingShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control) else {
            return false
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let hasShift = modifiers.contains(.shift)

        switch (key, hasShift) {
        case ("b", false): toggleSpanAction?("bold"); return true
        case ("i", false): toggleSpanAction?("italic"); return true
        case ("u", false): toggleSpanAction?("underline"); return true
        case ("x", true):  toggleSpanAction?("strike"); return true
        case ("e", false): toggleSpanAction?("inlineCode"); return true
        case ("k", false): requestLink?(); return true
        case ("1", false): setHeadingAction?(1); return true
        case ("2", false): setHeadingAction?(2); return true
        case ("3", false): setHeadingAction?(3); return true
        case ("0", false): setHeadingAction?(0); return true
        case ("l", true):  toggleListAction?(false); return true
        case ("o", true):  toggleListAction?(true); return true
        case ("p", false): toggleNotes?(); return true
        default: return false
        }
    }

    /// Cmd+Z reaches this ancestor text view before the focused code block does
    /// (NSView.performKeyEquivalent walks the hierarchy top-down), so undo must
    /// target the code block's own stack whenever it holds focus.
    private var activeUndoManager: UndoManager? {
        if let codeTextView = window?.firstResponder as? CodeBlockTextView {
            return codeTextView.undoManager
        }
        return undoManager
    }

    private func handleUndoRedoShortcut(_ event: NSEvent, allowCommand: Bool) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let usesUndoModifier = modifiers.contains(.control) || (allowCommand && modifiers.contains(.command))
        guard usesUndoModifier, !modifiers.contains(.option) else { return false }
        guard let manager = activeUndoManager else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z":
            if modifiers.contains(.shift) {
                if manager.canRedo { manager.redo() }
            } else if manager.canUndo {
                manager.undo()
            }
            return true
        case "y" where !modifiers.contains(.shift):
            if manager.canRedo { manager.redo() }
            return true
        default:
            return false
        }
    }
}
