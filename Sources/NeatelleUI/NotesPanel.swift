import AppKit
import SwiftUI

struct NoteSummary: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let modifiedAt: Int64
    let active: Bool
    let pinned: Bool
}

struct DeletedNoteSummary: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let modifiedAt: Int64
    let deletedAt: Int64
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

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var activeNoteGlassNamespace
    @State private var displayedActiveNote = ""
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
                HStack(spacing: 10) {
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
                .background {
                    if showingRecentlyDeleted || isHoveringRecentlyDeleted {
                        activeSelectionBackground
                            .opacity(showingRecentlyDeleted ? 1.0 : 0.65)
                    }
                }
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                    isHoveringRecentlyDeleted = hovering
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 14)
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(colorScheme == .dark ? Color.black.opacity(0.48) : Color.black.opacity(0.03))
                .ignoresSafeArea()
        }
        .background {
            if let activeRenameId = renamingNoteId {
                RenameClickAwayMonitor {
                    commitRename(activeRenameId)
                }
            }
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
    }

    private var activeNotesView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Notes")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.75))

                Spacer()

                Button {
                    if let renamingNoteId {
                        commitRename(renamingNoteId)
                    }
                    onCreate()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16))
                        .foregroundStyle(Color.primary.opacity(isHoveringNewNote ? 0.95 : 0.72))
                        .frame(width: 34, height: 34)
                        .background {
                            if isHoveringNewNote {
                                if #available(macOS 26.0, *) {
                                    Circle()
                                        .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.05))
                                        .overlay(
                                            Circle()
                                                .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08), lineWidth: 0.5)
                                        )
                                        .glassEffect(.regular.interactive(), in: .circle)
                                } else {
                                    Circle()
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                                }
                            }
                        }
                        .scaleEffect(isHoveringNewNote ? 1.04 : 1.0)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.spring(response: 0.18, dampingFraction: 0.85)) {
                        isHoveringNewNote = hovering
                    }
                }
                .help("New Note")
            }
            .padding(.horizontal, 18)
            .padding(.top, isFullScreen ? 24 : 52)
            .padding(.bottom, 14)

            ScrollView {
                notesListContent
                    .padding(.horizontal, 12)
            }
            .onAppear {
                if displayedActiveNote.isEmpty {
                    displayedActiveNote = activeNote
                }
            }
            .onChange(of: activeNote) { newValue in
                guard displayedActiveNote != newValue else { return }
                withAnimation(.spring(response: 0.14, dampingFraction: 0.90)) {
                    displayedActiveNote = newValue
                }
            }
            .onDisappear {
                pendingSelectTask?.cancel()
            }
        }
    }

    private var recentlyDeletedView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.18, dampingFraction: 0.88)) {
                        showingRecentlyDeleted = false
                        onSelectDeleted(nil)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Notes")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(Color.primary.opacity(isHoveringBackToNotes ? 0.96 : 0.75))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background {
                        if isHoveringBackToNotes {
                            if #available(macOS 26.0, *) {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.05))
                                    .glassEffect(.regular.interactive(), in: .capsule)
                            } else {
                                Capsule()
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                        isHoveringBackToNotes = hovering
                    }
                }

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
                    Text("No Deleted Notes")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.45))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(deletedNotes) { note in
                            Button {
                                withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                                    onSelectDeleted(note.id)
                                }
                            } label: {
                                deletedNoteRow(note)
                            }
                            .buttonStyle(.plain)
                            .overlay {
                                ContextMenuArea(items: [
                                    .init(
                                        title: "Recover",
                                        symbol: "arrow.uturn.backward",
                                        isDestructive: false,
                                        action: {
                                            onSelectDeleted(nil)
                                            onRestore(note.id)
                                            showingRecentlyDeleted = false
                                        }
                                    ),
                                    .separator,
                                    .init(
                                        title: "Delete Forever",
                                        symbol: "trash",
                                        isDestructive: true,
                                        action: { noteToPermanentlyDelete = note }
                                    )
                                ])
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
    }

    @ViewBuilder
    private var activeSelectionBackground: some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(
                    .regular.tint(colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.75)),
                    in: .rect(cornerRadius: 13)
                )
        } else {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.08))
        }
    }

    private func noteRow(_ note: NoteSummary, isActive: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Color.primary.opacity(isActive ? 0.78 : 0.55))

                    if renamingNoteId == note.id {
                        TextField("Note Title", text: $renameText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 15, weight: .medium))
                            .focused($renameFocused)
                            .onSubmit { commitRename(note.id) }
                            .onExitCommand { renamingNoteId = nil }
                            .onChange(of: renameFocused) { focused in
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
                        Text(Date(timeIntervalSince1970: TimeInterval(note.modifiedAt)).formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.primary.opacity(isActive ? 0.58 : 0.45))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.vertical, 11)
            .padding(.horizontal, 14)
        }
        .contentShape(Rectangle())
    }

    private var notesListContent: some View {
        let currentActiveId = displayedActiveNote.isEmpty ? activeNote : displayedActiveNote
        let hasActiveRow = !currentActiveId.isEmpty && notes.contains(where: { $0.id == currentActiveId })

        return ZStack(alignment: .topLeading) {
            if hasActiveRow {
                activeSelectionBackground
                    .matchedGeometryEffect(id: currentActiveId, in: activeNoteGlassNamespace, isSource: false)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 2) {
                ForEach(notes) { note in
                    let isHovered = hoveredNoteId == note.id && note.id != currentActiveId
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
                        noteRow(note, isActive: note.id == currentActiveId)
                            .background {
                                ZStack {
                                    if isHovered {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
                                    }
                                    Color.clear
                                        .matchedGeometryEffect(id: note.id, in: activeNoteGlassNamespace, isSource: true)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(.easeOut(duration: 0.12)) {
                            if hovering {
                                hoveredNoteId = note.id
                            } else if hoveredNoteId == note.id {
                                hoveredNoteId = nil
                            }
                        }
                    }
                    .overlay {
                        ContextMenuArea(items: [
                            .init(
                                title: note.pinned ? "Unpin" : "Pin",
                                symbol: note.pinned ? "pin.slash" : "pin",
                                isDestructive: false,
                                action: { onTogglePin(note.id, !note.pinned) }
                            ),
                            .init(
                                title: "Rename",
                                symbol: "pencil",
                                isDestructive: false,
                                action: {
                                    renameText = note.title == "New Note" ? "" : note.title
                                    renamingNoteId = note.id
                                    DispatchQueue.main.async {
                                        renameFocused = true
                                    }
                                }
                            ),
                            .separator,
                            .init(
                                title: "Delete",
                                symbol: "trash",
                                isDestructive: true,
                                action: { onDelete(note.id) }
                            )
                        ])
                    }
                }
            }
        }
        .animation(.spring(response: 0.14, dampingFraction: 0.90), value: currentActiveId)
    }

    private func deletedNoteRow(_ note: DeletedNoteSummary) -> some View {
        let daysLeft = remainingDays(from: note.deletedAt)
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
                .font(.system(size: 11.5))
                .foregroundStyle(Color.primary.opacity(isSelected ? 0.58 : (isHovered ? 0.50 : 0.40)))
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

    private func commitRename(_ identifier: String) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingNoteId = nil
        renameFocused = false
        guard !trimmed.isEmpty else { return }
        onRename(identifier, trimmed)
    }

    private func remainingDays(from deletedTimestamp: Int64) -> Int {
        guard deletedTimestamp > 0 else { return 30 }
        let elapsed = Int64(Date().timeIntervalSince1970) - deletedTimestamp
        let totalSeconds: Int64 = 30 * 24 * 60 * 60
        let remaining = max(0, totalSeconds - elapsed)
        return max(1, Int(ceil(Double(remaining) / 86400.0)))
    }
}

