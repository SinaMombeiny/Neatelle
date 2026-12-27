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
    let isVisible: Bool
    let isFullScreen: Bool
    var isNewNoteDisabled: Bool = false
    let onCreate: () -> Void
    let onSelect: (String) -> Void
    let onSelectDeleted: (String?) -> Void
    let onTogglePin: (String, Bool) -> Void
    let onTogglePinMany: ([String], Bool) -> Void
    let onRename: (String, String) -> Void
    let onDelete: (String) -> Void
    let onDeleteMany: ([String]) -> Void
    let onRestore: (String) -> Void
    let onRestoreMany: ([String]) -> Void
    let onPermanentDelete: (String) -> Void
    let onPermanentDeleteMany: ([String]) -> Void
    let onDeletedSelectionCountChanged: (Int) -> Void
    let onEditingChanged: (Bool) -> Void
    let onSetNotesVisible: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var activeNoteGlassNamespace
    @State private var displayedActiveNote = ""
    @State private var notesSelection = NeatelleCore.NoteSelectionState()
    @State private var deletedSelection = NeatelleCore.NoteSelectionState()
    @State private var materializedNoteIds: Set<String> = []
    @State private var hoveredNoteId: String?
    @State private var pendingSelectTask: Task<Void, Never>?
    @State private var isHoveringNewNote = false
    @State private var isHoveringRecentlyDeleted = false
    @State private var isHoveringBackToNotes = false
    @State private var deletedHoverTracker = DeletedHoverTracker()
    @State private var renamingNoteId: String?
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    @State private var notesToPermanentlyDelete: [DeletedNoteSummary] = []

    private static let panelPushAnimation: Animation = .spring(duration: 0.30, bounce: 0.0)

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let panelWidth = proxy.size.width
                let panelBackground = colorScheme == .dark ? Color(white: 0.04) : Color(white: 0.96)

                ZStack(alignment: .leading) {
                    activeNotesView
                        .frame(width: panelWidth, height: proxy.size.height)
                        .offset(x: showingRecentlyDeleted ? -panelWidth * 0.28 : 0)
                        .opacity(showingRecentlyDeleted ? 0.55 : 1.0)
                        .allowsHitTesting(!showingRecentlyDeleted)
                        .accessibilityHidden(showingRecentlyDeleted)

                    if showingRecentlyDeleted {
                        recentlyDeletedView
                            .frame(width: panelWidth, height: proxy.size.height)
                            .background(panelBackground)
                            .transition(.move(edge: .trailing))
                            .zIndex(1)
                    }
                }
                .frame(width: panelWidth, height: proxy.size.height, alignment: .leading)
                .clipped()
            }
            .animation(Self.panelPushAnimation, value: showingRecentlyDeleted)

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
                isVisible: isVisible,
                isRenaming: renamingNoteId != nil,
                showingRecentlyDeleted: showingRecentlyDeleted,
                interactionTracker: deletedHoverTracker,
                onAction: { action in
                    handleKeyAction(action)
                },
                onRightClick: {
                    handleRightClickSelection()
                },
                onSetNotesVisible: onSetNotesVisible,
                onBackToDrafts: {
                    withAnimation(Self.panelPushAnimation) {
                        showingRecentlyDeleted = false
                        onSelectDeleted(nil)
                        onDeletedSelectionCountChanged(0)
                    }
                }
            )
        }
        .confirmationDialog(
            notesToPermanentlyDelete.count > 1
                ? "Delete \(notesToPermanentlyDelete.count) Drafts Forever?"
                : "Delete Forever?",
            isPresented: Binding(
                get: { !notesToPermanentlyDelete.isEmpty },
                set: { if !$0 { notesToPermanentlyDelete = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button(
                notesToPermanentlyDelete.count > 1
                    ? "Delete \(notesToPermanentlyDelete.count) Drafts Forever"
                    : "Delete Forever",
                role: .destructive
            ) {
                let ids = notesToPermanentlyDelete.map(\.id)
                notesToPermanentlyDelete = []
                if ids.count == 1, let first = ids.first {
                    onPermanentDelete(first)
                } else if ids.count > 1 {
                    onPermanentDeleteMany(ids)
                }
            }
        } message: {
            if notesToPermanentlyDelete.count > 1 {
                Text("These \(notesToPermanentlyDelete.count) drafts will be permanently deleted from your Mac. This cannot be undone.")
            } else if let target = notesToPermanentlyDelete.first {
                Text("\"\(target.title)\" will be permanently deleted from your Mac. This cannot be undone.")
            }
        }
        .onChange(of: renamingNoteId) { _, newValue in
            onEditingChanged(newValue != nil)
        }
        .onChange(of: notes) { _, _ in
            reconcileActiveSelection()
        }
        .onChange(of: deletedNotes) { _, _ in
            reconcileDeletedSelection()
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
                        .background {
                            EditorScrollerInstaller(isDark: colorScheme == .dark)
                        }
                }
                .onAppear {
                    if displayedActiveNote.isEmpty {
                        displayedActiveNote = activeNote
                    }
                    reconcileActiveSelection()
                }
                .onChange(of: activeNote) { _, newValue in
                    if displayedActiveNote != newValue {
                        withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                            displayedActiveNote = newValue
                        }
                    }
                    if !newValue.isEmpty && selectedActiveIds.count <= 1 {
                        let ordered = activeOrderedIds
                        let single = NeatelleCore.applyNoteSelectionClick(
                            notesSelection,
                            ordered,
                            std.string(newValue),
                            false,
                            false
                        )
                        notesSelection = single.state
                    } else {
                        reconcileActiveSelection()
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
                        recentlyDeletedListContent
                            .padding(.horizontal, 12)
                            .background {
                                EditorScrollerInstaller(isDark: colorScheme == .dark)
                            }
                    }
                    .onAppear {
                        reconcileDeletedSelection()
                    }
                    .onChange(of: selectedDeletedNoteId) { _, newValue in
                        if let newValue {
                            if selectedDeletedIds.count <= 1 && !selectedDeletedIds.contains(newValue) {
                                let update = NeatelleCore.applyNoteSelectionClick(
                                    deletedSelection,
                                    deletedOrderedIds,
                                    std.string(newValue),
                                    false,
                                    false
                                )
                                deletedSelection = update.state
                                onDeletedSelectionCountChanged(selectedDeletedIds.count)
                            }
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newValue)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var newNoteButton: some View {
        let isDisabled = isNewNoteDisabled
        let label = Image(systemName: "square.and.pencil")
            .font(.system(size: 16))
            .foregroundStyle(Color.primary.opacity(isDisabled ? 0.28 : (isHoveringNewNote ? 0.95 : 0.76)))
            .frame(width: 34, height: 34)

        Button {
            guard !isDisabled else { return }
            if let renamingNoteId {
                commitRename(renamingNoteId)
            }
            onCreate()
        } label: {
            label
                .background {
                    if isHoveringNewNote && !isDisabled {
                        hoverCircleBackground
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHoveringNewNote = isDisabled ? false : $0 }
        .help(isDisabled ? "New Draft (current draft is empty)" : "New Draft")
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
                withAnimation(Self.panelPushAnimation) {
                    showingRecentlyDeleted = false
                    onSelectDeleted(nil)
                    onDeletedSelectionCountChanged(0)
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
                withAnimation(Self.panelPushAnimation) {
                    showingRecentlyDeleted = false
                    onSelectDeleted(nil)
                    onDeletedSelectionCountChanged(0)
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
            withAnimation(Self.panelPushAnimation) {
                showingRecentlyDeleted.toggle()
                if !showingRecentlyDeleted {
                    onSelectDeleted(nil)
                    onDeletedSelectionCountChanged(0)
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

    @ViewBuilder
    private func connectedSelectionBackground(connectTop: Bool, connectBottom: Bool) -> some View {
        let topRadius: CGFloat = connectTop ? 0 : 13
        let bottomRadius: CGFloat = connectBottom ? 0 : 13
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
        shape
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.09))
            .overlay {
                if #available(macOS 26.0, *) {
                    shape
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                            lineWidth: connectTop || connectBottom ? 0 : 0.5
                        )
                }
            }
    }

    private func noteRow(_ note: NoteSummary, isSelected: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.primary.opacity(isSelected ? 0.78 : 0.55))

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
                    .font(.system(size: 15, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 0.96 : 0.68))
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
                    .foregroundStyle(Color.primary.opacity(isSelected ? 0.58 : 0.45))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
    }

    private var notesListContent: some View {
        let selectedIds = selectedActiveIds
        let singleSelectedId = selectedIds.count == 1 ? selectedIds[0] : (selectedIds.isEmpty ? (displayedActiveNote.isEmpty ? activeNote : displayedActiveNote) : "")
        let hasSingleGlass = !singleSelectedId.isEmpty && materializedNoteIds.contains(singleSelectedId) && selectedIds.count <= 1

        let selectedSet = Set(selectedIds)

        return ZStack(alignment: .topLeading) {
            if hasSingleGlass {
                activeSelectionBackground
                    .padding(.vertical, 1)
                    .matchedGeometryEffect(id: singleSelectedId, in: activeNoteGlassNamespace, isSource: false)
                    .allowsHitTesting(false)
            }

            LazyVStack(spacing: 0) {
                ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                    let isSelected = selectedSet.contains(note.id)
                    let connectTop = isSelected && index > 0 && selectedSet.contains(notes[index - 1].id)
                    let connectBottom = isSelected && index + 1 < notes.count && selectedSet.contains(notes[index + 1].id)
                    let isConnected = connectTop || connectBottom
                    let isHovered = hoveredNoteId == note.id && !isSelected

                    Button {
                        if let renamingNoteId, renamingNoteId != note.id {
                            commitRename(renamingNoteId)
                        }
                        if renamingNoteId != note.id {
                            handleActiveNoteClick(note.id)
                        }
                    } label: {
                        noteRow(note, isSelected: isSelected)
                            .background {
                                Group {
                                    if isSelected && isConnected {
                                        connectedSelectionBackground(
                                            connectTop: connectTop,
                                            connectBottom: connectBottom
                                        )
                                    } else if isSelected && !hasSingleGlass {
                                        activeSelectionBackground
                                            .padding(.vertical, 1)
                                    } else if isHovered {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
                                            .padding(.vertical, 1)
                                    } else {
                                        Color.clear
                                    }
                                }
                                .matchedGeometryEffect(id: note.id, in: activeNoteGlassNamespace, isSource: true)
                            }
                    }
                    .id(note.id)
                    .buttonStyle(.plain)
                    .transition(.opacity)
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
                        let isPartOfMulti = selectedIds.count > 1 && selectedIds.contains(note.id)
                        let targets = isPartOfMulti ? selectedIds : [note.id]
                        if targets.count > 1 {
                            let allPinned = allPinnedInActiveSelection(targets)
                            Button {
                                onTogglePinMany(targets, !allPinned)
                            } label: {
                                Label(
                                    allPinned ? "Unpin \(targets.count) Drafts" : "Pin \(targets.count) Drafts",
                                    systemImage: allPinned ? "pin.slash" : "pin"
                                )
                            }
                            Divider()
                            Button(role: .destructive) {
                                performDeleteActiveTargets(targets)
                            } label: {
                                Label("Delete \(targets.count) Drafts", systemImage: "trash")
                            }
                        } else {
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
                                performDeleteActiveTargets([note.id])
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    private var recentlyDeletedListContent: some View {
        let nowEpoch = Int64(Date().timeIntervalSince1970)
        let selectedIds = selectedDeletedIds
        let selectedSet = Set(selectedIds)
        let isDark = colorScheme == .dark

        return LazyVStack(spacing: 0) {
            ForEach(deletedNotes.indices, id: \.self) { index in
                let note = deletedNotes[index]
                let isSelected = selectedSet.contains(note.id)
                let connectTop = isSelected && index > 0 && selectedSet.contains(deletedNotes[index - 1].id)
                let connectBottom = isSelected && index + 1 < deletedNotes.count && selectedSet.contains(deletedNotes[index + 1].id)
                let daysLeft = Int(NeatelleCore.trashDaysRemaining(note.deletedAt, nowEpoch))

                Button {
                    handleDeletedNoteClick(note.id)
                } label: {
                    DeletedNoteRowView(
                        title: note.title,
                        daysLeft: daysLeft,
                        isSelected: isSelected,
                        connectTop: connectTop,
                        connectBottom: connectBottom,
                        isDark: isDark,
                        onHoverChanged: { hovering in
                            if hovering {
                                deletedHoverTracker.hoveredId = note.id
                            } else if deletedHoverTracker.hoveredId == note.id {
                                deletedHoverTracker.hoveredId = nil
                            }
                        }
                    )
                }
                .id(note.id)
                .buttonStyle(.plain)
                .contextMenu {
                        let isPartOfMulti = selectedIds.count > 1 && selectedSet.contains(note.id)
                        let targets = isPartOfMulti ? selectedIds : [note.id]
                        if targets.count > 1 {
                            Button {
                                onSelectDeleted(nil)
                                onDeletedSelectionCountChanged(0)
                                onRestoreMany(targets)
                                showingRecentlyDeleted = false
                            } label: {
                                Label("Recover \(targets.count) Drafts", systemImage: "arrow.uturn.backward")
                            }
                            Divider()
                            Button(role: .destructive) {
                                let targetSet = Set(targets)
                                notesToPermanentlyDelete = deletedNotes.filter { targetSet.contains($0.id) }
                            } label: {
                                Label("Delete \(targets.count) Drafts Forever", systemImage: "trash")
                            }
                        } else {
                            Button {
                                onSelectDeleted(nil)
                                onDeletedSelectionCountChanged(0)
                                onRestore(note.id)
                                showingRecentlyDeleted = false
                            } label: {
                                Label("Recover", systemImage: "arrow.uturn.backward")
                            }
                            Divider()
                            Button(role: .destructive) {
                                notesToPermanentlyDelete = [note]
                            } label: {
                                Label("Delete Forever", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }

    // MARK: - Selection Helpers (C++ backed)

    private var activeOrderedIds: NeatelleCore.StringVector {
        var ids = NeatelleCore.StringVector()
        for note in notes {
            ids.push_back(std.string(note.id))
        }
        return ids
    }

    private var deletedOrderedIds: NeatelleCore.StringVector {
        var ids = NeatelleCore.StringVector()
        for note in deletedNotes {
            ids.push_back(std.string(note.id))
        }
        return ids
    }

    private var selectedActiveIds: [String] {
        var result: [String] = []
        result.reserveCapacity(notesSelection.selectedIds.size())
        for id in notesSelection.selectedIds {
            result.append(String(id))
        }
        return result
    }

    private var selectedDeletedIds: [String] {
        var result: [String] = []
        result.reserveCapacity(deletedSelection.selectedIds.size())
        for id in deletedSelection.selectedIds {
            result.append(String(id))
        }
        return result
    }

    private func allPinnedInActiveSelection(_ targetIds: [String]) -> Bool {
        var selectedVec = NeatelleCore.StringVector()
        for id in targetIds {
            selectedVec.push_back(std.string(id))
        }
        var pinnedVec = NeatelleCore.StringVector()
        for note in notes where note.pinned {
            pinnedVec.push_back(std.string(note.id))
        }
        return NeatelleCore.allSelectedNotesPinned(selectedVec, pinnedVec)
    }

    private func currentModifiers() -> (shift: Bool, command: Bool) {
        let rawFlags: NSEvent.ModifierFlags
        if let captured = deletedHoverTracker.lastMouseDownModifiers {
            deletedHoverTracker.lastMouseDownModifiers = nil
            rawFlags = captured
        } else {
            rawFlags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        }
        let flags = rawFlags.intersection(.deviceIndependentFlagsMask)
        return (flags.contains(.shift), flags.contains(.command))
    }

    private func handleActiveNoteClick(_ noteId: String) {
        let modifiers = currentModifiers()
        let update = NeatelleCore.applyNoteSelectionClick(
            notesSelection,
            activeOrderedIds,
            std.string(noteId),
            modifiers.shift,
            modifiers.command
        )
        withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
            notesSelection = update.state
        }

        let count = update.state.selectedIds.size()
        if count == 1 {
            let singleId = String(update.state.selectedIds[0])
            withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                displayedActiveNote = singleId
            }
            pendingSelectTask?.cancel()
            pendingSelectTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                onSelect(singleId)
            }
        } else {
            pendingSelectTask?.cancel()
        }
    }

    private func handleDeletedNoteClick(_ noteId: String) {
        let modifiers = currentModifiers()
        let update = NeatelleCore.applyNoteSelectionClick(
            deletedSelection,
            deletedOrderedIds,
            std.string(noteId),
            modifiers.shift,
            modifiers.command
        )
        withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
            deletedSelection = update.state
        }
        syncDeletedSelectionToParent()
    }

    private func handleRightClickSelection() {
        if showingRecentlyDeleted {
            guard let hovered = deletedHoverTracker.hoveredId else { return }
            let update = NeatelleCore.applyNoteRightClick(
                deletedSelection,
                deletedOrderedIds,
                std.string(hovered)
            )
            if update.selectionChanged || update.primaryChanged {
                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                    deletedSelection = update.state
                }
                syncDeletedSelectionToParent()
            }
        } else {
            guard let hovered = hoveredNoteId else { return }
            let update = NeatelleCore.applyNoteRightClick(
                notesSelection,
                activeOrderedIds,
                std.string(hovered)
            )
            if update.selectionChanged || update.primaryChanged {
                withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                    notesSelection = update.state
                }
                if update.state.selectedIds.size() == 1 {
                    let singleId = String(update.state.selectedIds[0])
                    displayedActiveNote = singleId
                    pendingSelectTask?.cancel()
                    onSelect(singleId)
                }
            }
        }
    }

    private func reconcileActiveSelection() {
        let update = NeatelleCore.reconcileNoteSelection(
            notesSelection,
            activeOrderedIds,
            std.string(activeNote)
        )
        if update.selectionChanged || update.primaryChanged || notesSelection.selectedIds.empty() {
            notesSelection = update.state
        }
    }

    private func reconcileDeletedSelection() {
        let update = NeatelleCore.reconcileNoteSelection(
            deletedSelection,
            deletedOrderedIds,
            std.string(selectedDeletedNoteId ?? "")
        )
        if update.selectionChanged || update.primaryChanged {
            deletedSelection = update.state
            syncDeletedSelectionToParent()
        }
    }

    private func syncDeletedSelectionToParent() {
        let ids = selectedDeletedIds
        onDeletedSelectionCountChanged(ids.count)
        if ids.count == 1, let single = ids.first {
            onSelectDeleted(single)
        } else {
            onSelectDeleted(nil)
        }
    }

    private func handleKeyAction(_ action: NeatelleCore.NotesPanelKeyAction) {
        if action == .deleteSelected {
            guard isVisible, renamingNoteId == nil else { return }
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSText {
                return
            }
        }
        if showingRecentlyDeleted {
            switch action {
            case .selectAll:
                let update = NeatelleCore.applyNoteSelectAll(deletedSelection, deletedOrderedIds)
                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                    deletedSelection = update.state
                }
                syncDeletedSelectionToParent()
            case .selectPrevious, .selectNext:
                let delta: Int32 = action == .selectPrevious ? -1 : 1
                let currentId = String(deletedSelection.primaryId)
                let nextId = String(NeatelleCore.adjacentNoteId(
                    deletedOrderedIds,
                    std.string(currentId.isEmpty ? (selectedDeletedNoteId ?? "") : currentId),
                    delta
                ))
                guard !nextId.isEmpty else { return }
                let update = NeatelleCore.applyNoteSelectionClick(
                    deletedSelection,
                    deletedOrderedIds,
                    std.string(nextId),
                    false,
                    false
                )
                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                    deletedSelection = update.state
                }
                syncDeletedSelectionToParent()
            case .deleteSelected:
                let ids = selectedDeletedIds
                if !ids.isEmpty {
                    notesToPermanentlyDelete = deletedNotes.filter { ids.contains($0.id) }
                } else if let selectedDeletedNoteId,
                          let target = deletedNotes.first(where: { $0.id == selectedDeletedNoteId }) {
                    notesToPermanentlyDelete = [target]
                }
            default:
                break
            }
            return
        }

        let currentId = displayedActiveNote.isEmpty ? activeNote : displayedActiveNote
        switch action {
        case .selectAll:
            let update = NeatelleCore.applyNoteSelectAll(notesSelection, activeOrderedIds)
            withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                notesSelection = update.state
            }
        case .selectPrevious, .selectNext:
            let delta: Int32 = action == .selectPrevious ? -1 : 1
            let anchor = String(notesSelection.primaryId)
            let nextId = String(NeatelleCore.adjacentNoteId(
                activeOrderedIds,
                std.string(anchor.isEmpty ? currentId : anchor),
                delta
            ))
            guard !nextId.isEmpty else { return }
            pendingSelectTask?.cancel()
            let update = NeatelleCore.applyNoteSelectionClick(
                notesSelection,
                activeOrderedIds,
                std.string(nextId),
                false,
                false
            )
            withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                notesSelection = update.state
                displayedActiveNote = nextId
            }
            pendingSelectTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled else { return }
                onSelect(nextId)
            }
        case .deleteSelected:
            let ids = selectedActiveIds
            let targets = ids.isEmpty ? [currentId] : ids
            performDeleteActiveTargets(targets)
        default:
            break
        }
    }

    private func performDeleteActiveTargets(_ rawTargets: [String]) {
        pendingSelectTask?.cancel()
        pendingSelectTask = nil

        let existingIds = Set(notes.map(\.id))
        var seen = Set<String>()
        var targets: [String] = []
        for id in rawTargets where !id.isEmpty && existingIds.contains(id) && seen.insert(id).inserted {
            targets.append(id)
        }
        guard !targets.isEmpty else { return }

        let ordered = activeOrderedIds
        var deletedVec = NeatelleCore.StringVector()
        for id in targets {
            deletedVec.push_back(std.string(id))
        }
        let nextId = String(NeatelleCore.nextNoteIdAfterDeletion(ordered, deletedVec))

        // Delete the exact captured IDs first, independent of animation timing.
        if targets.count > 1 {
            onDeleteMany(targets)
        } else {
            onDelete(targets[0])
        }

        // Update displayed selection synchronously so rapid repeated deletes always
        // target the exact note currently selected.
        withAnimation(.easeInOut(duration: 0.22)) {
            if !nextId.isEmpty {
                let update = NeatelleCore.applyNoteSelectionClick(
                    notesSelection,
                    ordered,
                    std.string(nextId),
                    false,
                    false
                )
                notesSelection = update.state
                displayedActiveNote = nextId
            } else {
                notesSelection = NeatelleCore.NoteSelectionState()
                displayedActiveNote = ""
            }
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
    let isVisible: Bool
    let isRenaming: Bool
    let showingRecentlyDeleted: Bool
    let interactionTracker: DeletedHoverTracker
    let onAction: (NeatelleCore.NotesPanelKeyAction) -> Void
    let onRightClick: () -> Void
    let onSetNotesVisible: (Bool) -> Void
    let onBackToDrafts: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isVisible: isVisible,
            isRenaming: isRenaming,
            showingRecentlyDeleted: showingRecentlyDeleted,
            interactionTracker: interactionTracker,
            onAction: onAction,
            onRightClick: onRightClick,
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
        context.coordinator.isVisible = isVisible
        if !isVisible {
            context.coordinator.hasPanelFocus = false
            interactionTracker.lastMouseDownModifiers = nil
        }
        context.coordinator.isRenaming = isRenaming
        context.coordinator.showingRecentlyDeleted = showingRecentlyDeleted
        context.coordinator.interactionTracker = interactionTracker
        context.coordinator.onAction = onAction
        context.coordinator.onRightClick = onRightClick
        context.coordinator.onSetNotesVisible = onSetNotesVisible
        context.coordinator.onBackToDrafts = onBackToDrafts
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var isVisible: Bool
        var isRenaming: Bool
        var showingRecentlyDeleted: Bool
        var interactionTracker: DeletedHoverTracker
        var onAction: (NeatelleCore.NotesPanelKeyAction) -> Void
        var onRightClick: () -> Void
        var onSetNotesVisible: (Bool) -> Void
        var onBackToDrafts: () -> Void
        private var keyMonitor: Any?
        private var mouseMonitor: Any?
        private var scrollMonitor: Any?
        var hasPanelFocus = false
        private var swipeState = NeatelleCore.NotesSwipeState()

        init(
            isVisible: Bool,
            isRenaming: Bool,
            showingRecentlyDeleted: Bool,
            interactionTracker: DeletedHoverTracker,
            onAction: @escaping (NeatelleCore.NotesPanelKeyAction) -> Void,
            onRightClick: @escaping () -> Void,
            onSetNotesVisible: @escaping (Bool) -> Void,
            onBackToDrafts: @escaping () -> Void
        ) {
            self.isVisible = isVisible
            self.isRenaming = isRenaming
            self.showingRecentlyDeleted = showingRecentlyDeleted
            self.interactionTracker = interactionTracker
            self.onAction = onAction
            self.onRightClick = onRightClick
            self.onSetNotesVisible = onSetNotesVisible
            self.onBackToDrafts = onBackToDrafts
        }

        private func isTextEditorResponder(_ responder: NSResponder?) -> Bool {
            responder is NSTextView || responder is NSText
        }

        private func isPanelEffectivelyVisible(_ hostView: NSView) -> Bool {
            isVisible && !hostView.isHiddenOrHasHiddenAncestor && hostView.bounds.width > 1 && hostView.visibleRect.width > 1
        }

        func startMonitoring() {
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                    guard let self,
                          let hostView = self.hostView,
                          let window = hostView.window else {
                        return event
                    }
                    guard event.window === window else {
                        self.hasPanelFocus = false
                        self.interactionTracker.lastMouseDownModifiers = nil
                        return event
                    }
                    guard self.isPanelEffectivelyVisible(hostView) else {
                        self.hasPanelFocus = false
                        self.interactionTracker.lastMouseDownModifiers = nil
                        return event
                    }
                    let point = hostView.convert(event.locationInWindow, from: nil)
                    let inside = hostView.bounds.contains(point)
                    self.hasPanelFocus = inside
                    if event.type == .leftMouseDown {
                        self.interactionTracker.lastMouseDownModifiers = inside
                            ? event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                            : nil
                    }
                    if inside && !self.isRenaming {
                        if let responder = window.firstResponder as? NSTextView,
                           responder is MarkdownTextView || responder is CodeBlockTextView {
                            window.makeFirstResponder(nil)
                        }
                        if event.type == .rightMouseDown {
                            self.onRightClick()
                        }
                    }
                    return event
                }
            }

            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self,
                          self.hasPanelFocus,
                          let hostView = self.hostView,
                          let window = hostView.window,
                          window.isKeyWindow,
                          event.window === window,
                          window.attachedSheet == nil else {
                        return event
                    }
                    guard self.isPanelEffectivelyVisible(hostView),
                          !self.isTextEditorResponder(window.firstResponder) else {
                        self.hasPanelFocus = false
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
                        guard let self,
                              self.hasPanelFocus,
                              !self.isRenaming,
                              let hostView = self.hostView,
                              let window = hostView.window,
                              window.attachedSheet == nil,
                              self.isPanelEffectivelyVisible(hostView),
                              !self.isTextEditorResponder(window.firstResponder) else {
                            return
                        }
                        self.onAction(action)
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
                          window.attachedSheet == nil,
                          self.isPanelEffectivelyVisible(hostView) else {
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

@MainActor
private final class DeletedHoverTracker {
    var hoveredId: String?
    var lastMouseDownModifiers: NSEvent.ModifierFlags?
}

private struct DeletedNoteRowView: View {
    let title: String
    let daysLeft: Int
    let isSelected: Bool
    let connectTop: Bool
    let connectBottom: Bool
    let isDark: Bool
    let onHoverChanged: (Bool) -> Void

    @State private var isHovering = false

    var body: some View {
        let isExpiringSoon = daysLeft <= 3
        let isConnected = connectTop || connectBottom
        let isHovered = isHovering && !isSelected

        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.primary.opacity(isSelected ? 0.78 : (isHovered ? 0.68 : 0.45)))
            Text(title)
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
            if isSelected && isConnected {
                let topRadius: CGFloat = connectTop ? 0 : 13
                let bottomRadius: CGFloat = connectBottom ? 0 : 13
                UnevenRoundedRectangle(
                    topLeadingRadius: topRadius,
                    bottomLeadingRadius: bottomRadius,
                    bottomTrailingRadius: bottomRadius,
                    topTrailingRadius: topRadius,
                    style: .continuous
                )
                .fill(Color.primary.opacity(isDark ? 0.11 : 0.09))
            } else if isSelected {
                let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
                shape
                    .fill(Color.primary.opacity(isDark ? 0.11 : 0.09))
                    .overlay {
                        if #available(macOS 26.0, *) {
                            shape
                                .strokeBorder(
                                    isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                                    lineWidth: 0.5
                                )
                        }
                    }
                    .padding(.vertical, 1)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.055 : 0.045))
                    .padding(.vertical, 1)
            }
        }
        .onHover { hovering in
            onHoverChanged(hovering)
            if isHovering != hovering {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovering = hovering
                }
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
