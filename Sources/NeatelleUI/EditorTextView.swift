import AppKit
import Carbon.HIToolbox
import CxxStdlib
import NeatelleCore
import Observation
import SwiftUI

private enum KeyboardInputDirection {
    static func current() -> NSWritingDirection {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else {
            return .leftToRight
        }
        let languages = Unmanaged<CFArray>.fromOpaque(ptr).takeUnretainedValue() as? [String]
        guard let primary = languages?.first, !primary.isEmpty else {
            return .leftToRight
        }
        return NeatelleCore.writingDirectionForLanguage(std.string(primary)) == .rightToLeft
            ? .rightToLeft
            : .leftToRight
    }

    static func naturalDirection(in text: NSString, paragraphRange: NSRange) -> NSWritingDirection? {
        guard paragraphRange.length > 0, paragraphRange.location >= 0,
              NSMaxRange(paragraphRange) <= text.length else {
            return nil
        }
        let direction = NeatelleCore.naturalWritingDirection(std.string(text.substring(with: paragraphRange)))
        switch direction {
        case .rightToLeft: return .rightToLeft
        case .leftToRight: return .leftToRight
        default: return nil
        }
    }

    static func isParagraphEmpty(in text: NSString, paragraphRange: NSRange) -> Bool {
        guard paragraphRange.length > 0, paragraphRange.location >= 0,
              NSMaxRange(paragraphRange) <= text.length else {
            return true
        }
        return NeatelleCore.isParagraphEmpty(std.string(text.substring(with: paragraphRange)))
    }
}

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
    var onCreateNote: (() -> Void)?
    var onSetNotesVisible: ((Bool) -> Void)?
    var isNewNoteDisabled: Bool = false

    func createNote() { onCreateNote?() }
    func setNotesVisible(_ visible: Bool) { onSetNotesVisible?(visible) }
    func focusEditor(placeCursorAtStart: Bool = false) {
        guard let textView else { return }
        coordinator?.focusEditor(textView, placeCursorAtStart: placeCursorAtStart)
    }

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
    func flushPendingSync() { coordinator?.flushPendingSync() }
    func currentDocumentText() -> String? { coordinator?.lastSerializedMarkdown }
    func disconnect() {
        coordinator = nil
        textView = nil
    }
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

    private static let boolKeys: [(NSAttributedString.Key, String)] = [
        (.neatelleBold, "bold"),
        (.neatelleItalic, "italic"),
        (.neatelleUnderline, "underline"),
        (.neatelleStrike, "strike"),
        (.neatelleInlineCode, "inlineCode")
    ]

    static func parse(_ markdown: String) -> NSMutableAttributedString {
        let parsed = NeatelleCore.parseMarkdownDoc(std.string(markdown))
        return attributedText(for: parsed)
    }

    /// Computes the plain string `attributedText(for:)` would produce (with
    /// object-replacement placeholders for code blocks) without allocating
    /// an attributed string or throwaway `CodeBlockAttachment` objects.
    static func plainText(for parsed: NeatelleCore.ParsedMarkdown) -> String {
        let base = NSMutableString(string: String(parsed.text))
        var codeRanges: [NSRange] = []
        for cppSpan in parsed.spans where String(cppSpan.kind) == "code" {
            let range = NSRange(location: Int(cppSpan.start), length: Int(cppSpan.length))
            guard range.location >= 0, NSMaxRange(range) <= base.length else { continue }
            codeRanges.append(range)
        }
        var endsWithCodeBlock = false
        if !codeRanges.isEmpty {
            let sorted = codeRanges.sorted { $0.location > $1.location }
            for range in sorted {
                base.replaceCharacters(in: range, with: "\u{FFFC}")
            }
            endsWithCodeBlock = base.length > 0 && base.character(at: base.length - 1) == 0xFFFC
        }
        if endsWithCodeBlock {
            base.append("\n")
        }
        return base as String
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
        documentMarkup(from: text).spans
    }

    private static func documentMarkup(from text: NSAttributedString) -> (spans: [CoreMarkdownSpan], codeBlocks: NeatelleCore.CodeBlockSpanVector) {
        var spans: [CoreMarkdownSpan] = []
        var codeBlocks = NeatelleCore.CodeBlockSpanVector()
        guard text.length > 0 else { return (spans, codeBlocks) }
        spans.reserveCapacity(16)
        let fullRange = NSRange(location: 0, length: text.length)
        // One pass over the attribute runs; the previous code walked the whole
        // document once per attribute kind, then again for code-block attachments.
        text.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > 0 else { return }
            if let codeAttachment = attrs[.attachment] as? CodeBlockAttachment {
                codeBlocks.push_back(NeatelleCore.CodeBlockSpan(
                    start: Int64(range.location),
                    length: Int64(range.length),
                    code: std.string(codeAttachment.code),
                    language: std.string(codeAttachment.language)
                ))
            }
            for (key, kind) in Self.boolKeys where (attrs[key] as? Bool) == true {
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: kind, value: ""))
            }
            if let level = attrs[.neatelleHeading] as? Int, (1...3).contains(level) {
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "h\(level)", value: ""))
            }
            if let value = attrs[.neatelleCodeLanguage] {
                let language = value as? String ?? "text"
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "code", value: language))
            }
            if let value = attrs[.link] {
                let destination = (value as? URL)?.absoluteString ?? String(describing: value)
                spans.append(CoreMarkdownSpan(start: range.location, length: range.length, kind: "link", value: destination))
            }
        }
        spans.sort { $0.start == $1.start ? $0.kind < $1.kind : $0.start < $1.start }
        return (spans, codeBlocks)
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
        let markup = documentMarkup(from: text)
        return String(NeatelleCore.serializeMarkdownDocWithCodeBlocks(
            std.string(text.string),
            toCppSpans(markup.spans),
            markup.codeBlocks
        ))
    }

    static func displayLength(ofPrefix prefix: NSAttributedString) -> Int {
        Int(NeatelleCore.parsedMarkdownDisplayLength(std.string(serialize(prefix))))
    }
}

extension NSColor {
    static func resolvedSelectionAttributes(for appearance: NSAppearance) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [:]
        appearance.performAsCurrentDrawingAppearance {
            if let bg = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB) {
                attrs[.backgroundColor] = bg
            } else {
                attrs[.backgroundColor] = NSColor.selectedTextBackgroundColor
            }
            if let fg = NSColor.selectedTextColor.usingColorSpace(.sRGB) {
                attrs[.foregroundColor] = fg
            } else {
                attrs[.foregroundColor] = NSColor.selectedTextColor
            }
        }
        return attrs
    }
}

@MainActor
final class DragAutoscrollController {
    private weak var textView: NSTextView?
    private var timer: Timer?
    private var lastTick: CFTimeInterval = 0
    private var holdStart: CFTimeInterval = 0
    private var dragAnchorIndex: Int = 0
    private var lastDragWindowPoint: NSPoint?
    private(set) var isActive = false
    var topSafeZoneHeight: () -> CGFloat

    init(textView: NSTextView, topSafeZoneHeight: @escaping () -> CGFloat) {
        self.textView = textView
        self.topSafeZoneHeight = topSafeZoneHeight
    }

    func recordEventPoint(_ windowPoint: NSPoint) {
        lastDragWindowPoint = windowPoint
    }

    func start(with event: NSEvent) {
        guard let anchor = characterIndex(atWindowPoint: event.locationInWindow) else { return }
        dragAnchorIndex = anchor
        lastDragWindowPoint = event.locationInWindow
        isActive = true
        lastTick = CFAbsoluteTimeGetCurrent()
        holdStart = 0
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        timer.tolerance = 0.0005
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isActive = false
        lastDragWindowPoint = nil
        holdStart = 0
    }

    private func characterIndex(atWindowPoint windowPoint: NSPoint) -> Int? {
        guard let textView,
              let storage = textView.textStorage,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return nil }
        guard storage.length > 0 else { return 0 }
        let local = textView.convert(windowPoint, from: nil)
        let origin = textView.textContainerOrigin
        let clampedX = min(max(local.x - origin.x, 0), max(0, textContainer.containerSize.width))
        let clampedY = max(0, local.y - origin.y)
        let index = layoutManager.characterIndex(
            for: NSPoint(x: clampedX, y: clampedY),
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        return min(max(0, index), storage.length)
    }

    private func tick() {
        guard isActive,
              NSEvent.pressedMouseButtons & 1 != 0,
              let textView,
              let window = textView.window,
              let scrollView = textView.enclosingScrollView,
              let storage = textView.textStorage else {
            stop()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let dt = min(0.05, max(1.0 / 240.0, now - lastTick))
        lastTick = now

        let windowPoint = window.mouseLocationOutsideOfEventStream
        lastDragWindowPoint = windowPoint

        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        let localPoint = textView.convert(windowPoint, from: nil)
        let visible = textView.visibleRect
        let safeTop = topSafeZoneHeight()
        let topThreshold = visible.minY + max(44, safeTop)
        let bottomThreshold = visible.maxY - 48

        let maxY = max(0, textView.frame.height - clipBounds.height)
        let overshoot: CGFloat
        if localPoint.y > bottomThreshold && clipBounds.origin.y < maxY - 0.5 {
            overshoot = localPoint.y - bottomThreshold
        } else if localPoint.y < topThreshold && clipBounds.origin.y > 0.5 {
            overshoot = localPoint.y - topThreshold
        } else {
            holdStart = 0
            return
        }

        if holdStart == 0 {
            holdStart = now
        }
        let holdDuration = max(0.0, now - holdStart)

        let absOvershoot = abs(overshoot)
        let baseSpeed = 180.0 + absOvershoot * 10.0
        let edgeBoost = pow(max(0.0, absOvershoot - 16.0), 1.35) * 1.1
        let holdMultiplier = 1.0 + min(holdDuration, 1.5) * 1.3
        let speed = min(6_000.0, (baseSpeed + edgeBoost) * holdMultiplier)
        let deltaY = (overshoot > 0 ? 1 : -1) * speed * CGFloat(dt)
        let targetY = min(max(0, clipBounds.origin.y + deltaY), maxY)
        guard abs(targetY - clipBounds.origin.y) > 0.1 else { return }

        clipView.scroll(to: NSPoint(x: clipBounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)

        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              storage.length > 0 else { return }
        let endIndex: Int
        if targetY >= maxY - 0.5 && overshoot > 0 {
            endIndex = storage.length
        } else if targetY <= 0.5 && overshoot < 0 {
            endIndex = 0
        } else {
            let newVisible = textView.visibleRect
            let postScrollLocal = textView.convert(windowPoint, from: nil)
            let topPadding: CGFloat = targetY > 0.5 ? max(4, safeTop) : 4
            let clampedY = min(max(postScrollLocal.y, newVisible.minY + topPadding), newVisible.maxY - 4)
            let origin = textView.textContainerOrigin
            let clampedX = min(max(postScrollLocal.x - origin.x, 0), max(0, textContainer.containerSize.width))
            let clampedContainerY = max(0, clampedY - origin.y)
            endIndex = min(max(0, layoutManager.characterIndex(
                for: NSPoint(x: clampedX, y: clampedContainerY),
                in: textContainer,
                fractionOfDistanceBetweenInsertionPoints: nil
            )), storage.length)
        }

        let start = min(dragAnchorIndex, endIndex)
        let end = min(max(dragAnchorIndex, endIndex), storage.length)
        let nextRange = NSRange(location: start, length: end - start)
        if textView.selectedRange() != nextRange {
            textView.setSelectedRanges(
                [NSValue(range: nextRange)],
                affinity: endIndex >= dragAnchorIndex ? .downstream : .upstream,
                stillSelecting: true
            )
        }
    }
}

final class PixelSnappingLayoutManager: NSLayoutManager {
    nonisolated(unsafe) var backingScaleFactor: CGFloat = 2.0

    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        guard rectCount > 0 else { return }
        let scale = max(1.0, backingScaleFactor)
        var snapped = [NSRect]()
        snapped.reserveCapacity(rectCount)
        for index in 0..<rectCount {
            let rect = rectArray[index]
            let minX = floor(rect.minX * scale) / scale
            let minY = floor(rect.minY * scale) / scale
            let maxX = ceil(rect.maxX * scale) / scale
            let maxY = ceil(rect.maxY * scale) / scale
            snapped.append(NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        }
        snapped.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            super.fillBackgroundRectArray(base, count: buffer.count, forCharacterRange: charRange, color: color)
        }
    }
}

final class EditorScrollView: NSScrollView {
    static let scrollbarHitZoneWidth: CGFloat = 24

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        if bounds.contains(localPoint),
           hasVerticalScroller,
           let scroller = verticalScroller,
           !scroller.isHidden,
           scroller.isEnabled {
            let zoneWidth = max(Self.scrollbarHitZoneWidth, scroller.frame.width + 8)
            if localPoint.x >= bounds.width - zoneWidth {
                return scroller
            }
        }
        return super.hitTest(point)
    }

