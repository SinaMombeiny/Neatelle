import AppKit
import CxxStdlib
import NeatelleCore

struct CodeLanguage: Identifiable, Hashable {
    let id: String
    let name: String

    static let plainText = CodeLanguage(id: "text", name: "Plain Text")

    static let all: [CodeLanguage] = [
        plainText,
        CodeLanguage(id: "ada", name: "Ada"),
        CodeLanguage(id: "apache", name: "Apache"),
        CodeLanguage(id: "apex", name: "Apex"),
        CodeLanguage(id: "asm", name: "Assembly language"),
        CodeLanguage(id: "bash", name: "Bash"),
        CodeLanguage(id: "c", name: "C"),
        CodeLanguage(id: "csharp", name: "C#"),
        CodeLanguage(id: "cpp", name: "C++"),
        CodeLanguage(id: "cmake", name: "CMake"),
        CodeLanguage(id: "css", name: "CSS"),
        CodeLanguage(id: "dart", name: "Dart"),
        CodeLanguage(id: "dockerfile", name: "Dockerfile"),
        CodeLanguage(id: "elixir", name: "Elixir"),
        CodeLanguage(id: "go", name: "Go"),
        CodeLanguage(id: "graphql", name: "GraphQL"),
        CodeLanguage(id: "html", name: "HTML"),
        CodeLanguage(id: "java", name: "Java"),
        CodeLanguage(id: "javascript", name: "JavaScript"),
        CodeLanguage(id: "json", name: "JSON"),
        CodeLanguage(id: "kotlin", name: "Kotlin"),
        CodeLanguage(id: "lua", name: "Lua"),
        CodeLanguage(id: "markdown", name: "Markdown"),
        CodeLanguage(id: "objc", name: "Objective-C"),
        CodeLanguage(id: "perl", name: "Perl"),
        CodeLanguage(id: "php", name: "PHP"),
        CodeLanguage(id: "powershell", name: "PowerShell"),
        CodeLanguage(id: "python", name: "Python"),
        CodeLanguage(id: "r", name: "R"),
        CodeLanguage(id: "ruby", name: "Ruby"),
        CodeLanguage(id: "rust", name: "Rust"),
        CodeLanguage(id: "scala", name: "Scala"),
        CodeLanguage(id: "shell", name: "Shell"),
        CodeLanguage(id: "sql", name: "SQL"),
        CodeLanguage(id: "swift", name: "Swift"),
        CodeLanguage(id: "toml", name: "TOML"),
        CodeLanguage(id: "typescript", name: "TypeScript"),
        CodeLanguage(id: "yaml", name: "YAML"),
        CodeLanguage(id: "zig", name: "Zig")
    ]

    static func displayName(for raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "text" || lower == "plain" || lower == "plaintext" {
            return plainText.name
        }
        switch lower {
        case "py", "python3": return "Python"
        case "js": return "JavaScript"
        case "ts": return "TypeScript"
        case "cs", "c#": return "C#"
        case "c++", "cc", "cxx": return "C++"
        case "sh", "zsh": return "Bash"
        case "yml": return "YAML"
        case "md": return "Markdown"
        case "objective-c", "objectivec": return "Objective-C"
        default:
            return all.first(where: { $0.id == lower })?.name ?? raw
        }
    }

