import AppKit
import NeatelleCore
import SwiftUI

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

    init(code: String, language: String, wrapLines: Bool = false, isCollapsed: Bool = false) {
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
        self.wrapLines = false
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
final class CodeBlockContainerView: NSView, NSTextViewDelegate {
    private weak var attachment: CodeBlockAttachment?

    private let headerHeight: CGFloat = 36
    private let gutterWidth: CGFloat = 38
    private let bodyTopPadding: CGFloat = 6
    private let bodyBottomPadding: CGFloat = 10

    private let headerView = NSView()
    private let collapseButton = NSButton()
    private let languageButton = NSButton()
    private let wrapButton = NSButton()
    private let copyButton = NSButton()
    private let divider1 = NSView()
    private let divider2 = NSView()

    private let bodyContainer = NSView()
    private let gutterView = CodeLineNumberGutterView()
    private let codeScrollView = NSScrollView()
    let codeTextView = CodeBlockTextView()

    private var isCodeFocused = false
    private var isUpdatingText = false
    private var lastReportedHeight: CGFloat = 0
    private var copyResetTask: Task<Void, Never>?
    private var languagePopover: NSPopover?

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

    override var isFlipped: Bool { true }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.115, alpha: 1).cgColor
        updateBorder()

        setupHeader()
        setupBody()
    }

    private func setupHeader() {
        headerView.wantsLayer = true
        addSubview(headerView)

        collapseButton.isBordered = false
        collapseButton.bezelStyle = .inline
        collapseButton.imagePosition = .imageLeading
        collapseButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        collapseButton.contentTintColor = NSColor(calibratedWhite: 0.58, alpha: 1)
        collapseButton.target = self
        collapseButton.action = #selector(toggleCollapse)
        headerView.addSubview(collapseButton)

        languageButton.isBordered = false
        languageButton.bezelStyle = .inline
        languageButton.imagePosition = .imageTrailing
        languageButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        languageButton.contentTintColor = NSColor(calibratedWhite: 0.90, alpha: 1)
        languageButton.target = self
        languageButton.action = #selector(showLanguagePicker)
        headerView.addSubview(languageButton)

        divider1.wantsLayer = true
        divider1.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.14).cgColor
        headerView.addSubview(divider1)

        wrapButton.isBordered = false
        wrapButton.bezelStyle = .inline
        wrapButton.imagePosition = .imageLeading
        wrapButton.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        wrapButton.image = NSImage(systemSymbolName: "arrow.uturn.left", accessibilityDescription: "Wrap lines")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        wrapButton.target = self
        wrapButton.action = #selector(toggleWrapLines)
        headerView.addSubview(wrapButton)

        divider2.wantsLayer = true
        divider2.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.14).cgColor
        headerView.addSubview(divider2)

        copyButton.isBordered = false
        copyButton.bezelStyle = .inline
        copyButton.imagePosition = .imageLeading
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
        bodyContainer.addSubview(gutterView)

        codeScrollView.drawsBackground = false
        codeScrollView.borderType = .noBorder
        codeScrollView.hasVerticalScroller = false
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.autohidesScrollers = true

        codeTextView.isRichText = false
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
        codeTextView.textContainerInset = NSSize(width: 4, height: bodyTopPadding)
        codeTextView.isVerticallyResizable = true
        codeTextView.minSize = NSSize(width: 0, height: 0)
        codeTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeTextView.delegate = self

        codeTextView.onFocusChanged = { [weak self] focused in
            self?.isCodeFocused = focused
            self?.updateBorder()
        }
        codeTextView.onExitBlock = { [weak self] direction in
            guard let self, let attachment = self.attachment else { return }
            attachment.coordinator?.exitCodeBlock(attachment, direction: direction)
        }

        codeScrollView.documentView = codeTextView
        bodyContainer.addSubview(codeScrollView)
    }

    private func loadFromAttachment() {
        guard let attachment else { return }
        isUpdatingText = true
        codeTextView.string = attachment.code
        isUpdatingText = false
        updateHeaderControls()
        applyWrapMode()
        applySyntaxHighlighting()
        gutterView.needsDisplay = true
    }

    private func updateHeaderControls() {
        guard let attachment else { return }

        let chevronName = attachment.isCollapsed ? "chevron.right" : "chevron.down"
        collapseButton.image = NSImage(systemSymbolName: chevronName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .bold))
        collapseButton.attributedTitle = NSAttributedString(
            string: " Code block",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.58, alpha: 1)
            ]
        )

        let langName = CodeLanguage.displayName(for: attachment.language)
        languageButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        languageButton.attributedTitle = NSAttributedString(
            string: langName + " ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1)
            ]
        )

        let wrapColor = attachment.wrapLines
            ? NSColor(calibratedRed: 0.36, green: 0.70, blue: 1, alpha: 1)
            : NSColor(calibratedWhite: 0.62, alpha: 1)
        wrapButton.contentTintColor = wrapColor
        wrapButton.attributedTitle = NSAttributedString(
            string: " Wrap lines",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: wrapColor
            ]
        )

        setCopyButtonCopied(false)
        bodyContainer.isHidden = attachment.isCollapsed
    }

    private func setCopyButtonCopied(_ copied: Bool) {
        let color = copied
            ? NSColor(calibratedRed: 0.36, green: 0.82, blue: 0.56, alpha: 1)
            : NSColor(calibratedWhite: 0.62, alpha: 1)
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
    }

    private func updateBorder() {
        if isCodeFocused {
            layer?.borderWidth = 1.5
            layer?.borderColor = NSColor(calibratedRed: 0.16, green: 0.48, blue: 1.0, alpha: 1).cgColor
        } else {
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
        }
    }

    private func applyWrapMode() {
        let wrap = attachment?.wrapLines ?? false
        if wrap {
            codeScrollView.hasHorizontalScroller = false
            codeTextView.isHorizontallyResizable = false
            codeTextView.autoresizingMask = [.width]
            codeTextView.textContainer?.widthTracksTextView = true
            let contentWidth = max(120, bounds.width - gutterWidth - 8)
            codeTextView.frame.size.width = contentWidth
            codeTextView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
        } else {
            codeScrollView.hasHorizontalScroller = true
            codeTextView.isHorizontallyResizable = true
            codeTextView.autoresizingMask = []
            codeTextView.textContainer?.widthTracksTextView = false
            codeTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        codeTextView.layoutManager?.ensureLayout(for: codeTextView.textContainer!)
    }

    func fittingHeight(forWidth width: CGFloat) -> CGFloat {
        guard let attachment else { return 90 }
        if attachment.isCollapsed {
            return headerHeight
        }
        let bodyHeight = measuredBodyHeight(forWidth: width)
        return headerHeight + bodyHeight
    }

    private func measuredBodyHeight(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager = codeTextView.layoutManager,
              let textContainer = codeTextView.textContainer else {
            return 44
        }
        if attachment?.wrapLines == true {
            let textWidth = max(120, width - gutterWidth - 8)
            if abs(textContainer.containerSize.width - textWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height
        let lineCount = max(1, codeTextView.string.split(separator: "\n", omittingEmptySubsequences: false).count)
        let minLineHeight = ceil(Self.vsCodeFont.ascender - Self.vsCodeFont.descender + Self.vsCodeFont.leading + 4)
        let textHeight = max(usedHeight, CGFloat(lineCount) * minLineHeight)
        return max(44, ceil(textHeight + bodyTopPadding + bodyBottomPadding))
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 0 else { return }

        headerView.frame = NSRect(x: 0, y: 0, width: width, height: headerHeight)

        let leftPadding: CGFloat = 12
        let rightPadding: CGFloat = 12

        collapseButton.sizeToFit()
        collapseButton.frame = NSRect(
            x: leftPadding,
            y: (headerHeight - collapseButton.frame.height) / 2,
            width: collapseButton.frame.width + 4,
            height: collapseButton.frame.height
        )

        copyButton.sizeToFit()
        wrapButton.sizeToFit()
        languageButton.sizeToFit()

        var cursorX = width - rightPadding - copyButton.frame.width
        copyButton.frame = NSRect(
            x: cursorX,
            y: (headerHeight - copyButton.frame.height) / 2,
            width: copyButton.frame.width,
            height: copyButton.frame.height
        )

        cursorX -= 10
        divider2.frame = NSRect(x: cursorX, y: (headerHeight - 14) / 2, width: 1, height: 14)

        cursorX -= (10 + wrapButton.frame.width)
        wrapButton.frame = NSRect(
            x: cursorX,
            y: (headerHeight - wrapButton.frame.height) / 2,
            width: wrapButton.frame.width,
            height: wrapButton.frame.height
        )

        cursorX -= 10
        divider1.frame = NSRect(x: cursorX, y: (headerHeight - 14) / 2, width: 1, height: 14)

        cursorX -= (10 + languageButton.frame.width)
        languageButton.frame = NSRect(
            x: cursorX,
            y: (headerHeight - languageButton.frame.height) / 2,
            width: languageButton.frame.width,
            height: languageButton.frame.height
        )

        guard attachment?.isCollapsed != true else { return }
        let bodyHeight = max(44, bounds.height - headerHeight)
        bodyContainer.frame = NSRect(x: 0, y: headerHeight, width: width, height: bodyHeight)
        gutterView.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bodyHeight)
        codeScrollView.frame = NSRect(x: gutterWidth, y: 0, width: max(100, width - gutterWidth - 8), height: bodyHeight)

        if attachment?.wrapLines == true {
            let textWidth = codeScrollView.contentSize.width
            if abs(codeTextView.frame.width - textWidth) > 0.5 {
                codeTextView.frame.size.width = textWidth
                codeTextView.textContainer?.containerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        codeTextView.frame.size.height = max(bodyHeight, codeTextView.frame.height)
        gutterView.needsDisplay = true
    }

    func focusEditor() {
        if attachment?.isCollapsed == true {
            attachment?.isCollapsed = false
            updateHeaderControls()
            notifyLayoutHeightChanged()
        }
        window?.makeFirstResponder(codeTextView)
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        guard !isUpdatingText, let attachment else { return }
        attachment.code = codeTextView.string
        applySyntaxHighlighting()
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

    private func applySyntaxHighlighting() {
        guard let storage = codeTextView.textStorage else { return }
        let entire = NSRange(location: 0, length: storage.length)
        let baseColor = NSColor(calibratedWhite: 0.86, alpha: 1)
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

        let language = attachment?.language ?? "text"
        if language != "text", entire.length > 0,
           let jsonPtr = NeatelleCore.markdownSyntaxSpansJSON(storage.string, language),
           let data = String(cString: jsonPtr).data(using: .utf8),
           let spans = try? JSONDecoder().decode([SyntaxSpan].self, from: data) {
            let palette: [String: NSColor] = [
                "keyword": NSColor(calibratedRed: 0.78, green: 0.58, blue: 1, alpha: 1),
                "builtin": NSColor(calibratedRed: 0.50, green: 0.76, blue: 1, alpha: 1),
                "string": NSColor(calibratedRed: 0.88, green: 0.68, blue: 0.48, alpha: 1),
                "comment": NSColor(calibratedWhite: 0.48, alpha: 1),
                "number": NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.56, alpha: 1)
            ]
            for span in spans {
                guard let color = palette[span.kind] else { continue }
                let range = NSRange(location: span.start, length: span.length)
                if range.location >= 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.foregroundColor, value: color, range: range)
                }
            }
        }
        storage.endEditing()
        codeTextView.typingAttributes = [
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph
        ]
        codeTextView.undoManager?.enableUndoRegistration()
    }

    private struct SyntaxSpan: Decodable {
        let start: Int
        let length: Int
        let kind: String
    }

    // MARK: - Actions

    @objc private func toggleCollapse() {
        guard let attachment else { return }
        attachment.isCollapsed.toggle()
        updateHeaderControls()
        notifyLayoutHeightChanged()
    }

    @objc private func toggleWrapLines() {
        guard let attachment else { return }
        attachment.wrapLines.toggle()
        updateHeaderControls()
        applyWrapMode()
        gutterView.needsDisplay = true
        notifyLayoutHeightChanged()
    }

    @objc private func copyCode() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(codeTextView.string, forType: .string)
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
        popover.appearance = NSAppearance(named: .darkAqua)
        let picker = LanguagePickerPopoverView(selectedLanguageId: attachment.language) { [weak self, weak popover] chosen in
            guard let self, let attachment = self.attachment else { return }
            attachment.language = chosen.id
            self.updateHeaderControls()
            self.applySyntaxHighlighting()
            attachment.coordinator?.codeBlockDidChange(attachment)
            popover?.close()
            self.window?.makeFirstResponder(self.codeTextView)
        }
        let hosting = NSHostingController(rootView: picker)
        hosting.preferredContentSize = NSSize(width: 240, height: 320)
        popover.contentViewController = hosting
        popover.show(relativeTo: languageButton.bounds, of: languageButton, preferredEdge: .maxY)
        languagePopover = popover
    }
}

