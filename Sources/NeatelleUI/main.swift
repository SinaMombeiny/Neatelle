import SwiftUI
import AppKit
import CoreText
import CxxStdlib
import Foundation
import NeatelleCore
import Observation

/// Stateless NSObject target for closure-based undo registrations so
/// NSUndoManager never targets itself (avoiding retain cycles / leak reports).
@MainActor
final class UndoTargetToken: NSObject {
    static let shared = UndoTargetToken()
    private override init() { super.init() }
}

@MainActor
@Observable
final class AppUndoController {
    let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 20
        return manager
    }()

    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var undoActionName = ""
    private(set) var redoActionName = ""

    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    private var isSyncing = false

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            .NSUndoManagerDidCloseUndoGroup
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: undoManager, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.sync()
                }
            }
            observers.append(token)
        }
        sync()
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var undoTitle: String {
        undoActionName.isEmpty ? "Undo" : "Undo \(undoActionName)"
    }

    var redoTitle: String {
        redoActionName.isEmpty ? "Redo" : "Redo \(redoActionName)"
    }

    func sync() {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        NeatelleLogger.trackRate("AppUndoController.sync", category: "Undo")
        let nextCanUndo = undoManager.canUndo
        let nextCanRedo = undoManager.canRedo
        let nextUndoName = undoManager.undoActionName
        let nextRedoName = undoManager.redoActionName
        if canUndo != nextCanUndo { canUndo = nextCanUndo }
        if canRedo != nextCanRedo { canRedo = nextCanRedo }
        if undoActionName != nextUndoName { undoActionName = nextUndoName }
        if redoActionName != nextRedoName { redoActionName = nextRedoName }
    }

    func undo() {
        if let codeTextView = NSApp.keyWindow?.firstResponder as? CodeBlockTextView,
           let manager = codeTextView.undoManager {
            if manager.canUndo { manager.undo() }
            return
        }
        guard undoManager.canUndo else { return }
        undoManager.undo()
        sync()
    }

    func redo() {
        if let codeTextView = NSApp.keyWindow?.firstResponder as? CodeBlockTextView,
           let manager = codeTextView.undoManager {
            if manager.canRedo { manager.redo() }
            return
        }
        guard undoManager.canRedo else { return }
        undoManager.redo()
        sync()
    }
}

@MainActor
@Observable
final class UpdateStatusController {
    static let shared = UpdateStatusController()
    var availableVersion: String? = {
        let version = String(NeatelleCore.availableUpdateVersionString())
        return version.isEmpty ? nil : version
    }()
    var quitForUpdateHandler: (() -> Void)?
    private init() {}
}

@main
struct NeatelleApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var preferences: WritingPreferences
    @State private var noteFontSize: Double
    @State private var showsNotes = false
    @State private var undoController = AppUndoController()
    @State private var commandRelay = EditorCommandRelay()
    @State private var updateStatus = UpdateStatusController.shared

    init() {
        NeatelleCore.ensureFreedMemoryIsReturned()
        UserDefaults.standard.register(defaults: [
            "NSAutoFillHeuristicControllerEnabled": false
        ])
        Self.registerBundledFonts()
        NeatelleCore.setLogCallback(neatelleCoreLog)
        NeatelleCore.initializeLogging(std.string(NeatelleLogger.logFileURL.path))
        NeatelleCore.setUpdateMessageCallback(neatelleUpdateMessage)
        NeatelleCore.setUpdatePromptCallback(neatelleUpdatePrompt)
        NeatelleCore.setUpdateAvailableCallback(neatelleUpdateAvailable)
        NeatelleCore.setUpdateQuitCallback(neatelleUpdateQuit)
        _ = NeatelleCore.runInstallerIfNeeded()
        NeatelleCore.initialize()
        _preferences = State(initialValue: WritingPreferences.load())
        _noteFontSize = State(initialValue: NeatelleCore.noteFontSize())
        let relay = commandRelay
        UpdateStatusController.shared.quitForUpdateHandler = {
            MainActor.assumeIsolated {
                relay.flushPendingSync()
                NeatelleCore.save()
                NeatelleLogger.flushSync()
                for window in NSApp.windows {
                    var sheet = window.attachedSheet
                    while let activeSheet = sheet {
                        let nextSheet = activeSheet.attachedSheet
                        window.endSheet(activeSheet, returnCode: .cancel)
                        sheet = nextSheet
                    }
                }
                while NSApp.modalWindow != nil {
                    NSApp.abortModal()
                }
                NSApp.terminate(nil)
            }
        }
        NeatelleCore.checkForUpdatesOnLaunch()
        Task { @MainActor in
            NeatelleLogger.shared.startMonitoring()
        }
    }

    private static func registerBundledFonts() {
        guard let fontsDir = Bundle.main.resourceURL?.appendingPathComponent("Fonts", isDirectory: true),
              let urls = try? FileManager.default.contentsOfDirectory(
                  at: fontsDir,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ),
              !urls.isEmpty else { return }
        let hasSystemSTIX = NSFontManager.shared.availableFontFamilies.contains("STIX Two Text")
        for url in urls where ["ttf", "otf"].contains(url.pathExtension.lowercased()) {
            if hasSystemSTIX && url.lastPathComponent.hasPrefix("STIXTwoText") {
                continue
            }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                preferences: $preferences,
                noteFontSize: $noteFontSize,
                showsNotes: $showsNotes,
                undoController: undoController,
                commandRelay: commandRelay
            )
            .preferredColorScheme(preferences.colorScheme)
            .onAppear {
                applyAppAppearance(preferences.appearance)
            }
            .onChange(of: preferences.appearance) { _, newValue in
                applyAppAppearance(newValue)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                commandRelay.flushPendingSync()
                NeatelleCore.save()
                CodeBlockContainerView.clearSyntaxPaletteCache()
                URLCache.shared.removeAllCachedResponses()
                NeatelleCore.releaseIdleMemory()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
                commandRelay.flushPendingSync()
                NeatelleCore.save()
                CodeBlockContainerView.clearSyntaxPaletteCache()
                URLCache.shared.removeAllCachedResponses()
                NeatelleCore.releaseIdleMemory()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willPowerOffNotification)) { _ in
                commandRelay.flushPendingSync()
                NeatelleCore.save()
                NeatelleLogger.flushSync()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
                commandRelay.flushPendingSync()
                NeatelleCore.save()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                commandRelay.flushPendingSync()
                NeatelleCore.shutdown()
                NeatelleLogger.flushSync()
            }
        }
        .defaultSize(width: 1120, height: 740)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Neatelle") {
                    openWindow(id: "about")
                }
            }
            CommandGroup(after: .appSettings) {
                Button(updateStatus.availableVersion != nil ? "New Update is Available..." : "Check for Updates...") {
                    NeatelleCore.checkForUpdates()
                }
            }
            CommandGroup(replacing: .undoRedo) {
                Button(undoController.undoTitle) {
                    undoController.undo()
                }
                .keyboardShortcut("z", modifiers: .command)

                Button(undoController.redoTitle) {
                    undoController.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .newItem) {
                Button("New Draft") {
                    commandRelay.createNote()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(commandRelay.isNewNoteDisabled)
            }
            CommandGroup(replacing: .printItem) {}
            CommandGroup(after: .textEditing) {
                Button("Make Text Bigger") {
                    adjustFontSize(by: 1, actionName: "Make Text Bigger")
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Make Text Smaller") {
                    adjustFontSize(by: -1, actionName: "Make Text Smaller")
                }
                .keyboardShortcut("-", modifiers: .command)
            }
            CommandMenu("Format") {
                Button("Bold") { commandRelay.toggleBold() }
                    .keyboardShortcut("b", modifiers: .command)
                Button("Italic") { commandRelay.toggleItalic() }
                    .keyboardShortcut("i", modifiers: .command)
                Button("Underline") { commandRelay.toggleUnderline() }
                    .keyboardShortcut("u", modifiers: .command)
                Button("Strikethrough") { commandRelay.toggleStrike() }
                    .keyboardShortcut("x", modifiers: [.command, .shift])
                Button("Monostyled") { commandRelay.toggleInlineCode() }
                    .keyboardShortcut("e", modifiers: .command)
                Divider()
                Button("Add Link...") { commandRelay.requestLink() }
                    .keyboardShortcut("k", modifiers: .command)
                Divider()
                Button("Title (Heading 1)") { commandRelay.setHeading(1) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Heading (Heading 2)") { commandRelay.setHeading(2) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Subheading (Heading 3)") { commandRelay.setHeading(3) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Body") { commandRelay.setHeading(0) }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                Button("Bulleted List") { commandRelay.toggleBulletList() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Numbered List") { commandRelay.toggleNumberedList() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .sidebar) {
                Button(showsNotes ? "Hide Drafts" : "Show Drafts") {
                    if commandRelay.onSetNotesVisible != nil {
                        commandRelay.setNotesVisible(!showsNotes)
                    } else {
                        withAnimation(NeatelleSidebarMotion.animation) {
                            showsNotes.toggle()
                        }
                    }
                }
                .keyboardShortcut("p", modifiers: .command)
            }
            CommandGroup(after: .windowList) {
                Button("Diagnostic Logs") {
                    openWindow(id: "logs")
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .help) {
                Button {
                    Self.openGitHubPage("issues")
                } label: {
                    Label("Report a Bug...", systemImage: "ladybug")
                }
                Button {
                    Self.openGitHubPage("discussions")
                } label: {
                    Label("Feedback & Feature Requests...", systemImage: "bubble.left.and.bubble.right")
                }
                Divider()
                Button {
                    if let url = URL(string: "mailto:contact@sinamombeiny.com") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("Contact the Developer via Email...", systemImage: "envelope")
                }
            }
        }

        Window("neatelle — memory & logs", id: "logs") {
            NeatelleLogsView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 700)

        Window("About Neatelle", id: "about") {
            AboutNeatelleView()
                .preferredColorScheme(preferences.colorScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        Settings {
            WritingPreferencesView(preferences: $preferences, undoManager: undoController.undoManager)
                .preferredColorScheme(preferences.colorScheme)
                .onAppear {
                    applyAppAppearance(preferences.appearance)
                }
                .onChange(of: preferences.appearance) { _, newValue in
                    applyAppAppearance(newValue)
                }
        }
    }

    private func adjustFontSize(by delta: Double, actionName: String) {
        let previous = noteFontSize > 0 ? noteFontSize : preferences.fontSize
        let updated = min(48, max(9, previous + delta))
        guard updated != previous else { return }
        setFontSizeWithUndo(from: noteFontSize, to: updated, actionName: actionName)
    }

    private func setFontSizeWithUndo(from previous: Double, to updated: Double, actionName: String) {
        let manager = undoController.undoManager
        manager.setActionName(actionName)
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                setFontSizeWithUndo(from: updated, to: previous, actionName: actionName)
            }
        }
        noteFontSize = updated
        NeatelleCore.setNoteFontSize(updated)
        undoController.sync()
    }

    @MainActor
    private func applyAppAppearance(_ appearance: String) {
        switch appearance {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }

    private static func openGitHubPage(_ path: String) {
        let base = ["https:", "", "github.com", "SinaMombeiny", "Neatelle", path].joined(separator: "/")
        if let url = URL(string: base) {
            NSWorkspace.shared.open(url)
        }
    }

}

private struct AboutNeatelleView: View {
    @Environment(\.colorScheme) private var colorScheme

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.3.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)

            VStack(spacing: 6) {
                Text("Neatelle")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text(versionString)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                    )
            }

            Divider()
                .frame(width: 180)
                .opacity(0.5)

            VStack(spacing: 5) {
                Text("A writing app created by Sina Mombeiny")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.85))

                Link("sinamombeiny.com", destination: URL(string: "https://sinamombeiny.com")!)
                    .font(.system(size: 12.5, weight: .medium))
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 28)
        .frame(width: 310)
        .background {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                    .ignoresSafeArea()
            } else {
                (colorScheme == .dark ? Color(white: 0.10) : Color(white: 0.96))
                    .ignoresSafeArea()
            }
        }
    }
}

