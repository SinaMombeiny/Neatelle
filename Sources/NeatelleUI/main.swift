import SwiftUI
import AppKit
import Foundation
import NeatelleCore

@main
struct NeatelleApp: App {
    @State private var preferences: WritingPreferences
    @State private var showsNotes = false

    init() {
        NeatelleCore.setUpdateMessageCallback(neatelleUpdateMessage)
        _ = NeatelleCore.runInstallerIfNeeded()
        NeatelleCore.initialize()
        _preferences = State(initialValue: WritingPreferences.load())
    }

    var body: some Scene {
        WindowGroup {
            ContentView(preferences: $preferences, showsNotes: $showsNotes)
                .preferredColorScheme(preferences.colorScheme)
                .background(TahoeWindowChrome())
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    NeatelleCore.shutdown()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .systemServices) {
                Button("Check for Updates...") {
                    NeatelleCore.checkForUpdates()
                }
            }
            // Keep SwiftUI's standard Undo/Redo commands. They target the focused
            // responder's UndoManager, which is the editor's own manager, so menu
            // enablement and Cmd-Z/Cmd-Shift-Z stay in sync with the actual stack.
            CommandGroup(replacing: .printItem) {}
            CommandGroup(after: .textEditing) {
                Button("Make Text Bigger") {
                    preferences.fontSize = min(48, preferences.fontSize + 1)
                    preferences.persist()
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Make Text Smaller") {
                    preferences.fontSize = max(9, preferences.fontSize - 1)
                    preferences.persist()
                }
                .keyboardShortcut("-", modifiers: .command)
            }
        }

        Settings {
            WritingPreferencesView(preferences: $preferences)
                .preferredColorScheme(preferences.colorScheme)
        }
    }
}

private struct TahoeWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { Self.apply(to: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Self.apply(to: nsView.window)
    }

    private static func apply(to window: NSWindow?) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .black
        window.isOpaque = true
        window.isMovableByWindowBackground = true
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "Neatelle.MainToolbar")
            toolbar.showsBaselineSeparator = false
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            window.toolbar = toolbar
        }
        window.toolbar?.isVisible = true
    }
}

struct ContentView: View {
    @State private var documentText = ""
    @State private var notes: [NoteSummary] = []
    @State private var activeNote = ""
    @State private var pendingLibraryRefresh: Task<Void, Never>?
    @State private var linkRequest: LinkRequest?
    @State private var linkInsertion: LinkInsertion?
    @Binding var preferences: WritingPreferences
    @Binding var showsNotes: Bool

    var body: some View {
        GeometryReader { geometry in
            let sidebarWidth = min(310.0, geometry.size.width * 0.36)
            let occupiedSidebarWidth = showsNotes ? sidebarWidth + 1.0 : 0.0
            let availableEditorWidth = max(0.0, geometry.size.width - occupiedSidebarWidth - 96.0)
            let editorWidth = min(availableEditorWidth, CGFloat(preferences.editorMaxWidth))

            HStack(spacing: 0) {
                if showsNotes {
                    NotesPanel(
                        notes: notes,
                        activeNote: activeNote,
                        onCreate: createNote,
                        onSelect: selectNote,
                        onTogglePin: toggleNotePin,
                        onDelete: deleteNote
                    )
                    .frame(width: sidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))

                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 1)
                        .transition(.opacity)
                }

                EditorTextView(
                    text: $documentText,
                    preferences: preferences,
                    linkRequest: $linkRequest,
                    linkInsertion: $linkInsertion,
                    toggleNotes: { showsNotes.toggle() }
                )
                .frame(maxWidth: editorWidth, maxHeight: .infinity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 48)
            }
            .background(Color.black)
            .animation(.spring(response: 0.38, dampingFraction: 0.88), value: showsNotes)
        }
        .background(Color.black)
        .frame(minWidth: 700, minHeight: 480)
        .onAppear {
            loadCurrentNote()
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
            .preferredColorScheme(.dark)
        }
    }

    private func loadCurrentNote() {
        if let body = NeatelleCore.body() {
            documentText = String(cString: body)
        }
        if let identifier = NeatelleCore.activeNoteId() {
            activeNote = String(cString: identifier)
        }
        refreshNotes()
    }

    private func refreshNotes() {
        guard let encoded = NeatelleCore.notesJSON() else { return }
        let json = String(cString: encoded)
        guard let data = json.data(using: .utf8),
              let loaded = try? JSONDecoder().decode([NoteSummary].self, from: data) else { return }
        notes = loaded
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
        guard let identifier = NeatelleCore.createNote() else { return }
        let createdIdentifier = String(cString: identifier)
        guard !createdIdentifier.isEmpty else { return }
        activeNote = createdIdentifier
        documentText = ""
        refreshNotes()
    }

    private func selectNote(_ identifier: String) {
        guard NeatelleCore.selectNote(identifier) else { return }
        activeNote = identifier
        if let body = NeatelleCore.body() {
            documentText = String(cString: body)
        }
        refreshNotes()
    }

    private func toggleNotePin(_ identifier: String, pinned: Bool) {
        guard NeatelleCore.setNotePinned(identifier, pinned) else { return }
        refreshNotes()
    }

    private func deleteNote(_ identifier: String) {
        guard NeatelleCore.deleteNote(identifier) else { return }
        loadCurrentNote()
    }

    private func insertLink(_ destination: String, for request: LinkRequest) {
        linkInsertion = LinkInsertion(
            location: request.location,
            length: request.length,
            selectedText: request.selectedText,
            destination: destination.replacingOccurrences(of: ")", with: "%29"),
            removeLink: false
        )
        linkRequest = nil
    }

    private func removeLink(for request: LinkRequest) {
        linkInsertion = LinkInsertion(
            location: request.location,
            length: request.length,
            selectedText: request.selectedText,
            destination: request.destination,
            removeLink: true
        )
        linkRequest = nil
    }
}

private struct LinkInsertionSheet: View {
    let initialText: String
    let initialDestination: String
    let onInsert: (String) -> Void
    let onRemove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var destination: String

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
                .onSubmit(insert)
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
        .background(Color.black)
    }

    private func insert() {
        let value = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "https://" else { return }
        onInsert(value)
        dismiss()
    }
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