    static func canonicalId(for raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "plain" || lower == "plaintext" {
            return "text"
        }
        switch lower {
        case "py", "python3": return "python"
        case "js": return "javascript"
        case "ts": return "typescript"
        case "c#": return "csharp"
        case "c++", "cc", "cxx": return "cpp"
        case "sh", "zsh": return "bash"
        case "yml": return "yaml"
        case "md": return "markdown"
        case "objective-c", "objectivec": return "objc"
        default: return lower
        }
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

    func computedBounds(for textContainer: NSTextContainer?, proposedLineFragment: CGRect) -> CGRect {
        let containerWidth = textContainer?.size.width ?? proposedLineFragment.width
        let padding = (textContainer?.lineFragmentPadding ?? 5) * 2
        let width = max(260, floor(containerWidth - padding))
        let box = UncheckedSendableBox(value: self)
        let height: CGFloat = MainActor.assumeIsolated {
            box.value.ensureContainerView().fittingHeight(forWidth: width)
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
final class CodeBlockContainerView: NSView, NSTextViewDelegate, NSPopoverDelegate {
    private weak var attachment: CodeBlockAttachment?

    private let headerHeight: CGFloat = 36
    private let bodyTopPadding: CGFloat = 6
    private let bodyBottomPadding: CGFloat = 8
    private let measurementSettleDelay: Duration = .milliseconds(120)

    /// Grows with the line count so 3-4 digit numbers are never clipped.
    private var gutterWidth: CGFloat {
        var lines = 1
        for byte in codeTextView.string.utf8 where byte == 10 { lines += 1 }
        let digits = String(lines).count
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: Self.vsCodeFont]).width
        return max(38, ceil(digitWidth * CGFloat(digits)) + 20)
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
    private var isMeasurementPending = false
    private var pendingMeasurement: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var languagePopover: NSPopover?
    private var hoverTrackingArea: NSTrackingArea?
    nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?

    private static var vsCodeFont: NSFont {
        NSFont(name: "Menlo", size: 13.5) ?? NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    }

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
    }

    override var isFlipped: Bool { true }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    private func applyThemeColors() {
        let dark = isDarkAppearance
        layer?.backgroundColor = dark
            ? NSColor(calibratedRed: 0.055, green: 0.055, blue: 0.065, alpha: 1).cgColor
            : NSColor(calibratedRed: 0.945, green: 0.948, blue: 0.960, alpha: 1).cgColor
        codeTextView.textColor = dark
            ? NSColor(calibratedWhite: 0.86, alpha: 1)
            : NSColor(calibratedWhite: 0.14, alpha: 1)
        codeTextView.insertionPointColor = dark
            ? NSColor(calibratedWhite: 0.90, alpha: 1)
            : NSColor(calibratedWhite: 0.14, alpha: 1)
        updateHeaderControls()
        applySyntaxHighlighting()
        cachedHeightDirty = true
        gutterView.needsDisplay = true
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        setupHeader()
        setupBody()
        applyThemeColors()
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
        codeTextView.delegate = self

        codeTextView.onExitBlock = { [weak self] direction in
            guard let self, let attachment = self.attachment else { return }
            attachment.coordinator?.exitCodeBlock(attachment, direction: direction)
        }

        codeScrollView.documentView = codeTextView
        codeScrollView.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: codeScrollView.contentView, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.gutterView.needsDisplay = true
            }
        }
        bodyContainer.addSubview(codeScrollView)
    }

    private func loadFromAttachment() {
        guard let attachment else { return }
        isUpdatingText = true
        codeTextView.insertsWrapOpportunities = attachment.wrapLines
        codeTextView.string = attachment.wrapLines
            ? String(NeatelleCore.withWrapOpportunities(std.string(attachment.code), std.string("")))
            : attachment.code
        isUpdatingText = false
        cachedHeightDirty = true
        updateHeaderControls()
        applyWrapMode()
        applySyntaxHighlighting()
        gutterView.needsDisplay = true
    }