private struct TahoeWindowChrome: NSViewRepresentable {
    let isFullScreen: Bool

    private static let frameDefaultsKey = "NeatelleMainWindowFrame"
    private static let defaultSize = NSSize(width: 1120, height: 740)
    private static let minSize = NSSize(width: 700, height: 480)

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            Self.configure(window: view.window, isFullScreen: isFullScreen, coordinator: context.coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            let needsToolbar = !isFullScreen && window.toolbar == nil
            let needsNoToolbar = isFullScreen && window.toolbar != nil
            let needsRestore = context.coordinator.configuredWindowID != ObjectIdentifier(window)
            if needsRestore || needsToolbar || needsNoToolbar || !window.styleMask.contains(.fullSizeContentView) {
                Self.configure(window: window, isFullScreen: isFullScreen, coordinator: context.coordinator)
            }
        }
    }

    private static func configure(window: NSWindow?, isFullScreen: Bool, coordinator: Coordinator) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        if isFullScreen {
            window.toolbar = nil
            coordinator.setTitlebarScrollbarGuardEnabled(false, on: window)
        } else {
            let toolbar = window.toolbar ?? NSToolbar(identifier: "NeatelleToolbar")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            coordinator.setTitlebarScrollbarGuardEnabled(true, on: window)
        }
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white
        }
        window.isOpaque = true
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.styleMask.insert(.fullSizeContentView)
        window.contentMinSize = minSize

        let windowID = ObjectIdentifier(window)
        if coordinator.configuredWindowID != windowID {
            coordinator.configuredWindowID = windowID
            coordinator.attach(to: window)
            restoreFrame(for: window)
        }
    }

    private static func restoreFrame(for window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        if let raw = UserDefaults.standard.string(forKey: frameDefaultsKey) {
            var rect = NSRectFromString(raw)
            if rect.width >= minSize.width, rect.height >= minSize.height {
                if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                    rect.size.width = min(rect.width, visible.width)
                    rect.size.height = min(rect.height, visible.height)
                    rect.origin.x = min(max(rect.origin.x, visible.minX), visible.maxX - rect.width)
                    rect.origin.y = min(max(rect.origin.y, visible.minY), visible.maxY - rect.height)
                }
                window.setFrame(rect, display: true)
                return
            }
        }
        window.setContentSize(defaultSize)
        window.center()
    }

    @MainActor
    private final class TitlebarScrollbarGuardView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            discardCursorRects()
            addCursorRect(bounds, cursor: .arrow)
        }

        override func cursorUpdate(with event: NSEvent) {
            NSCursor.arrow.set()
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, let scroller = activeRightEdgeScroller(in: window) else {
                return
            }
            scroller.mouseDown(with: event)
        }

        private func activeRightEdgeScroller(in window: NSWindow) -> NSScroller? {
            guard let contentView = window.contentView else { return nil }
            func find(in view: NSView) -> NSScroller? {
                guard !view.isHidden, view.alphaValue > 0.01 else { return nil }
                if let scrollView = view as? NSScrollView,
                   scrollView.hasVerticalScroller,
                   let scroller = scrollView.verticalScroller,
                   !scroller.isHidden,
                   scroller.isEnabled {
                    let rectInWindow = scrollView.convert(scrollView.bounds, to: nil)
                    if abs(rectInWindow.maxX - contentView.bounds.width) < 6 {
                        return scroller
                    }
                }
                for subview in view.subviews.reversed() {
                    if let found = find(in: subview) {
                        return found
                    }
                }
                return nil
            }
            return find(in: contentView)
        }
    }

    @MainActor
    final class Coordinator {
        var configuredWindowID: ObjectIdentifier?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        private var persistTask: Task<Void, Never>?
        private var scrollbarGuardController: NSTitlebarAccessoryViewController?

        func setTitlebarScrollbarGuardEnabled(_ enabled: Bool, on window: NSWindow) {
            if enabled {
                if let existing = scrollbarGuardController {
                    existing.isHidden = false
                    if !window.titlebarAccessoryViewControllers.contains(existing) {
                        window.addTitlebarAccessoryViewController(existing)
                    }
                    return
                }
                let guardView = TitlebarScrollbarGuardView(
                    frame: NSRect(x: 0, y: 0, width: EditorScrollView.scrollbarHitZoneWidth, height: 40)
                )
                guardView.translatesAutoresizingMaskIntoConstraints = false
                guardView.widthAnchor.constraint(equalToConstant: EditorScrollView.scrollbarHitZoneWidth).isActive = true
                let controller = NSTitlebarAccessoryViewController()
                controller.view = guardView
                controller.layoutAttribute = .right
                controller.fullScreenMinHeight = 0
                controller.isHidden = false
                window.addTitlebarAccessoryViewController(controller)
                scrollbarGuardController = controller
            } else {
                scrollbarGuardController?.isHidden = true
            }
        }

        func attach(to window: NSWindow) {
            removeObservers()
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window else { return }
                        // Live resize/move fires continuously; writing the frame
                        // to UserDefaults on every event is wasted work.
                        self.scheduleFramePersist(window)
                    }
                }
                observers.append(token)
            }
            let closeToken = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    guard let window else { return }
                    TahoeWindowChrome.Coordinator.persistFrame(window)
                }
            }
            observers.append(closeToken)
        }

        private func scheduleFramePersist(_ window: NSWindow) {
            persistTask?.cancel()
            persistTask = Task { @MainActor [weak window] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let window else { return }
                Self.persistFrame(window)
            }
        }

        private static func persistFrame(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            let frame = window.frame
            guard frame.width >= TahoeWindowChrome.minSize.width,
                  frame.height >= TahoeWindowChrome.minSize.height else { return }
            UserDefaults.standard.set(NSStringFromRect(frame), forKey: TahoeWindowChrome.frameDefaultsKey)
        }

        private func removeObservers() {
            persistTask?.cancel()
            persistTask = nil
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
            observers.removeAll()
        }

        deinit {
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }
}