    var editorMaxWidth: CGFloat = 760 {
        didSet {
            if abs(oldValue - editorMaxWidth) > 0.5 {
                pinScrollAnchor()
                needsLayout = true
            }
        }
    }

    var verticalInset: CGFloat = 104 {
        didSet {
            if abs(oldValue - verticalInset) > 0.5 {
                pinScrollAnchor()
                needsLayout = true
            }
        }
    }

    private struct ScrollAnchor {
        let origin: NSPoint
        let characterIndex: Int?
        let offsetFromLine: CGFloat
    }

    private var lastLayoutBoundsWidth: CGFloat = -1
    private var lastAppliedMaxWidth: CGFloat = -1
    private var lastAppliedVerticalInset: CGFloat = -1
    var isSuppressingAutoScroll = false
    var setNotesVisible: ((Bool) -> Void)?

    private var swipeState = NeatelleCore.NotesSwipeState()
    /// Pinned while the editor width changes (sidebar toggle, window resize).
    /// AppKit issues its own scrolls and NSClipView clamps during reflow;
    /// pinning holds the anchor line steady until layout settles.
    private var pinnedScrollAnchor: ScrollAnchor?
    private var pinReleaseTask: Task<Void, Never>?
    var isScrollPinned: Bool { pinnedScrollAnchor != nil }

    private func pinScrollAnchor() {
        if pinnedScrollAnchor == nil {
            pinnedScrollAnchor = makeScrollAnchor()
        }
        schedulePinRelease()
    }

    private func schedulePinRelease() {
        pinReleaseTask?.cancel()
        pinReleaseTask = Task { @MainActor [weak self] in
            // Stay pinned past the full 300ms sidebar animation so the anchor
            // never drops mid-transition and causes a late scroll jump.
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled, let self else { return }
            let hadPin = self.pinnedScrollAnchor != nil
            self.pinnedScrollAnchor = nil
            if hadPin {
                let clipView = self.contentView
                let constrained = clipView.constrainBoundsRect(clipView.bounds)
                guard constrained.origin.x.isFinite, constrained.origin.y.isFinite else { return }
                if abs(constrained.origin.x - clipView.bounds.origin.x) > 0.25
                    || abs(constrained.origin.y - clipView.bounds.origin.y) > 0.25 {
                    clipView.setBoundsOrigin(constrained.origin)
                    self.reflectScrolledClipView(clipView)
                }
            }
        }
    }

    /// Drops the pin immediately; used when the user takes over (scroll,
    /// click, typing) or the text changes under the anchor.
    func releaseScrollPin() {
        pinReleaseTask?.cancel()
        pinReleaseTask = nil
        pinnedScrollAnchor = nil
    }

    /// Capture the top visible character (and exact offset within its line)
    /// before width/container invalidation so reflow keeps the same reading
    /// position anchored across resize and sidebar animations.
    private func makeScrollAnchor() -> ScrollAnchor {
        let origin = contentView.bounds.origin
        guard origin.y > 0.5,
              let textView = documentView as? NSTextView,
              let storage = textView.textStorage, storage.length > 0,
              let manager = textView.layoutManager,
              let container = textView.textContainer else {
            return ScrollAnchor(origin: origin, characterIndex: nil, offsetFromLine: 0)
        }
        let visibleTop = textView.convert(contentView.bounds, from: contentView).minY
        let visibleContainerRect = NSRect(
            x: 0,
            y: max(0, visibleTop - textView.textContainerOrigin.y),
            width: max(1, container.containerSize.width),
            height: max(1, contentView.bounds.height)
        )
        manager.ensureLayout(forBoundingRect: visibleContainerRect, in: container)
        guard manager.numberOfGlyphs > 0 else {
            return ScrollAnchor(origin: origin, characterIndex: nil, offsetFromLine: 0)
        }
        let point = NSPoint(x: container.lineFragmentPadding + 1,
                            y: max(0, visibleTop - textView.textContainerOrigin.y))
        let glyph = manager.glyphIndex(for: point, in: container)
        let index = min(glyph, manager.numberOfGlyphs - 1)
        let line = manager.lineFragmentRect(forGlyphAt: index, effectiveRange: nil)
        let character = min(manager.characterIndexForGlyph(at: index), storage.length - 1)
        return ScrollAnchor(
            origin: origin,
            characterIndex: character,
            offsetFromLine: visibleTop - (textView.textContainerOrigin.y + line.minY)
        )
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        let markdownTextView = documentView as? MarkdownTextView
        if widthChanged {
            pinScrollAnchor()
        }
        let wasSuppressing = isSuppressingAutoScroll
        let wasTextSuppressing = markdownTextView?.isSuppressingAutoScroll ?? false
        if widthChanged {
            isSuppressingAutoScroll = true
            markdownTextView?.isSuppressingAutoScroll = true
        }
        defer {
            if widthChanged {
                isSuppressingAutoScroll = wasSuppressing
                markdownTextView?.isSuppressingAutoScroll = wasTextSuppressing
            }
        }
        super.setFrameSize(newSize)
    }

    override func scrollWheel(with event: NSEvent) {
        if handleNotesSwipe(with: event) {
            return
        }
        // Explicit user scrolling wins over any in-flight reflow pin.
        releaseScrollPin()
        super.scrollWheel(with: event)
    }

    private func handleNotesSwipe(with event: NSEvent) -> Bool {
        let phase: Int32 = if event.phase == .began {
            1
        } else if event.phase == .ended || event.phase == .cancelled {
            2
        } else {
            0
        }
        let decision = NeatelleCore.updateNotesSwipe(
            swipeState,
            event.hasPreciseScrollingDeltas,
            !event.momentumPhase.isEmpty,
            phase,
            Double(event.scrollingDeltaX),
            Double(event.scrollingDeltaY),
            event.isDirectionInvertedFromDevice
        )
        swipeState = decision.state
        if decision.shouldTogglePanel {
            let shouldOpen = decision.openPanel
            // Trigger outside AppKit's synchronous scroll-tracking pass so
            // SwiftUI runs the exact same smooth spring animation as Cmd+P.
            DispatchQueue.main.async { [weak self] in
                self?.setNotesVisible?(shouldOpen)
            }
        }
        return decision.consumeEvent
    }

    override func scroll(_ clipView: NSClipView, to point: NSPoint) {
        if isSuppressingAutoScroll || pinnedScrollAnchor != nil {
            return
        }
        super.scroll(clipView, to: point)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        // Code block editors are materialized lazily around the viewport, so
        // scrolling needs to bring newly visible blocks to life.
        (documentView as? MarkdownTextView)?.scheduleCodeBlockSync()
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
            if let anchor = pinnedScrollAnchor {
                restore(anchor, in: textView)
            }
            return
        }

        if pinnedScrollAnchor == nil {
            pinnedScrollAnchor = makeScrollAnchor()
        }
        let anchor = pinnedScrollAnchor
        let markdownTextView = textView as? MarkdownTextView
        let wasSuppressing = isSuppressingAutoScroll
        let wasTextSuppressing = markdownTextView?.isSuppressingAutoScroll ?? false
        isSuppressingAutoScroll = true
        markdownTextView?.isSuppressingAutoScroll = true
        defer {
            isSuppressingAutoScroll = wasSuppressing
            markdownTextView?.isSuppressingAutoScroll = wasTextSuppressing
        }

        let isInitialLayout = lastLayoutBoundsWidth <= 0
        lastLayoutBoundsWidth = width
        lastAppliedMaxWidth = editorMaxWidth
        lastAppliedVerticalInset = verticalInset

        // Integer-point-align wrapping width and side insets to eliminate
        // subpixel glyph shimmer and line-wrap hysteresis during animation.
        let targetWidth = floor(min(max(0, width - 96), editorMaxWidth))
        let horizontalInset = floor(max(48, (width - targetWidth) / 2))
        let alignedVerticalInset = floor(verticalInset)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Apply insets and container width before super.layout() so TextKit
        // rewraps once per frame instead of laying out at stale geometry.
        if abs(textView.textContainerInset.width - horizontalInset) > 0.01
            || abs(textView.textContainerInset.height - alignedVerticalInset) > 0.01 {
            textView.textContainerInset = NSSize(width: horizontalInset, height: alignedVerticalInset)
        }
        if let container = textView.textContainer {
            let containerWidth = max(1, targetWidth)
            if abs(container.size.width - containerWidth) > 0.01 {
                container.containerSize = NSSize(width: containerWidth, height: container.size.height)
            }
        }
        super.layout()
        if isInitialLayout {
            markdownTextView?.ensureViewportLayout()
        }
        if let anchor {
            restore(anchor, in: textView)
        }
        schedulePinRelease()
        CATransaction.commit()
    }

    /// Puts the viewport back on the anchor's line after layout changes.
    /// Ensures layout for both the anchor line and the visible rect before
    /// restoring bounds origin so no lines render blank during reflow and
    /// stale textView.bounds.height never clamps the scroll upward.
    private func restore(_ anchor: ScrollAnchor, in textView: NSTextView) {
        let clipView = contentView
        var targetY = anchor.origin.y
        if let character = anchor.characterIndex,
           let storage = textView.textStorage, storage.length > 0,
           let manager = textView.layoutManager,
           let container = textView.textContainer {
            let safeChar = min(character, storage.length - 1)
            // Lay out from the start through the anchor so non-contiguous
            // layout never returns a stale/estimated lineFragmentRect.minY.
            manager.ensureLayout(forCharacterRange: NSRange(location: 0, length: safeChar + 1))
            let glyph = manager.glyphIndexForCharacter(at: safeChar)
            if glyph < manager.numberOfGlyphs {
                let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let point = NSPoint(x: 0, y: line.minY + textView.textContainerOrigin.y + anchor.offsetFromLine)
                targetY = clipView.convert(point, from: textView).y
            }
            let visibleRectAtTarget = NSRect(
                x: 0,
                y: max(0, targetY - textView.textContainerOrigin.y - 64),
                width: max(1, container.containerSize.width),
                height: max(1, clipView.bounds.height + 192)
            )
            manager.ensureLayout(forBoundingRect: visibleRectAtTarget, in: container)
        }
        let docHeight: CGFloat
        if let manager = textView.layoutManager, let container = textView.textContainer {
            docHeight = max(
                textView.bounds.height,
                manager.usedRect(for: container).maxY + textView.textContainerOrigin.y + textView.textContainerInset.height
            )
        } else {
            docHeight = textView.bounds.height
        }
        let safeX = anchor.origin.x.isFinite ? floor(anchor.origin.x) : 0
        let safeTargetY = targetY.isFinite ? targetY : (anchor.origin.y.isFinite ? anchor.origin.y : 0)
        let safeDocHeight = docHeight.isFinite ? docHeight : 0
        let safeClipHeight = clipView.bounds.height.isFinite ? clipView.bounds.height : 0
        let maxY = max(0, safeDocHeight - safeClipHeight)
        let clampedY = floor(min(max(0, safeTargetY), maxY))
        guard clampedY.isFinite else { return }
        if textView.frame.height + 0.5 < safeDocHeight {
            var frame = textView.frame
            frame.size.height = ceil(safeDocHeight)
            textView.frame = frame
        }
        if abs(clipView.bounds.origin.x - safeX) > 0.5
            || abs(clipView.bounds.origin.y - clampedY) > 0.5 {
            clipView.setBoundsOrigin(NSPoint(x: safeX, y: clampedY))
            reflectScrolledClipView(clipView)
        }
        textView.setNeedsDisplay(textView.visibleRect)
    }
}

