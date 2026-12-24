import CxxStdlib
import NeatelleCore
import SwiftUI

struct LogsTerminalPane: View {
    @Binding var searchText: String
    @Binding var selectedCategory: String
    @Binding var selectedLevel: NeatelleLogsView.LevelFilter
    @Binding var showDebug: Bool
    @Binding var autoScroll: Bool
    let categories: NeatelleCore.StringVector
    let lines: [InspectorDisplayLine]
    let shownCount: Int
    let totalCount: Int
    let onRefresh: () -> Void
    let onCopy: () -> Void
    let onReveal: () -> Void
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(MemoryTerminalStyle.rule)
                .frame(height: 1)
                .padding(.horizontal, 18)

            HStack(spacing: 12) {
                Text("logs")
                    .foregroundStyle(MemoryTerminalStyle.prompt)
                command("all", selected: selectedLevel == .all) { selectedLevel = .all }
                command("info", selected: selectedLevel == .info) { selectedLevel = .info }
                command("warn", selected: selectedLevel == .warning) { selectedLevel = .warning }
                command("error", selected: selectedLevel == .error) { selectedLevel = .error }
                Spacer(minLength: 12)
                command(showDebug ? "debug" : "nodebug", selected: showDebug) { showDebug.toggle() }
                command(autoScroll ? "follow" : "nofollow", selected: autoScroll) { autoScroll.toggle() }
                Text("\(shownCount)/\(totalCount)")
                    .foregroundStyle(MemoryTerminalStyle.dim)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

            HStack(spacing: 12) {
                Text("filter")
                    .foregroundStyle(MemoryTerminalStyle.dim)
                TextField("_", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(MemoryTerminalStyle.font)
                    .foregroundStyle(MemoryTerminalStyle.ink)
                    .frame(width: searchText.isEmpty ? 18 : 180)
                Text("category")
                    .foregroundStyle(MemoryTerminalStyle.dim)
                Button(selectedCategory == "All Categories" ? "all" : selectedCategory) {
                    selectedCategory = String(NeatelleCore.nextLogCategory(categories, std.string(selectedCategory)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(MemoryTerminalStyle.ink)
                .help("Click to change category")
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)

            HStack(spacing: 12) {
                command("refresh", selected: false, action: onRefresh)
                command("copy", selected: false, action: onCopy)
                command("reveal", selected: false, action: onReveal)
                command("clear", selected: false, action: onClear)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 6)

            ScrollViewReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if lines.isEmpty {
                            Text("no log entries")
                                .foregroundStyle(MemoryTerminalStyle.dim)
                        } else {
                            ForEach(lines) { line in
                                Text(line.text)
                                    .foregroundStyle(color(for: line.level))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .id(line.id)
                            }
                        }
                        Text("█")
                            .foregroundStyle(MemoryTerminalStyle.prompt)
                            .padding(.top, 4)
                    }
                    .font(MemoryTerminalStyle.font)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                }
                .onChange(of: lines.last?.id) { _, lastID in
                    if autoScroll, let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
        .font(MemoryTerminalStyle.font)
        .foregroundStyle(MemoryTerminalStyle.ink)
    }

    private func command(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(selected ? "[\(title)]" : title)
                .foregroundStyle(selected ? MemoryTerminalStyle.prompt : MemoryTerminalStyle.dim)
        }
        .buttonStyle(.plain)
    }

    private func color(for level: Int32) -> Color {
        switch level {
        case 0: return MemoryTerminalStyle.dim
        case 2: return MemoryTerminalStyle.warn
        case 3: return MemoryTerminalStyle.alert
        default: return MemoryTerminalStyle.ink
        }
    }
}

struct InspectorDisplayLine: Identifiable {
    let id: UUID
    let text: String
    let level: Int32
}