/// A zero-cost hover strip: it reports pointer entry/exit but never takes
/// clicks, so the window's traffic lights and editor stay fully interactive.
private struct EdgeHoverView: NSViewRepresentable {
    let onHoverChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onHoverChange = onHoverChange
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onHoverChange = onHoverChange
    }

    final class TrackingView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        private var hoverTrackingArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTrackingArea {
                removeTrackingArea(hoverTrackingArea)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            onHoverChange?(false)
        }
    }
}

private enum NeatelleSidebarMotion {
    static let animation: Animation = .spring(response: 0.32, dampingFraction: 1.0)
}



struct ContentView: View {
    private var sidebarAnimation: Animation {
        NeatelleSidebarMotion.animation
    }
    @State private var documentRevision = 0
    @State private var notes: [NoteSummary] = []
    @State private var deletedNotes: [DeletedNoteSummary] = []
    @State private var activeNote = String(NeatelleCore.activeNoteIdString())
    @State private var showingRecentlyDeleted = false
    @State private var selectedDeletedNoteId: String?
    @State private var selectedDeletedNoteCount = 0
    @State private var deletedNotePreviewText = ""
    @State private var deletedNoteToPermanentlyDelete: DeletedNoteSummary?
    @State private var pendingLibraryRefresh: Task<Void, Never>?
    @State private var startupLibraryTask: Task<Void, Never>?
    @State private var hasLoadedLibrary = false
    @State private var linkRequest: LinkRequest?
    @State private var isFullScreen = false
    @State private var hoverRevealOpened = false
    @State private var hoverCloseTask: Task<Void, Never>?
    @State private var hoverRevealTask: Task<Void, Never>?
    @State private var idleMemoryReleaseTask: Task<Void, Never>?
    @State private var pointerInEdgeStrip = false
    @State private var pointerInPanel = false
    @State private var isMenuTracking = false
    @State private var isRenamingNote = false
    @State private var isWindowResizing = false
    @State private var currentDraftIsEmpty = false
    @State private var createdEmptyDraftId: String?
    @State private var editorFocusRequest = 0
    @Binding var preferences: WritingPreferences
    @Binding var noteFontSize: Double
    @Binding var showsNotes: Bool
    var undoController: AppUndoController
    var commandRelay: EditorCommandRelay
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let sidebarWidth = min(310.0, geometry.size.width * 0.36)

