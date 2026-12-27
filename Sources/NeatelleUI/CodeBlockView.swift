import AppKit
import CxxStdlib
import NeatelleCore

struct CodeLanguage: Identifiable, Hashable {
    let id: String
    let name: String

    static let plainText = CodeLanguage(id: "text", name: "Plain Text")

    static let all: [CodeLanguage] = NeatelleCore.codeLanguageItems().map {
        CodeLanguage(id: String($0.id), name: String($0.name))
    }

    static func displayName(for raw: String) -> String {
        String(NeatelleCore.codeLanguageDisplayName(std.string(raw)))
    }

    static func canonicalId(for raw: String) -> String {
        String(NeatelleCore.codeLanguageCanonicalId(std.string(raw)))
    }
}

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
}

final class CodeBlockAttachment: NSTextAttachment, @unchecked Sendable {
    let id = UUID()
    var code: String
    var language: String
    var wrapLines: Bool
    var isCollapsed: Bool

    weak var hostTextView: MarkdownTextView?
    weak var coordinator: EditorTextView.Coordinator?
    var activeView: CodeBlockContainerView?
    private var cachedHeight: CGFloat = 0
    private var cachedHeightWidth: CGFloat = -1


    init(code: String, language: String, wrapLines: Bool = true, isCollapsed: Bool = false) {
        self.code = code
        self.language = CodeLanguage.canonicalId(for: language)
        self.wrapLines = wrapLines
        self.isCollapsed = isCollapsed
        super.init(data: nil, ofType: nil)
        let cellBox = MainActor.assumeIsolated {
            UncheckedSendableBox(value: CodeBlockAttachmentCell(textCell: ""))
        }
        self.attachmentCell = cellBox.value
    }

    required init?(coder: NSCoder) {
        self.code = ""
        self.language = "text"
        self.wrapLines = true
        self.isCollapsed = false
        super.init(coder: coder)
        let cellBox = MainActor.assumeIsolated {
            UncheckedSendableBox(value: CodeBlockAttachmentCell(textCell: ""))
        }
        self.attachmentCell = cellBox.value
    }

    @MainActor
    func ensureContainerView() -> CodeBlockContainerView {
        if let activeView {
            return activeView
        }
        let container = CodeBlockContainerView(attachment: self)
        activeView = container
        return container
    }

    @MainActor
    var isEditing: Bool {
        guard let activeView else { return false }
        return activeView.codeTextView.window?.firstResponder === activeView.codeTextView
    }

    /// Releases the whole AppKit stack of an off-screen block; `code` keeps the
    /// content so the view can be rebuilt when it scrolls back in.
    @MainActor
    func disposeActiveView(force: Bool = false) {
        guard let activeView else { return }
        if !force && isEditing { return }
        if force && activeView.codeTextView.window?.firstResponder === activeView.codeTextView {
            activeView.codeTextView.window?.makeFirstResponder(hostTextView)
        }
        let width = max(260, activeView.bounds.width)
        if !force {
            cachedHeight = activeView.fittingHeight(forWidth: width)
            cachedHeightWidth = width
        }
        activeView.prepareForRemoval()
        activeView.removeFromSuperview()
        self.activeView = nil
    }

    func invalidateCachedHeight() {
        cachedHeightWidth = -1
    }

    @MainActor
    private func height(forWidth width: CGFloat) -> CGFloat {
        if let activeView {
            let height = activeView.fittingHeight(forWidth: width)
            cachedHeight = height
            cachedHeightWidth = width
            return height
        }
        if cachedHeightWidth > 0 && abs(cachedHeightWidth - width) <= 0.5 {
            return cachedHeight
        }
        let estimate = estimatedHeight(forWidth: width)
        cachedHeight = estimate
        cachedHeightWidth = width
        return estimate
    }

    /// Cheap guess for blocks that were never laid out; the exact height is
    /// measured as soon as the block scrolls into view.
    @MainActor
    private func estimatedHeight(forWidth width: CGFloat) -> CGFloat {
        return CGFloat(NeatelleCore.estimateCodeBlockHeight(
            std.string(code),
            Double(width),
            Double(CodeBlockContainerView.codeLineHeight),
            Double(CodeBlockContainerView.codeSpaceWidth),
            Double(CodeBlockContainerView.codeDigitWidth)
        ))
    }

    func computedBounds(for textContainer: NSTextContainer?, proposedLineFragment: CGRect) -> CGRect {
        let containerWidth = textContainer?.size.width ?? proposedLineFragment.width
        let padding = (textContainer?.lineFragmentPadding ?? 5) * 2
        let width = max(260, floor(containerWidth - padding))
        let box = UncheckedSendableBox(value: self)
        let height: CGFloat = MainActor.assumeIsolated {
            box.value.height(forWidth: width)
        }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: NSRect, glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        computedBounds(for: textContainer, proposedLineFragment: lineFrag)
    }
}

final class CodeBlockAttachmentCell: NSTextAttachmentCell {
    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect, glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        if let codeAttachment = attachment as? CodeBlockAttachment {
            return codeAttachment.computedBounds(for: textContainer, proposedLineFragment: lineFrag)
        }
        return NSRect(x: 0, y: 0, width: max(260, lineFrag.width), height: 90)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        // Rendered by CodeBlockContainerView subview in MarkdownTextView.
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int) {
        // Rendered by CodeBlockContainerView subview in MarkdownTextView.
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int, layoutManager: NSLayoutManager) {
        // Rendered by CodeBlockContainerView subview in MarkdownTextView.
    }

    override func wantsToTrackMouse() -> Bool {
        false
    }
}

@MainActor
final class CodeBlockContainerView: NSView, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, NSPopoverDelegate {
    weak var attachment: CodeBlockAttachment?

    private let headerHeight: CGFloat = 36
    private let bodyTopPadding: CGFloat = 6
    private let bodyBottomPadding: CGFloat = 8
    private let measurementSettleDelay: Duration = .milliseconds(120)

    /// Grows with the line count so 3-4 digit numbers are never clipped.
    private var gutterWidth: CGFloat {
        let digits = String(max(1, cachedLineCount)).count
        return max(38, ceil(CodeBlockContainerView.codeDigitWidth * CGFloat(digits)) + 20)
    }

    private let headerView = NSView()
    private let languageButton = NSButton()
    private let copyButton = NSButton()

    private let bodyContainer = NSView()
    private let gutterView = CodeLineNumberGutterView()
    private let codeScrollView = HorizontalCodeScrollView()
    let codeTextView = CodeBlockTextView()

    private var isMouseInside = false
    private var isUpdatingText = false
    private var lastReportedHeight: CGFloat = 0
    private var cachedFittingHeight: CGFloat = 0
    private var cachedFittingWidth: CGFloat = -1
    private var cachedHeightDirty = true
    private var lastGutterBoundsSize: CGSize = .zero
    private var cachedLineCount = 1
    private var isMeasurementPending = false
    private var pendingMeasurement: Task<Void, Never>?
    private var fullRecolorTask: Task<Void, Never>?
    private var pendingFullRecolor = false
    private var pendingColorRanges: [NSRange] = []
    private var pendingEditRange: NSRange?
    private var pendingEditRisky = false
    private var copyResetTask: Task<Void, Never>?
    private var warningDismissTask: Task<Void, Never>?
    private var languagePopover: NSPopover?
    private var hoverTrackingArea: NSTrackingArea?
    nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?
    private let warningPill = PassthroughView()
    private let warningLabel = WarningPillLabelView()