@MainActor
private struct NativeMenuItem {
    let title: String
    let symbol: String
    let isDestructive: Bool
    let isSeparator: Bool
    let action: @MainActor () -> Void

    static let separator = NativeMenuItem(title: "", symbol: "", isDestructive: false, isSeparator: true, action: {})

    init(title: String, symbol: String, isDestructive: Bool, isSeparator: Bool = false, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.symbol = symbol
        self.isDestructive = isDestructive
        self.isSeparator = isSeparator
        self.action = action
    }
}

private struct ContextMenuArea: NSViewRepresentable {
    let items: [NativeMenuItem]

    func makeNSView(context: Context) -> ContextMenuNSView {
        let view = ContextMenuNSView()
        view.items = items
        return view
    }

    func updateNSView(_ nsView: ContextMenuNSView, context: Context) {
        nsView.items = items
    }
}

private final class ContextMenuNSView: NSView {
    var items: [NativeMenuItem] = []

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }
        if let event = NSApp.currentEvent {
            let isRightClick = event.type == .rightMouseDown || event.type == .rightMouseUp
            let isCtrlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
            if isRightClick || isCtrlClick {
                return self
            }
        }
        return nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        for item in items {
            if item.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let menuItem = NSMenuItem()
            let rowView = MenuItemRowView(
                title: item.title,
                symbol: item.symbol,
                isDestructive: item.isDestructive,
                onSelect: item.action
            )
            menuItem.view = rowView
            menu.addItem(menuItem)
        }
        return menu
    }
}

private final class MenuItemRowView: NSView {
    private let onSelect: @MainActor () -> Void

    init(title: String, symbol: String, isDestructive: Bool, onSelect: @escaping @MainActor () -> Void) {
        self.onSelect = onSelect
        super.init(frame: NSRect(x: 0, y: 0, width: 176, height: 28))

        let color: NSColor = isDestructive ? .systemRed : .labelColor

        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        if let baseImage = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            let configured = baseImage.withSymbolConfiguration(config) ?? baseImage
            configured.isTemplate = true
            imageView.image = configured
        }
        imageView.contentTintColor = color

        let label = NSTextField(labelWithString: title)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.menuFont(ofSize: 13)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail

        addSubview(imageView)
        addSubview(label)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 16),
            imageView.heightAnchor.constraint(equalToConstant: 16),

            label.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        if enclosingMenuItem?.isHighlighted == true {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else {
            super.mouseUp(with: event)
            return
        }
        enclosingMenuItem?.menu?.cancelTracking()
        onSelect()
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
                DispatchQueue.main.async {
                    self.onDismiss()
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