            HStack(spacing: 0) {
                if showsNotes {
                    NotesPanel(
                        notes: notes,
                        deletedNotes: deletedNotes,
                        activeNote: activeNote,
                        selectedDeletedNoteId: selectedDeletedNoteId,
                        showingRecentlyDeleted: $showingRecentlyDeleted,
                        isVisible: showsNotes,
                        isFullScreen: isFullScreen,
                        isNewNoteDisabled: currentDraftIsEmpty,
                        onCreate: createNote,
                        onSelect: selectNote,
                        onSelectDeleted: selectDeletedNote,
                        onTogglePin: toggleNotePin,
                        onTogglePinMany: toggleNotesPin,
                        onRename: renameNote,
                        onDelete: deleteNote,
                        onDeleteMany: deleteNotes,
                        onRestore: restoreNote,
                        onRestoreMany: restoreNotes,
                        onPermanentDelete: permanentlyDeleteNote,
                        onPermanentDeleteMany: permanentlyDeleteNotes,
                        onDeletedSelectionCountChanged: { selectedDeletedNoteCount = $0 },
                        onEditingChanged: { isRenamingNote = $0 },
                        onSetNotesVisible: setNotesVisible
                    )
                    .frame(width: sidebarWidth)
                    .onHover { hovering in
                        // Separate flag per region: tracking-area events arrive
                        // in no fixed order, so one shared flag made leaving the
                        // edge strip cancel the panel's own "entered" state.
                        pointerInPanel = hovering
                        if hovering { cancelHoverClose() } else { scheduleHoverClose() }
                    }
                    .transition(.move(edge: .leading).combined(with: .opacity))

                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .transition(.opacity)
                }

                ZStack {
                    EditorTextView(
                        noteId: activeNote,
                        documentRevision: documentRevision,
                        preferences: preferences,
                        noteFontSize: noteFontSize,
                        isDark: colorScheme == .dark,
                        topContentInset: isFullScreen ? 76 : 104,
                        topSafeZoneHeight: isFullScreen ? 44 : 58,
                        bottomContentInset: 56,
                        isEditorHidden: showingRecentlyDeleted,
                        focusRequestRevision: editorFocusRequest,
                        linkRequest: $linkRequest,
                        undoManager: undoController.undoManager,
                        commandRelay: commandRelay,
                        onDocumentChanged: scheduleNotesRefresh,
                        onContentEmptyChanged: { isEmpty in
                            currentDraftIsEmpty = isEmpty
                            commandRelay.isNewNoteDisabled = isEmpty
                        },
                        onSelectNote: selectNote,
                        toggleNotes: { setNotesVisible(!showsNotes) },
                        setNotesVisible: setNotesVisible
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        editorEdgeFade(edge: .top, height: isFullScreen ? 44 : 58)
                            .background { ArrowCursorResetView() }
                    }
                    .overlay(alignment: .bottom) {
                        editorEdgeFade(edge: .bottom, height: 48)
                    }
                    .opacity(showingRecentlyDeleted ? 0 : 1)
                    .allowsHitTesting(!showingRecentlyDeleted)

                    if showingRecentlyDeleted {
                        Group {
                            if let deletedId = selectedDeletedNoteId {
                                deletedNotePreviewView(for: deletedId)
                            } else {
                                recentlyDeletedPlaceholderView
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(colorScheme == .dark ? Color.black : Color.white)
                        .transition(.opacity)
                    }
                }
                .clipped()
                .animation(.easeInOut(duration: 0.20), value: showingRecentlyDeleted)
            }
            .ignoresSafeArea(.container, edges: .top)
            .background(colorScheme == .dark ? Color.black : Color.white)
            .animation(sidebarAnimation, value: showsNotes)
            .overlay(alignment: .leading) {
                if preferences.edgeRevealNotes {
                    EdgeHoverView { hovering in
                        pointerInEdgeStrip = hovering
                        if hovering {
                            scheduleHoverReveal()
                        } else {
                            cancelHoverReveal()
                            scheduleHoverClose()
                        }
                    }
                    .frame(width: 28)
                    .padding(.top, isFullScreen ? 0 : 44)
                }
            }
        }
        .background(TahoeWindowChrome(isFullScreen: isFullScreen))
        .frame(minWidth: 700, minHeight: 480)
        .onAppear {
            isFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
            commandRelay.onCreateNote = { createNote() }
            commandRelay.onSetNotesVisible = { setNotesVisible($0) }
            loadCurrentNote(refreshLibrary: false)
            if !hasLoadedLibrary {
                // Let the editor render its first frame, then scan the sidebar
                // and Recently Deleted library on the core worker thread.
                scheduleLibraryLoad(delayMilliseconds: 120)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        .onChange(of: currentDraftIsEmpty) { _, isEmpty in
            commandRelay.isNewNoteDisabled = isEmpty
        }
        .onChange(of: showingRecentlyDeleted) { _, isShowing in
            if isShowing {
                cancelHoverReveal()
                cancelHoverClose()
                hoverRevealOpened = false
                if !showsNotes {
                    withAnimation(sidebarAnimation) {
                        showsNotes = true
                    }
                }
                if hasLoadedLibrary {
                    refreshDeletedNotes()
                } else {
                    scheduleLibraryLoad()
                }
            } else {
                selectedDeletedNoteId = nil
                deletedNotePreviewText = ""
                NeatelleCore.releaseIdleMemory()
                scheduleIdleMemoryRelease()
            }
        }
        .onChange(of: preferences) { _, newValue in
            newValue.persist()
        }
        .onChange(of: showsNotes) { _, isShowing in
            if isShowing {
                if !hasLoadedLibrary {
                    scheduleLibraryLoad()
                }
            } else if showingRecentlyDeleted {
                showsNotes = true
            } else {
                hoverRevealOpened = false
            }
        }
        .onChange(of: preferences.edgeRevealNotes) { _, enabled in
            guard !enabled else { return }
            cancelHoverClose()
            cancelHoverReveal()
            if hoverRevealOpened && !showingRecentlyDeleted {
                hoverRevealOpened = false
                withAnimation(sidebarAnimation) {
                    showsNotes = false
                }
            }
        }
        .onChange(of: isRenamingNote) { _, renaming in
            if !renaming { scheduleHoverClose() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            isMenuTracking = true
            cancelHoverClose()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            isMenuTracking = false
            scheduleHoverClose()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { _ in
            isWindowResizing = true
            cancelHoverReveal()
            if hoverRevealOpened && !showingRecentlyDeleted {
                hoverRevealOpened = false
                withAnimation(sidebarAnimation) {
                    showsNotes = false
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
            isWindowResizing = false
        }
        .onDisappear {
            commandRelay.onCreateNote = nil
            commandRelay.onSetNotesVisible = nil
            startupLibraryTask?.cancel()
            startupLibraryTask = nil
            pendingLibraryRefresh?.cancel()
            hoverCloseTask?.cancel()
            hoverRevealTask?.cancel()
            idleMemoryReleaseTask?.cancel()
            idleMemoryReleaseTask = nil
            commandRelay.flushPendingSync()
            NeatelleCore.save()
        }
        .sheet(item: $linkRequest) { request in
            LinkInsertionSheet(
                initialText: request.selectedText,
                initialDestination: request.destination,
                onInsert: { destination in insertLink(destination, for: request) },
                onRemove: { removeLink(for: request) }
            )
        }
    }

    @ViewBuilder
    private func editorEdgeFade(edge: VerticalEdge, height: CGFloat) -> some View {
        let base = colorScheme == .dark ? Color.black : Color.white
        let stops: [Gradient.Stop] = edge == .top
            ? [
                .init(color: base, location: 0.0),
                .init(color: base.opacity(0.92), location: 0.28),
                .init(color: base.opacity(0.55), location: 0.62),
                .init(color: base.opacity(0.18), location: 0.85),
                .init(color: base.opacity(0.0), location: 1.0)
            ]
            : [
                .init(color: base.opacity(0.0), location: 0.0),
                .init(color: base.opacity(0.18), location: 0.22),
                .init(color: base.opacity(0.58), location: 0.56),
                .init(color: base.opacity(0.92), location: 0.84),
                .init(color: base, location: 1.0)
            ]

        LinearGradient(
            stops: stops,
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .padding(.trailing, 16)
        .allowsHitTesting(false)
    }

    private func loadCurrentNote(refreshLibrary: Bool = true) {
        let nextId = String(NeatelleCore.activeNoteIdString())
        let nextFontSize = NeatelleCore.noteFontSize()
        let changedNote = activeNote != nextId
        if changedNote {
            activeNote = nextId
        }
        if noteFontSize != nextFontSize {
            noteFontSize = nextFontSize
        }
        currentDraftIsEmpty = NeatelleCore.isActiveNoteEmpty()
        if changedNote || refreshLibrary {
            documentRevision &+= 1
        }
        if refreshLibrary {
            refreshNotes()
        }
    }

    private func scheduleLibraryLoad(delayMilliseconds: Int = 0) {
        guard !hasLoadedLibrary else { return }
        startupLibraryTask?.cancel()
        startupLibraryTask = Task { @MainActor in
            if delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(delayMilliseconds))
                guard !Task.isCancelled else { return }
            }
            await Task.detached(priority: .utility) {
                NeatelleCore.waitForLibraryLoad()
            }.value
            guard !Task.isCancelled else { return }
            refreshNotes()
            hasLoadedLibrary = true
            startupLibraryTask = nil
            NeatelleCore.releaseIdleMemory()
            // SwiftUI finishes its first layout after the library scan, and a
            // freed window buffer can sit in malloc for a few seconds after that.
            scheduleIdleMemoryRelease(afterMilliseconds: 1600)
        }
    }

    private func refreshActiveNotes() {
        // A pending targeted refresh is superseded by a full one.
        pendingLibraryRefresh?.cancel()
        notes = NeatelleCore.notesList().map(NoteSummary.init(cpp:))
    }

    private func refreshDeletedNotes() {
        deletedNotes = NeatelleCore.deletedNotesList().map(DeletedNoteSummary.init(cpp:))
    }

    private func refreshNotes() {
        refreshActiveNotes()
        refreshDeletedNotes()
    }

    private func upsertNoteSummary(_ updated: NoteSummary) {
        guard !updated.id.isEmpty else { return }
        if let index = notes.firstIndex(where: { $0.id == updated.id }) {
            notes[index] = updated
        } else {
            notes.append(updated)
        }
        notes.sort { left, right in
            if left.pinned != right.pinned { return left.pinned }
            if left.modifiedAt != right.modifiedAt { return left.modifiedAt > right.modifiedAt }
            return left.title < right.title
        }
    }

    private func scheduleNotesRefresh() {
        pendingLibraryRefresh?.cancel()
        pendingLibraryRefresh = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            // Typing only changes the active note's summary. Rebuilding the
            // whole list re-read and re-mapped every note on each pause, so
            // update just that row (and keep the core's sort order).
            upsertNoteSummary(NoteSummary(cpp: NeatelleCore.activeNoteSummary()))
        }
    }

    private func scheduleHoverReveal() {
        cancelHoverClose()
        guard preferences.edgeRevealNotes, !showsNotes, !showingRecentlyDeleted, !isWindowResizing else { return }
        hoverRevealTask?.cancel()
        hoverRevealTask = Task { @MainActor in
            // Dwell first: merely passing the pointer across the edge, or
            // dragging a window border, must not open the panel.
            try? await Task.sleep(for: .milliseconds(1000))
            guard !Task.isCancelled, pointerInEdgeStrip, !isWindowResizing else { return }
            hoverRevealOpened = true
            withAnimation(sidebarAnimation) {
                showsNotes = true
            }
        }
    }

    private func cancelHoverReveal() {
        hoverRevealTask?.cancel()
        hoverRevealTask = nil
    }

    private func setNotesVisible(_ visible: Bool) {
        cancelHoverReveal()
        cancelHoverClose()
        hoverRevealOpened = false
        if showingRecentlyDeleted && !visible { return }
        guard showsNotes != visible else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 1.0)) {
            showsNotes = visible
        }
    }

    private func cancelHoverClose() {
        hoverCloseTask?.cancel()
        hoverCloseTask = nil
    }

    private var pointerInRevealRegion: Bool { pointerInEdgeStrip || pointerInPanel }

    /// Closes a hover-revealed panel after a short delay, so crossing the
    /// panel's edge or opening a context menu does not flicker it shut.
    /// A manually opened panel is never touched.
    private func scheduleHoverClose() {
        guard hoverRevealOpened, !showingRecentlyDeleted, !pointerInRevealRegion else { return }
        hoverCloseTask?.cancel()
        hoverCloseTask = Task { @MainActor in
            while !Task.isCancelled {
                // Long enough for the slide-in animation to finish, so a quick
                // move from the edge into the panel always lands first.
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, hoverRevealOpened, !showingRecentlyDeleted else { return }
                if pointerInRevealRegion { return }
                if isMenuTracking || isRenamingNote { continue }
                hoverRevealOpened = false
                withAnimation(sidebarAnimation) {
                    showsNotes = false
                }
                return
            }
        }
    }

    private func isCurrentNoteEmptyForCreation() -> Bool {
        if currentDraftIsEmpty { return true }
        let live = commandRelay.currentDocumentText() ?? String(NeatelleCore.bodyString())
        return NeatelleCore.isNoteBodyEmpty(std.string(live))
    }

    private func createNote() {
        guard !isCurrentNoteEmptyForCreation() else { return }
        commandRelay.flushPendingSync()
        guard !NeatelleCore.isActiveNoteEmpty() else {
            currentDraftIsEmpty = true
            return
        }
        let previousActive = activeNote
        let createdIdentifier = String(NeatelleCore.createNoteString())
        guard !createdIdentifier.isEmpty else { return }
        if showingRecentlyDeleted {
            showingRecentlyDeleted = false
        }
        activeNote = createdIdentifier
        createdEmptyDraftId = createdIdentifier
        currentDraftIsEmpty = true
        commandRelay.isNewNoteDisabled = true
        noteFontSize = 0
        documentRevision &+= 1
        editorFocusRequest &+= 1
        refreshActiveNotes()
        NeatelleLogger.log(.info, category: "Drafts", "Created draft \(createdIdentifier)")
        registerCreateNoteUndo(createdId: createdIdentifier, previousActiveId: previousActive)
        scheduleIdleMemoryRelease()
    }

    private func registerCreateNoteUndo(createdId: String, previousActiveId: String) {
        let manager = undoController.undoManager
        manager.setActionName("New Draft")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                commandRelay.flushPendingSync()
                let bodySnapshot = readBody(for: createdId) ?? ""
                let wasPinned = notes.first(where: { $0.id == createdId })?.pinned ?? false
                guard NeatelleCore.deleteNote(std.string(createdId)) else { return }
                if !previousActiveId.isEmpty {
                    _ = NeatelleCore.selectNote(std.string(previousActiveId))
                }
                loadCurrentNote()
                registerRestoreNoteUndo(body: bodySnapshot, pinned: wasPinned, previousActiveId: previousActiveId)
            }
        }
    }