final class EditorScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static func knobColor(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor.black.withAlphaComponent(0.24)
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Keep the overlay slot completely transparent.
    }

    override func drawKnob() {
        let knobRect = rect(for: .knob)
        guard !knobRect.isEmpty else { return }
        let radius = min(knobRect.width, knobRect.height) / 2
        let path = NSBezierPath(roundedRect: knobRect, xRadius: radius, yRadius: radius)
        Self.knobColor(for: effectiveAppearance).setFill()
        path.fill()
    }
}

/// Installs `EditorScroller` on the enclosing `NSScrollView` of a SwiftUI
/// `ScrollView` so every scrollbar across the app shares the exact same color.
struct EditorScrollerInstaller: NSViewRepresentable {
    var isDark: Bool? = nil

    func makeNSView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isDark = isDark
        return view
    }

    func updateNSView(_ nsView: InstallerView, context: Context) {
        nsView.isDark = isDark
        nsView.installIfNeeded()
    }

    final class InstallerView: NSView {
        var isDark: Bool?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installIfNeeded()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            installIfNeeded()
        }

        func installIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .overlay
            scrollView.verticalScrollElasticity = .allowed
            if !(scrollView.verticalScroller is EditorScroller) {
                let scroller = EditorScroller()
                scroller.scrollerStyle = .overlay
                scrollView.verticalScroller = scroller
            }
            if let isDark {
                let target = NSAppearance(named: isDark ? .darkAqua : .aqua)
                if scrollView.verticalScroller?.appearance !== target {
                    scrollView.verticalScroller?.appearance = target
                }
            }
        }
    }
}

struct EditorTextView: NSViewRepresentable {
    private static let darkAppearance = NSAppearance(named: .darkAqua)
    private static let lightAppearance = NSAppearance(named: .aqua)