    static let vsCodeFont: NSFont = NSFont(name: "Menlo", size: 13.5)
        ?? NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    private static let darkBaseTextColor = NSColor(calibratedWhite: 0.86, alpha: 1)
    private static let lightBaseTextColor = NSColor(calibratedWhite: 0.14, alpha: 1)
    private static let baseParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style.copy() as? NSParagraphStyle ?? style
    }()
    /// Text metrics are expensive to query and constant for the fixed font.
    static let codeSpaceWidth: CGFloat =
        (" " as NSString).size(withAttributes: [.font: vsCodeFont]).width
    static let codeDigitWidth: CGFloat =
        ("0" as NSString).size(withAttributes: [.font: vsCodeFont]).width
    static let codeLineHeight: CGFloat = {
        let font = vsCodeFont
        return ceil(font.ascender - font.descender + font.leading + 3)
    }()


    init(attachment: CodeBlockAttachment) {
        self.attachment = attachment
        super.init(frame: NSRect(x: 0, y: 0, width: 620, height: 90))
        setupUI()
        loadFromAttachment()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
        pendingMeasurement?.cancel()
        fullRecolorTask?.cancel()
        copyResetTask?.cancel()
        warningDismissTask?.cancel()
    }

    /// Explicitly releases observers, tasks, delegates, undo history, and text
    /// backing storage before the container is detached from the editor.
    func prepareForRemoval() {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        pendingMeasurement?.cancel()
        pendingMeasurement = nil
        isMeasurementPending = false
        fullRecolorTask?.cancel()
        fullRecolorTask = nil
        copyResetTask?.cancel()
        copyResetTask = nil
        warningDismissTask?.cancel()
        warningDismissTask = nil
        languagePopover?.close()
        languagePopover = nil
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
            self.hoverTrackingArea = nil
        }
        isUpdatingText = true
        codeTextView.delegate = nil
        codeTextView.textStorage?.delegate = nil
        codeTextView.undoManager?.removeAllActions()
        codeTextView.textStorage?.setAttributedString(NSAttributedString())
        gutterView.codeTextView = nil
        codeScrollView.contentView.postsBoundsChangedNotifications = false
        isUpdatingText = false
    }

    override var isFlipped: Bool { true }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    private func applyThemeColors(highlightSyntax: Bool = true) {
        let dark = isDarkAppearance
        let chrome = NeatelleCore.codeBlockChromeColors(dark)
        layer?.backgroundColor = NSColor(calibratedRed: chrome.background.r, green: chrome.background.g, blue: chrome.background.b, alpha: 1).cgColor
        codeTextView.textColor = NSColor(calibratedRed: chrome.text.r, green: chrome.text.g, blue: chrome.text.b, alpha: 1)
        codeTextView.insertionPointColor = NSColor(calibratedRed: chrome.insertionPoint.r, green: chrome.insertionPoint.g, blue: chrome.insertionPoint.b, alpha: 1)
        codeTextView.applyResolvedSelectionAttributes(for: effectiveAppearance)
        if highlightSyntax {
            updateHeaderControls()
            applySyntaxHighlighting()
        }
        cachedHeightDirty = true
        gutterView.needsDisplay = true
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        setupHeader()
        setupBody()
        applyThemeColors(highlightSyntax: false)
    }

    private func setupHeader() {
        headerView.wantsLayer = true
        headerView.alphaValue = 0
        addSubview(headerView)

        languageButton.isBordered = false
        languageButton.bezelStyle = .inline
        languageButton.imagePosition = .imageTrailing
        languageButton.lineBreakMode = .byClipping
        languageButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        languageButton.target = self
        languageButton.action = #selector(showLanguagePicker)
        headerView.addSubview(languageButton)

        copyButton.isBordered = false
        copyButton.bezelStyle = .inline
        copyButton.imagePosition = .imageLeading
        copyButton.lineBreakMode = .byClipping
        copyButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        headerView.addSubview(copyButton)
    }

    private func setupBody() {
        addSubview(bodyContainer)

        gutterView.codeTextView = codeTextView
        gutterView.codeFont = Self.vsCodeFont
        gutterView.topInset = bodyTopPadding
        gutterView.alphaValue = 0
        bodyContainer.addSubview(gutterView)

        codeScrollView.drawsBackground = false
        codeScrollView.borderType = .noBorder
        codeScrollView.hasVerticalScroller = false
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.scrollerStyle = .overlay
        codeScrollView.horizontalScroller = EditorScroller()
        codeScrollView.horizontalScrollElasticity = .allowed
        codeScrollView.autohidesScrollers = true

        codeTextView.isRichText = true
        codeTextView.importsGraphics = false
        codeTextView.usesFontPanel = false
        codeTextView.allowsUndo = true
        codeTextView.drawsBackground = false
        codeTextView.isAutomaticQuoteSubstitutionEnabled = false
        codeTextView.isAutomaticDashSubstitutionEnabled = false
        codeTextView.isAutomaticTextReplacementEnabled = false
        codeTextView.isAutomaticSpellingCorrectionEnabled = false
        codeTextView.isContinuousSpellCheckingEnabled = false
        codeTextView.isAutomaticTextCompletionEnabled = false
        if #available(macOS 14.0, *) {
            codeTextView.inlinePredictionType = .no
        }
        if #available(macOS 15.0, *) {
            codeTextView.writingToolsBehavior = .none
        }
        codeTextView.font = Self.vsCodeFont
        codeTextView.textColor = NSColor(calibratedWhite: 0.86, alpha: 1)
        codeTextView.insertionPointColor = NSColor(calibratedWhite: 0.90, alpha: 1)
        codeTextView.textContainerInset = NSSize(width: 8, height: bodyTopPadding)
        codeTextView.isVerticallyResizable = true
        codeTextView.minSize = NSSize(width: 0, height: 0)
        codeTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeTextView.layoutManager?.allowsNonContiguousLayout = true
        codeTextView.layoutManager?.backgroundLayoutEnabled = true
        codeTextView.delegate = self
        codeTextView.textStorage?.delegate = self

        codeTextView.onRevealSelection = { [weak self] in
            self?.revealSelectionInOuterEditor()
        }
        codeTextView.onExitBlock = { [weak self] direction in
            guard let self, let attachment = self.attachment else { return }
            attachment.coordinator?.exitCodeBlock(attachment, direction: direction)
        }
        codeTextView.onLineLimitExceeded = { [weak self] in
            self?.showLineLimitWarning()
        }

        codeScrollView.documentView = codeTextView
        codeScrollView.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: codeScrollView.contentView, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.gutterView.needsDisplay = true
            }
        }
        bodyContainer.addSubview(codeScrollView)

        warningPill.isHidden = true
        addSubview(warningPill)

        warningPill.addSubview(warningLabel)
    }

    private func loadFromAttachment() {
        guard let attachment else { return }
        isUpdatingText = true
        pendingEditRange = nil
        pendingEditRisky = false
        pendingColorRanges.removeAll()
        codeTextView.insertsWrapOpportunities = attachment.wrapLines
        codeTextView.string = attachment.wrapLines
            ? String(NeatelleCore.withWrapOpportunities(std.string(attachment.code), std.string("")))
            : attachment.code
        cachedLineCount = max(1, Int(NeatelleCore.lineCount(std.string(attachment.code))))
        isUpdatingText = false
        cachedHeightDirty = true
        updateHeaderControls()
        applyWrapMode(ensureLayout: false)
        applySyntaxHighlighting()
        gutterView.needsDisplay = true
    }

    private func updateHeaderControls() {
        guard let attachment else { return }
        let dark = isDarkAppearance
        let chrome = NeatelleCore.codeBlockChromeColors(dark)
        let primaryColor = NSColor(calibratedRed: chrome.headerPrimary.r, green: chrome.headerPrimary.g, blue: chrome.headerPrimary.b, alpha: 1)

        let langName = CodeLanguage.displayName(for: attachment.language)
        languageButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        languageButton.contentTintColor = primaryColor
        languageButton.attributedTitle = NSAttributedString(
            string: langName + " ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: primaryColor
            ]
        )

        setCopyButtonCopied(false)
        updateHeaderVisibility(animated: false)
        needsLayout = true
    }

    private func setCopyButtonCopied(_ copied: Bool) {
        let dark = isDarkAppearance
        let chrome = NeatelleCore.codeBlockChromeColors(dark)
        let copiedGreen = NSColor(calibratedRed: chrome.copiedGreen.r, green: chrome.copiedGreen.g, blue: chrome.copiedGreen.b, alpha: 1)
        let controlColor = NSColor(calibratedRed: chrome.control.r, green: chrome.control.g, blue: chrome.control.b, alpha: 1)
        let color = copied ? copiedGreen : controlColor
        copyButton.image = NSImage(systemSymbolName: copied ? "checkmark" : "doc.on.doc", accessibilityDescription: "Copy")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        copyButton.contentTintColor = color
        copyButton.attributedTitle = NSAttributedString(
            string: copied ? " Copied" : " Copy",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: color
            ]
        )
        needsLayout = true
    }

    private func applyWrapMode(ensureLayout: Bool = true) {
        let wrap = attachment?.wrapLines ?? false
        if wrap {
            codeScrollView.hasHorizontalScroller = false
            codeTextView.isHorizontallyResizable = false
            codeTextView.autoresizingMask = [.width]
            // The container width is driven explicitly from `layout()` and
            // `measuredBodyHeight`; letting the view track it instead fights
            // those measurements and invalidates their layout.
            codeTextView.textContainer?.widthTracksTextView = false
            let contentWidth = max(120, bounds.width - gutterWidth - 8)
            codeTextView.frame.size.width = contentWidth
            codeTextView.textContainer?.containerSize = NSSize(
                width: max(120, contentWidth - 2 * codeTextView.textContainerInset.width),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            codeScrollView.hasHorizontalScroller = true
            codeTextView.isHorizontallyResizable = true
            codeTextView.autoresizingMask = []
            codeTextView.textContainer?.widthTracksTextView = false
            codeTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        cachedHeightDirty = true
        if ensureLayout, let textContainer = codeTextView.textContainer {
            codeTextView.layoutManager?.ensureLayout(for: textContainer)
        }
    }

    func updateWrapMode() {
        codeTextView.insertsWrapOpportunities = attachment?.wrapLines ?? true
        applyWrapMode()
        applySyntaxHighlighting()
        needsLayout = true
        notifyLayoutHeightChanged()
    }

    func fittingHeight(forWidth width: CGFloat) -> CGFloat {
        guard let attachment else { return 90 }
        if attachment.isCollapsed {
            return headerHeight
        }
        if !cachedHeightDirty && (!attachment.wrapLines || abs(width - cachedFittingWidth) <= 0.5) {
            return cachedFittingHeight
        }
        // During window/notes-panel animations the width changes every frame.
        // Re-laying out the whole code text per frame is what made the panel
        // toggle stutter, so keep the last height and re-measure once the
        // width stops moving.
        if attachment.wrapLines, cachedFittingWidth > 0, abs(width - cachedFittingWidth) > 0.5 {
            scheduleMeasurement(forWidth: width)
            return cachedFittingHeight
        }
        pendingMeasurement?.cancel()
        isMeasurementPending = false
        return measureAndCache(forWidth: width)
    }

    @discardableResult
    private func measureAndCache(forWidth width: CGFloat) -> CGFloat {
        let bodyHeight = measuredBodyHeight(forWidth: width)
        let total = headerHeight + bodyHeight
        cachedFittingHeight = total
        cachedFittingWidth = width
        cachedHeightDirty = false
        return total
    }

    private func scheduleMeasurement(forWidth width: CGFloat) {
        pendingMeasurement?.cancel()
        isMeasurementPending = true
        pendingMeasurement = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.measurementSettleDelay ?? .milliseconds(120))
            guard !Task.isCancelled, let self, let attachment = self.attachment else { return }
            self.isMeasurementPending = false
            self.measureAndCache(forWidth: width)
            self.needsLayout = true
            attachment.coordinator?.invalidateAttachmentLayout(for: attachment)
        }
    }

    private func measuredBodyHeight(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager = codeTextView.layoutManager,
              let textContainer = codeTextView.textContainer else {
            return 38
        }
        let storageLength = codeTextView.textStorage?.length ?? 0
        if attachment?.wrapLines == true {
            let textWidth = max(120, width - gutterWidth - 8 - 2 * codeTextView.textContainerInset.width)
            if abs(textContainer.containerSize.width - textWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        if storageLength > 24_000 {
            let lineHeight = Self.vsCodeFont.ascender - Self.vsCodeFont.descender + Self.vsCodeFont.leading + Self.baseParagraphStyle.lineSpacing
            let textHeight = ceil(CGFloat(max(1, cachedLineCount)) * lineHeight)
            return max(38, ceil(textHeight + bodyTopPadding + bodyBottomPadding))
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height
        let textHeight: CGFloat
        if codeTextView.string.isEmpty {
            textHeight = ceil(Self.vsCodeFont.ascender - Self.vsCodeFont.descender + Self.vsCodeFont.leading)
        } else {
            textHeight = usedHeight
        }
        return max(38, ceil(textHeight + bodyTopPadding + bodyBottomPadding))
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 0 else { return }

        headerView.frame = NSRect(x: 0, y: 0, width: width, height: headerHeight)

        let leftPadding: CGFloat = 14
        let rightPadding: CGFloat = 14

        let langSize = languageButton.fittingSize
        let langWidth = ceil(langSize.width) + 10
        languageButton.frame = NSRect(
            x: leftPadding,
            y: (headerHeight - langSize.height) / 2,
            width: langWidth,
            height: langSize.height
        )

        let copySize = copyButton.fittingSize
        let copyWidth = ceil(copySize.width) + 6
        copyButton.frame = NSRect(
            x: width - rightPadding - copyWidth,
            y: (headerHeight - copySize.height) / 2,
            width: copyWidth,
            height: copySize.height
        )

        let bodyHeight = max(38, bounds.height - headerHeight)
        bodyContainer.frame = NSRect(x: 0, y: headerHeight, width: width, height: bodyHeight)
        let gutterWidth = self.gutterWidth
        gutterView.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bodyHeight)
        codeScrollView.frame = NSRect(x: gutterWidth, y: 0, width: max(100, width - gutterWidth - 8), height: bodyHeight)

        // While the width is settling, leave the code text container alone:
        // each change invalidates the whole text layout and is the cost that
        // made animated resizes stutter. The pending measurement reapplies it.
        if attachment?.wrapLines == true, !isMeasurementPending {
            let textWidth = max(120, codeScrollView.contentSize.width)
            if abs(codeTextView.frame.width - textWidth) > 0.5 {
                codeTextView.frame.size.width = textWidth
            }
            let containerWidth = max(120, textWidth - 2 * codeTextView.textContainerInset.width)
            if abs((codeTextView.textContainer?.containerSize.width ?? 0) - containerWidth) > 0.5 {
                codeTextView.textContainer?.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        codeTextView.frame.size.height = bodyHeight
        if gutterView.bounds.size != lastGutterBoundsSize {
            lastGutterBoundsSize = gutterView.bounds.size
            gutterView.needsDisplay = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            let localPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isMouseInside = bounds.contains(localPoint)
        } else {
            isMouseInside = false
        }
        updateHeaderVisibility(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isMouseInside = true
        updateHeaderVisibility(animated: true)
        applyCursor(for: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        applyCursor(for: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isMouseInside = false
        updateHeaderVisibility(animated: true)
    }

    override func cursorUpdate(with event: NSEvent) {
        applyCursor(for: event.locationInWindow)
    }

    func cursor(at windowPoint: NSPoint) -> NSCursor? {
        let localPoint = convert(windowPoint, from: nil)
        guard bounds.contains(localPoint) else { return nil }
        if languageButton.convert(languageButton.bounds, to: self).contains(localPoint)
            || copyButton.convert(copyButton.bounds, to: self).contains(localPoint) {
            return .pointingHand
        }
        if headerView.frame.contains(localPoint)
            || gutterView.convert(gutterView.bounds, to: self).contains(localPoint) {
            return .arrow
        }
        if codeScrollView.frame.contains(localPoint) {
            return .iBeam
        }
        return .arrow
    }

    private func applyCursor(for windowPoint: NSPoint) {
        cursor(at: windowPoint)?.set()
    }

    private func updateHeaderVisibility(animated: Bool) {
        let shouldShow = isMouseInside || (languagePopover?.isShown == true)
        let targetAlpha: CGFloat = shouldShow ? 1.0 : 0.0
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                headerView.animator().alphaValue = targetAlpha
                gutterView.animator().alphaValue = targetAlpha
            }
        } else {
            headerView.alphaValue = targetAlpha
            gutterView.alphaValue = targetAlpha
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let gutterRect = gutterView.convert(gutterView.bounds, to: self)
        if !gutterRect.isEmpty {
            addCursorRect(gutterRect, cursor: .arrow)
        }
        addCursorRect(headerView.frame, cursor: .arrow)
        addCursorRect(languageButton.convert(languageButton.bounds, to: self), cursor: .pointingHand)
        addCursorRect(copyButton.convert(copyButton.bounds, to: self), cursor: .pointingHand)
        if !codeScrollView.frame.isEmpty {
            addCursorRect(codeScrollView.frame, cursor: .iBeam)
        }
    }

    func focusEditor() {
        if attachment?.isCollapsed == true {
            attachment?.isCollapsed = false
            cachedHeightDirty = true
            updateHeaderControls()
            notifyLayoutHeightChanged()
        }
        window?.makeFirstResponder(codeTextView)
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isUpdatingText, let attachment else { return }
        let editedRange = pendingEditRange
        pendingEditRange = nil
        let editRisky = pendingEditRisky
        pendingEditRisky = false
        let content = codeTextView.codeContent
        attachment.code = content
        cachedLineCount = max(1, Int(NeatelleCore.lineCount(std.string(content))))
        cachedHeightDirty = true
        // The gutter width follows the digit count of the line numbers.
        needsLayout = true
        gutterView.needsDisplay = true
        attachment.coordinator?.codeBlockDidChange(attachment)

        let highlightDecision = NeatelleCore.syntaxHighlightDecision(
            Int64(cachedLineCount),
            Int64(codeTextView.textStorage?.length ?? 0),
            0,
            editRisky
        )
        if highlightDecision.shouldDefer, let editedRange, editedRange.location != NSNotFound {
            // Update font/indent on the touched paragraphs immediately, but
            // defer the syntax scan for a large block until typing pauses.
            // A full restyle took ~170 ms; scanning on every keystroke still
            // added ~25 ms (debug) to each character.
            scheduleIncrementalHighlighting(in: editedRange, tokenStateDirty: editRisky)
        } else {
            fullRecolorTask?.cancel()
            applySyntaxHighlighting()
        }
        notifyLayoutHeightChanged()
        revealSelectionInOuterEditor()
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                  replacementString: String?) -> Bool {
        guard !isUpdatingText, let storage = textView.textStorage else { return true }
        let ns = storage.string as NSString
        let length = ns.length
        let start = max(0, min(affectedCharRange.location, length))
        let end = max(start, min(length, affectedCharRange.location + affectedCharRange.length))
        let oldText = end > start
            ? ns.substring(with: NSRange(location: start, length: end - start))
            : ""
        let windowStart = max(0, start - 3)
        let windowEnd = min(length, end + 3)
        let prefix = windowStart < start
            ? ns.substring(with: NSRange(location: windowStart, length: start - windowStart))
            : ""
        let suffix = end < windowEnd
            ? ns.substring(with: NSRange(location: end, length: windowEnd - end))
            : ""
        let replacement = replacementString ?? ""
        // Check the text as it will be after the edit so delimiters completed
        // across the insertion boundary (`/` before `*`, deleted char inside
        // `<!--`, ...) also trigger a full recolour.
        let beforeContext = prefix + oldText + suffix
        let afterContext = prefix + replacement + suffix
        pendingEditRisky = NeatelleCore.editAffectsTokenState(std.string(beforeContext), std.string(afterContext))
        return true
    }

    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard !isUpdatingText, editedMask.contains(.editedCharacters) else { return }
        let length = textStorage.length
        let start = max(0, min(editedRange.location, length))
        let end = max(start, min(length, editedRange.location + editedRange.length))
        pendingEditRange = NSRange(location: start, length: end - start)
        let ns = textStorage.string as NSString
        let windowStart = max(0, start - 3)
        let windowEnd = min(length, end + 3)
        if windowStart < windowEnd {
            let window = ns.substring(with: NSRange(location: windowStart, length: windowEnd - windowStart))
            if NeatelleCore.containsTokenDelimiter(std.string(window)) {
                pendingEditRisky = true
            }
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        revealSelectionInOuterEditor()
    }

    /// Update paragraph/indent attributes on the touched paragraphs now and
    /// schedule syntax re-colouring once typing settles.
    private func scheduleIncrementalHighlighting(in editedRange: NSRange, tokenStateDirty: Bool) {
        guard let storage = codeTextView.textStorage, let attachment else { return }
        let ns = storage.string as NSString
        let length = ns.length
        guard length > 0 else { return }
        let safeLocation = min(max(0, editedRange.location), length)
        let safeEnd = editedRange.length > 0
            ? min(length, NSMaxRange(editedRange))
            : safeLocation
        let startParagraph = ns.paragraphRange(for: NSRange(location: safeLocation, length: 0))
        let endParagraph = ns.paragraphRange(for: NSRange(location: min(safeEnd, length), length: 0))
        var affected = NSUnionRange(startParagraph, endParagraph)
        affected = NSIntersectionRange(affected, NSRange(location: 0, length: length))
        guard affected.length > 0 else { return }

        let dark = isDarkAppearance
        let baseColor = dark ? Self.darkBaseTextColor : Self.lightBaseTextColor
        let font = Self.vsCodeFont
        let paragraph = Self.baseParagraphStyle

        // Leave existing foreground colours in place so the line does not
        // flash uncoloured while typing; only font/indent change immediately.
        codeTextView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        storage.addAttributes([
            .font: font,
            .paragraphStyle: paragraph
        ], range: affected)
        applyWrappedIndentation(in: storage, range: affected, font: font, lineSpacing: paragraph.lineSpacing)
        storage.endEditing()
        codeTextView.typingAttributes = [
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ]
        codeTextView.undoManager?.enableUndoRegistration()

        if tokenStateDirty {
            pendingFullRecolor = true
        }
        mergePendingColorRange(affected)
        let language = attachment.language
        guard language != "text", !language.isEmpty else {
            pendingFullRecolor = false
            pendingColorRanges.removeAll()
            fullRecolorTask?.cancel()
            return
        }

        fullRecolorTask?.cancel()
        let decision = NeatelleCore.syntaxHighlightDecision(
            Int64(cachedLineCount),
            Int64(codeTextView.textStorage?.length ?? 0),
            Int32(pendingColorRanges.count),
            pendingFullRecolor
        )
        fullRecolorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(decision.debounceMilliseconds)))
            guard !Task.isCancelled, let self else { return }
            if decision.fullRecolor {
                self.pendingFullRecolor = false
                self.pendingColorRanges.removeAll()
                self.applySyntaxColorsOnly()
            } else {
                let ranges = self.pendingColorRanges
                self.pendingColorRanges.removeAll()
                for range in ranges {
                    self.applySyntaxColors(in: range)
                }
            }
        }
    }

    private func mergePendingColorRange(_ range: NSRange) {
        guard range.length > 0 else { return }
        var cppRanges = NeatelleCore.RangeSpanVector()
        cppRanges.reserve(pendingColorRanges.count)
        for existing in pendingColorRanges {
            cppRanges.push_back(NeatelleCore.RangeSpan(start: Int64(existing.location), length: Int64(existing.length)))
        }
        let merged = NeatelleCore.mergeRangeSpan(
            cppRanges,
            NeatelleCore.RangeSpan(start: Int64(range.location), length: Int64(range.length))
        )
        pendingColorRanges = merged.map { NSRange(location: Int($0.start), length: Int($0.length)) }
    }

    /// Wrapped-line hanging indent for a subrange of the storage, avoiding a
    /// scan of every line in the block.
    private func applyWrappedIndentation(in storage: NSTextStorage, range: NSRange, font: NSFont, lineSpacing: CGFloat) {
        guard attachment?.wrapLines == true else { return }
        let spaceWidth = CodeBlockContainerView.codeSpaceWidth
        guard spaceWidth > 0 else { return }
        var styles: [Int32: NSParagraphStyle] = [:]
        for line in NeatelleCore.lineIndentationColumnsInRange(
            std.string(storage.string),
            Int64(range.location),
            Int64(range.length),
            4
        ) {
            let style: NSParagraphStyle
            if let cached = styles[line.columns] {
                style = cached
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = lineSpacing
                paragraph.headIndent = CGFloat(line.columns) * spaceWidth
                styles[line.columns] = paragraph
                style = paragraph
            }
            storage.addAttribute(
                .paragraphStyle,
                value: style,
                range: NSRange(location: Int(line.start), length: Int(line.length))
            )
        }
    }

    private func applySyntaxColors(in range: NSRange) {
        guard let storage = codeTextView.textStorage, let attachment else { return }
        let length = storage.length
        let target = NSIntersectionRange(range, NSRange(location: 0, length: length))
        guard target.length > 0 else { return }
        let dark = isDarkAppearance
        let baseColor = dark ? Self.darkBaseTextColor : Self.lightBaseTextColor
        codeTextView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: baseColor, range: target)
        let language = attachment.language
        if language != "text", !language.isEmpty {
            let spans = NeatelleCore.syntaxSpansInRange(
                std.string(storage.string),
                std.string(language),
                Int64(target.location),
                Int64(target.length)
            )
            let palette = Self.syntaxPalette(for: language, dark: dark)
            for span in spans {
                guard let color = palette[String(span.kind)] else { continue }
                let spanRange = NSRange(location: Int(span.start), length: Int(span.length))
                let clipped = NSIntersectionRange(spanRange, target)
                guard clipped.length > 0, NSMaxRange(clipped) <= length else { continue }
                storage.addAttribute(.foregroundColor, value: color, range: clipped)
            }
        }
        storage.endEditing()
        codeTextView.needsDisplay = true
        codeTextView.undoManager?.enableUndoRegistration()
    }

    /// A token that changed extent (quote, comment delimiter) can recolour
    /// later lines, so refresh colours only once typing pauses. Font, indent
    /// and layout stay untouched, so this is far cheaper than a full restyle.
    private func applySyntaxColorsOnly() {
        guard let storage = codeTextView.textStorage, let attachment else { return }
        let entire = NSRange(location: 0, length: storage.length)
        guard entire.length > 0 else { return }
        let dark = isDarkAppearance
        let baseColor = dark ? Self.darkBaseTextColor : Self.lightBaseTextColor
        codeTextView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: baseColor, range: entire)
        let language = attachment.language
        if language != "text", !language.isEmpty {
            let spans = NeatelleCore.syntaxSpans(std.string(storage.string), std.string(language))
            let palette = Self.syntaxPalette(for: language, dark: dark)
            for span in spans {
                guard let color = palette[String(span.kind)] else { continue }
                let range = NSRange(location: Int(span.start), length: Int(span.length))
                if range.location >= 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.foregroundColor, value: color, range: range)
                }
            }
        }
        storage.endEditing()
        codeTextView.needsDisplay = true
        codeTextView.undoManager?.enableUndoRegistration()
    }

    /// Keeps the code caret inside the outer editor viewport. The code block
    /// has its own non-scrolling NSTextView, so AppKit's normal scroll-to-caret
    /// stops at the inner scroll view and leaves the caret below the window.
    func revealSelectionInOuterEditor() {
        guard codeTextView.window?.firstResponder === codeTextView,
              let outer = codeScrollView.enclosingScrollView,
              let documentView = outer.documentView,
              let layoutManager = codeTextView.layoutManager,
              let textContainer = codeTextView.textContainer else { return }
        let selection = codeTextView.selectedRange()
        let length = (codeTextView.string as NSString).length
        let caretLocation = min(NSMaxRange(selection), length)
        layoutManager.ensureLayout(for: textContainer)

        let lineRect: NSRect
        if length == 0 {
            let extra = layoutManager.extraLineFragmentRect
            lineRect = extra.isEmpty
                ? NSRect(x: 0, y: 0, width: 2, height: ceil(Self.vsCodeFont.ascender - Self.vsCodeFont.descender + 3))
                : extra
        } else if caretLocation >= length, NSString(string: codeTextView.string).hasSuffix("\n") {
            let extra = layoutManager.extraLineFragmentRect
            if !extra.isEmpty {
                lineRect = extra
            } else {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: length - 1)
                lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            }
        } else {
            let charIndex = min(caretLocation, length - 1)
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let glyphBounds = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyphIndex, length: 1),
                in: textContainer
            )
            let caretX = caretLocation >= length || charIndex < caretLocation ? glyphBounds.maxX : glyphBounds.minX
            lineRect = NSRect(x: caretX, y: line.minY, width: 1, height: line.height)
        }
        let codeRect = lineRect.offsetBy(
            dx: codeTextView.textContainerOrigin.x,
            dy: codeTextView.textContainerOrigin.y
        )
        let documentRect = codeTextView.convert(codeRect, to: documentView)
        let visible = outer.documentVisibleRect
        let margin: CGFloat = 12
        var targetY = visible.origin.y
        if documentRect.minY < visible.minY + margin {
            targetY = max(0, documentRect.minY - margin)
        } else if documentRect.maxY > visible.maxY - margin {
            targetY = documentRect.maxY - visible.height + margin
        }
        if abs(targetY - visible.origin.y) > 0.5 {
            outer.contentView.scroll(to: NSPoint(x: visible.origin.x, y: targetY))
            outer.reflectScrolledClipView(outer.contentView)
        }
    }

    private func notifyLayoutHeightChanged() {
        guard let attachment else { return }
        let newHeight = fittingHeight(forWidth: max(260, bounds.width))
        if abs(newHeight - lastReportedHeight) > 0.5 {
            lastReportedHeight = newHeight
            attachment.coordinator?.invalidateAttachmentLayout(for: attachment)
        }
    }

    /// VS Code-style warning pill that slides up from the bottom edge.
    private func showLineLimitWarning() {
        if !warningPill.wantsLayer {
            warningPill.wantsLayer = true
            warningPill.layer?.cornerRadius = 13
            warningPill.layer?.masksToBounds = true
        }
        let messageText = String(NeatelleCore.codeBlockLineLimitWarningText())
        let dark = isDarkAppearance
        let chrome = NeatelleCore.codeBlockChromeColors(dark)
        let textColor = NSColor(calibratedRed: chrome.warningText.r, green: chrome.warningText.g, blue: chrome.warningText.b, alpha: 1)
        warningPill.layer?.backgroundColor = NSColor(calibratedRed: chrome.warningBackground.r, green: chrome.warningBackground.g, blue: chrome.warningBackground.b, alpha: 1).cgColor
        warningPill.layer?.borderWidth = 1
        warningPill.layer?.borderColor = NSColor(calibratedRed: chrome.warningBorder.r, green: chrome.warningBorder.g, blue: chrome.warningBorder.b, alpha: 1).cgColor

        warningDismissTask?.cancel()
        warningPill.isHidden = false
        warningPill.alphaValue = 1

        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let message = messageText as NSString
        let textSize = message.size(withAttributes: [.font: font])
        let horizontalPadding: CGFloat = 13
        let maxWidth = max(140, bounds.width - 24)
        let idealWidth = ceil(textSize.width) + horizontalPadding * 2 + 4
        let width = min(max(160, idealWidth), maxWidth)
        let labelWidth = max(40, width - horizontalPadding * 2)
        let paragraph = NSMutableParagraphStyle()
        var labelHeight = ceil(textSize.height)
        if idealWidth > maxWidth {
            paragraph.lineBreakMode = .byWordWrapping
            let measured = message.boundingRect(
                with: NSSize(width: labelWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            labelHeight = ceil(measured.height) + 1
        } else {
            paragraph.lineBreakMode = .byClipping
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph
        ]
        warningLabel.attributedText = NSAttributedString(string: messageText, attributes: attributes)
        let height = max(26, labelHeight + 12)
        warningPill.layer?.cornerRadius = height / 2
        let targetY = bounds.height - height - 10
        warningLabel.frame = NSRect(x: horizontalPadding, y: (height - labelHeight) / 2, width: labelWidth, height: labelHeight)
        // The container is flipped: starting at bounds.height puts the pill
        // just below the bottom edge, clipped, then it animates up into view.
        warningPill.frame = NSRect(x: (bounds.width - width) / 2, y: bounds.height, width: width, height: height)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            warningPill.animator().setFrameOrigin(NSPoint(x: warningPill.frame.origin.x, y: targetY))
        }

        warningDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled, let self else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                self.warningPill.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    self?.warningPill.isHidden = true
                    self?.warningPill.alphaValue = 1
                }
            }
        }
    }

    private static var syntaxPaletteCache: [String: [String: NSColor]] = [:]

    static func clearSyntaxPaletteCache() {
        syntaxPaletteCache.removeAll(keepingCapacity: false)
    }

    static func syntaxPalette(for language: String, dark: Bool) -> [String: NSColor] {
        let canonical = CodeLanguage.canonicalId(for: language)
        let key = "\(dark ? "d" : "l"):\(canonical)"
        if let cached = syntaxPaletteCache[key] {
            return cached
        }
        let p = NeatelleCore.syntaxPalette(std.string(canonical), dark)
        let palette: [String: NSColor] = [
            "keyword": NSColor(calibratedRed: p.keyword.r, green: p.keyword.g, blue: p.keyword.b, alpha: 1),
            "control": NSColor(calibratedRed: p.control.r, green: p.control.g, blue: p.control.b, alpha: 1),
            "function": NSColor(calibratedRed: p.function.r, green: p.function.g, blue: p.function.b, alpha: 1),
            "type": NSColor(calibratedRed: p.type.r, green: p.type.g, blue: p.type.b, alpha: 1),
            "variable": NSColor(calibratedRed: p.variable.r, green: p.variable.g, blue: p.variable.b, alpha: 1),
            "builtin": NSColor(calibratedRed: p.builtin.r, green: p.builtin.g, blue: p.builtin.b, alpha: 1),
            "string": NSColor(calibratedRed: p.string.r, green: p.string.g, blue: p.string.b, alpha: 1),
            "comment": NSColor(calibratedRed: p.comment.r, green: p.comment.g, blue: p.comment.b, alpha: 1),
            "number": NSColor(calibratedRed: p.number.r, green: p.number.g, blue: p.number.b, alpha: 1),
            "punctuation": NSColor(calibratedRed: p.punctuation.r, green: p.punctuation.g, blue: p.punctuation.b, alpha: 1)
        ]
        syntaxPaletteCache[key] = palette
        return palette
    }

    private func applySyntaxHighlighting() {
        fullRecolorTask?.cancel()
        pendingFullRecolor = false
        pendingColorRanges.removeAll()
        guard let storage = codeTextView.textStorage else { return }
        let dark = isDarkAppearance
        let entire = NSRange(location: 0, length: storage.length)
        let baseColor = dark ? Self.darkBaseTextColor : Self.lightBaseTextColor
        let font = Self.vsCodeFont
        let paragraph = Self.baseParagraphStyle

        let isLargeBlock = entire.length > 24_000
        codeTextView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        storage.addAttributes([
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ], range: entire)
        if !isLargeBlock {
            applyWrappedLineIndentation(in: storage, font: font, lineSpacing: paragraph.lineSpacing)
        }

        let language = attachment?.language ?? "text"
        if language != "text", entire.length > 0 {
            let palette = Self.syntaxPalette(for: language, dark: dark)
            if isLargeBlock {
                let initialLength = min(entire.length, 12_000)
                let initialRange = NSRange(location: 0, length: initialLength)
                let prefix = (storage.string as NSString).substring(to: initialLength)
                let spans = NeatelleCore.syntaxSpansInRange(
                    std.string(prefix),
                    std.string(language),
                    0,
                    Int64(initialLength)
                )
                for span in spans {
                    guard let color = palette[String(span.kind)] else { continue }
                    let spanRange = NSRange(location: Int(span.start), length: Int(span.length))
                    let clipped = NSIntersectionRange(spanRange, initialRange)
                    if clipped.length > 0, NSMaxRange(clipped) <= storage.length {
                        storage.addAttribute(.foregroundColor, value: color, range: clipped)
                    }
                }
            } else {
                let spans = NeatelleCore.syntaxSpans(std.string(storage.string), std.string(language))
                for span in spans {
                    guard let color = palette[String(span.kind)] else { continue }
                    let range = NSRange(location: Int(span.start), length: Int(span.length))
                    if range.location >= 0, NSMaxRange(range) <= storage.length {
                        storage.addAttribute(.foregroundColor, value: color, range: range)
                    }
                }
            }
        }
        storage.endEditing()
        if let layoutManager = codeTextView.layoutManager, let textContainer = codeTextView.textContainer {
            if isLargeBlock {
                let visibleRect = codeTextView.visibleRect
                if visibleRect.height > 0 {
                    layoutManager.ensureLayout(forBoundingRect: visibleRect, in: textContainer)
                }
            } else {
                layoutManager.ensureLayout(for: textContainer)
            }
        }
        codeTextView.needsDisplay = true
        if isLargeBlock, language != "text" {
            fullRecolorTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self else { return }
                self.applySyntaxColorsOnly()
            }
        }
        codeTextView.typingAttributes = [
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ]
        codeTextView.undoManager?.enableUndoRegistration()
    }

    /// VS Code-style wrapping keeps continuation lines aligned with the wrapped
    /// line's own leading whitespace instead of restarting at column zero.
    private func applyWrappedLineIndentation(in storage: NSTextStorage, font: NSFont, lineSpacing: CGFloat) {
        guard attachment?.wrapLines == true else { return }
        let spaceWidth = CodeBlockContainerView.codeSpaceWidth
        guard spaceWidth > 0 else { return }
        var styles: [Int32: NSParagraphStyle] = [:]
        for line in NeatelleCore.lineIndentationColumns(std.string(storage.string), 4) where line.columns > 0 {
            let style: NSParagraphStyle
            if let cached = styles[line.columns] {
                style = cached
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = lineSpacing
                paragraph.headIndent = CGFloat(line.columns) * spaceWidth
                styles[line.columns] = paragraph
                style = paragraph
            }
            storage.addAttribute(
                .paragraphStyle,
                value: style,
                range: NSRange(location: Int(line.start), length: Int(line.length))
            )
        }
    }

    // MARK: - Actions

    @objc private func copyCode() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(codeTextView.codeContent, forType: .string)
        setCopyButtonCopied(true)
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.setCopyButtonCopied(false)
        }
    }

    @objc private func showLanguagePicker() {
        guard let attachment else { return }
        if let existing = languagePopover, existing.isShown {
            existing.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.appearance = isDarkAppearance ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        let currentLanguage = CodeLanguage.canonicalId(for: attachment.language)
        attachment.language = currentLanguage
        let pickerVC = LanguagePickerViewController(selectedLanguageId: currentLanguage) { [weak self, weak popover] chosen in
            guard let self, let attachment = self.attachment else { return }
            attachment.language = CodeLanguage.canonicalId(for: chosen.id)
            self.cachedHeightDirty = true
            self.updateHeaderControls()
            self.applySyntaxHighlighting()
            attachment.coordinator?.codeBlockDidChange(attachment)
            popover?.close()
            self.window?.makeFirstResponder(self.codeTextView)
        }
        popover.contentViewController = pickerVC
        popover.show(relativeTo: languageButton.bounds, of: languageButton, preferredEdge: .maxY)
        languagePopover = popover
        updateHeaderVisibility(animated: false)
    }

    func popoverDidClose(_ notification: Notification) {
        languagePopover = nil
        updateHeaderVisibility(animated: true)
    }
}