    private func registerRestoreNoteUndo(body: String, pinned: Bool, previousActiveId: String) {
        let manager = undoController.undoManager
        manager.setActionName("Delete Draft")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                commandRelay.flushPendingSync()
                let restoredId = String(NeatelleCore.createNoteString())
                guard !restoredId.isEmpty else { return }
                NeatelleCore.setBody(std.string(body))
                if pinned {
                    _ = NeatelleCore.setNotePinned(std.string(restoredId), true)
                }
                activeNote = restoredId
                documentRevision &+= 1
                refreshNotes()
                registerCreateNoteUndo(createdId: restoredId, previousActiveId: previousActiveId)
            }
        }
    }

    private func readBody(for identifier: String) -> String? {
        if identifier == activeNote {
            if let live = commandRelay.currentDocumentText() {
                return live
            }
            let body = String(NeatelleCore.bodyString())
            return body.isEmpty ? nil : body
        }
        let body = String(NeatelleCore.noteBodyString(std.string(identifier)))
        return body.isEmpty ? nil : body
    }

    private func selectNote(_ identifier: String) {
        selectedDeletedNoteId = nil
        deletedNotePreviewText = ""
        commandRelay.flushPendingSync()
        let outgoingEmptyDraftId: String?
        if let draftId = createdEmptyDraftId, draftId != identifier,
           NeatelleCore.isNoteEmpty(std.string(draftId)) {
            outgoingEmptyDraftId = draftId
        } else {
            outgoingEmptyDraftId = nil
        }
        // Flushing may have changed the outgoing note's summary. Pack just that
        // row instead of re-reading and re-mapping the whole library on every
        // note click; selection only changes which note is active.
        let previousSummary = NoteSummary(cpp: NeatelleCore.activeNoteSummary())
        guard NeatelleCore.selectNote(std.string(identifier)) else {
            upsertNoteSummary(previousSummary)
            return
        }
        activeNote = identifier
        noteFontSize = NeatelleCore.noteFontSize()
        currentDraftIsEmpty = NeatelleCore.isActiveNoteEmpty()
        documentRevision &+= 1
        if let outgoingEmptyDraftId, NeatelleCore.discardEmptyDraft(std.string(outgoingEmptyDraftId)) {
            createdEmptyDraftId = nil
            notes.removeAll { $0.id == outgoingEmptyDraftId }
        } else {
            if let draftId = createdEmptyDraftId, draftId != identifier {
                createdEmptyDraftId = nil
            }
            upsertNoteSummary(previousSummary)
        }
        let bytes = NeatelleCore.activeNoteByteCount()
        NeatelleLogger.log(.debug, category: "Drafts", "Selected draft \(identifier) (\(bytes) B)")
        scheduleIdleMemoryRelease()
    }

    private func scheduleIdleMemoryRelease(afterMilliseconds: Int = 700) {
        idleMemoryReleaseTask?.cancel()
        idleMemoryReleaseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(afterMilliseconds))
            guard !Task.isCancelled else { return }
            NeatelleCore.releaseIdleMemory()
            // A note switch can free a large buffer a moment later, so ask
            // malloc to return that cache once more after it settles.
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled else { return }
            NeatelleCore.releaseIdleMemory()
        }
    }

    private func toggleNotePin(_ identifier: String, pinned: Bool) {
        guard NeatelleCore.setNotePinned(std.string(identifier), pinned) else { return }
        refreshActiveNotes()
        let manager = undoController.undoManager
        manager.setActionName(pinned ? "Pin Draft" : "Unpin Draft")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                toggleNotePin(identifier, pinned: !pinned)
            }
        }
    }

    private func toggleNotesPin(_ identifiers: [String], pinned: Bool) {
        guard !identifiers.isEmpty else { return }
        var vec = NeatelleCore.StringVector()
        for id in identifiers {
            vec.push_back(std.string(id))
        }
        guard NeatelleCore.setNotesPinned(vec, pinned) > 0 else { return }
        refreshActiveNotes()
        let manager = undoController.undoManager
        manager.setActionName(pinned ? "Pin Drafts" : "Unpin Drafts")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                toggleNotesPin(identifiers, pinned: !pinned)
            }
        }
    }

    private func renameNote(_ identifier: String, _ newTitle: String) {
        commandRelay.flushPendingSync()
        guard NeatelleCore.renameNote(std.string(identifier), std.string(newTitle)) else { return }
        if identifier == activeNote {
            documentRevision &+= 1
        }
        refreshActiveNotes()
    }

    private func deleteNote(_ identifier: String) {
        commandRelay.flushPendingSync()
        let wasPinned = notes.first(where: { $0.id == identifier })?.pinned ?? false
        guard NeatelleCore.deleteNote(std.string(identifier)) else { return }
        NeatelleLogger.log(.info, category: "Drafts", "Moved draft \(identifier) to Trash")
        withAnimation(.easeInOut(duration: 0.22)) {
            loadCurrentNote()
        }
        let manager = undoController.undoManager
        manager.setActionName("Delete Draft")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                guard NeatelleCore.restoreNote(std.string(identifier)) else { return }
                if wasPinned { _ = NeatelleCore.setNotePinned(std.string(identifier), true) }
                withAnimation(.easeInOut(duration: 0.22)) {
                    loadCurrentNote()
                }
            }
        }
    }

    private func deleteNotes(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        commandRelay.flushPendingSync()
        let pinnedBefore = Set(notes.filter { $0.pinned && identifiers.contains($0.id) }.map(\.id))
        var vec = NeatelleCore.StringVector()
        for id in identifiers {
            vec.push_back(std.string(id))
        }
        let deletedCount = NeatelleCore.deleteNotes(vec)
        guard deletedCount > 0 else { return }
        NeatelleLogger.log(.info, category: "Drafts", "Moved \(deletedCount) drafts to Trash")
        withAnimation(.easeInOut(duration: 0.22)) {
            loadCurrentNote()
        }
        let manager = undoController.undoManager
        manager.setActionName("Delete Drafts")
        manager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                var restoreVec = NeatelleCore.StringVector()
                for id in identifiers {
                    restoreVec.push_back(std.string(id))
                }
                _ = NeatelleCore.restoreNotes(restoreVec)
                if !pinnedBefore.isEmpty {
                    var pinVec = NeatelleCore.StringVector()
                    for id in pinnedBefore {
                        pinVec.push_back(std.string(id))
                    }
                    _ = NeatelleCore.setNotesPinned(pinVec, true)
                }
                withAnimation(.easeInOut(duration: 0.22)) {
                    loadCurrentNote()
                }
            }
        }
    }

    private func selectDeletedNote(_ identifier: String?) {
        guard let identifier else {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
            return
        }
        let rawBody = NeatelleCore.deletedNoteBodyString(std.string(identifier))
        selectedDeletedNoteId = identifier
        deletedNotePreviewText = rawBody.empty() ? "" : String(NeatelleCore.parseMarkdownDoc(rawBody).text)
    }

    private var recentlyDeletedPlaceholderView: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: selectedDeletedNoteCount > 1 ? "doc.on.doc" : "trash")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.primary.opacity(0.24))
                .padding(.bottom, 2)
            Text(selectedDeletedNoteCount > 1 ? "\(selectedDeletedNoteCount) Drafts Selected" : "Recently Deleted")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.70))
            Text(
                selectedDeletedNoteCount > 1
                    ? "Right-click the selection or press Delete to recover or permanently remove these drafts."
                    : "Select a deleted draft to view, recover, or delete it forever."
            )
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.45))
            Text("Drafts are permanently removed after 30 days.")
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.32))
            Spacer()
        }
        .padding(.bottom, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func deletedNotePreviewView(for identifier: String) -> some View {
        let effectiveFontSize = noteFontSize > 0 ? noteFontSize : preferences.fontSize
        let summary = deletedNotes.first(where: { $0.id == identifier })
        let previewText = deletedNotePreviewText.isEmpty ? "Empty Draft" : deletedNotePreviewText
        DeletedNotePreviewTextView(
            text: previewText,
            isEmpty: deletedNotePreviewText.isEmpty,
            fontFamily: preferences.fontFamily,
            fontSize: CGFloat(effectiveFontSize),
            editorMaxWidth: CGFloat(preferences.editorMaxWidth),
            lineSpacing: CGFloat(preferences.lineSpacing),
            paragraphSpacing: CGFloat(preferences.paragraphSpacing),
            textAlignment: preferences.textAlignment,
            isDark: colorScheme == .dark,
            topInset: isFullScreen ? 76 : 104,
            topSafeZoneHeight: isFullScreen ? 44 : 58,
            bottomInset: 88
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            editorEdgeFade(edge: .top, height: isFullScreen ? 44 : 58)
        }
        .overlay(alignment: .bottom) {
            editorEdgeFade(edge: .bottom, height: 76)
        }
        .overlay(alignment: .bottom) {
            recentlyDeletedActionBar(for: identifier, summary: summary)
                .padding(.horizontal, 48)
                .padding(.bottom, 28)
        }
        .confirmationDialog("Delete Forever?", isPresented: Binding(
            get: { deletedNoteToPermanentlyDelete != nil },
            set: { if !$0 { deletedNoteToPermanentlyDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Forever", role: .destructive) {
                if let note = deletedNoteToPermanentlyDelete {
                    permanentlyDeleteNote(note.id)
                }
                deletedNoteToPermanentlyDelete = nil
            }
        } message: {
            if let note = deletedNoteToPermanentlyDelete {
                Text("\"\(note.title)\" will be permanently deleted from your Mac. This cannot be undone.")
            }
        }
    }

    private func restoreNote(_ identifier: String) {
        if selectedDeletedNoteId == identifier {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
        }
        guard NeatelleCore.restoreNote(std.string(identifier)) else { return }
        loadCurrentNote()
    }

    private func restoreNotes(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        if let selected = selectedDeletedNoteId, identifiers.contains(selected) {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
        }
        selectedDeletedNoteCount = 0
        var vec = NeatelleCore.StringVector()
        for id in identifiers {
            vec.push_back(std.string(id))
        }
        guard NeatelleCore.restoreNotes(vec) > 0 else { return }
        loadCurrentNote()
    }

    private func permanentlyDeleteNote(_ identifier: String) {
        if selectedDeletedNoteId == identifier {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
        }
        guard NeatelleCore.permanentlyDeleteNote(std.string(identifier)) else { return }
        refreshDeletedNotes()
    }

    private func permanentlyDeleteNotes(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        if let selected = selectedDeletedNoteId, identifiers.contains(selected) {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
        }
        selectedDeletedNoteCount = 0
        var vec = NeatelleCore.StringVector()
        for id in identifiers {
            vec.push_back(std.string(id))
        }
        guard NeatelleCore.permanentlyDeleteNotes(vec) > 0 else { return }
        refreshDeletedNotes()
    }

    private func insertLink(_ destination: String, for request: LinkRequest) {
        let insertion = LinkInsertion(
            location: request.location,
            length: request.length,
            selectedText: request.selectedText,
            destination: destination.replacingOccurrences(of: ")", with: "%29"),
            removeLink: false
        )
        linkRequest = nil
        commandRelay.applyLink(insertion)
    }

    private func removeLink(for request: LinkRequest) {
        let insertion = LinkInsertion(
            location: request.location,
            length: request.length,
            selectedText: request.selectedText,
            destination: request.destination,
            removeLink: true
        )
        linkRequest = nil
        commandRelay.applyLink(insertion)
    }

    @ViewBuilder
    private func recentlyDeletedActionBar(for identifier: String, summary: DeletedNoteSummary?) -> some View {
        let bar = HStack(spacing: 10) {
            recentlyDeletedReadOnlyBadge

            Spacer()

            RecentlyDeletedGlassButton(
                title: "Delete Forever",
                isDestructive: true,
                colorScheme: colorScheme
            ) {
                if let summary {
                    deletedNoteToPermanentlyDelete = summary
                } else {
                    permanentlyDeleteNote(identifier)
                }
            }

            RecentlyDeletedGlassButton(
                title: "Recover",
                isDestructive: false,
                colorScheme: colorScheme
            ) {
                restoreNote(identifier)
                showingRecentlyDeleted = false
            }
        }

        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 10) {
                bar
            }
            .background { ArrowCursorResetView() }
        } else {
            bar
                .background { ArrowCursorResetView() }
        }
    }

    @ViewBuilder
    private var recentlyDeletedReadOnlyBadge: some View {
        let label = Text("Read Only — Recover to edit")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.62))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

        if #available(macOS 26.0, *) {
            label
                .glassEffect(.regular, in: .capsule)
                .allowsHitTesting(false)
        } else {
            label
                .background {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                }
                .allowsHitTesting(false)
        }
    }
}

