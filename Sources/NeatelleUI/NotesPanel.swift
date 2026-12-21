import AppKit
import CxxStdlib
import NeatelleCore
import SwiftUI

struct NoteSummary: Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let modifiedAt: Int64
    let active: Bool
    let pinned: Bool

    init(cpp item: NeatelleCore.NoteSummaryItem) {
        self.id = String(item.id)
        self.title = String(item.title)
        self.preview = String(item.preview)
        self.modifiedAt = item.modifiedAt
        self.active = item.active
        self.pinned = item.pinned
    }
}

struct DeletedNoteSummary: Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let modifiedAt: Int64
    let deletedAt: Int64

    init(cpp item: NeatelleCore.DeletedNoteSummaryItem) {
        self.id = String(item.id)
        self.title = String(item.title)
        self.preview = String(item.preview)
        self.modifiedAt = item.modifiedAt
        self.deletedAt = item.deletedAt
    }
}

struct NotesPanel: View {
    let notes: [NoteSummary]
    let deletedNotes: [DeletedNoteSummary]
    let activeNote: String
    let selectedDeletedNoteId: String?
    @Binding var showingRecentlyDeleted: Bool
    let isFullScreen: Bool
    let onCreate: () -> Void
    let onSelect: (String) -> Void
    let onSelectDeleted: (String?) -> Void
    let onTogglePin: (String, Bool) -> Void
    let onRename: (String, String) -> Void
    let onDelete: (String) -> Void
    let onRestore: (String) -> Void
    let onPermanentDelete: (String) -> Void
    let onEditingChanged: (Bool) -> Void
    let onSetNotesVisible: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var activeNoteGlassNamespace
    @State private var displayedActiveNote = ""
    @State private var materializedNoteIds: Set<String> = []
    @State private var hoveredNoteId: String?
    @State private var pendingSelectTask: Task<Void, Never>?
    @State private var isHoveringNewNote = false
    @State private var isHoveringRecentlyDeleted = false
    @State private var isHoveringBackToNotes = false
    @State private var hoveredDeletedNoteId: String?
    @State private var renamingNoteId: String?
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    @State private var noteToPermanentlyDelete: DeletedNoteSummary?

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if showingRecentlyDeleted {
                    recentlyDeletedView
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .trailing).combined(with: .opacity)
                        ))
                } else {
                    activeNotesView
                        .transition(.asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                }
            }
            .clipped()
            .animation(.spring(response: 0.24, dampingFraction: 0.90), value: showingRecentlyDeleted)

            recentlyDeletedFooterButton
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 14)
        }
        .background {
            (colorScheme == .dark ? Color(white: 0.04) : Color(white: 0.96))
                .ignoresSafeArea()
        }
        .background {
            ArrowCursorResetView()
                .ignoresSafeArea()
        }
        .background {
            if let activeRenameId = renamingNoteId {
                RenameClickAwayMonitor {
                    commitRename(activeRenameId)
                }
            }
        }
        .background {
            NotesPanelKeyMonitor(
                isRenaming: renamingNoteId != nil,
                showingRecentlyDeleted: showingRecentlyDeleted,
                onAction: { action in
                    handleKeyAction(action)
                },
                onSetNotesVisible: onSetNotesVisible,
                onBackToDrafts: {
                    withAnimation(.spring(response: 0.18, dampingFraction: 0.88)) {
                        showingRecentlyDeleted = false
                        onSelectDeleted(nil)
                    }
                }
            )
        }
        .confirmationDialog("Delete Forever?", isPresented: Binding(
            get: { noteToPermanentlyDelete != nil },
            set: { if !$0 { noteToPermanentlyDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Forever", role: .destructive) {
                if let noteToPermanentlyDelete {
                    onPermanentDelete(noteToPermanentlyDelete.id)
                }
                noteToPermanentlyDelete = nil
            }
        } message: {
            if let noteToPermanentlyDelete {
                Text("\"\(noteToPermanentlyDelete.title)\" will be permanently deleted from your Mac. This cannot be undone.")
            }
        }
        .onChange(of: renamingNoteId) { _, newValue in
            onEditingChanged(newValue != nil)
        }
    }

    private var activeNotesView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Drafts")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.75))

                Spacer()

                newNoteButton
            }
            .padding(.horizontal, 18)
            .padding(.top, isFullScreen ? 24 : 52)
            .padding(.bottom, 14)

            ScrollViewReader { proxy in
                ScrollView {
                    notesListContent
                        .padding(.horizontal, 12)
                }
                .onAppear {
                    if displayedActiveNote.isEmpty {
                        displayedActiveNote = activeNote
                    }
                }
                .onChange(of: activeNote) { _, newValue in
                    if displayedActiveNote != newValue {
                        withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                            displayedActiveNote = newValue
                        }
                    }
                    guard !newValue.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(newValue)
                    }
                }
                .onDisappear {
                    pendingSelectTask?.cancel()
                }
            }
        }
    }

    private var recentlyDeletedView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                backToNotesButton

                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, isFullScreen ? 24 : 52)
            .padding(.bottom, 14)

            if deletedNotes.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "trash")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.primary.opacity(0.25))
                    Text("No Deleted Drafts")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.45))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(deletedNotes) { note in
                                Button {
                                    withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                                        onSelectDeleted(note.id)
                                    }
                                } label: {
                                    deletedNoteRow(note)
                                }
                                .id(note.id)
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        onSelectDeleted(nil)
                                        onRestore(note.id)
                                        showingRecentlyDeleted = false
                                    } label: {
                                        Label("Recover", systemImage: "arrow.uturn.backward")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        noteToPermanentlyDelete = note
                                    } label: {
                                        Label("Delete Forever", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    .onChange(of: selectedDeletedNoteId) { _, newValue in
                        guard let newValue else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(newValue)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var newNoteButton: some View {
        let label = Image(systemName: "square.and.pencil")
            .font(.system(size: 16))
            .foregroundStyle(Color.primary.opacity(isHoveringNewNote ? 0.95 : 0.76))
            .frame(width: 34, height: 34)

        Button {
            if let renamingNoteId {
                commitRename(renamingNoteId)
            }
            onCreate()
        } label: {
            label
                .background {
                    if isHoveringNewNote {
                        hoverCircleBackground
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { isHoveringNewNote = $0 }
        .help("New Draft")
    }

    @ViewBuilder
    private var backToNotesButton: some View {
        let label = HStack(spacing: 4) {
            Image(systemName: "chevron.left")
                .font(.system(size: 13, weight: .semibold))
            Text("Drafts")
                .font(.system(size: 14, weight: .medium))
        }
        .foregroundStyle(Color.primary.opacity(isHoveringBackToNotes ? 0.96 : 0.78))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Capsule())

        if #available(macOS 26.0, *) {
            Button {
                withAnimation(.spring(response: 0.18, dampingFraction: 0.88)) {
                    showingRecentlyDeleted = false
                    onSelectDeleted(nil)
                }
            } label: {
                label
            }
            .buttonStyle(.plain)
            .contentShape(Capsule())
            .glassEffect(.regular.interactive(), in: .capsule)
            .onHover { isHoveringBackToNotes = $0 }
        } else {
            Button {
                withAnimation(.spring(response: 0.18, dampingFraction: 0.88)) {
                    showingRecentlyDeleted = false
                    onSelectDeleted(nil)
                }
            } label: {
                label
                    .background {
                        if isHoveringBackToNotes {
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                        }
                    }
            }
            .buttonStyle(.plain)
            .contentShape(Capsule())
            .onHover { isHoveringBackToNotes = $0 }
        }
    }

    @ViewBuilder
    private var recentlyDeletedFooterButton: some View {
        let content = HStack(spacing: 10) {
            Image(systemName: "trash")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Color.primary.opacity(showingRecentlyDeleted ? 0.82 : 0.55))
            Text("Recently Deleted")
                .font(.system(size: 14, weight: showingRecentlyDeleted ? .semibold : .medium))
                .foregroundStyle(Color.primary.opacity(showingRecentlyDeleted ? 0.96 : 0.72))
            Spacer()
            if !deletedNotes.isEmpty {
                Text("\(deletedNotes.count)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(showingRecentlyDeleted ? 0.62 : 0.45))
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())

        Button {
            if let renamingNoteId {
                commitRename(renamingNoteId)
            }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                showingRecentlyDeleted.toggle()
                if !showingRecentlyDeleted {
                    onSelectDeleted(nil)
                }
            }
        } label: {
            content
                .background {
                    if showingRecentlyDeleted || isHoveringRecentlyDeleted {
                        activeSelectionBackground
                            .opacity(showingRecentlyDeleted ? 1.0 : 0.65)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { isHoveringRecentlyDeleted = $0 }
    }

    @ViewBuilder
    private var hoverCircleBackground: some View {
        if #available(macOS 26.0, *) {
            Circle()
                .fill(Color.clear)
                .glassEffect(.regular.interactive(), in: .circle)
        } else {
            Circle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
        }
    }

    @ViewBuilder
    private var activeSelectionBackground: some View {
        if #available(macOS 26.0, *) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.clear)
                .glassEffect(
                    .regular.tint(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.12)),
                    in: .rect(cornerRadius: 13)
                )
        } else {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.09))
        }
    }

    private func noteRow(_ note: NoteSummary, isActive: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.primary.opacity(isActive ? 0.78 : 0.55))

            if renamingNoteId == note.id {
                TextField("Draft Title", text: $renameText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium))
                    .focused($renameFocused)
                    .onSubmit { commitRename(note.id) }
                    .onExitCommand { renamingNoteId = nil }
                    .onChange(of: renameFocused) { _, focused in
                        if !focused && renamingNoteId == note.id {
                            commitRename(note.id)
                        }
                    }
            } else {
                Text(note.title)
                    .font(.system(size: 15, weight: isActive ? .medium : .regular))
                    .foregroundStyle(Color.primary.opacity(isActive ? 0.96 : 0.68))
                    .lineLimit(1)
            }

            if note.pinned && renamingNoteId != note.id {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.55))
            }
            Spacer(minLength: 2)
            if note.modifiedAt > 0 && renamingNoteId != note.id {
                Text(Self.shortTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(note.modifiedAt))))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.primary.opacity(isActive ? 0.58 : 0.45))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
    }

    private var notesListContent: some View {
        let currentActiveId = displayedActiveNote.isEmpty ? activeNote : displayedActiveNote
        // The lazy stack only builds rows near the viewport, so the highlight can
        // follow its row only while that row exists; off screen it is invisible anyway.
        let hasActiveRow = !currentActiveId.isEmpty && materializedNoteIds.contains(currentActiveId)

        return ZStack(alignment: .topLeading) {
            if hasActiveRow {
                activeSelectionBackground
                    .matchedGeometryEffect(id: currentActiveId, in: activeNoteGlassNamespace, isSource: false)
                    .allowsHitTesting(false)
            }

            // Lazy: building every row up front cost ~50 MB with a few hundred notes.
            LazyVStack(spacing: 2) {
                ForEach(notes) { note in
                    let isActive = note.id == currentActiveId
                    let isHovered = hoveredNoteId == note.id && !isActive
                    Button {
                        if let renamingNoteId, renamingNoteId != note.id {
                            commitRename(renamingNoteId)
                        }
                        if renamingNoteId != note.id {
                            withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                                displayedActiveNote = note.id
                            }
                            pendingSelectTask?.cancel()
                            let targetId = note.id
                            pendingSelectTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(155))
                                guard !Task.isCancelled else { return }
                                onSelect(targetId)
                            }
                        }
                    } label: {
                        noteRow(note, isActive: isActive)
                            .background {
                                Group {
                                    if isHovered {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
                                    } else {
                                        Color.clear
                                    }
                                }
                                .matchedGeometryEffect(id: note.id, in: activeNoteGlassNamespace, isSource: true)
                            }
                    }
                    .id(note.id)
                    .buttonStyle(.plain)
                    .onAppear { materializedNoteIds.insert(note.id) }
                    .onDisappear { materializedNoteIds.remove(note.id) }
                    .onHover { hovering in
                        withAnimation(.easeOut(duration: 0.12)) {
                            if hovering {
                                hoveredNoteId = note.id
                            } else if hoveredNoteId == note.id {
                                hoveredNoteId = nil
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            onTogglePin(note.id, !note.pinned)
                        } label: {
                            Label(note.pinned ? "Unpin" : "Pin", systemImage: note.pinned ? "pin.slash" : "pin")
                        }
                        Button {
                            renameText = note.title == "New Draft" ? "" : note.title
                            renamingNoteId = note.id
                            DispatchQueue.main.async {
                                renameFocused = true
                            }
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Divider()
                        Button(role: .destructive) {
                            onDelete(note.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func deletedNoteRow(_ note: DeletedNoteSummary) -> some View {
        let daysLeft = Int(NeatelleCore.trashDaysRemaining(note.deletedAt, Int64(Date().timeIntervalSince1970)))
        let isExpiringSoon = daysLeft <= 3
        let isSelected = selectedDeletedNoteId == note.id
        let isHovered = hoveredDeletedNoteId == note.id && !isSelected
        return HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.primary.opacity(isSelected ? 0.78 : (isHovered ? 0.68 : 0.45)))
            Text(note.title)
                .font(.system(size: 15, weight: isSelected ? .medium : .regular))
                .foregroundStyle(Color.primary.opacity(isSelected ? 0.96 : (isHovered ? 0.88 : 0.75)))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text("\(daysLeft)d")
                .font(.system(size: 11.5, weight: isExpiringSoon ? .semibold : .regular))
                .foregroundStyle(
                    isExpiringSoon
                        ? Color.red.opacity(isSelected ? 1.0 : 0.90)
                        : Color.primary.opacity(isSelected ? 0.58 : (isHovered ? 0.50 : 0.40))
                )
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
        .background {
            if isSelected {
                activeSelectionBackground
            } else if isHovered {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
            }
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                if hovering {
                    hoveredDeletedNoteId = note.id
                } else if hoveredDeletedNoteId == note.id {
                    hoveredDeletedNoteId = nil
                }
            }
        }
    }

    private func handleKeyAction(_ action: NeatelleCore.NotesPanelKeyAction) {
        if showingRecentlyDeleted {
            switch action {
            case .selectPrevious, .selectNext:
                var ids = NeatelleCore.StringVector()
                for note in deletedNotes {
                    ids.push_back(std.string(note.id))
                }
                let delta: Int32 = action == .selectPrevious ? -1 : 1
                let nextId = String(NeatelleCore.adjacentNoteId(ids, std.string(selectedDeletedNoteId ?? ""), delta))
                guard !nextId.isEmpty else { return }
                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                    onSelectDeleted(nextId)
                }
            case .deleteSelected:
                guard let selectedDeletedNoteId,
                      let target = deletedNotes.first(where: { $0.id == selectedDeletedNoteId }) else {
                    return
                }
                noteToPermanentlyDelete = target
            default:
                break
            }
            return
        }

        let currentId = displayedActiveNote.isEmpty ? activeNote : displayedActiveNote
        switch action {
        case .selectPrevious, .selectNext:
            var ids = NeatelleCore.StringVector()
            for note in notes {
                ids.push_back(std.string(note.id))
            }
            let delta: Int32 = action == .selectPrevious ? -1 : 1
            let nextId = String(NeatelleCore.adjacentNoteId(ids, std.string(currentId), delta))
            guard !nextId.isEmpty else { return }
            pendingSelectTask?.cancel()
            withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                displayedActiveNote = nextId
            }
            onSelect(nextId)
        case .deleteSelected:
            guard !currentId.isEmpty, notes.contains(where: { $0.id == currentId }) else { return }
            onDelete(currentId)
        default:
            break
        }
    }

    private func commitRename(_ identifier: String) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingNoteId = nil
        renameFocused = false
        guard !trimmed.isEmpty else { return }
        onRename(identifier, trimmed)
    }
}

