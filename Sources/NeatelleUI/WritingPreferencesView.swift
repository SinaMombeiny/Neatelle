import AppKit
import NeatelleCore
import SwiftUI

struct WritingPreferences: Equatable {
    var fontFamily: String
    var fontSize: Double
    var lineSpacing: Double
    var paragraphSpacing: Double
    var editorMaxWidth: Double
    var textAlignment: String
    var appearance: String

    static func load() -> WritingPreferences {
        let family = NeatelleCore.fontFamily().map(String.init(cString:)) ?? "Menlo"
        let alignment = NeatelleCore.textAlignment().map(String.init(cString:)) ?? "left"
        let appearance = NeatelleCore.appearance().map(String.init(cString:)) ?? "dark"
        return WritingPreferences(
            fontFamily: family,
            fontSize: NeatelleCore.fontSize(),
            lineSpacing: NeatelleCore.lineSpacing(),
            paragraphSpacing: NeatelleCore.paragraphSpacing(),
            editorMaxWidth: NeatelleCore.editorMaxWidth(),
            textAlignment: alignment,
            appearance: appearance
        )
    }

    var colorScheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    func persist() {
        NeatelleCore.setFontFamily(fontFamily)
        NeatelleCore.setFontSize(fontSize)
        NeatelleCore.setLineSpacing(lineSpacing)
        NeatelleCore.setParagraphSpacing(paragraphSpacing)
        NeatelleCore.setEditorMaxWidth(editorMaxWidth)
        NeatelleCore.setTextAlignment(textAlignment)
        NeatelleCore.setAppearance(appearance)
    }
}

struct WritingPreferencesView: View {
    @Binding var preferences: WritingPreferences
    var undoManager: UndoManager? = nil
    @State private var lastRecordedPreferences: WritingPreferences?
    @State private var isApplyingUndo = false

    private var fontFamilies: [String] {
        let available = NSFontManager.shared.availableFontFamilies.sorted()
        return available.contains(preferences.fontFamily)
            ? available
            : ([preferences.fontFamily] + available).sorted()
    }

    var body: some View {
        Form {
            Section("Typography") {
                Picker("Font family", selection: $preferences.fontFamily) {
                    ForEach(fontFamilies, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                LabeledContent("Font size", value: "\(Int(preferences.fontSize)) pt")
                Slider(value: $preferences.fontSize, in: 9...48, step: 1)
                LabeledContent("Line spacing", value: "\(Int(preferences.lineSpacing)) pt")
                Slider(value: $preferences.lineSpacing, in: 0...16, step: 1)
                LabeledContent("Paragraph spacing", value: "\(Int(preferences.paragraphSpacing)) pt")
                Slider(value: $preferences.paragraphSpacing, in: 0...40, step: 1)
                LabeledContent("Maximum editor width", value: "\(Int(preferences.editorMaxWidth)) pt")
                Slider(value: $preferences.editorMaxWidth, in: 440...1600, step: 20)
            }

            Section("Writing") {
                Picker("Text alignment", selection: $preferences.textAlignment) {
                    Text("Left").tag("left")
                    Text("Center").tag("center")
                    Text("Right").tag("right")
                    Text("Justified").tag("justified")
                }
            }

            Section("Appearance") {
                Picker("Color scheme", selection: $preferences.appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            }

            HStack {
                Spacer()
                Button("Restore Defaults") {
                    let previous = preferences
                    NeatelleCore.resetWritingPreferences()
                    let defaults = WritingPreferences.load()
                    applyPreferencesWithUndo(from: previous, to: defaults, actionName: "Restore Defaults")
                }
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 460)
        .onAppear {
            lastRecordedPreferences = preferences
        }
        .onChange(of: preferences) { newValue in
            newValue.persist()
            guard !isApplyingUndo else {
                lastRecordedPreferences = newValue
                return
            }
            if let previous = lastRecordedPreferences, previous != newValue {
                registerPreferencesUndo(from: previous, to: newValue, actionName: "Preferences")
            }
            lastRecordedPreferences = newValue
        }
    }

    private func applyPreferencesWithUndo(from previous: WritingPreferences,
                                          to updated: WritingPreferences,
                                          actionName: String) {
        guard previous != updated else { return }
        registerPreferencesUndo(from: previous, to: updated, actionName: actionName)
        isApplyingUndo = true
        preferences = updated
        updated.persist()
        lastRecordedPreferences = updated
        Task { @MainActor in
            isApplyingUndo = false
        }
    }

    private func registerPreferencesUndo(from previous: WritingPreferences,
                                         to current: WritingPreferences,
                                         actionName: String) {
        guard let undoManager else { return }
        undoManager.setActionName(actionName)
        undoManager.registerUndo(withTarget: undoManager) { _ in
            MainActor.assumeIsolated {
                applyPreferencesWithUndo(from: current, to: previous, actionName: actionName)
            }
        }
    }
}
