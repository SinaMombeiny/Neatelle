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
                    NeatelleCore.resetWritingPreferences()
                    preferences = .load()
                }
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 460)
        .onChange(of: preferences) { newValue in
            newValue.persist()
        }
    }
}
