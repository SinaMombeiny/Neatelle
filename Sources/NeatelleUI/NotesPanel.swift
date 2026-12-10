import AppKit
import SwiftUI

struct NoteSummary: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let modifiedAt: Int64
    let active: Bool
}

struct NotesPanel: View {
    let notes: [NoteSummary]
    let activeNote: String
    let onCreate: () -> Void
    let onSelect: (String) -> Void

    @State private var filter = ""
    @State private var sortByTitle = false

    private var visibleNotes: [NoteSummary] {
        let filtered = notes.filter {
            filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) ||
                $0.preview.localizedCaseInsensitiveContains(filter)
        }
        if sortByTitle {
            return filtered.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
        return filtered.sorted { $0.modifiedAt > $1.modifiedAt }
    }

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

            Menu {
                Button("Date Modified") { sortByTitle = false }
                Button("Name") { sortByTitle = true }
            } label: {
                HStack(spacing: 8) {
                    Text("Sort by \(sortByTitle ? "Name" : "Date Modified")")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.72))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Color.white.opacity(0.06), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleNotes) { note in
                        Button { onSelect(note.id) } label: {
                            noteRow(note)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(Color.white.opacity(0.48))
                TextField("Filter", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.82))
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.07), lineWidth: 1))
            .padding(12)
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.48))
                .ignoresSafeArea()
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