    private func updateHeaderControls() {
        guard let attachment else { return }
        let dark = isDarkAppearance
        let primaryColor = dark ? NSColor(calibratedWhite: 0.88, alpha: 1) : NSColor(calibratedWhite: 0.18, alpha: 1)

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
        let copiedGreen = dark ? NSColor(calibratedRed: 0.36, green: 0.82, blue: 0.56, alpha: 1) : NSColor(calibratedRed: 0.12, green: 0.58, blue: 0.32, alpha: 1)
        let controlColor = dark ? NSColor(calibratedWhite: 0.62, alpha: 1) : NSColor(calibratedWhite: 0.38, alpha: 1)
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

    private func applyWrapMode() {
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
        codeTextView.layoutManager?.ensureLayout(for: codeTextView.textContainer!)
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
        if attachment?.wrapLines == true {
            let textWidth = max(120, width - gutterWidth - 8 - 2 * codeTextView.textContainerInset.width)
            if abs(textContainer.containerSize.width - textWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            }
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
        attachment.code = codeTextView.codeContent
        cachedHeightDirty = true
        applySyntaxHighlighting()
        // The gutter width follows the digit count of the line numbers.
        needsLayout = true
        gutterView.needsDisplay = true
        notifyLayoutHeightChanged()
        attachment.coordinator?.codeBlockDidChange(attachment)
    }

    private func notifyLayoutHeightChanged() {
        guard let attachment else { return }
        let newHeight = fittingHeight(forWidth: max(260, bounds.width))
        if abs(newHeight - lastReportedHeight) > 0.5 {
            lastReportedHeight = newHeight
            attachment.coordinator?.invalidateAttachmentLayout(for: attachment)
        }
    }

    private static func syntaxPalette(for language: String, dark: Bool) -> [String: NSColor] {
        switch language {
        case "typescript", "javascript":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.34, green: 0.61, blue: 0.84, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.31, green: 0.79, blue: 0.69, alpha: 1),
                "string": NSColor(calibratedRed: 0.81, green: 0.57, blue: 0.47, alpha: 1),
                "comment": NSColor(calibratedRed: 0.42, green: 0.60, blue: 0.33, alpha: 1),
                "number": NSColor(calibratedRed: 0.71, green: 0.81, blue: 0.66, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.00, green: 0.20, blue: 0.70, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.15, green: 0.50, blue: 0.60, alpha: 1),
                "string": NSColor(calibratedRed: 0.64, green: 0.08, blue: 0.08, alpha: 1),
                "comment": NSColor(calibratedRed: 0.00, green: 0.50, blue: 0.00, alpha: 1),
                "number": NSColor(calibratedRed: 0.04, green: 0.52, blue: 0.34, alpha: 1)
            ]
        case "python":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.77, green: 0.53, blue: 0.75, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.86, green: 0.86, blue: 0.67, alpha: 1),
                "string": NSColor(calibratedRed: 0.60, green: 0.76, blue: 0.47, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.50, alpha: 1),
                "number": NSColor(calibratedRed: 0.82, green: 0.60, blue: 0.40, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.69, green: 0.00, blue: 0.86, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.47, green: 0.37, blue: 0.15, alpha: 1),
                "string": NSColor(calibratedRed: 0.00, green: 0.48, blue: 0.24, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.44, alpha: 1),
                "number": NSColor(calibratedRed: 0.70, green: 0.35, blue: 0.00, alpha: 1)
            ]
        case "swift", "objc":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.99, green: 0.37, blue: 0.64, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.36, green: 0.85, blue: 1.00, alpha: 1),
                "string": NSColor(calibratedRed: 0.99, green: 0.42, blue: 0.36, alpha: 1),
                "comment": NSColor(calibratedRed: 0.42, green: 0.47, blue: 0.53, alpha: 1),
                "number": NSColor(calibratedRed: 0.82, green: 0.75, blue: 0.41, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.61, green: 0.14, blue: 0.58, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.06, green: 0.41, blue: 0.63, alpha: 1),
                "string": NSColor(calibratedRed: 0.77, green: 0.10, blue: 0.09, alpha: 1),
                "comment": NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.47, alpha: 1),
                "number": NSColor(calibratedRed: 0.11, green: 0.00, blue: 0.81, alpha: 1)
            ]
        case "html", "css":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.34, green: 0.61, blue: 0.84, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.61, green: 0.86, blue: 1.00, alpha: 1),
                "string": NSColor(calibratedRed: 0.81, green: 0.57, blue: 0.47, alpha: 1),
                "comment": NSColor(calibratedRed: 0.42, green: 0.60, blue: 0.33, alpha: 1),
                "number": NSColor(calibratedRed: 0.71, green: 0.81, blue: 0.66, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.50, green: 0.00, blue: 0.00, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.90, green: 0.00, blue: 0.00, alpha: 1),
                "string": NSColor(calibratedRed: 0.00, green: 0.00, blue: 0.85, alpha: 1),
                "comment": NSColor(calibratedRed: 0.00, green: 0.50, blue: 0.00, alpha: 1),
                "number": NSColor(calibratedRed: 0.04, green: 0.52, blue: 0.34, alpha: 1)
            ]
        case "rust", "go":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.94, green: 0.52, blue: 0.38, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.38, green: 0.82, blue: 0.78, alpha: 1),
                "string": NSColor(calibratedRed: 0.64, green: 0.82, blue: 0.52, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.50, alpha: 1),
                "number": NSColor(calibratedRed: 0.82, green: 0.68, blue: 0.96, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.74, green: 0.24, blue: 0.12, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.05, green: 0.46, blue: 0.48, alpha: 1),
                "string": NSColor(calibratedRed: 0.16, green: 0.52, blue: 0.18, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.45, alpha: 1),
                "number": NSColor(calibratedRed: 0.48, green: 0.20, blue: 0.76, alpha: 1)
            ]
        case "json", "yaml", "toml", "sql":
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.34, green: 0.64, blue: 0.98, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.56, green: 0.84, blue: 0.98, alpha: 1),
                "string": NSColor(calibratedRed: 0.84, green: 0.62, blue: 0.46, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.50, alpha: 1),
                "number": NSColor(calibratedRed: 0.71, green: 0.84, blue: 0.60, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.02, green: 0.32, blue: 0.78, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.02, green: 0.32, blue: 0.65, alpha: 1),
                "string": NSColor(calibratedRed: 0.64, green: 0.10, blue: 0.10, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.45, alpha: 1),
                "number": NSColor(calibratedRed: 0.04, green: 0.52, blue: 0.34, alpha: 1)
            ]
        default:
            return dark ? [
                "keyword": NSColor(calibratedRed: 0.78, green: 0.58, blue: 1.0, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.50, green: 0.76, blue: 1.0, alpha: 1),
                "string": NSColor(calibratedRed: 0.88, green: 0.68, blue: 0.48, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.48, alpha: 1),
                "number": NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.56, alpha: 1)
            ] : [
                "keyword": NSColor(calibratedRed: 0.56, green: 0.22, blue: 0.78, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.08, green: 0.42, blue: 0.82, alpha: 1),
                "string": NSColor(calibratedRed: 0.72, green: 0.34, blue: 0.12, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.46, alpha: 1),
                "number": NSColor(calibratedRed: 0.14, green: 0.52, blue: 0.26, alpha: 1)
            ]
        }
    }

    private func applySyntaxHighlighting() {
        guard let storage = codeTextView.textStorage else { return }
        let dark = isDarkAppearance
        let entire = NSRange(location: 0, length: storage.length)
        let baseColor = dark
            ? NSColor(calibratedWhite: 0.86, alpha: 1)
            : NSColor(calibratedWhite: 0.14, alpha: 1)
        let font = Self.vsCodeFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3

        codeTextView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        storage.addAttributes([
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ], range: entire)
        applyWrappedLineIndentation(in: storage, font: font, lineSpacing: paragraph.lineSpacing)

        let language = attachment?.language ?? "text"
        if language != "text", entire.length > 0 {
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
        codeTextView.layoutManager?.ensureLayout(for: codeTextView.textContainer!)
        codeTextView.needsDisplay = true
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
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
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
        let pickerVC = LanguagePickerViewController(selectedLanguageId: attachment.language) { [weak self, weak popover] chosen in
            guard let self, let attachment = self.attachment else { return }
            attachment.language = chosen.id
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

final class HorizontalCodeScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let dy = abs(event.scrollingDeltaY)
        let dx = abs(event.scrollingDeltaX)
        if dy > dx {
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
    /// Whether typed text gets zero-width spaces after commas so wrapped lines
    /// can break between tokens instead of inside them.
    var insertsWrapOpportunities = true

    // Code block text views are created/destroyed frequently; a per-instance
    // undo manager keeps automatic registrations from outliving this view
    // on a longer-lived (window) undo stack.
    private let codeBlockUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 20
        return manager
    }()

    override var undoManager: UndoManager? { codeBlockUndoManager }

    /// The code without the invisible wrap opportunities, for saving and copying.
    var codeContent: String {
        String(NeatelleCore.strippingWrapOpportunities(std.string(string)))
    }

    private static let wrapOpportunity: unichar = 0x200B

    private func isWrapOpportunity(at index: Int) -> Bool {
        index >= 0 && index < (string as NSString).length && (string as NSString).character(at: index) == Self.wrapOpportunity
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard insertsWrapOpportunities else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let replacement: String
        switch string {
        case let value as String: replacement = value
        case let value as NSAttributedString: replacement = value.string
        default: replacement = String(describing: string)
        }
        let source = self.string as NSString
        let range = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        let safeEnd = min(NSMaxRange(range), source.length)
        let following = source.substring(from: safeEnd).prefix(8)
        let transformed = String(NeatelleCore.withWrapOpportunities(std.string(replacement), std.string(String(following))))
        super.insertText(transformed, replacementRange: range)
    }

    override func deleteBackward(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, selection.location > 0, isWrapOpportunity(at: selection.location - 1) {
            var start = selection.location - 1
            while start > 0 && isWrapOpportunity(at: start - 1) { start -= 1 }
            if start > 0 { start -= 1 }
            setSelectedRange(NSRange(location: start, length: selection.location - start))
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, isWrapOpportunity(at: selection.location) {
            var end = selection.location
            let length = (string as NSString).length
            while end < length && isWrapOpportunity(at: end) { end += 1 }
            if end < length { end += 1 }
            setSelectedRange(NSRange(location: selection.location, length: end - selection.location))
        }
        super.deleteForward(sender)
    }

    override func moveLeft(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, isWrapOpportunity(at: selection.location - 1) {
            setSelectedRange(NSRange(location: selection.location - 1, length: 0))
            return
        }
        super.moveLeft(sender)
    }

    override func moveRight(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, isWrapOpportunity(at: selection.location) {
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
        pasteAsPlainText(sender)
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
            let prefix = (string as NSString).substring(to: sel.location)
            if !prefix.contains("\n") {
                onExitBlock?(-1)
                return
            }
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0 {
            let suffix = (string as NSString).substring(from: sel.location)
            if !suffix.contains("\n") {
                onExitBlock?(1)
                return
            }
        }
        super.moveDown(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control),
           event.charactersIgnoringModifiers?.lowercased() == "z",
           let manager = undoManager {
            if modifiers.contains(.shift) {
                if manager.canRedo { manager.redo() }
            } else if manager.canUndo {
                manager.undo()
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class CodeLineNumberGutterView: NSView {
    weak var codeTextView: NSTextView?
    var codeFont: NSFont = NSFont(name: "Menlo", size: 13.5) ?? NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    var topInset: CGFloat = 6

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

        layoutManager.ensureLayout(for: textContainer)

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let attrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: isDark ? NSColor(calibratedWhite: 0.34, alpha: 1) : NSColor(calibratedWhite: 0.45, alpha: 1)
        ]

        let source = textView.string as NSString
        let length = source.length
        let scrollY = textView.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let originY = textView.textContainerOrigin.y - scrollY
        let lineHeight = ceil(codeFont.ascender - codeFont.descender + codeFont.leading + 4)

        var lineNumber = 1
        var charIndex = 0
        repeat {
            let y: CGFloat
            if length == 0 {
                y = originY
            } else if charIndex < length {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
                let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil, withoutAdditionalLayout: true)
                y = lineRect.minY + originY
            } else {
                let extraRect = layoutManager.extraLineFragmentRect
                y = extraRect.minY + originY
            }

            if y > dirtyRect.maxY + lineHeight {
                break
            }

            if y + lineHeight >= dirtyRect.minY - lineHeight {
                let label = "\(lineNumber)" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: y), withAttributes: attrs)
            }

            if charIndex >= length { break }
            let lineRange = source.lineRange(for: NSRange(location: charIndex, length: 0))
            let nextIndex = NSMaxRange(lineRange)
            let endsWithNewline = lineRange.length > 0 && (
                source.character(at: nextIndex - 1) == 10 || source.character(at: nextIndex - 1) == 13
            )
            charIndex = nextIndex
            lineNumber += 1
            if charIndex == length && !endsWithNewline {
                break
            }
        } while true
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
        let trimmed = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            filteredLanguages = CodeLanguage.all
        } else {
            filteredLanguages = CodeLanguage.all.filter {
                $0.name.lowercased().contains(trimmed) || $0.id.lowercased().contains(trimmed)
            }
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
