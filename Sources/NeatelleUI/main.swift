import SwiftUI
import AppKit
import CoreText
import Foundation
import NeatelleCore

@MainActor
final class AppUndoController: ObservableObject {
    let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 40
        return manager
    }()

    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var undoActionName = ""
    @Published private(set) var redoActionName = ""

    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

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
        guard undoManager.canUndo else { return }
        undoManager.undo()
        sync()
    }

    func redo() {
        guard undoManager.canRedo else { return }
        undoManager.redo()
        sync()
    }
}

@main
struct NeatelleApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var preferences: WritingPreferences
    @State private var noteFontSize: Double
    @State private var showsNotes = false
    @StateObject private var undoController = AppUndoController()
    @StateObject private var commandRelay = EditorCommandRelay()

    init() {
        UserDefaults.standard.register(defaults: [
            "NSAutoFillHeuristicControllerEnabled": false
        ])
        Self.registerBundledFonts()
        NeatelleCore.setLogCallback(neatelleCoreLog)
        NeatelleCore.setUpdateMessageCallback(neatelleUpdateMessage)
        NeatelleCore.setUpdatePromptCallback(neatelleUpdatePrompt)
        _ = NeatelleCore.runInstallerIfNeeded()
        NeatelleCore.initialize()
        NeatelleCore.checkForUpdatesOnLaunch()
        Self.removeCustomICloudFolderIconIfNeeded()
        _preferences = State(initialValue: WritingPreferences.load())
        _noteFontSize = State(initialValue: NeatelleCore.noteFontSize())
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
              ) else { return }
        for url in urls where ["ttf", "otf"].contains(url.pathExtension.lowercased()) {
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
            .onChange(of: preferences.appearance) { newValue in
                applyAppAppearance(newValue)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                NeatelleCore.save()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
                NeatelleCore.save()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willPowerOffNotification)) { _ in
                NeatelleCore.save()
                NeatelleLogger.flushSync()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
                NeatelleCore.save()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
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
                Button("Check for Updates...") {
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

        Window("Neatelle Logs", id: "logs") {
            NeatelleLogsView()
                .preferredColorScheme(preferences.colorScheme)
        }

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
                .onChange(of: preferences.appearance) { newValue in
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
        manager.registerUndo(withTarget: manager) { _ in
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

    private static func removeCustomICloudFolderIconIfNeeded() {
        let iCloudFolder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Neatelle", isDirectory: true)
        guard FileManager.default.fileExists(atPath: iCloudFolder.path) else { return }
        NSWorkspace.shared.setIcon(nil, forFile: iCloudFolder.path, options: [])
        let iconFile = iCloudFolder.appendingPathComponent("Icon\r")
        if FileManager.default.fileExists(atPath: iconFile.path) {
            try? FileManager.default.removeItem(at: iconFile)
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
                Text("A note app created by Sina Mombeiny")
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
                AboutGlassBackground()
                    .ignoresSafeArea()
            } else {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
            }
        }
    }
}

@available(macOS 26.0, *)
private struct AboutGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSGlassEffectView {
        let glass = NSGlassEffectView()
        glass.cornerRadius = 16
        return glass
    }

    func updateNSView(_ nsView: NSGlassEffectView, context: Context) {}
}

private struct TahoeWindowChrome: NSViewRepresentable {
    let isFullScreen: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { Self.apply(to: view.window, isFullScreen: isFullScreen) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            let needsToolbar = !isFullScreen && window.toolbar == nil
            let needsNoToolbar = isFullScreen && window.toolbar != nil
            if needsToolbar || needsNoToolbar || !window.styleMask.contains(.fullSizeContentView) {
                Self.apply(to: window, isFullScreen: isFullScreen)
            }
        }
    }

    private static func apply(to window: NSWindow?, isFullScreen: Bool) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        if isFullScreen {
            window.toolbar = nil
        } else {
            let toolbar = window.toolbar ?? NSToolbar(identifier: "NeatelleToolbar")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white
        }
        window.isOpaque = true
        window.isMovableByWindowBackground = true
        window.styleMask.insert(.fullSizeContentView)
        let frameKey = "NeatelleMainWindow"
        if UserDefaults.standard.string(forKey: "NSWindow Frame \(frameKey)") == nil {
            window.setContentSize(NSSize(width: 1120, height: 740))
            window.center()
        }
        window.setFrameAutosaveName(frameKey)
    }
}