private struct RecentlyDeletedGlassButton: View {
    let title: String
    let isDestructive: Bool
    let colorScheme: ColorScheme
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let label = Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isDestructive ? Color.red.opacity(isHovering ? 1.0 : 0.92) : Color.primary.opacity(isHovering ? 1.0 : 0.90))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

        if #available(macOS 26.0, *) {
            Button(action: action) {
                label
            }
            .buttonStyle(.plain)
            .glassEffect(
                isDestructive
                    ? .regular.tint(Color.red.opacity(isHovering ? 0.24 : 0.14)).interactive()
                    : (isHovering
                        ? .regular.tint(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.14)).interactive()
                        : .regular.interactive()),
                in: .capsule
            )
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovering = hovering
                }
            }
        } else {
            Button(action: action) {
                label
                    .background {
                        Capsule(style: .continuous)
                            .fill(isDestructive
                                ? Color.red.opacity(isHovering ? 0.18 : 0.10)
                                : Color.primary.opacity(colorScheme == .dark ? (isHovering ? 0.14 : 0.08) : (isHovering ? 0.10 : 0.05)))
                    }
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovering = hovering
                }
            }
        }
    }
}

private final class DeletedNotePreviewScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        if bounds.contains(localPoint),
           hasVerticalScroller,
           let scroller = verticalScroller,
           !scroller.isHidden,
           scroller.isEnabled {
            let zoneWidth = max(EditorScrollView.scrollbarHitZoneWidth, scroller.frame.width + 8)
            if localPoint.x >= bounds.width - zoneWidth {
                return scroller
            }
        }
        return super.hitTest(point)
    }

    var editorMaxWidth: CGFloat = 820 {
        didSet { if abs(oldValue - editorMaxWidth) > 0.5 { needsLayout = true } }
    }
    var verticalInset: CGFloat = 104 {
        didSet { if abs(oldValue - verticalInset) > 0.5 { needsLayout = true } }
    }
    private var lastWidth: CGFloat = -1
    private var lastMaxWidth: CGFloat = -1
    private var lastVerticalInset: CGFloat = -1

    func ensureFullDocumentLayout(for textView: NSTextView) {
        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer,
              textContainer.size.width > 1 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let targetHeight = max(
            contentSize.height,
            ceil(layoutManager.usedRect(for: textContainer).maxY + textView.textContainerOrigin.y + textView.textContainerInset.height)
        )
        if abs(textView.frame.size.height - targetHeight) > 0.5 {
            var frame = textView.frame
            frame.size.height = targetHeight
            textView.frame = frame
        }
        reflectScrolledClipView(contentView)
    }

    override func layout() {
        var needsTextRepaint = false
        let isInitialLayout = lastWidth <= 0
        if let textView = documentView as? NSTextView, bounds.width > 0,
           abs(bounds.width - lastWidth) > 0.5
            || abs(editorMaxWidth - lastMaxWidth) > 0.5
            || abs(verticalInset - lastVerticalInset) > 0.5 {
            lastWidth = bounds.width
            lastMaxWidth = editorMaxWidth
            lastVerticalInset = verticalInset
            let targetWidth = min(max(0, bounds.width - 96), editorMaxWidth)
            let horizontalInset = floor(max(48, (bounds.width - targetWidth) / 2))
            textView.textContainerInset = NSSize(width: horizontalInset, height: floor(verticalInset))
            needsTextRepaint = true
        }
        super.layout()
        if needsTextRepaint, let textView = documentView as? NSTextView {
            if isInitialLayout {
                ensureFullDocumentLayout(for: textView)
            }
            textView.setNeedsDisplay(textView.visibleRect)
        }
    }
}