final class CodeBlockTextView: NSTextView {
    var onFocusChanged: ((Bool) -> Void)?
    var onExitBlock: ((Int) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChanged?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChanged?(false) }
        return ok
    }

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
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

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let textView = codeTextView,
              let layoutManager = textView.layoutManager,
              textView.textContainer != nil else { return }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: NSColor(calibratedWhite: 0.45, alpha: 1)
        ]

        let source = textView.string as NSString
        let length = source.length
        let insetY = textView.textContainerInset.height

        var lineNumber = 1
        var charIndex = 0
        repeat {
            let y: CGFloat
            if length == 0 {
                y = insetY
            } else if charIndex < length {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
                let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil, withoutAdditionalLayout: true)
                y = lineRect.minY + insetY
            } else {
                let extraRect = layoutManager.extraLineFragmentRect
                y = extraRect.minY + insetY
            }

            let label = "\(lineNumber)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: bounds.width - size.width - 10, y: y), withAttributes: attrs)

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

private struct LanguagePickerPopoverView: View {
    let selectedLanguageId: String
    let onSelect: (CodeLanguage) -> Void

    @State private var query = ""
    @State private var hoveredId: String?
    @FocusState private var searchFocused: Bool

    private var filteredLanguages: [CodeLanguage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return CodeLanguage.all }
        return CodeLanguage.all.filter {
            $0.name.lowercased().contains(trimmed) || $0.id.lowercased().contains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.45))
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white)
                    .focused($searchFocused)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(0.24), lineWidth: 1)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                    )
            )
            .padding(.horizontal, 10)
            .padding(.top, 10)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filteredLanguages) { lang in
                        let isSelected = lang.id == selectedLanguageId
                        let isHovered = lang.id == hoveredId
                        Button {
                            onSelect(lang)
                        } label: {
                            HStack {
                                Text(lang.name)
                                    .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                                    .foregroundStyle(Color.white.opacity(isSelected || isHovered ? 0.96 : 0.85))
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isSelected || isHovered ? Color.white.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredId = hovering ? lang.id : (hoveredId == lang.id ? nil : hoveredId)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1)))
        .onAppear {
            searchFocused = true
        }
    }
}