final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Draws the warning text directly so AppKit text-field single-line quirks
/// can never clip or truncate the message; wrapping is explicit and measured.
final class WarningPillLabelView: NSView {
    var attributedText: NSAttributedString? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let attributedText else { return }
        attributedText.draw(
            with: bounds,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
    }
}

final class HorizontalCodeScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let dy = abs(event.scrollingDeltaY)
        let dx = abs(event.scrollingDeltaX)
        let docWidth = documentView?.bounds.width ?? 0
        let canScrollHorizontally = hasHorizontalScroller && docWidth > contentView.bounds.width + 1
        if dy > dx || !canScrollHorizontally {
            if let outer = enclosingScrollView {
                outer.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
            return
        }
        super.scrollWheel(with: event)
    }
}

final class CodeBlockTextView: NSTextView {
    var onExitBlock: ((Int) -> Void)?
    var onLineLimitExceeded: (() -> Void)?
    var onRevealSelection: (() -> Void)?
    /// Whether typed text gets zero-width spaces after commas so wrapped lines
    /// can break between tokens instead of inside them.
    var insertsWrapOpportunities = true

    // Code block text views are created/destroyed frequently; a per-instance
    // undo manager keeps automatic registrations from outliving this view
    // on a longer-lived (window) undo stack.
    private lazy var codeBlockUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 20
        return manager
    }()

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

    override var undoManager: UndoManager? { codeBlockUndoManager }

    /// The code without the invisible wrap opportunities, for saving and copying.
    var codeContent: String {
        String(NeatelleCore.strippingWrapOpportunities(std.string(string)))
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let replacement: String
        switch string {
        case let value as String: replacement = value
        case let value as NSAttributedString: replacement = value.string
        default: replacement = String(describing: string)
        }
        let source = self.string as NSString
        let range = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        guard allowsInsertion(of: replacement, in: range) else { return }

        guard insertsWrapOpportunities else {
            super.insertText(string, replacementRange: range)
            return
        }
        let safeEnd = min(NSMaxRange(range), source.length)
        let following = source.substring(from: safeEnd).prefix(8)
        let transformed = String(NeatelleCore.withWrapOpportunities(std.string(replacement), std.string(String(following))))
        super.insertText(transformed, replacementRange: range)
    }

    /// Rejects edits that would push the block past the core's line limit and
    /// reports them so the container can show a warning.
    private func allowsInsertion(of replacement: String, in range: NSRange) -> Bool {
        let exceeded = NeatelleCore.exceedsLineLimit(
            std.string(string),
            Int64(range.location),
            Int64(range.length),
            std.string(replacement),
            NeatelleCore.codeBlockLineLimit()
        )
        if exceeded {
            onLineLimitExceeded?()
            return false
        }
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0 {
            let range = NeatelleCore.backspaceWrapRange(std.string(string), Int64(selection.location))
            if range.length > 0 {
                setSelectedRange(NSRange(location: Int(range.start), length: Int(range.length)))
            }
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0 {
            let range = NeatelleCore.deleteForwardWrapRange(std.string(string), Int64(selection.location))
            if range.length > 0 {
                setSelectedRange(NSRange(location: Int(range.start), length: Int(range.length)))
            }
        }
        super.deleteForward(sender)
    }

    override func moveLeft(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, selection.location > 0,
           NeatelleCore.isWrapOpportunityAt(std.string(string), Int64(selection.location - 1)) {
            setSelectedRange(NSRange(location: selection.location - 1, length: 0))
            return
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0,
           NeatelleCore.isWrapOpportunityAt(std.string(string), Int64(selection.location)) {
            setSelectedRange(NSRange(location: selection.location + 1, length: 0))
            return
        }
        super.moveRight(sender)
    }

    override func copy(_ sender: Any?) {
        let selection = selectedRange()
        guard selection.length > 0 else { return }
        let selected = (string as NSString).substring(with: selection)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(String(NeatelleCore.strippingWrapOpportunities(std.string(selected))), forType: .string)
    }

    override func cut(_ sender: Any?) {
        copy(sender)
        deleteBackward(sender)
    }

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }

    override func paste(_ sender: Any?) {
        if let pasted = NSPasteboard.general.string(forType: .string),
           !allowsInsertion(of: pasted, in: selectedRange()) {
            return
        }
        pasteAsPlainText(sender)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        onRevealSelection?()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Cmd+Return exits the code block below
        if modifiers.contains(.command), event.keyCode == 36 {
            onExitBlock?(1)
            return
        }
        super.keyDown(with: event)
    }

    override func moveUp(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0 {
            let source = string as NSString
            let prefixRange = NSRange(location: 0, length: min(sel.location, source.length))
            if source.range(of: "\n", options: [], range: prefixRange).location == NSNotFound {
                onExitBlock?(-1)
                return
            }
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0 {
            let source = string as NSString
            let start = min(sel.location, source.length)
            let suffixRange = NSRange(location: start, length: source.length - start)
            if source.range(of: "\n", options: [], range: suffixRange).location == NSNotFound {
                onExitBlock?(1)
                return
            }
        }
        super.moveDown(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key: String
        if let chars = event.charactersIgnoringModifiers,
           chars.utf8.count == 1,
           let byte = chars.utf8.first,
           byte < 0x80 {
            key = chars
        } else {
            key = String(NeatelleCore.shortcutKeyForKeyCode(event.keyCode))
        }
        if !key.isEmpty, let manager = undoManager {
            let action = NeatelleCore.undoRedoShortcutAction(
                std.string(key),
                modifiers.contains(.command),
                modifiers.contains(.shift),
                modifiers.contains(.option),
                false
            )
            if action == .redo {
                if manager.canRedo { manager.redo() }
                return true
            }
            if action == .undo {
                if manager.canUndo { manager.undo() }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class CodeLineNumberGutterView: NSView {
    private static let darkGutterTextColor = NSColor(calibratedWhite: 0.34, alpha: 1)
    private static let lightGutterTextColor = NSColor(calibratedWhite: 0.45, alpha: 1)
    weak var codeTextView: NSTextView?
    var codeFont: NSFont = CodeBlockContainerView.vsCodeFont {
        didSet { cachedDarkAttrs = nil; cachedLightAttrs = nil }
    }
    var topInset: CGFloat = 6
    private var cachedDarkAttrs: [NSAttributedString.Key: Any]?
    private var cachedLightAttrs: [NSAttributedString.Key: Any]?

    override var isFlipped: Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let textView = codeTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let attrs: [NSAttributedString.Key: Any]
        if isDark {
            if let cachedDarkAttrs {
                attrs = cachedDarkAttrs
            } else {
                let created: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: Self.darkGutterTextColor]
                cachedDarkAttrs = created
                attrs = created
            }
        } else {
            if let cachedLightAttrs {
                attrs = cachedLightAttrs
            } else {
                let created: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: Self.lightGutterTextColor]
                cachedLightAttrs = created
                attrs = created
            }
        }

        let source = textView.string as NSString
        let length = source.length
        let scrollY = textView.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let originY = textView.textContainerOrigin.y - scrollY
        let lineHeight = ceil(codeFont.ascender - codeFont.descender + codeFont.leading + 4)

        if length == 0 {
            let label = "1" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: originY), withAttributes: attrs)
            return
        }

        // Start at the logical line containing the top of the dirty rect and
        // only walk visible lines. Scanning from line 1 on every redraw (and
        // forcing full layout) made scrolling a large block crawl.
        let containerY = max(0, dirtyRect.minY - originY)
        let probePoint = NSPoint(x: 4, y: containerY)
        var charIndex = layoutManager.characterIndex(
            for: probePoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        charIndex = min(charIndex, length - 1)
        charIndex = source.lineRange(for: NSRange(location: charIndex, length: 0)).location
        var lineNumber = 1
        for i in 0..<charIndex where source.character(at: i) == 10 {
            lineNumber += 1
        }

        while charIndex < length {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let y = lineRect.minY + originY
            if y > dirtyRect.maxY + lineHeight { break }
            if y + lineHeight >= dirtyRect.minY - lineHeight {
                let label = "\(lineNumber)" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: y), withAttributes: attrs)
            }
            let lineRange = source.lineRange(for: NSRange(location: charIndex, length: 0))
            let nextIndex = NSMaxRange(lineRange)
            if nextIndex <= charIndex { break }
            charIndex = nextIndex
            lineNumber += 1
        }
    }
}