struct ContentView: View {
    @State private var documentText = ""
    @State private var notes: [NoteSummary] = []
    @State private var deletedNotes: [DeletedNoteSummary] = []
    @State private var activeNote = ""
    @State private var showingRecentlyDeleted = false
    @State private var selectedDeletedNoteId: String?
    @State private var deletedNotePreviewText = ""
    @State private var deletedNoteToPermanentlyDelete: DeletedNoteSummary?
    @State private var pendingLibraryRefresh: Task<Void, Never>?
    @State private var linkRequest: LinkRequest?
    @State private var isFullScreen = false
    @Binding var preferences: WritingPreferences
    @Binding var noteFontSize: Double
    @Binding var showsNotes: Bool
    @ObservedObject var undoController: AppUndoController
    @ObservedObject var commandRelay: EditorCommandRelay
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
                        isFullScreen: isFullScreen,
                        onCreate: createNote,
                        onSelect: selectNote,
                        onSelectDeleted: selectDeletedNote,
                        onTogglePin: toggleNotePin,
                        onRename: renameNote,
                        onDelete: deleteNote,
                        onRestore: restoreNote,
                        onPermanentDelete: permanentlyDeleteNote
                    )
                    .frame(width: sidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))

                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .transition(.opacity)
                }

                ZStack {
                    EditorTextView(
                        text: $documentText,
                        noteId: activeNote,
                        preferences: preferences,
                        noteFontSize: noteFontSize,
                        isDark: colorScheme == .dark,
                        linkRequest: $linkRequest,
                        undoManager: undoController.undoManager,
                        commandRelay: commandRelay,
                        onSelectNote: selectNote,
                        toggleNotes: { showsNotes.toggle() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, isFullScreen ? 76 : 104)
                    .opacity(showingRecentlyDeleted ? 0 : 1)
                    .allowsHitTesting(!showingRecentlyDeleted)

                    if showingRecentlyDeleted {
                        Group {
                            if let deletedId = selectedDeletedNoteId {
                                deletedNotePreviewView(for: deletedId)
                                    .padding(.top, isFullScreen ? 76 : 104)
                            } else {
                                recentlyDeletedPlaceholderView
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(colorScheme == .dark ? Color.black : Color.white)
                        .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.20), value: showingRecentlyDeleted)
            }
            .ignoresSafeArea(.container, edges: .top)
            .background(colorScheme == .dark ? Color.black : Color.white)
            .animation(.spring(response: 0.38, dampingFraction: 0.88), value: showsNotes)
        }
        .background(TahoeWindowChrome(isFullScreen: isFullScreen))
        .background(colorScheme == .dark ? Color.black : Color.white)
        .frame(minWidth: 700, minHeight: 480)
        .onAppear {
            isFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
            loadCurrentNote()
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
        .onChange(of: documentText) { newValue in
            NeatelleCore.setBody(newValue)
            scheduleNotesRefresh()
        }
        .onChange(of: preferences) { newValue in
            newValue.persist()
        }
        .onDisappear {
            pendingLibraryRefresh?.cancel()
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

    private func loadCurrentNote() {
        if let body = NeatelleCore.body() {
            documentText = String(cString: body)
        }
        if let identifier = NeatelleCore.activeNoteId() {
            activeNote = String(cString: identifier)
        }
        noteFontSize = NeatelleCore.noteFontSize()
        refreshNotes()
    }

    private static let notesDecoder = JSONDecoder()

    private func refreshNotes() {
        if let encoded = NeatelleCore.notesJSON() {
            let json = String(cString: encoded)
            if let data = json.data(using: .utf8),
               let loaded = try? Self.notesDecoder.decode([NoteSummary].self, from: data) {
                notes = loaded
            }
        }
        if let encodedTrash = NeatelleCore.deletedNotesJSON() {
            let json = String(cString: encodedTrash)
            if let data = json.data(using: .utf8),
               let loadedTrash = try? Self.notesDecoder.decode([DeletedNoteSummary].self, from: data) {
                deletedNotes = loadedTrash
            }
        }
    }

    private func scheduleNotesRefresh() {
        pendingLibraryRefresh?.cancel()
        pendingLibraryRefresh = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            refreshNotes()
        }
    }

    private func createNote() {
        let previousActive = activeNote
        guard let identifier = NeatelleCore.createNote() else { return }
        let createdIdentifier = String(cString: identifier)
        guard !createdIdentifier.isEmpty else { return }
        activeNote = createdIdentifier
        documentText = ""
        noteFontSize = 0
        refreshNotes()
        registerCreateNoteUndo(createdId: createdIdentifier, previousActiveId: previousActive)
    }

    private func registerCreateNoteUndo(createdId: String, previousActiveId: String) {
        let manager = undoController.undoManager
        manager.setActionName("New Note")
        manager.registerUndo(withTarget: manager) { _ in
            MainActor.assumeIsolated {
                let bodySnapshot = (createdId == activeNote ? documentText : readBody(for: createdId)) ?? ""
                let wasPinned = notes.first(where: { $0.id == createdId })?.pinned ?? false
                guard NeatelleCore.deleteNote(createdId) else { return }
                if !previousActiveId.isEmpty {
                    _ = NeatelleCore.selectNote(previousActiveId)
                }
                loadCurrentNote()
                registerRestoreNoteUndo(body: bodySnapshot, pinned: wasPinned, previousActiveId: previousActiveId)
            }
        }
    }

    private func registerRestoreNoteUndo(body: String, pinned: Bool, previousActiveId: String) {
        let manager = undoController.undoManager
        manager.setActionName("Delete Note")
        manager.registerUndo(withTarget: manager) { _ in
            MainActor.assumeIsolated {
                guard let identifier = NeatelleCore.createNote() else { return }
                let restoredId = String(cString: identifier)
                guard !restoredId.isEmpty else { return }
                NeatelleCore.setBody(body)
                if pinned {
                    _ = NeatelleCore.setNotePinned(restoredId, true)
                }
                activeNote = restoredId
                documentText = body
                refreshNotes()
                registerCreateNoteUndo(createdId: restoredId, previousActiveId: previousActiveId)
            }
        }
    }

    private func readBody(for identifier: String) -> String? {
        let previous = activeNote
        guard identifier != previous else { return documentText }
        guard NeatelleCore.selectNote(identifier) else { return nil }
        let captured = NeatelleCore.body().map(String.init(cString:))
        if !previous.isEmpty {
            _ = NeatelleCore.selectNote(previous)
        }
        return captured
    }

    private func selectNote(_ identifier: String) {
        selectedDeletedNoteId = nil
        deletedNotePreviewText = ""
        guard NeatelleCore.selectNote(identifier) else { return }
        activeNote = identifier
        if let body = NeatelleCore.body() {
            documentText = String(cString: body)
        }
        noteFontSize = NeatelleCore.noteFontSize()
        refreshNotes()
    }

    private func toggleNotePin(_ identifier: String, pinned: Bool) {
        guard NeatelleCore.setNotePinned(identifier, pinned) else { return }
        refreshNotes()
        let manager = undoController.undoManager
        manager.setActionName(pinned ? "Pin Note" : "Unpin Note")
        manager.registerUndo(withTarget: manager) { _ in
            MainActor.assumeIsolated {
                toggleNotePin(identifier, pinned: !pinned)
            }
        }
    }

    private func renameNote(_ identifier: String, _ newTitle: String) {
        guard NeatelleCore.renameNote(identifier, newTitle) else { return }
        if identifier == activeNote, let body = NeatelleCore.body() {
            documentText = String(cString: body)
        }
        refreshNotes()
    }

    private func deleteNote(_ identifier: String) {
        let wasPinned = notes.first(where: { $0.id == identifier })?.pinned ?? false
        guard NeatelleCore.deleteNote(identifier) else { return }
        loadCurrentNote()
        let manager = undoController.undoManager
        manager.setActionName("Delete Note")
        manager.registerUndo(withTarget: manager) { _ in
            MainActor.assumeIsolated {
                guard NeatelleCore.restoreNote(identifier) else { return }
                if wasPinned { _ = NeatelleCore.setNotePinned(identifier, true) }
                loadCurrentNote()
            }
        }
    }

    private func selectDeletedNote(_ identifier: String?) {
        guard let identifier else {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
            return
        }
        selectedDeletedNoteId = identifier
        if let body = NeatelleCore.deletedNoteBody(identifier) {
            deletedNotePreviewText = String(cString: body)
        } else {
            deletedNotePreviewText = ""
        }
    }

    private var recentlyDeletedPlaceholderView: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "trash")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.primary.opacity(0.24))
                .padding(.bottom, 2)
            Text("Recently Deleted")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.70))
            Text("Select a deleted note to view, recover, or delete it forever.")
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.45))
            Text("Notes are permanently removed after 30 days.")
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label("Recently Deleted — Read Only", systemImage: "trash")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.50))
                Spacer()
            }
            .padding(.horizontal, 48)
            .padding(.bottom, 16)

            ScrollView {
                Text(deletedNotePreviewText.isEmpty ? "Empty Note" : deletedNotePreviewText)
                    .font(.system(size: effectiveFontSize))
                    .foregroundStyle(Color.primary.opacity(deletedNotePreviewText.isEmpty ? 0.35 : 0.88))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.horizontal, 48)
                    .padding(.bottom, 24)
            }

            HStack(spacing: 10) {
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
            .padding(.horizontal, 48)
            .padding(.top, 12)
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
        guard NeatelleCore.restoreNote(identifier) else { return }
        loadCurrentNote()
    }

    private func permanentlyDeleteNote(_ identifier: String) {
        if selectedDeletedNoteId == identifier {
            selectedDeletedNoteId = nil
            deletedNotePreviewText = ""
        }
        guard NeatelleCore.permanentlyDeleteNote(identifier) else { return }
        refreshNotes()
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
}

private struct RecentlyDeletedGlassButton: View {
    let title: String
    let isDestructive: Bool
    let colorScheme: ColorScheme
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    isDestructive
                        ? Color.red.opacity(isHovering ? 0.98 : 0.85)
                        : Color.primary.opacity(isHovering ? 0.98 : 0.86)
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background {
                    buttonBackground
                }
                .scaleEffect(isHovering ? 1.02 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                isHovering = hovering
            }
        }
    }

    @ViewBuilder
    private var buttonBackground: some View {
        let baseFill: Color = isDestructive
            ? Color.red.opacity(isHovering ? 0.16 : 0.10)
            : Color.primary.opacity(colorScheme == .dark ? (isHovering ? 0.11 : 0.06) : (isHovering ? 0.08 : 0.04))

        if #available(macOS 26.0, *) {
            Capsule(style: .continuous)
                .fill(baseFill)
                .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            Capsule(style: .continuous)
                .fill(baseFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isDestructive
                                ? Color.red.opacity(0.24)
                                : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10),
                            lineWidth: 0.5
                        )
                )
        }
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
            Text(initialText.isEmpty ? "Add a link to your note." : "Link “\(initialText)” to a destination.")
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
        alert.addButton(withTitle: "Update Now")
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