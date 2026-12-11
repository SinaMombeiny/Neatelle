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

struct NotesPanel: View {
    let notes: [NoteSummary]
    let activeNote: String
    let onCreate: () -> Void
    let onSelect: (String) -> Void
    let onTogglePin: (String, Bool) -> Void
    let onDelete: (String) -> Void

    @State private var noteToDelete: NoteSummary?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Notes")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))

                Spacer()

                Button(action: onCreate) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .help("New Note")
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 14)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(notes) { note in
                        Button { onSelect(note.id) } label: {
                            noteRow(note)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(note.pinned ? "Unpin Note" : "Pin Note",
                                   systemImage: note.pinned ? "pin.slash" : "pin") {
                                onTogglePin(note.id, !note.pinned)
                            }
                            Divider()
                            Button("Delete Note", systemImage: "trash", role: .destructive) {
                                noteToDelete = note
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.48))
                .ignoresSafeArea()
        }
        .confirmationDialog("Delete this note?", isPresented: Binding(
            get: { noteToDelete != nil },
            set: { if !$0 { noteToDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Note", role: .destructive) {
                if let noteToDelete { onDelete(noteToDelete.id) }
                noteToDelete = nil
            }
        } message: {
            if let noteToDelete { Text("\"\(noteToDelete.title)\" will be permanently deleted.") }
        }
    }

    private func noteRow(_ note: NoteSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.55))
                    Text(note.title)
                        .font(.system(size: 15, weight: note.id == activeNote ? .medium : .regular))
                        .foregroundStyle(Color.white.opacity(note.id == activeNote ? 0.95 : 0.64))
                        .lineLimit(1)
                    if note.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.55))
                    }
                    Spacer(minLength: 2)
                    if note.modifiedAt > 0 {
                        Text(Date(timeIntervalSince1970: TimeInterval(note.modifiedAt)).formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.42))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.vertical, 11)
            .padding(.horizontal, 14)
        }
        .contentShape(Rectangle())
        .background {
            if note.id == activeNote {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.white.opacity(0.09))
            }
        }
    }
}