@MainActor
private final class LanguagePickerViewController: NSViewController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let selectedLanguageId: String
    private let onSelect: (CodeLanguage) -> Void
    private var filteredLanguages: [CodeLanguage] = CodeLanguage.all

    private let searchField = NSSearchField()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()

    init(selectedLanguageId: String, onSelect: @escaping (CodeLanguage) -> Void) {
        self.selectedLanguageId = selectedLanguageId
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
        self.preferredContentSize = NSSize(width: 230, height: 310)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 310))
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        root.wantsLayer = true
        root.layer?.backgroundColor = isDark
            ? NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 1).cgColor
            : NSColor(calibratedWhite: 0.97, alpha: 1).cgColor

        searchField.placeholderString = "Search"
        searchField.font = NSFont.systemFont(ofSize: 13)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.frame = NSRect(x: 10, y: 270, width: 210, height: 28)
        searchField.autoresizingMask = [.width, .minYMargin]
        root.addSubview(searchField)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("lang"))
        column.width = 210
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.rowHeight = 28
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.frame = NSRect(x: 6, y: 8, width: 218, height: 254)
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller = EditorScroller()
        scrollView.verticalScrollElasticity = .allowed
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView
        root.addSubview(scrollView)

        self.view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
        if let idx = filteredLanguages.firstIndex(where: { $0.id == selectedLanguageId }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            tableView.scrollRowToVisible(idx)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        filteredLanguages = NeatelleCore.filterCodeLanguages(std.string(searchField.stringValue)).map {
            CodeLanguage(id: String($0.id), name: String($0.name))
        }
        tableView.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredLanguages.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let lang = filteredLanguages[row]
        let cellId = NSUserInterfaceItemIdentifier("LangCell")
        let cell: NSTableCellView
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView,
           let existingField = reused.textField {
            cell = reused
            field = existingField
        } else {
            cell = NSTableCellView()
            cell.identifier = cellId
            field = NSTextField(labelWithString: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.lineBreakMode = .byTruncatingTail
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let isSelected = lang.id == selectedLanguageId
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        field.stringValue = lang.name
        if isDark {
            field.textColor = isSelected ? .white : NSColor(calibratedWhite: 0.86, alpha: 1)
        } else {
            field.textColor = isSelected ? NSColor(calibratedWhite: 0.08, alpha: 1) : NSColor(calibratedWhite: 0.20, alpha: 1)
        }
        field.font = NSFont.systemFont(ofSize: 13, weight: isSelected ? .semibold : .regular)
        return cell
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < filteredLanguages.count else { return }
        onSelect(filteredLanguages[row])
    }
}