private final class DeletedNotePreviewNSTextView: NSTextView {
    var topSafeZoneHeight: CGFloat = 58
    override var mouseDownCanMoveWindow: Bool { false }

    private var cursorTrackingArea: NSTrackingArea?
    private var lastSelectionAppearanceName: NSAppearance.Name?
    private lazy var dragAutoscroll = DragAutoscrollController(textView: self) { [weak self] in
        self?.topSafeZoneHeight ?? 58
    }

    func applyResolvedSelectionAttributes(for appearance: NSAppearance) {
        let name = appearance.bestMatch(from: [.darkAqua, .aqua]) ?? appearance.name
        guard lastSelectionAppearanceName != name else { return }
        lastSelectionAppearanceName = name
        selectedTextAttributes = NSColor.resolvedSelectionAttributes(for: appearance)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedSelectionAttributes(for: effectiveAppearance)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        guard selectedRanges != ranges,
              let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
            return
        }
        let visible = visibleRect
        let origin = textContainerOrigin
        var oldRects: [NSRect] = []
        if !visible.isEmpty {
            let visibleContainerRect = visible.offsetBy(dx: -origin.x, dy: -origin.y)
            let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: visibleContainerRect, in: textContainer)
            if visibleGlyphs.length > 0 {
                for value in selectedRanges {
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
                        oldRects.append(clippedRect)
                    }
                }
            }
        }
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

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1 && !event.modifierFlags.contains(.shift) {
            dragAutoscroll.start(with: event)
        }
        defer {
            dragAutoscroll.stop()
        }
        super.mouseDown(with: event)
    }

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

    private func textColumnRect() -> NSRect {
        guard let textContainer else { return .zero }
        let origin = textContainerOrigin
        let topBoundary = max(origin.y, visibleRect.minY + topSafeZoneHeight)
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

    private func updateCursor(at windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else {
            NSCursor.arrow.set()
            return
        }
        if textColumnRect().contains(point) {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateCursor(at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        NSCursor.arrow.set()
    }

    override func resetCursorRects() {
        discardCursorRects()
        let textRect = textColumnRect()
        if !textRect.isEmpty {
            addCursorRect(textRect, cursor: .iBeam)
        }
        let topRect = NSRect(x: 0, y: 0, width: bounds.width, height: textRect.minY)
        let leftRect = NSRect(x: 0, y: textRect.minY, width: textRect.minX, height: max(0, bounds.height - textRect.minY))
        let rightRect = NSRect(x: textRect.maxX, y: textRect.minY,
                               width: max(0, bounds.width - textRect.maxX),
                               height: max(0, bounds.height - textRect.minY))
        for rect in [topRect, leftRect, rightRect] where !rect.isEmpty {
            addCursorRect(rect, cursor: .arrow)
        }
    }
}

private struct DeletedNotePreviewTextView: NSViewRepresentable {
    let text: String
    let isEmpty: Bool
    let fontFamily: String
    let fontSize: CGFloat
    let editorMaxWidth: CGFloat
    let lineSpacing: CGFloat
    let paragraphSpacing: CGFloat
    let textAlignment: String
    let isDark: Bool
    let topInset: CGFloat
    let topSafeZoneHeight: CGFloat
    let bottomInset: CGFloat

    func makeNSView(context: Context) -> DeletedNotePreviewScrollView {
        let scrollView = DeletedNotePreviewScrollView()
        scrollView.editorMaxWidth = editorMaxWidth
        scrollView.verticalInset = topInset
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller = EditorScroller()
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.backgroundColor = isDark ? .black : .white

        let textView = DeletedNotePreviewNSTextView(frame: .zero)
        textView.topSafeZoneHeight = topSafeZoneHeight
        textView.isEditable = false
        textView.isSelectable = true
        textView.allowsUndo = false
        textView.isRichText = false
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
        textView.displaysLinkToolTips = false
        textView.drawsBackground = true
        textView.backgroundColor = isDark ? .black : .white
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        let layoutManager = PixelSnappingLayoutManager()
        layoutManager.backingScaleFactor = NSScreen.main?.backingScaleFactor ?? 2.0
        layoutManager.allowsNonContiguousLayout = false
        layoutManager.backgroundLayoutEnabled = false
        textView.textContainer?.replaceLayoutManager(layoutManager)
        scrollView.documentView = textView

        applyContent(to: textView, in: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: DeletedNotePreviewScrollView, context: Context) {
        guard let textView = scrollView.documentView as? DeletedNotePreviewNSTextView else { return }
        applyContent(to: textView, in: scrollView)
    }

    static func dismantleNSView(_ scrollView: DeletedNotePreviewScrollView, coordinator: ()) {
        if let textView = scrollView.documentView as? NSTextView {
            textView.textStorage?.setAttributedString(NSAttributedString())
        }
    }

    private func applyContent(to textView: DeletedNotePreviewNSTextView, in scrollView: DeletedNotePreviewScrollView) {
        let bg: NSColor = isDark ? .black : .white
        let fg: NSColor = isDark
            ? NSColor.white.withAlphaComponent(isEmpty ? 0.35 : 0.88)
            : NSColor.black.withAlphaComponent(isEmpty ? 0.35 : 0.88)
        let font = NSFont(name: fontFamily, size: fontSize)
            ?? NSFont(name: "Georgia", size: fontSize)
            ?? NSFont.systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.paragraphSpacing = paragraphSpacing
        switch textAlignment {
        case "center": paragraph.alignment = .center
        case "right": paragraph.alignment = .right
        case "justified": paragraph.alignment = .justified
        default: paragraph.alignment = .left
        }
        let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if scrollView.appearance !== targetAppearance {
            scrollView.appearance = targetAppearance
        }
        textView.applyResolvedSelectionAttributes(for: targetAppearance ?? textView.effectiveAppearance)
        scrollView.editorMaxWidth = editorMaxWidth
        scrollView.verticalInset = topInset
        scrollView.backgroundColor = bg
        textView.topSafeZoneHeight = topSafeZoneHeight
        textView.backgroundColor = bg
        textView.font = font
        textView.textColor = fg
        textView.defaultParagraphStyle = paragraph
        if textView.string != text {
            textView.string = text
            textView.scrollToBeginningOfDocument(nil)
        }
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttributes([
                .font: font,
                .foregroundColor: fg,
                .paragraphStyle: paragraph
            ], range: NSRange(location: 0, length: storage.length))
        }
        scrollView.ensureFullDocumentLayout(for: textView)
        textView.setNeedsDisplay(textView.visibleRect)
    }
}

private struct LinkInsertionSheet: View {
    let initialText: String
    let initialDestination: String
    let onInsert: (String) -> Void
    let onRemove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var destination: String
    @FocusState private var isDestinationFocused: Bool

    init(initialText: String, initialDestination: String,
         onInsert: @escaping (String) -> Void, onRemove: @escaping () -> Void) {
        self.initialText = initialText
        self.initialDestination = initialDestination
        self.onInsert = onInsert
        self.onRemove = onRemove
        _destination = State(initialValue: initialDestination.isEmpty ? "https://" : initialDestination)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Insert Link")
                .font(.title2.weight(.semibold))
            Text(initialText.isEmpty ? "Add a link to your draft." : "Link “\(initialText)” to a destination.")
                .foregroundStyle(.secondary)
            TextField("https://example.com", text: $destination)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($isDestinationFocused)
                .onSubmit(insert)
                .onAppear { isDestinationFocused = true }
            HStack {
                Spacer()
                if !initialDestination.isEmpty {
                    Button("Remove Link", role: .destructive) {
                        onRemove()
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Insert Link", action: insert)
                    .keyboardShortcut(.defaultAction)
                    .disabled(destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || destination == "https://")
            }
        }
        .padding(22)
        .frame(width: initialDestination.isEmpty ? 420 : 500)
        .background(colorScheme == .dark ? Color.black : Color.white)
    }

    private func insert() {
        let value = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "https://" else { return }
        onInsert(value)
        dismiss()
    }
}

@_cdecl("NeatelleCoreLog")
private func neatelleCoreLog(_ level: Int32, _ category: UnsafePointer<CChar>?, _ message: UnsafePointer<CChar>?) {
    let mappedLevel: NeatelleLogLevel = switch level {
    case 0: .debug
    case 2: .warning
    case 3: .error
    default: .info
    }
    let cat = category.map(String.init(cString:)) ?? "Core"
    let msg = message.map(String.init(cString:)) ?? ""
    NeatelleLogger.log(mappedLevel, category: cat, msg)
}

@_cdecl("NeatelleUpdateMessage")
private func neatelleUpdateMessage(_ title: UnsafePointer<CChar>?, _ message: UnsafePointer<CChar>?) {
    let alertTitle = title.map(String.init(cString:)) ?? "Update Neatelle"
    let alertMessage = message.map(String.init(cString:)) ?? "Neatelle could not complete the update."
    let presentAlert = { @MainActor in
        let alert = NSAlert()
        alert.messageText = alertTitle
        alert.informativeText = alertMessage
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    if Thread.isMainThread {
        MainActor.assumeIsolated { presentAlert() }
    } else {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated { presentAlert() }
        }
    }
}

@_cdecl("NeatelleUpdatePrompt")
private func neatelleUpdatePrompt(_ title: UnsafePointer<CChar>?, _ message: UnsafePointer<CChar>?) -> Bool {
    let alertTitle = title.map(String.init(cString:)) ?? "Update Available"
    let alertMessage = message.map(String.init(cString:)) ?? "A newer version of Neatelle is available."
    let presentPrompt = { @MainActor () -> Bool in
        let alert = NSAlert()
        alert.messageText = alertTitle
        alert.informativeText = alertMessage
        alert.addButton(withTitle: "Install Update")
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn
    }
    if Thread.isMainThread {
        return MainActor.assumeIsolated { presentPrompt() }
    }
    return DispatchQueue.main.sync {
        MainActor.assumeIsolated { presentPrompt() }
    }
}

@_cdecl("NeatelleUpdateAvailable")
private func neatelleUpdateAvailable(_ version: UnsafePointer<CChar>?) {
    let raw = version.map(String.init(cString:)) ?? ""
    let nextVersion: String? = raw.isEmpty ? nil : raw
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            UpdateStatusController.shared.availableVersion = nextVersion
        }
    }
}

@_cdecl("NeatelleUpdateQuit")
private func neatelleUpdateQuit() {
    let performQuit = {
        MainActor.assumeIsolated {
            if let handler = UpdateStatusController.shared.quitForUpdateHandler {
                handler()
            } else {
                NeatelleCore.save()
                NeatelleLogger.flushSync()
                while NSApp.modalWindow != nil {
                    NSApp.abortModal()
                }
                NSApp.terminate(nil)
            }
        }
    }
    if Thread.isMainThread {
        performQuit()
        return
    }
    let mainRunLoop = CFRunLoopGetMain()
    CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.commonModes.rawValue) {
        performQuit()
    }
    CFRunLoopWakeUp(mainRunLoop)
}