private struct NotesPanelKeyMonitor: NSViewRepresentable {
    let isRenaming: Bool
    let showingRecentlyDeleted: Bool
    let onAction: (NeatelleCore.NotesPanelKeyAction) -> Void
    let onSetNotesVisible: (Bool) -> Void
    let onBackToDrafts: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isRenaming: isRenaming,
            showingRecentlyDeleted: showingRecentlyDeleted,
            onAction: onAction,
            onSetNotesVisible: onSetNotesVisible,
            onBackToDrafts: onBackToDrafts
        )
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.hostView = view
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.isRenaming = isRenaming
        context.coordinator.showingRecentlyDeleted = showingRecentlyDeleted
        context.coordinator.onAction = onAction
        context.coordinator.onSetNotesVisible = onSetNotesVisible
        context.coordinator.onBackToDrafts = onBackToDrafts
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var isRenaming: Bool
        var showingRecentlyDeleted: Bool
        var onAction: (NeatelleCore.NotesPanelKeyAction) -> Void
        var onSetNotesVisible: (Bool) -> Void
        var onBackToDrafts: () -> Void
        private var keyMonitor: Any?
        private var mouseMonitor: Any?
        private var scrollMonitor: Any?
        private var hasPanelFocus = false
        private var swipeState = NeatelleCore.NotesSwipeState()

        init(
            isRenaming: Bool,
            showingRecentlyDeleted: Bool,
            onAction: @escaping (NeatelleCore.NotesPanelKeyAction) -> Void,
            onSetNotesVisible: @escaping (Bool) -> Void,
            onBackToDrafts: @escaping () -> Void
        ) {
            self.isRenaming = isRenaming
            self.showingRecentlyDeleted = showingRecentlyDeleted
            self.onAction = onAction
            self.onSetNotesVisible = onSetNotesVisible
            self.onBackToDrafts = onBackToDrafts
        }

        func startMonitoring() {
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                    guard let self,
                          let hostView = self.hostView,
                          let window = hostView.window,
                          event.window === window else {
                        return event
                    }
                    let point = hostView.convert(event.locationInWindow, from: nil)
                    let inside = hostView.bounds.contains(point)
                    self.hasPanelFocus = inside
                    if inside && !self.isRenaming {
                        if let responder = window.firstResponder as? NSTextView,
                           responder is MarkdownTextView || responder is CodeBlockTextView {
                            window.makeFirstResponder(nil)
                        }
                    }
                    return event
                }
            }

            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self,
                          self.hasPanelFocus,
                          let window = self.hostView?.window,
                          event.window === window,
                          window.attachedSheet == nil else {
                        return event
                    }
                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    let action = NeatelleCore.notesPanelKeyAction(
                        event.keyCode,
                        flags.contains(.command),
                        flags.contains(.shift),
                        flags.contains(.option),
                        flags.contains(.control),
                        self.isRenaming
                    )
                    guard action != .none else { return event }
                    DispatchQueue.main.async { [weak self] in
                        self?.onAction(action)
                    }
                    return nil
                }
            }

            if scrollMonitor == nil {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self,
                          let hostView = self.hostView,
                          let window = hostView.window,
                          event.window === window,
                          window.attachedSheet == nil else {
                        return event
                    }
                    let point = hostView.convert(event.locationInWindow, from: nil)
                    guard hostView.bounds.contains(point) else { return event }
                    let phase: Int32 = if event.phase == .began {
                        1
                    } else if event.phase == .ended || event.phase == .cancelled {
                        2
                    } else {
                        0
                    }
                    let decision = NeatelleCore.updateNotesSwipe(
                        self.swipeState,
                        event.hasPreciseScrollingDeltas,
                        !event.momentumPhase.isEmpty,
                        phase,
                        Double(event.scrollingDeltaX),
                        Double(event.scrollingDeltaY),
                        event.isDirectionInvertedFromDevice
                    )
                    self.swipeState = decision.state
                    if decision.shouldTogglePanel {
                        let shouldOpen = decision.openPanel
                        let inRecentlyDeleted = self.showingRecentlyDeleted
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            if inRecentlyDeleted {
                                if shouldOpen {
                                    self.onBackToDrafts()
                                }
                            } else {
                                self.onSetNotesVisible(shouldOpen)
                            }
                        }
                    }
                    return decision.consumeEvent ? nil : event
                }
            }
        }

        func stopMonitoring() {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            if let scrollMonitor {
                NSEvent.removeMonitor(scrollMonitor)
                self.scrollMonitor = nil
            }
        }
    }
}

private struct RenameClickAwayMonitor: NSViewRepresentable {
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onDismiss = onDismiss
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var onDismiss: () -> Void
        private var monitor: Any?

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self else { return event }
                if let window = event.window,
                   let firstResponder = window.firstResponder as? NSTextView,
                   firstResponder.delegate is NSTextField {
                    let pointInField = firstResponder.convert(event.locationInWindow, from: nil)
                    if firstResponder.bounds.contains(pointInField) {
                        return event
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    self?.onDismiss()
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

struct ArrowCursorResetView: NSViewRepresentable {
    func makeNSView(context: Context) -> ArrowCursorNSView {
        ArrowCursorNSView()
    }

    func updateNSView(_ nsView: ArrowCursorNSView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }

    final class ArrowCursorNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func resetCursorRects() {
            discardCursorRects()
            addCursorRect(bounds, cursor: .arrow)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            window?.invalidateCursorRects(for: self)
        }
    }
}