    let noteId: String
    let documentRevision: Int
    let preferences: WritingPreferences
    let noteFontSize: Double
    let isDark: Bool
    var topContentInset: CGFloat = 104
    var topSafeZoneHeight: CGFloat = 58
    var bottomContentInset: CGFloat = 56
    var isEditorHidden: Bool = false
    var focusRequestRevision: Int = 0
    @Binding var linkRequest: LinkRequest?
    let undoManager: UndoManager
    let commandRelay: EditorCommandRelay
    let onDocumentChanged: () -> Void
    var onContentEmptyChanged: ((Bool) -> Void)? = nil
    let onSelectNote: (String) -> Void
    let toggleNotes: () -> Void
    let setNotesVisible: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> EditorScrollView {
        let scrollView = EditorScrollView()
        scrollView.editorMaxWidth = CGFloat(preferences.editorMaxWidth)
        scrollView.verticalInset = topContentInset
        scrollView.setNotesVisible = setNotesVisible
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.drawsBackground = true
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller = EditorScroller()
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.borderType = .noBorder
        scrollView.appearance = isDark ? Self.darkAppearance : Self.lightAppearance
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
        textView.allowsDocumentBackgroundColorChange = false
        textView.usesFontPanel = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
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
        let layoutManager = PixelSnappingLayoutManager()
        layoutManager.backingScaleFactor = NSScreen.main?.backingScaleFactor ?? 2.0
        layoutManager.allowsNonContiguousLayout = true
        layoutManager.backgroundLayoutEnabled = false
        textView.textContainer?.replaceLayoutManager(layoutManager)
        textView.applyResolvedSelectionAttributes(for: scrollView.appearance ?? textView.effectiveAppearance)
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.displaysLinkToolTips = false
        textView.isIncrementalSearchingEnabled = false
        textView.textContainer?.widthTracksTextView = false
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
        let initialMarkdown = String(NeatelleCore.bodyString())
        let resolvedNoteId = noteId.isEmpty ? String(NeatelleCore.activeNoteIdString()) : noteId
        coordinator.loadMarkdown(initialMarkdown, into: textView, noteId: resolvedNoteId, revision: documentRevision)
        coordinator.startObservingInputSource(for: textView)
        if focusRequestRevision > 0 && !isEditorHidden {
            coordinator.lastHandledFocusRequest = focusRequestRevision
            coordinator.focusEditor(textView, placeCursorAtStart: true)
        } else {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                if window.firstResponder == nil || window.firstResponder === window {
                    window.makeFirstResponder(textView)
                }
            }
        }
        return scrollView
    }

    static func dismantleNSView(_ nsView: EditorScrollView, coordinator: Coordinator) {
        coordinator.flushPendingSync()
        if coordinator.parent.commandRelay.coordinator === coordinator {
            coordinator.parent.commandRelay.disconnect()
        }
        if let textView = nsView.documentView as? MarkdownTextView {
            textView.disposeAllCodeBlockViews()
            coordinator.teardown(in: textView)
        }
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
        scrollView.setNotesVisible = setNotesVisible

        let targetAppearance = isDark ? Self.darkAppearance : Self.lightAppearance
        if scrollView.appearance !== targetAppearance {
            scrollView.appearance = targetAppearance
        }

        let needsReload = context.coordinator.currentNoteId != noteId || context.coordinator.lastDocumentRevision != documentRevision
        let needsStyle = !needsReload && (context.coordinator.lastPreferences != preferences || context.coordinator.lastNoteFontSize != noteFontSize || context.coordinator.lastIsDark != isDark)

        let wasHidden = scrollView.isHidden
        if scrollView.isHidden != isEditorHidden || textView.isHidden != isEditorHidden {
            scrollView.isHidden = isEditorHidden
            textView.isHidden = isEditorHidden
            if isEditorHidden {
                context.coordinator.flushPendingSync()
                textView.disposeAllCodeBlockViews()
                context.coordinator.releaseHiddenEditorMemory(in: textView)
                if let window = textView.window, window.firstResponder === textView {
                    window.makeFirstResponder(nil)
                }
                textView.window?.invalidateCursorRects(for: textView)
                NSCursor.arrow.set()
            } else if wasHidden {
                textView.window?.invalidateCursorRects(for: textView)
            }
        }

        if isEditorHidden {
            return
        }

        if needsReload {
            let markdown = String(NeatelleCore.bodyString())
            let loaded = context.coordinator.loadMarkdown(markdown, into: textView, noteId: noteId, revision: documentRevision)
            if !loaded {
                textView.syncCodeBlockViews()
            }
        } else if needsStyle {
            context.coordinator.attachCodeBlockDelegates(in: textView, syncViews: false)
            context.coordinator.applyVisualStyles(to: textView)
        }

        if context.coordinator.lastHandledFocusRequest != focusRequestRevision {
            context.coordinator.lastHandledFocusRequest = focusRequestRevision
            context.coordinator.focusEditor(textView, placeCursorAtStart: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var parent: EditorTextView
        var currentNoteId: String = ""
        var lastDocumentRevision: Int = -1
        var lastHandledFocusRequest: Int = 0
        var lastSerializedMarkdown: String?
        var lastPreferences: WritingPreferences?
        var lastNoteFontSize: Double?
        var lastIsDark: Bool?

        private struct StyleSignature: Equatable {
            let preferences: WritingPreferences
            let noteFontSize: Double
            let isDark: Bool
        }

        private struct FontKey: Hashable {
            let heading: Int
            let bold: Bool
            let italic: Bool
            let inlineCode: Bool
        }

        private var cachedStyleSignature: StyleSignature?
        private var cachedBaseFont: NSFont?
        private var cachedParagraphStyle: NSParagraphStyle?
        private var cachedRTLParagraphStyle: NSParagraphStyle?
        private var cachedInkColor: NSColor?
        private var cachedBackgroundColor: NSColor?
        private var cachedLinkColor: NSColor?
        private var cachedInlineCodeBackgroundColor: NSColor?
        private var cachedInlineCodeInkColor: NSColor?
        private var cachedCodeFont: NSFont?
        private var cachedCodeInkColor: NSColor?
        private var cachedPlainRunAttributes: [NSAttributedString.Key: Any]?
        private var cachedRTLPlainRunAttributes: [NSAttributedString.Key: Any]?
        private var cachedFonts: [FontKey: NSFont] = [:]
        private var currentKeyboardDirection: NSWritingDirection = KeyboardInputDirection.current()
        nonisolated(unsafe) private var inputSourceObserver: NSObjectProtocol?

        private var effectiveFontSize: CGFloat {
            CGFloat(parent.noteFontSize > 0 ? parent.noteFontSize : parent.preferences.fontSize)
        }
        private var applyingMarkdown = false
        private var pendingUserUndoRegistration = false
        private var pendingLinkSpansAfterEdit: [CoreMarkdownSpan]?
        private var pastedLinkSpans: [CoreMarkdownSpan] = []
        private var pendingTypingAttributes: [NSAttributedString.Key: Any]?
        fileprivate var needsFullStylePass = false
        private var undoCoalesceState = NeatelleCore.UndoCoalesceState()
        private let undoCoalesceWindow: TimeInterval = 1.0
        private var pendingUndoBeforeMarkdown: String?
        private var pendingUndoBeforeSelection = NSRange(location: 0, length: 0)
        private var pendingUndoActionName = ""
        private var pendingCoreSyncWorkItem: DispatchWorkItem?
        private var pendingCoreSyncMarkdown: String?
        private var lastReportedEmpty: Bool?

        private func reportContentEmptyIfNeeded(for markdown: String) {
            let isEmpty = NeatelleCore.isNoteBodyEmpty(std.string(markdown))
            if lastReportedEmpty != isEmpty {
                lastReportedEmpty = isEmpty
                parent.onContentEmptyChanged?(isEmpty)
            }
        }

        init(parent: EditorTextView) {
            self.parent = parent
        }

        /// Rebuilds the fonts, colors, and paragraph style only when appearance
        /// or writing settings change. Style passes otherwise reuse the same
        /// immutable objects instead of allocating fonts for every text run.
        private func refreshStyleCacheIfNeeded() {
            let signature = StyleSignature(
                preferences: parent.preferences,
                noteFontSize: parent.noteFontSize,
                isDark: parent.isDark
            )
            guard cachedStyleSignature != signature else { return }
            cachedStyleSignature = signature

            let fontSize = effectiveFontSize
            let baseFont = NSFont(name: parent.preferences.fontFamily, size: fontSize)
                ?? NSFont(name: "Georgia", size: fontSize)
                ?? NSFont.systemFont(ofSize: fontSize)
            cachedBaseFont = baseFont

            let ltrStyle = NSMutableParagraphStyle()
            ltrStyle.lineSpacing = CGFloat(parent.preferences.lineSpacing)
            ltrStyle.paragraphSpacing = CGFloat(parent.preferences.paragraphSpacing)
            ltrStyle.baseWritingDirection = .leftToRight
            switch parent.preferences.textAlignment {
            case "center": ltrStyle.alignment = .center
            case "right": ltrStyle.alignment = .right
            case "justified": ltrStyle.alignment = .justified
            default: ltrStyle.alignment = .left
            }
            cachedParagraphStyle = ltrStyle.copy() as? NSParagraphStyle ?? ltrStyle

            let rtlStyle = NSMutableParagraphStyle()
            rtlStyle.lineSpacing = CGFloat(parent.preferences.lineSpacing)
            rtlStyle.paragraphSpacing = CGFloat(parent.preferences.paragraphSpacing)
            rtlStyle.baseWritingDirection = .rightToLeft
            switch parent.preferences.textAlignment {
            case "center": rtlStyle.alignment = .center
            case "justified": rtlStyle.alignment = .justified
            default: rtlStyle.alignment = .right
            }
            cachedRTLParagraphStyle = rtlStyle.copy() as? NSParagraphStyle ?? rtlStyle

            let theme = NeatelleCore.editorThemeColors(parent.isDark)
            cachedBackgroundColor = NSColor(calibratedRed: theme.background.r,
                                           green: theme.background.g,
                                           blue: theme.background.b, alpha: 1)
            cachedInkColor = NSColor(calibratedRed: theme.ink.r,
                                     green: theme.ink.g,
                                     blue: theme.ink.b, alpha: 1)
            cachedInlineCodeBackgroundColor = NSColor(calibratedRed: theme.inlineCodeBackground.r,
                                                      green: theme.inlineCodeBackground.g,
                                                      blue: theme.inlineCodeBackground.b, alpha: 1)
            cachedLinkColor = NSColor(calibratedRed: theme.link.r,
                                      green: theme.link.g,
                                      blue: theme.link.b, alpha: 1)
            cachedInlineCodeInkColor = parent.isDark
                ? NSColor(calibratedWhite: 0.92, alpha: 1)
                : NSColor(calibratedWhite: 0.16, alpha: 1)
            cachedCodeFont = NSFont.monospacedSystemFont(ofSize: max(9, fontSize - 2), weight: .regular)
            cachedCodeInkColor = NSColor(calibratedWhite: 0.80, alpha: 1)
            cachedPlainRunAttributes = [
                .font: baseFont,
                .foregroundColor: cachedInkColor ?? NSColor.labelColor,
                .paragraphStyle: cachedParagraphStyle ?? NSParagraphStyle.default
            ]
            cachedRTLPlainRunAttributes = [
                .font: baseFont,
                .foregroundColor: cachedInkColor ?? NSColor.labelColor,
                .paragraphStyle: cachedRTLParagraphStyle ?? NSParagraphStyle.default
            ]
            cachedFonts.removeAll(keepingCapacity: true)
        }

        private func baseFont() -> NSFont {
            refreshStyleCacheIfNeeded()
            return cachedBaseFont ?? NSFont.systemFont(ofSize: effectiveFontSize)
        }

        private func paragraphStyle(for direction: NSWritingDirection = .leftToRight) -> NSParagraphStyle {
            refreshStyleCacheIfNeeded()
            if direction == .rightToLeft {
                return cachedRTLParagraphStyle ?? cachedParagraphStyle ?? NSParagraphStyle.default
            }
            return cachedParagraphStyle ?? NSParagraphStyle.default
        }

        fileprivate func startObservingInputSource(for textView: MarkdownTextView) {
            guard inputSourceObserver == nil else { return }
            currentKeyboardDirection = KeyboardInputDirection.current()
            inputSourceObserver = NotificationCenter.default.addObserver(
                forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self, weak textView] _ in
                Task { @MainActor [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.handleKeyboardInputSourceChanged(in: textView)
                }
            }
        }

        private func handleKeyboardInputSourceChanged(in textView: MarkdownTextView) {
            let direction = KeyboardInputDirection.current()
            currentKeyboardDirection = direction
            let style = paragraphStyle(for: direction)
            textView.defaultParagraphStyle = style
            guard !applyingMarkdown else { return }
            guard let storage = textView.textStorage else {
                textView.typingAttributes[.paragraphStyle] = style
                return
            }
            let selection = textView.selectedRange()
            let nsString = storage.string as NSString
            if storage.length == 0 {
                textView.typingAttributes[.paragraphStyle] = style
                return
            }
            let safeLoc = min(max(selection.location, 0), nsString.length)
            let pRange = nsString.paragraphRange(for: NSRange(location: safeLoc, length: 0))
            if KeyboardInputDirection.isParagraphEmpty(in: nsString, paragraphRange: pRange) {
                textView.typingAttributes[.paragraphStyle] = style
                if pRange.length > 0 {
                    textView.undoManager?.disableUndoRegistration()
                    storage.addAttribute(.paragraphStyle, value: style, range: pRange)
                    textView.undoManager?.enableUndoRegistration()
                }
                textView.needsDisplay = true
            }
        }

        fileprivate func releaseHiddenEditorMemory(in textView: MarkdownTextView) {
            pendingLinkSpansAfterEdit = nil
            pastedLinkSpans.removeAll(keepingCapacity: false)
            pendingTypingAttributes = nil
            pendingUndoBeforeMarkdown = nil
            pendingUndoBeforeSelection = NSRange(location: 0, length: 0)
            pendingUndoActionName = ""
            lastSerializedMarkdown = nil
            currentNoteId = ""
            lastDocumentRevision = -1
            cachedFonts.removeAll(keepingCapacity: false)
            cachedStyleSignature = nil
            cachedBaseFont = nil
            cachedParagraphStyle = nil
            cachedRTLParagraphStyle = nil
            cachedInkColor = nil
            cachedBackgroundColor = nil
            cachedLinkColor = nil
            cachedInlineCodeBackgroundColor = nil
            cachedInlineCodeInkColor = nil
            cachedCodeFont = nil
            cachedCodeInkColor = nil
            cachedPlainRunAttributes = nil
            cachedRTLPlainRunAttributes = nil
            textView.textStorage?.setAttributedString(NSAttributedString())
        }

        fileprivate func teardown(in textView: MarkdownTextView) {
            if let observer = inputSourceObserver {
                NotificationCenter.default.removeObserver(observer)
                inputSourceObserver = nil
            }
            pendingCoreSyncWorkItem?.cancel()
            pendingCoreSyncWorkItem = nil
            pendingCoreSyncMarkdown = nil
            pendingLinkSpansAfterEdit = nil
            pastedLinkSpans.removeAll(keepingCapacity: false)
            pendingTypingAttributes = nil
            pendingUndoBeforeMarkdown = nil
            pendingUndoBeforeSelection = NSRange(location: 0, length: 0)
            pendingUndoActionName = ""
            lastSerializedMarkdown = nil
            currentNoteId = ""
            lastDocumentRevision = -1
            cachedFonts.removeAll(keepingCapacity: false)
            cachedStyleSignature = nil
            cachedBaseFont = nil
            cachedParagraphStyle = nil
            cachedRTLParagraphStyle = nil
            cachedInkColor = nil
            cachedBackgroundColor = nil
            cachedLinkColor = nil
            cachedInlineCodeBackgroundColor = nil
            cachedInlineCodeInkColor = nil
            cachedCodeFont = nil
            cachedCodeInkColor = nil
            cachedPlainRunAttributes = nil
            cachedRTLPlainRunAttributes = nil
            textView.delegate = nil
            textView.sharedUndoManager = nil
            textView.toggleSpanAction = nil
            textView.setHeadingAction = nil
            textView.toggleListAction = nil
            textView.requestLink = nil
            textView.toggleNotes = nil
            textView.textStorage?.setAttributedString(NSAttributedString())
        }

        fileprivate func scheduleCoreSync(markdown: String) {
            pendingCoreSyncMarkdown = markdown
            pendingCoreSyncWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.flushPendingSync()
            }
            pendingCoreSyncWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.375, execute: item)
        }

        func flushPendingSync() {
            pendingCoreSyncWorkItem?.cancel()
            pendingCoreSyncWorkItem = nil
            guard let markdown = pendingCoreSyncMarkdown else { return }
            pendingCoreSyncMarkdown = nil
            NeatelleCore.setBody(std.string(markdown))
            parent.onDocumentChanged()
        }

        func focusEditor(_ textView: MarkdownTextView, placeCursorAtStart: Bool) {
            let targetRange = NSRange(location: 0, length: 0)
            let applyFocus = { @MainActor [weak self, weak textView] in
                guard let self, let textView, !textView.isHidden,
                      textView.enclosingScrollView?.isHidden != true,
                      let window = textView.window,
                      window.attachedSheet == nil else { return }
                if placeCursorAtStart {
                    if textView.selectedRange() != targetRange {
                        textView.setSelectedRange(targetRange)
                    }
                    textView.scrollRangeToVisible(targetRange)
                }
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
                if textView.typingAttributes[.paragraphStyle] == nil {
                    textView.typingAttributes[.paragraphStyle] = self.paragraphStyle(for: self.currentKeyboardDirection)
                }
                textView.needsDisplay = true
            }
            applyFocus()
            DispatchQueue.main.async {
                applyFocus()
            }
        }

        @discardableResult
        fileprivate func loadMarkdown(_ markdown: String, into textView: MarkdownTextView, noteId: String, revision: Int) -> Bool {
            if currentNoteId == noteId && lastSerializedMarkdown == markdown {
                lastDocumentRevision = revision
                if lastPreferences != parent.preferences || lastNoteFontSize != parent.noteFontSize || lastIsDark != parent.isDark {
                    attachCodeBlockDelegates(in: textView, syncViews: false)
                    applyVisualStyles(to: textView)
                }
                return false
            }
            let switchingNote = !currentNoteId.isEmpty && currentNoteId != noteId
            pendingCoreSyncWorkItem?.cancel()
            pendingCoreSyncWorkItem = nil
            pendingCoreSyncMarkdown = nil
            applyingMarkdown = true
            undoCoalesceState = NeatelleCore.UndoCoalesceState()
            pendingUndoBeforeMarkdown = nil
            pendingUndoBeforeSelection = NSRange(location: 0, length: 0)
            pendingUndoActionName = ""
            pendingUserUndoRegistration = false
            pendingLinkSpansAfterEdit = nil
            pendingTypingAttributes = nil
            currentNoteId = noteId
            lastDocumentRevision = revision
            NeatelleCore.clearTextUndoHistory(std.string(noteId))
            textView.disposeAllCodeBlockViews()
            let parsed = MarkdownPresentationAdapter.parse(markdown)
            let styleSettingsChanged = lastPreferences != parent.preferences
                || lastNoteFontSize != parent.noteFontSize
                || lastIsDark != parent.isDark
            refreshStyleCacheIfNeeded()
            let fontSize = effectiveFontSize
            let baseFont = baseFont()
            let ink = editorInkColor()
            let background = editorBackgroundColor()
            let link = linkColor()
            let activeParagraphStyle = paragraphStyle(for: currentKeyboardDirection)
            if styleSettingsChanged {
                textView.backgroundColor = background
                textView.enclosingScrollView?.backgroundColor = background
                textView.insertionPointColor = ink
                textView.font = baseFont
                textView.textColor = ink
                textView.defaultParagraphStyle = activeParagraphStyle
                textView.linkTextAttributes = [
                    .foregroundColor: link,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .cursor: NSCursor.pointingHand
                ]
                textView.applyResolvedSelectionAttributes(for: textView.effectiveAppearance)
            }
            lastPreferences = parent.preferences
            lastNoteFontSize = parent.noteFontSize
            lastIsDark = parent.isDark

            var foundInlineCode = false
            if parsed.length > 0 {
                foundInlineCode = applyInlineStyles(
                    in: parsed,
                    range: NSRange(location: 0, length: parsed.length),
                    baseFont: baseFont,
                    baseFontSize: fontSize,
                    ink: ink,
                    link: link,
                    isFreshLoad: true,
                    caretLocation: 0
                )
            }
            textView.hasInlineCodeSpans = foundInlineCode

            let undoManager = textView.undoManager
            if switchingNote {
                undoManager?.removeAllActions()
            }
            undoManager?.disableUndoRegistration()
            if let layoutManager = textView.layoutManager {
                let newStorage = NSTextStorage(attributedString: parsed)
                newStorage.delegate = textView.textStorage?.delegate
                layoutManager.replaceTextStorage(newStorage)
            } else {
                textView.textStorage?.setAttributedString(parsed)
            }
            attachCodeBlockDelegates(in: textView, syncViews: false)
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            if textView.hasCodeBlockAttachments, let storage = textView.textStorage {
                applyCodeStyles(in: storage, baseFontSize: fontSize)
            }
            undoManager?.enableUndoRegistration()
            lastSerializedMarkdown = markdown
            reportContentEmptyIfNeeded(for: markdown)
            var nextTypingAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: activeParagraphStyle
            ]
            updateTypingAttributes(for: textView, baseFont: baseFont, ink: ink, paragraphStyle: activeParagraphStyle, defaults: &nextTypingAttributes)
            if textView.hasCodeBlockAttachments {
                textView.syncCodeBlockViews(forceScan: true)
            }
            textView.window?.invalidateCursorRects(for: textView)
            if styleSettingsChanged {
                textView.setNeedsDisplay(textView.visibleRect)
            }
            textView.ensureViewportLayout()
            applyingMarkdown = false
            return true
        }

        fileprivate func attachCodeBlockDelegates(in textView: MarkdownTextView, syncViews: Bool = true) {
            let wrapLines = parent.preferences.codeWordWrap
            var foundCodeBlock = false
            if let storage = textView.textStorage, storage.length > 0 {
                let fullRange = NSRange(location: 0, length: storage.length)
                storage.enumerateAttribute(.attachment, in: fullRange) { value, _, _ in
                    guard let attachment = value as? CodeBlockAttachment else { return }
                    foundCodeBlock = true
                    attachment.hostTextView = textView
                    attachment.coordinator = self
                    if attachment.wrapLines != wrapLines {
                        attachment.wrapLines = wrapLines
                        attachment.invalidateCachedHeight()
                        attachment.activeView?.updateWrapMode()
                    }
                }
            }
            textView.hasCodeBlockAttachments = foundCodeBlock
            if syncViews {
                textView.syncCodeBlockViews(forceScan: true)
            }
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
            guard selection.length == 0,
                  NeatelleCore.slashCodeTrigger(std.string(storage.string), Int64(selection.location)) else { return false }
            let nsString = storage.string as NSString
            let probeRange = NSRange(location: selection.location - 5, length: 5)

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
            // Plain prose cannot change under a live parse. Skip the C++ parse
            // unless the visible text still contains raw Markdown markers.
            let needsLiveParse = NeatelleCore.markdownNeedsLiveParse(std.string(storage.string))
            let parsed = needsLiveParse ? NeatelleCore.parseMarkdownDoc(std.string(serialized)) : nil

            let didReparseText = parsed.map { MarkdownPresentationAdapter.plainText(for: $0) != storage.string } ?? false
            if didReparseText, let parsed {
                let reparsed = MarkdownPresentationAdapter.attributedText(for: parsed)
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
                let mappedStart = MarkdownPresentationAdapter.displayLength(ofPrefix: prefixAttributed)

                let endPrefixAttributed = storage.attributedSubstring(from: NSRange(location: 0, length: safeEnd))
                let mappedEnd = safeEnd == safeStart
                    ? mappedStart
                    : MarkdownPresentationAdapter.displayLength(ofPrefix: endPrefixAttributed)

                storage.setAttributedString(reparsed)
                attachCodeBlockDelegates(in: textView, syncViews: false)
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
            if let markdownTextView = notification.object as? MarkdownTextView,
               markdownTextView.isDragSelecting {
                return
            }
            if !applyingMarkdown && !pendingUserUndoRegistration {
                undoCoalesceState = NeatelleCore.UndoCoalesceState()
                pendingTypingAttributes = nil
            }
            guard !applyingMarkdown,
                  let textView = notification.object as? MarkdownTextView,
                  let storage = textView.textStorage else { return }
            let selection = textView.selectedRange()
            guard selection.length == 0 else { return }
            let nsString = storage.string as NSString
            let safeLoc = min(max(selection.location, 0), nsString.length)
            let pRange = nsString.paragraphRange(for: NSRange(location: safeLoc, length: 0))
            let isEmptyParagraph = storage.length == 0 || KeyboardInputDirection.isParagraphEmpty(in: nsString, paragraphRange: pRange)
            if isEmptyParagraph {
                textView.typingAttributes[.paragraphStyle] = paragraphStyle(for: currentKeyboardDirection)
            }
            guard selection.location > 0 else { return }
            // Walk past any consecutive blank lines after a code block so every
            // empty line below a block (1st, 2nd, 3rd, etc.) keeps normal body
            // font metrics and caret height instead of collapsing.
            var probe = selection.location - 1
            while probe > 0 {
                let ch = nsString.character(at: probe)
                if ch == 10 || ch == 13 {
                    probe -= 1
                } else {
                    break
                }
            }
            let isAfterCodeBlock = storage.attribute(.attachment, at: probe, effectiveRange: nil) is CodeBlockAttachment
            if isAfterCodeBlock && (isEmptyParagraph || selection.location - 1 == probe) {
                textView.typingAttributes = [
                    .font: baseFont(),
                    .foregroundColor: editorInkColor(),
                    .paragraphStyle: paragraphStyle(for: currentKeyboardDirection)
                ]
            }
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
            let edit = NeatelleCore.listNewlineEdit(
                std.string(line),
                Int64(selection.location - lineRange.location)
            )
            guard edit.handled else { return false }
            textView.insertText(
                String(edit.replacement),
                replacementRange: NSRange(
                    location: lineRange.location + Int(edit.location),
                    length: Int(edit.length)
                )
            )
            return true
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
            pendingLinkSpansAfterEdit = MarkdownPresentationAdapter.fromCppSpans(
                NeatelleCore.remapSpansAfterEdit(
                    MarkdownPresentationAdapter.toCppSpans(MarkdownPresentationAdapter.linkSpans(from: storage)),
                    Int64(changeStart),
                    Int64(affectedCharRange.length),
                    Int64(replacementLength)
                )
            )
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
                    next[.backgroundColor] = nil
                default: break
                }
                let fontSize = effectiveFontSize
                let baseFont = baseFont()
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
            let scrollView = textView.enclosingScrollView
            let editorScrollView = scrollView as? EditorScrollView
            let markdownTextView = textView as? MarkdownTextView
            let savedOrigin = scrollView?.contentView.bounds.origin
            let wasScrollSuppressing = editorScrollView?.isSuppressingAutoScroll ?? false
            let wasTextSuppressing = markdownTextView?.isSuppressingAutoScroll ?? false
            editorScrollView?.isSuppressingAutoScroll = true
            markdownTextView?.isSuppressingAutoScroll = true
            defer {
                editorScrollView?.isSuppressingAutoScroll = wasScrollSuppressing
                markdownTextView?.isSuppressingAutoScroll = wasTextSuppressing
            }
            applyingMarkdown = true
            let nsString = storage.string as NSString
            let safeTarget = NSIntersectionRange(target, NSRange(location: 0, length: storage.length))
            let styleScope = nsString.paragraphRange(for: safeTarget)
            storage.beginEditing()
            storage.removeAttribute(attrKey, range: styleScope)
            for span in updatedSpans where span.kind == kind {
                let fullSpanRange = NSRange(location: span.start, length: span.length)
                let range = NSIntersectionRange(fullSpanRange, styleScope)
                guard range.length > 0 else { continue }
                if kind == "inlineCode" {
                    for subRange in MarkdownTextView.nonNewlineSubranges(in: nsString, range: range) {
                        storage.addAttribute(attrKey, value: true, range: subRange)
                    }
                } else {
                    storage.addAttribute(attrKey, value: true, range: range)
                }
            }
            storage.endEditing()
            textView.setSelectedRange(target)
            publishDocument(from: textView)
            applyVisualStyles(to: textView, scope: styleScope)
            textView.didChangeText()
            if let scrollView, let savedOrigin, let docView = scrollView.documentView {
                let clipView = scrollView.contentView
                let maxY = max(0, docView.bounds.height - clipView.bounds.height)
                let clampedOrigin = NSPoint(x: savedOrigin.x, y: min(max(0, savedOrigin.y), maxY))
                if abs(clipView.bounds.origin.y - clampedOrigin.y) > 0.5
                    || abs(clipView.bounds.origin.x - clampedOrigin.x) > 0.5 {
                    clipView.setBoundsOrigin(clampedOrigin)
                    scrollView.reflectScrolledClipView(clipView)
                }
            }
            applyingMarkdown = false
        }

        func setHeading(_ level: Int, in textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let selection = textView.selectedRange()
            let content = NeatelleCore.lineContentRange(
                std.string(storage.string),
                Int64(selection.location),
                Int64(selection.length)
            )
            let target = NSRange(location: Int(content.start), length: Int(content.length))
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
            let selection = textView.selectedRange()
            let result = NeatelleCore.toggleListEdits(
                std.string(storage.string),
                Int64(selection.location),
                Int64(selection.length),
                numbered
            )

            prepareProgrammaticUndo(in: textView, actionName: numbered ? "Numbered List" : "Bulleted List")
            defer { textView.undoManager?.enableUndoRegistration() }
            applyingMarkdown = true
            storage.beginEditing()

            let inlineKeys: [NSAttributedString.Key] = [
                .neatelleBold, .neatelleItalic, .neatelleUnderline,
                .neatelleStrike, .neatelleInlineCode, .link
            ]
            // Edits arrive in application order (descending location) so each
            // replacement keeps the remaining ranges valid.
            for edit in result.edits {
                let replacement = String(edit.replacement)
                storage.replaceCharacters(
                    in: NSRange(location: Int(edit.location), length: Int(edit.length)),
                    with: replacement
                )
                let insertedLength = (replacement as NSString).length
                if insertedLength > 0 {
                    let insertedRange = NSRange(location: Int(edit.location), length: insertedLength)
                    for key in inlineKeys {
                        storage.removeAttribute(key, range: insertedRange)
                    }
                }
            }

            storage.endEditing()
            textView.setSelectedRange(NSRange(location: Int(result.cursor), length: 0))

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

        private func editorBackgroundColor() -> NSColor {
            refreshStyleCacheIfNeeded()
            return cachedBackgroundColor
                ?? NSColor(calibratedRed: 1, green: 1, blue: 1, alpha: 1)
        }

        private func editorInkColor() -> NSColor {
            refreshStyleCacheIfNeeded()
            return cachedInkColor
                ?? NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 1)
        }

        private func inlineCodeBackgroundColor() -> NSColor {
            refreshStyleCacheIfNeeded()
            return cachedInlineCodeBackgroundColor
                ?? NSColor(calibratedWhite: 0.9, alpha: 1)
        }

        private func inlineCodeInkColor() -> NSColor {
            refreshStyleCacheIfNeeded()
            return cachedInlineCodeInkColor
                ?? NSColor(calibratedWhite: 0.16, alpha: 1)
        }

        private func linkColor() -> NSColor {
            refreshStyleCacheIfNeeded()
            return cachedLinkColor
                ?? NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1)
        }

        func applyVisualStyles(to textView: NSTextView, scope: NSRange? = nil, isFreshLoad: Bool = false) {
            NeatelleLogger.trackRate("Coordinator.applyVisualStyles", category: "Editor")
            let styleSettingsChanged = lastPreferences != parent.preferences
                || lastNoteFontSize != parent.noteFontSize
                || lastIsDark != parent.isDark
            refreshStyleCacheIfNeeded()
            let fontSize = effectiveFontSize
            let baseFont = baseFont()
            let ink = editorInkColor()
            let background = editorBackgroundColor()
            let link = linkColor()
            let activeParagraphStyle = paragraphStyle(for: currentKeyboardDirection)

            if styleSettingsChanged {
                textView.backgroundColor = background
                textView.enclosingScrollView?.backgroundColor = background
                textView.insertionPointColor = ink
                textView.font = baseFont
                textView.textColor = ink
                textView.defaultParagraphStyle = activeParagraphStyle
                textView.linkTextAttributes = [
                    .foregroundColor: link,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .cursor: NSCursor.pointingHand
                ]
                (textView as? MarkdownTextView)?.applyResolvedSelectionAttributes(for: textView.effectiveAppearance)
            }
            var nextTypingAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: activeParagraphStyle
            ]
            lastPreferences = parent.preferences
            lastNoteFontSize = parent.noteFontSize
            lastIsDark = parent.isDark

            guard let storage = textView.textStorage, storage.length > 0 else {
                (textView as? MarkdownTextView)?.hasInlineCodeSpans = false
                textView.typingAttributes = pendingTypingAttributes ?? nextTypingAttributes
                return
            }
            let entire = NSRange(location: 0, length: storage.length)
            let targetRange = scope.map { NSIntersectionRange($0, entire) } ?? entire
            var hasLocalAttachment = false
            if targetRange.length > 0 {
                if scope != nil {
                    hasLocalAttachment = storage.containsAttachments(in: targetRange)
                }
                textView.undoManager?.disableUndoRegistration()
                storage.beginEditing()
                if !isFreshLoad {
                    storage.removeAttribute(.backgroundColor, range: targetRange)
                    storage.removeAttribute(.underlineStyle, range: targetRange)
                    storage.removeAttribute(.strikethroughStyle, range: targetRange)
                }

                let foundInlineCode = applyInlineStyles(in: storage, range: targetRange, baseFont: baseFont,
                                                        baseFontSize: fontSize, ink: ink, link: link,
                                                        isFreshLoad: isFreshLoad,
                                                        caretLocation: textView.selectedRange().location)
                if let markdownTextView = textView as? MarkdownTextView {
                    if scope == nil {
                        markdownTextView.hasInlineCodeSpans = foundInlineCode
                    } else if foundInlineCode {
                        markdownTextView.hasInlineCodeSpans = true
                    }
                }
                if scope == nil || hasLocalAttachment {
                    applyCodeStyles(in: storage, baseFontSize: fontSize)
                }
                storage.endEditing()
                textView.undoManager?.enableUndoRegistration()
            }
            if let pending = pendingTypingAttributes {
                textView.typingAttributes = pending
            } else {
                updateTypingAttributes(for: textView, baseFont: baseFont, ink: ink, paragraphStyle: activeParagraphStyle,
                                       defaults: &nextTypingAttributes)
            }
            if let markdownTextView = textView as? MarkdownTextView,
               scope == nil || hasLocalAttachment {
                markdownTextView.syncCodeBlockViews(forceScan: true)
            }
            var hasLinks = styleSettingsChanged || scope == nil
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
            if styleSettingsChanged {
                textView.setNeedsDisplay(textView.visibleRect)
            }
        }

        private func fontFor(baseFont: NSFont, baseFontSize: CGFloat, heading: Int,
                             bold: Bool, italic: Bool, inlineCode: Bool) -> NSFont {
            refreshStyleCacheIfNeeded()
            let key = FontKey(heading: heading, bold: bold, italic: italic, inlineCode: inlineCode)
            if let cached = cachedFonts[key] {
                return cached
            }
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
            cachedFonts[key] = font
            return font
        }

        private func updateTypingAttributes(for textView: NSTextView, baseFont: NSFont, ink: NSColor,
                                            paragraphStyle: NSParagraphStyle,
                                            defaults: inout [NSAttributedString.Key: Any]) {
            guard let storage = textView.textStorage, storage.length > 0 else {
                textView.typingAttributes = defaults
                return
            }
            let nsString = storage.string as NSString
            let selection = textView.selectedRange()
            let location = min(max(selection.location, 0), storage.length)
            let probe = location == storage.length ? location - 1 : location
            let caretParagraph = nsString.paragraphRange(for: NSRange(location: location, length: 0))
            let isCaretParagraphEmpty = KeyboardInputDirection.isParagraphEmpty(in: nsString, paragraphRange: caretParagraph)
            let probeChar = nsString.character(at: probe)
            let probeIsNewline = (probeChar == 10 || probeChar == 13)

            let bold = storage.attribute(.neatelleBold, at: probe, effectiveRange: nil) as? Bool ?? false
            let italic = storage.attribute(.neatelleItalic, at: probe, effectiveRange: nil) as? Bool ?? false
            let underline = storage.attribute(.neatelleUnderline, at: probe, effectiveRange: nil) as? Bool ?? false
            let strike = storage.attribute(.neatelleStrike, at: probe, effectiveRange: nil) as? Bool ?? false
            let inlineCode = !isCaretParagraphEmpty && !probeIsNewline && (storage.attribute(.neatelleInlineCode, at: probe, effectiveRange: nil) as? Bool ?? false)
            let heading = storage.attribute(.neatelleHeading, at: probe, effectiveRange: nil) as? Int ?? 0

            if bold { defaults[.neatelleBold] = true }
            if italic { defaults[.neatelleItalic] = true }
            if underline { defaults[.neatelleUnderline] = true; defaults[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if strike { defaults[.neatelleStrike] = true; defaults[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if inlineCode { defaults[.neatelleInlineCode] = true }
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
                defaults[.font] = cachedCodeFont
                    ?? NSFont.monospacedSystemFont(ofSize: max(9, effectiveFontSize - 2),
                                                   weight: .regular)
                defaults[.foregroundColor] = ink
            }
            if isCaretParagraphEmpty {
                defaults[.paragraphStyle] = self.paragraphStyle(for: currentKeyboardDirection)
            } else if let existingStyle = storage.attribute(.paragraphStyle, at: probe, effectiveRange: nil) as? NSParagraphStyle {
                defaults[.paragraphStyle] = self.paragraphStyle(for: existingStyle.baseWritingDirection)
            } else {
                defaults[.paragraphStyle] = paragraphStyle
            }
            textView.typingAttributes = defaults
        }

        private func applyInlineStyles(in storage: NSMutableAttributedString, range targetRange: NSRange,
                                       baseFont: NSFont, baseFontSize: CGFloat, ink: NSColor,
                                       link: NSColor, isFreshLoad: Bool, caretLocation: Int) -> Bool {
            var foundInlineCode = false
            let codeInk = inlineCodeInkColor()
            let ltrStyle = paragraphStyle(for: .leftToRight)
            let rtlStyle = paragraphStyle(for: .rightToLeft)
            let ltrPlainAttrs = cachedPlainRunAttributes ?? [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: ltrStyle
            ]
            let rtlPlainAttrs = cachedRTLPlainRunAttributes ?? [
                .font: baseFont,
                .foregroundColor: ink,
                .paragraphStyle: rtlStyle
            ]
            let nsString = storage.string as NSString
            var directionCache: [Int: NSWritingDirection] = [:]
            func directionFor(location: Int) -> NSWritingDirection {
                let pRange = nsString.paragraphRange(for: NSRange(location: min(location, nsString.length), length: 0))
                if let cached = directionCache[pRange.location] {
                    return cached
                }
                let resolved: NSWritingDirection
                if !isFreshLoad,
                   pRange.location < storage.length,
                   let existing = storage.attribute(.paragraphStyle, at: pRange.location, effectiveRange: nil) as? NSParagraphStyle,
                   existing.baseWritingDirection == .rightToLeft || existing.baseWritingDirection == .leftToRight {
                    resolved = existing.baseWritingDirection
                } else if let natural = KeyboardInputDirection.naturalDirection(in: nsString, paragraphRange: pRange) {
                    resolved = natural
                } else if KeyboardInputDirection.isParagraphEmpty(in: nsString, paragraphRange: pRange),
                          caretLocation >= pRange.location && caretLocation <= NSMaxRange(pRange) {
                    resolved = currentKeyboardDirection
                } else {
                    resolved = .leftToRight
                }
                directionCache[pRange.location] = resolved
                return resolved
            }

            var updates: [(NSRange, [NSAttributedString.Key: Any])] = []
            var inlineCodeNewlineRemovals: [NSRange] = []
            storage.enumerateAttributes(in: targetRange, options: []) { attrs, range, _ in
                let direction = directionFor(location: range.location)
                let runStyle = direction == .rightToLeft ? rtlStyle : ltrStyle
                let bold = attrs[.neatelleBold] as? Bool ?? false
                let italic = attrs[.neatelleItalic] as? Bool ?? false
                let underline = attrs[.neatelleUnderline] as? Bool ?? false
                let strike = attrs[.neatelleStrike] as? Bool ?? false
                let inlineCode = attrs[.neatelleInlineCode] as? Bool ?? false
                let heading = attrs[.neatelleHeading] as? Int ?? 0
                let hasLink = attrs[.link] != nil

                if !(bold || italic || heading > 0 || inlineCode || underline || strike || hasLink) {
                    updates.append((range, direction == .rightToLeft ? rtlPlainAttrs : ltrPlainAttrs))
                    return
                }

                if inlineCode {
                    foundInlineCode = true
                    let subRanges = MarkdownTextView.nonNewlineSubranges(in: nsString, range: range)
                    let nonNewlineCoversAll = subRanges.count == 1 && subRanges[0] == range
                    if !nonNewlineCoversAll {
                        let newlineRanges = MarkdownTextView.newlineSubranges(in: nsString, range: range)
                        inlineCodeNewlineRemovals.append(contentsOf: newlineRanges)
                        let plainAttrs = direction == .rightToLeft ? rtlPlainAttrs : ltrPlainAttrs
                        for nlRange in newlineRanges {
                            updates.append((nlRange, plainAttrs))
                        }
                    }
                    var codeRunUpdates: [NSAttributedString.Key: Any] = [
                        .font: fontFor(baseFont: baseFont, baseFontSize: baseFontSize,
                                       heading: heading, bold: bold, italic: italic, inlineCode: true),
                        .foregroundColor: hasLink ? link : codeInk,
                        .paragraphStyle: runStyle
                    ]
                    if underline || hasLink {
                        codeRunUpdates[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                    if strike {
                        codeRunUpdates[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    }
                    for subRange in subRanges {
                        updates.append((subRange, codeRunUpdates))
                    }
                    return
                }

                var runUpdates: [NSAttributedString.Key: Any] = [
                    .font: (bold || italic || heading > 0)
                        ? fontFor(baseFont: baseFont, baseFontSize: baseFontSize,
                                  heading: heading, bold: bold, italic: italic, inlineCode: false)
                        : baseFont,
                    .foregroundColor: ink,
                    .paragraphStyle: runStyle
                ]
                if underline {
                    runUpdates[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                if strike {
                    runUpdates[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                if hasLink {
                    runUpdates[.foregroundColor] = link
                    runUpdates[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                updates.append((range, runUpdates))
            }
            for nlRange in inlineCodeNewlineRemovals {
                storage.removeAttribute(.neatelleInlineCode, range: nlRange)
            }
            for (range, runUpdates) in updates {
                storage.addAttributes(runUpdates, range: range)
            }
            return foundInlineCode
        }

        private func applyCodeStyles(in storage: NSTextStorage, baseFontSize: CGFloat) {
            let codeFont = cachedCodeFont
                ?? NSFont.monospacedSystemFont(ofSize: max(9, baseFontSize - 2), weight: .regular)
            let codeInk = cachedCodeInkColor ?? NSColor(calibratedWhite: 0.80, alpha: 1)
            var cursor = 0
            while cursor < storage.length {
                var range = NSRange(location: 0, length: 0)
                guard let language = storage.attribute(.neatelleCodeLanguage, at: cursor, effectiveRange: &range) as? String else {
                    cursor = max(cursor + 1, NSMaxRange(range))
                    continue
                }
                storage.addAttributes([
                    .font: codeFont,
                    .foregroundColor: codeInk
                ], range: range)
                applySyntaxColors(in: storage, range: range, language: language)
                cursor = max(cursor + 1, NSMaxRange(range))
            }
        }

        private func syntaxPalette(for language: String) -> [String: NSColor] {
            CodeBlockContainerView.syntaxPalette(for: language, dark: parent.isDark)
        }

        private func applySyntaxColors(in storage: NSTextStorage, range: NSRange, language: String) {
            let source = storage.string as NSString
            guard range.location >= 0, NSMaxRange(range) <= source.length else { return }
            let code = source.substring(with: range)
            let spans = NeatelleCore.syntaxSpans(std.string(code), std.string(language))
            let palette = syntaxPalette(for: language)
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
            let expected = links.map {
                CoreMarkdownSpan(start: $0.range.location, length: $0.range.length,
                                 kind: "link", value: $0.url.absoluteString)
            }
            var actual: [CoreMarkdownSpan] = []
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let value else { return }
                let destination = (value as? URL)?.absoluteString ?? String(describing: value)
                actual.append(CoreMarkdownSpan(start: range.location, length: range.length,
                                               kind: "link", value: destination))
            }
            return NeatelleCore.linkSpansMatch(
                MarkdownPresentationAdapter.toCppSpans(expected),
                MarkdownPresentationAdapter.toCppSpans(actual)
            )
        }

        private func publishDocument(from textView: NSTextView, markdown serializedMarkdown: String? = nil) {
            guard let storage = textView.textStorage else { return }
            let markdown = serializedMarkdown ?? MarkdownPresentationAdapter.serialize(storage)
            lastSerializedMarkdown = markdown
            reportContentEmptyIfNeeded(for: markdown)
            scheduleCoreSync(markdown: markdown)
        }

        private func flushPendingUndoDiff(for textView: NSTextView) {
            guard let beforeText = pendingUndoBeforeMarkdown else { return }
            let afterText = lastSerializedMarkdown ?? textView.textStorage.map(MarkdownPresentationAdapter.serialize) ?? textView.string
            let afterSelection = textView.selectedRange()
            pendingUndoBeforeMarkdown = nil
            guard beforeText != afterText else { return }
            NeatelleCore.recordTextUndo(
                std.string(currentNoteId),
                std.string(beforeText),
                std.string(afterText),
                Int64(pendingUndoBeforeSelection.location),
                Int64(pendingUndoBeforeSelection.length),
                Int64(afterSelection.location),
                Int64(afterSelection.length),
                std.string(pendingUndoActionName)
            )
        }

        private func registerUserEditUndo(for textView: NSTextView, affectedCharRange: NSRange,
                                          replacementString: String?) {
            let replacement = replacementString ?? ""
            let hasNewline = replacement.contains { $0 == "\n" || $0 == "\r" }
            let decision = NeatelleCore.undoCoalesceDecision(
                undoCoalesceState,
                Int64(affectedCharRange.location),
                Int64(affectedCharRange.length),
                Int64((replacement as NSString).length),
                hasNewline,
                Date().timeIntervalSinceReferenceDate,
                undoCoalesceWindow
            )
            undoCoalesceState = decision.state

            if decision.registerSnapshot {
                flushPendingUndoDiff(for: textView)
                pendingUndoBeforeMarkdown = lastSerializedMarkdown ?? textView.textStorage.map(MarkdownPresentationAdapter.serialize) ?? textView.string
                pendingUndoBeforeSelection = textView.selectedRange()
                pendingUndoActionName = String(decision.actionName)
                registerUndoToken(noteId: currentNoteId, actionName: pendingUndoActionName, for: textView, isRedo: false)
            }

            if !pendingUserUndoRegistration {
                textView.undoManager?.disableUndoRegistration()
                pendingUserUndoRegistration = true
            }
        }

        private func prepareProgrammaticUndo(in textView: NSTextView, actionName: String) {
            undoCoalesceState = NeatelleCore.UndoCoalesceState()
            flushPendingUndoDiff(for: textView)
            pendingUndoBeforeMarkdown = lastSerializedMarkdown ?? textView.textStorage.map(MarkdownPresentationAdapter.serialize) ?? textView.string
            pendingUndoBeforeSelection = textView.selectedRange()
            pendingUndoActionName = actionName
            registerUndoToken(noteId: currentNoteId, actionName: actionName, for: textView, isRedo: false)
            textView.undoManager?.disableUndoRegistration()
        }

        private func registerUndoToken(noteId: String, actionName: String,
                                       for textView: NSTextView, isRedo: Bool) {
            guard let undoManager = textView.undoManager else { return }
            undoManager.setActionName(actionName)
            // Only capture lightweight references; the actual text diff lives in
            // NeatelleCore's bounded, single-note C++ undo stack.
            undoManager.registerUndo(withTarget: UndoTargetToken.shared) { [weak self, weak textView] _ in
                MainActor.assumeIsolated {
                    guard let self, let target = textView else { return }
                    self.performTextUndoOrRedo(noteId: noteId, actionName: actionName,
                                               for: target, isRedo: isRedo)
                }
            }
        }

        private func performTextUndoOrRedo(noteId: String, actionName: String,
                                           for target: NSTextView, isRedo: Bool) {
            guard let storage = target.textStorage else { return }
            if currentNoteId != noteId {
                parent.onSelectNote(noteId)
                currentNoteId = noteId
            }
            flushPendingUndoDiff(for: target)
            let current = lastSerializedMarkdown ?? MarkdownPresentationAdapter.serialize(storage)
            let result = isRedo
                ? NeatelleCore.redoText(std.string(noteId), std.string(current))
                : NeatelleCore.undoText(std.string(noteId), std.string(current))
            guard result.applied else { return }

            let restoredMarkdown = String(result.text)
            let restoredActionName = String(result.actionName)
            registerUndoToken(noteId: noteId,
                              actionName: restoredActionName.isEmpty ? actionName : restoredActionName,
                              for: target,
                              isRedo: !isRedo)
            undoCoalesceState = NeatelleCore.UndoCoalesceState()
            applyingMarkdown = true
            let scrollView = target.enclosingScrollView
            let editorScrollView = scrollView as? EditorScrollView
            let markdownTarget = target as? MarkdownTextView
            let savedOrigin = scrollView?.contentView.bounds.origin
            let wasScrollSuppressing = editorScrollView?.isSuppressingAutoScroll ?? false
            let wasTextSuppressing = markdownTarget?.isSuppressingAutoScroll ?? false
            editorScrollView?.isSuppressingAutoScroll = true
            markdownTarget?.isSuppressingAutoScroll = true
            let manager = target.undoManager
            manager?.disableUndoRegistration()
            markdownTarget?.disposeAllCodeBlockViews()
            storage.setAttributedString(MarkdownPresentationAdapter.parse(restoredMarkdown))
            if let markdownTarget {
                attachCodeBlockDelegates(in: markdownTarget, syncViews: false)
            }
            let length = storage.length
            let location = min(max(Int(result.selectionStart), 0), length)
            let selectionLength = min(max(Int(result.selectionLength), 0), length - location)
            let restoredRange = NSRange(location: location, length: selectionLength)
            target.setSelectedRange(restoredRange)
            lastSerializedMarkdown = restoredMarkdown
            reportContentEmptyIfNeeded(for: restoredMarkdown)
            scheduleCoreSync(markdown: restoredMarkdown)
            applyVisualStyles(to: target)
            target.didChangeText()
            if let markdownTarget {
                markdownTarget.ensureFullDocumentLayout()
            } else if let container = target.textContainer {
                target.layoutManager?.ensureLayout(for: container)
            }
            if let scrollView, let savedOrigin, let docView = scrollView.documentView {
                let clipView = scrollView.contentView
                let maxY = max(0, docView.bounds.height - clipView.bounds.height)
                let clampedOrigin = NSPoint(x: savedOrigin.x, y: min(max(0, savedOrigin.y), maxY))
                clipView.setBoundsOrigin(clampedOrigin)
                scrollView.reflectScrolledClipView(clipView)
            }
            editorScrollView?.isSuppressingAutoScroll = wasScrollSuppressing
            markdownTarget?.isSuppressingAutoScroll = wasTextSuppressing
            manager?.enableUndoRegistration()
            applyingMarkdown = false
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
    var hasCodeBlockAttachments = false
    var hasInlineCodeSpans = false
    var isDragSelecting = false
    private lazy var dragAutoscroll = DragAutoscrollController(textView: self) { [weak self] in
        self?.topSafeZoneHeight ?? 58
    }
    private var lastSelectionAppearanceName: NSAppearance.Name?

    func applyResolvedSelectionAttributes(for appearance: NSAppearance) {
        let name = appearance.bestMatch(from: [.darkAqua, .aqua]) ?? appearance.name
        guard lastSelectionAppearanceName != name else { return }
        lastSelectionAppearanceName = name
        selectedTextAttributes = NSColor.resolvedSelectionAttributes(for: appearance)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedSelectionAttributes(for: effectiveAppearance)
    }

    private lazy var fallbackUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 20
        return manager
    }()

    override var undoManager: UndoManager? { sharedUndoManager ?? fallbackUndoManager }

    private func paddedSelectionRects(for ranges: [NSValue]) -> [NSRect] {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return [] }
        let visible = visibleRect
        guard !visible.isEmpty else { return [] }
        let origin = textContainerOrigin
        let visibleContainerRect = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: visibleContainerRect, in: textContainer)
        guard visibleGlyphs.length > 0 else { return [] }
        var rects: [NSRect] = []
        for value in ranges {
            let range = value.rangeValue
            guard range.length > 0, range.location >= 0, NSMaxRange(range) <= storage.length else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let clippedGlyphs = NSIntersectionRange(glyphRange, visibleGlyphs)
            guard clippedGlyphs.length > 0 else { continue }
            let rect = layoutManager.boundingRect(forGlyphRange: clippedGlyphs, in: textContainer)
                .offsetBy(dx: origin.x, dy: origin.y)
                .insetBy(dx: -4, dy: -6)
                .integral
            let clippedRect = NSIntersectionRect(rect, visible)
            if !clippedRect.isNull && !clippedRect.isEmpty {
                rects.append(clippedRect)
            }
        }
        return rects
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        if selectedRanges == ranges {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
            return
        }
        let oldRects = paddedSelectionRects(for: selectedRanges)
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        for rect in oldRects {
            setNeedsDisplay(rect)
        }
    }

    override func autoscroll(with event: NSEvent) -> Bool {
        if dragAutoscroll.isActive {
            dragAutoscroll.recordEventPoint(event.locationInWindow)
            return false
        }
        return super.autoscroll(with: event)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        if isSuppressingAutoScroll || (enclosingScrollView as? EditorScrollView)?.isScrollPinned == true {
            return
        }
        super.scrollRangeToVisible(range)
    }

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        if isSuppressingAutoScroll || (enclosingScrollView as? EditorScrollView)?.isScrollPinned == true {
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

    private func syncLayoutManagerScale() {
        guard let snappingManager = layoutManager as? PixelSnappingLayoutManager else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if abs(snappingManager.backingScaleFactor - scale) > 0.01 {
            snappingManager.backingScaleFactor = scale
            setNeedsDisplay(visibleRect)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncLayoutManagerScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayoutManagerScale()
    }

    override func layout() {
        super.layout()
        guard !isDragSelecting else { return }
        // Typing already syncs code-block views in `didChangeText`. Repeating
        // that walk during the following layout pass does the same work twice
        // unless the editor size changed.
        if codeBlocksSyncedAfterEdit, lastCodeBlockSyncBounds.equalTo(bounds) {
            codeBlocksSyncedAfterEdit = false
            return
        }
        codeBlocksSyncedAfterEdit = false
        syncCodeBlockViews()
    }

    static func nonNewlineSubranges(in text: NSString, range: NSRange) -> [NSRange] {
        let end = min(NSMaxRange(range), text.length)
        var result: [NSRange] = []
        var runStart: Int?
        var i = max(0, range.location)
        while i < end {
            let ch = text.character(at: i)
            if ch == 10 || ch == 13 {
                if let start = runStart {
                    result.append(NSRange(location: start, length: i - start))
                    runStart = nil
                }
            } else if runStart == nil {
                runStart = i
            }
            i += 1
        }
        if let start = runStart {
            result.append(NSRange(location: start, length: end - start))
        }
        return result
    }

    static func newlineSubranges(in text: NSString, range: NSRange) -> [NSRange] {
        let end = min(NSMaxRange(range), text.length)
        var result: [NSRange] = []
        var runStart: Int?
        var i = max(0, range.location)
        while i < end {
            let ch = text.character(at: i)
            if ch == 10 || ch == 13 {
                if runStart == nil {
                    runStart = i
                }
            } else if let start = runStart {
                result.append(NSRange(location: start, length: i - start))
                runStart = nil
            }
            i += 1
        }
        if let start = runStart {
            result.append(NSRange(location: start, length: end - start))
        }
        return result
    }

    override func drawBackground(in rect: NSRect) {
        if isDragSelecting {
            super.drawBackground(in: rect)
            return
        }
        super.drawBackground(in: rect)
        guard hasInlineCodeSpans, let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let pillFill = isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.055)
        let origin = textContainerOrigin
        let containerRect = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        let visibleRange = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        guard visibleRange.length > 0 else { return }

        var cachedString: NSString?
        storage.enumerateAttribute(.neatelleInlineCode, in: visibleRange) { value, charRange, _ in
            guard (value as? Bool) == true, charRange.length > 0 else { return }
            let nsString = cachedString ?? (storage.string as NSString)
            cachedString = nsString
            for subRange in Self.nonNewlineSubranges(in: nsString, range: charRange) {
                let glyphRange = layoutManager.glyphRange(forCharacterRange: subRange, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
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
    }

    override func didChangeText() {
        super.didChangeText()
        // The pinned top-of-viewport character index is stale once the text
        // changes; typing also means the caret should win over the pin.
        (enclosingScrollView as? EditorScrollView)?.releaseScrollPin()
        syncCodeBlockViews(forceScan: true)
        codeBlocksSyncedAfterEdit = true
    }

    private var codeBlockSyncScheduled = false

    /// Lays out only the visible viewport so large notes open immediately.
    /// With `allowsNonContiguousLayout` and `backgroundLayoutEnabled` enabled,
    /// AppKit finishes laying out the rest of the document in the background.
    func ensureViewportLayout() {
        guard let layoutManager, let textContainer, textContainer.size.width > 1 else { return }
        let visible = enclosingScrollView?.contentView.bounds ?? bounds
        let layoutRect = NSRect(
            x: 0,
            y: max(0, visible.minY - textContainerOrigin.y),
            width: textContainer.containerSize.width,
            height: max(600, visible.height + 200)
        )
        layoutManager.ensureLayout(forBoundingRect: layoutRect, in: textContainer)
        if let scrollView = enclosingScrollView {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// Forces layout of the entire document container so the vertical
    /// scrollbar knob has the accurate proportion from the very first frame
    /// instead of shrinking as the user scrolls down.
    func ensureFullDocumentLayout() {
        guard let layoutManager, let textContainer, textContainer.size.width > 1 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let targetHeight = max(
            enclosingScrollView?.contentSize.height ?? 0,
            ceil(layoutManager.usedRect(for: textContainer).maxY + textContainerOrigin.y + textContainerInset.height)
        )
        if abs(frame.size.height - targetHeight) > 0.5 {
            let wasSuppressing = isSuppressingAutoScroll
            isSuppressingAutoScroll = true
            var nextFrame = frame
            nextFrame.size.height = targetHeight
            frame = nextFrame
            isSuppressingAutoScroll = wasSuppressing
        }
        if let scrollView = enclosingScrollView {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// Scroll events coalesce into one sync per run-loop pass.
    func scheduleCodeBlockSync() {
        guard !isDragSelecting else { return }
        guard hasCodeBlockAttachments || subviews.contains(where: { $0 is CodeBlockContainerView }) else { return }
        guard !codeBlockSyncScheduled else { return }
        codeBlockSyncScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.codeBlockSyncScheduled = false
            self.syncCodeBlockViews()
        }
    }

    func disposeAllCodeBlockViews() {
        // Active code-block views are always subviews; skipping the storage walk
        // when nothing is materialized keeps plain-text note switches cheap.
        guard subviews.contains(where: { $0 is CodeBlockContainerView }) else { return }
        if let storage = textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: fullRange) { value, _, _ in
                if let attachment = value as? CodeBlockAttachment {
                    attachment.disposeActiveView(force: true)
                }
            }
        }
        removeAllCodeBlockSubviews()
    }

    private func removeAllCodeBlockSubviews() {
        for subview in subviews {
            guard let codeView = subview as? CodeBlockContainerView else { continue }
            if codeView.codeTextView.window?.firstResponder === codeView.codeTextView {
                codeView.codeTextView.window?.makeFirstResponder(self)
            }
            codeView.prepareForRemoval()
            codeView.removeFromSuperview()
        }
    }

    private var lastCodeBlockSyncBounds = NSRect.null
    private var codeBlocksSyncedAfterEdit = false

    func syncCodeBlockViews(forceScan: Bool = false) {
        guard let storage = textStorage, let layoutManager, let textContainer else { return }
        lastCodeBlockSyncBounds = bounds
        if storage.length == 0 {
            hasCodeBlockAttachments = false
            removeAllCodeBlockSubviews()
            return
        }
        if !forceScan && !hasCodeBlockAttachments && !subviews.contains(where: { $0 is CodeBlockContainerView }) {
            return
        }
        guard bounds.width > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        var attachments: [(CodeBlockAttachment, NSRange)] = []
        var validAttachmentIds = Set<ObjectIdentifier>()
        storage.enumerateAttribute(.attachment, in: fullRange) { value, range, _ in
            if let attachment = value as? CodeBlockAttachment {
                attachments.append((attachment, range))
                validAttachmentIds.insert(ObjectIdentifier(attachment))
            }
        }
        hasCodeBlockAttachments = !attachments.isEmpty
        if attachments.isEmpty {
            if subviews.contains(where: { $0 is CodeBlockContainerView }) {
                removeAllCodeBlockSubviews()
            }
            return
        }

        // Materialize only blocks near the viewport. Off-screen blocks keep
        // just their code string, so a note with many code blocks no longer
        // pays for a full AppKit editor per block.
        let origin = textContainerOrigin
        let visible = visibleRect
        let activationMargin = max(200, visible.height * 0.5)
        let keepMargin = max(400, visible.height)
        let activationRect = visible.insetBy(dx: 0, dy: -activationMargin)
        let keepRect = visible.insetBy(dx: 0, dy: -keepMargin)

        // A code block attachment is a single glyph spanning the block's whole
        // height. `glyphRange(forBoundingRect:)` reports nothing when the
        // viewport sits inside such a tall glyph, so measure each attachment's
        // own layout rect instead; that is always reliable for large blocks.
        func layoutRect(for range: NSRange) -> NSRect {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return .null }
            return layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                .offsetBy(dx: origin.x, dy: origin.y)
        }

        var keptContainers = Set<ObjectIdentifier>()
        var toPosition: [(CodeBlockAttachment, NSRange)] = []
        for (attachment, range) in attachments {
            let rect = layoutRect(for: range)
            if rect.intersects(activationRect) || attachment.isEditing {
                let wasActive = attachment.activeView != nil
                let containerView = attachment.ensureContainerView()
                keptContainers.insert(ObjectIdentifier(containerView))
                toPosition.append((attachment, range))
                if !wasActive {
                    // The layout manager cached an estimated height for this
                    // block. Re-layout it now that its real editor exists so
                    // the document height and the container agree immediately.
                    layoutManager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                }
            } else if rect.intersects(keepRect), let containerView = attachment.activeView {
                keptContainers.insert(ObjectIdentifier(containerView))
            } else {
                attachment.disposeActiveView()
            }
        }

        for subview in subviews {
            guard let codeView = subview as? CodeBlockContainerView else { continue }
            if keptContainers.contains(ObjectIdentifier(codeView)) { continue }
            // Never pull the editor out from under active typing if its
            // attachment still belongs to the current note.
            if let attachment = codeView.attachment,
               validAttachmentIds.contains(ObjectIdentifier(attachment)),
               attachment.isEditing {
                keptContainers.insert(ObjectIdentifier(codeView))
                continue
            }
            codeView.prepareForRemoval()
            codeView.removeFromSuperview()
        }


        guard !toPosition.isEmpty else { return }
        // `boundingRect` below lays out exactly the attachment's range on demand.
        // Forcing layout of the whole container here defeated non-contiguous
        // layout and allocated glyph storage for the entire note.
        for (attachment, range) in toPosition {
            let containerView = attachment.ensureContainerView()
            if containerView.superview !== self {
                addSubview(containerView)
            }
            let rect = layoutRect(for: range)
            guard !rect.isEmpty else { continue }
            if abs(containerView.frame.origin.x - rect.origin.x) > 0.5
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

    private func isInScrollbarZone(_ point: NSPoint) -> Bool {
        guard let scrollView = enclosingScrollView, scrollView.hasVerticalScroller else { return false }
        let exclusion = max(EditorScrollView.scrollbarHitZoneWidth, (scrollView.verticalScroller?.frame.width ?? 0) + 8)
        return point.x >= bounds.width - exclusion
    }

    override func mouseDown(with event: NSEvent) {
        (enclosingScrollView as? EditorScrollView)?.releaseScrollPin()
        let localPoint = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let topBoundary = minEditableY(for: origin)
        let insideCodeBlock = subviews.contains { $0 is CodeBlockContainerView && $0.frame.contains(localPoint) }
        if !insideCodeBlock, localPoint.y < topBoundary {
            if isInScrollbarZone(localPoint) {
                // Reserve the right-edge strip for the scrollbar so grabbing it at the top never drags the window.
                NSCursor.arrow.set()
                return
            }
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
                    var attrs: [NSAttributedString.Key: Any] = [:]
                    if let font = font { attrs[.font] = font }
                    if let ink = textColor { attrs[.foregroundColor] = ink }
                    if let style = defaultParagraphStyle { attrs[.paragraphStyle] = style }
                    storage.append(NSAttributedString(string: "\n", attributes: attrs))
                    didChangeText()
                }
                window?.makeFirstResponder(self)
                setSelectedRange(NSRange(location: storage.length, length: 0))
                return
            }
        }
        isDragSelecting = true
        let useSmoothAutoscroll = !insideCodeBlock && event.clickCount == 1 && !event.modifierFlags.contains(.shift)
        if useSmoothAutoscroll {
            dragAutoscroll.start(with: event)
        }
        defer {
            dragAutoscroll.stop()
            isDragSelecting = false
            setNeedsDisplay(visibleRect)
            if hasCodeBlockAttachments {
                scheduleCodeBlockSync()
            }
            window?.invalidateCursorRects(for: self)
        }
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        if isHidden || enclosingScrollView?.isHidden == true || isDragSelecting {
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
        var cppExcluded = NeatelleCore.BandSpanVector()
        cppExcluded.reserve(excluded.count)
        for item in excluded {
            cppExcluded.push_back(NeatelleCore.BandSpan(minY: Double(item.minY), maxY: Double(item.maxY)))
        }
        let bands = NeatelleCore.subtractVerticalBands(cppExcluded, Double(rect.minY), Double(rect.maxY))
        return bands.map {
            NSRect(x: rect.minX, y: CGFloat($0.minY), width: rect.width, height: CGFloat($0.maxY - $0.minY))
        }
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
        var rawSpans = NeatelleCore.RawPastedSpanVector()
        source.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > 0 else { return }
            var link = ""
            if let linkValue = attrs[.link] {
                link = (linkValue as? URL)?.absoluteString ?? String(describing: linkValue)
            }
            var isBold = false
            var isItalic = false
            if let font = attrs[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                isBold = traits.contains(.bold)
                isItalic = traits.contains(.italic)
            }
            let isUnderline = (attrs[.underlineStyle] as? Int ?? 0) != 0
            let isStrike = (attrs[.strikethroughStyle] as? Int ?? 0) != 0
            rawSpans.push_back(NeatelleCore.RawPastedSpan(
                start: Int64(range.location),
                length: Int64(range.length),
                isBold: isBold,
                isItalic: isItalic,
                isUnderline: isUnderline,
                isStrike: isStrike,
                link: std.string(link)
            ))
        }
        for span in NeatelleCore.normalizePastedSpans(rawSpans) {
            let range = NSRange(location: Int(span.start), length: Int(span.length))
            switch String(span.kind) {
            case "link":
                if let url = URL(string: String(span.value)) {
                    output.addAttribute(.link, value: url, range: range)
                }
            case "bold":
                output.addAttribute(.neatelleBold, value: true, range: range)
            case "italic":
                output.addAttribute(.neatelleItalic, value: true, range: range)
            case "underline":
                output.addAttribute(.neatelleUnderline, value: true, range: range)
            case "strike":
                output.addAttribute(.neatelleStrike, value: true, range: range)
            default:
                break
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
        // Keyboard input (caret moves, page scroll) outranks a reflow pin.
        (enclosingScrollView as? EditorScrollView)?.releaseScrollPin()
        if handleUndoRedoShortcut(event, allowCommand: true) { return }
        super.keyDown(with: event)
    }

    private static func shortcutKey(from event: NSEvent) -> String {
        if let chars = event.charactersIgnoringModifiers,
           chars.utf8.count == 1,
           let byte = chars.utf8.first,
           byte < 0x80 {
            return chars
        }
        return String(NeatelleCore.shortcutKeyForKeyCode(event.keyCode))
    }

    private func handleFormattingShortcut(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = Self.shortcutKey(from: event)
        guard !key.isEmpty else { return false }
        let action = NeatelleCore.formattingShortcutAction(
            std.string(key),
            modifiers.contains(.command),
            modifiers.contains(.shift),
            modifiers.contains(.option),
            modifiers.contains(.control)
        )
        switch action {
        case .toggleBold: toggleSpanAction?("bold"); return true
        case .toggleItalic: toggleSpanAction?("italic"); return true
        case .toggleUnderline: toggleSpanAction?("underline"); return true
        case .toggleStrike: toggleSpanAction?("strike"); return true
        case .toggleInlineCode: toggleSpanAction?("inlineCode"); return true
        case .requestLink: requestLink?(); return true
        case .heading1: setHeadingAction?(1); return true
        case .heading2: setHeadingAction?(2); return true
        case .heading3: setHeadingAction?(3); return true
        case .heading0: setHeadingAction?(0); return true
        case .toggleBulletList: toggleListAction?(false); return true
        case .toggleNumberedList: toggleListAction?(true); return true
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
        let key = Self.shortcutKey(from: event)
        guard !key.isEmpty else { return false }
        let action = NeatelleCore.undoRedoShortcutAction(
            std.string(key),
            allowCommand && modifiers.contains(.command),
            modifiers.contains(.shift),
            modifiers.contains(.option),
            false
        )
        guard action == .undo || action == .redo, let manager = activeUndoManager else { return false }
        if action == .redo {
            if manager.canRedo { manager.redo() }
        } else if manager.canUndo {
            manager.undo()
        }
        return true
    }
}
