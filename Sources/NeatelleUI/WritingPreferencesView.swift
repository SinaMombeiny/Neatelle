import AppKit
import CxxStdlib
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
    var edgeRevealNotes: Bool
    var codeWordWrap: Bool

    static let defaults: WritingPreferences = {
        let d = NeatelleCore.defaultWritingPreferences()
        return WritingPreferences(
            fontFamily: String(d.fontFamily),
            fontSize: d.fontSize,
            lineSpacing: d.lineSpacing,
            paragraphSpacing: d.paragraphSpacing,
            editorMaxWidth: d.editorMaxWidth,
            textAlignment: String(d.textAlignment),
            appearance: String(d.appearance),
            edgeRevealNotes: d.edgeRevealNotes,
            codeWordWrap: d.codeWordWrap
        )
    }()

    static func load() -> WritingPreferences {
        WritingPreferences(
            fontFamily: String(NeatelleCore.fontFamilyString()),
            fontSize: NeatelleCore.fontSize(),
            lineSpacing: NeatelleCore.lineSpacing(),
            paragraphSpacing: NeatelleCore.paragraphSpacing(),
            editorMaxWidth: NeatelleCore.editorMaxWidth(),
            textAlignment: String(NeatelleCore.textAlignmentString()),
            appearance: String(NeatelleCore.appearanceString()),
            edgeRevealNotes: NeatelleCore.edgeRevealNotesEnabled(),
            codeWordWrap: NeatelleCore.codeWordWrapEnabled()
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
        NeatelleCore.setFontFamily(std.string(fontFamily))
        NeatelleCore.setFontSize(fontSize)
        NeatelleCore.setLineSpacing(lineSpacing)
        NeatelleCore.setParagraphSpacing(paragraphSpacing)
        NeatelleCore.setEditorMaxWidth(editorMaxWidth)
        NeatelleCore.setTextAlignment(std.string(textAlignment))
        NeatelleCore.setAppearance(std.string(appearance))
        NeatelleCore.setEdgeRevealNotes(edgeRevealNotes)
        NeatelleCore.setCodeWordWrap(codeWordWrap)
    }
}

struct WritingPreferencesView: View {
    @Binding var preferences: WritingPreferences
    var undoManager: UndoManager? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var lastRecordedPreferences: WritingPreferences?
    @State private var isApplyingUndo = false
    @State private var cachedFontFamilies: [String] = []

    private var fontFamilies: [String] {
        let base = cachedFontFamilies.isEmpty ? [preferences.fontFamily] : cachedFontFamilies
        return base.contains(preferences.fontFamily)
            ? base
            : ([preferences.fontFamily] + base).sorted()
    }

    private var hasModifiedSettings: Bool {
        preferences != WritingPreferences.defaults
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsSection(title: "Typography", colorScheme: colorScheme) {
                    SettingsRow(
                        title: "Font Family",
                        subtitle: "Typeface used for draft body text",
                        isModified: preferences.fontFamily != WritingPreferences.defaults.fontFamily,
                        onReset: { preferences.fontFamily = WritingPreferences.defaults.fontFamily }
                    ) {
                        Picker("", selection: $preferences.fontFamily) {
                            ForEach(fontFamilies, id: \.self) { family in
                                Text(family).tag(family)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsStepperRow(
                        title: "Font Size",
                        subtitle: "Default text size for new drafts",
                        valueText: "\(Int(preferences.fontSize)) pt",
                        value: $preferences.fontSize,
                        range: 9...48,
                        step: 1,
                        defaultValue: WritingPreferences.defaults.fontSize
                    )

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsStepperRow(
                        title: "Line Spacing",
                        subtitle: "Vertical space between lines",
                        valueText: "\(Int(preferences.lineSpacing)) pt",
                        value: $preferences.lineSpacing,
                        range: 0...16,
                        step: 1,
                        defaultValue: WritingPreferences.defaults.lineSpacing
                    )

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsStepperRow(
                        title: "Paragraph Spacing",
                        subtitle: "Space added after each paragraph",
                        valueText: "\(Int(preferences.paragraphSpacing)) pt",
                        value: $preferences.paragraphSpacing,
                        range: 0...40,
                        step: 1,
                        defaultValue: WritingPreferences.defaults.paragraphSpacing
                    )

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsStepperRow(
                        title: "Editor Width",
                        subtitle: "Maximum line width in the editor",
                        valueText: "\(Int(preferences.editorMaxWidth)) pt",
                        value: $preferences.editorMaxWidth,
                        range: 440...1600,
                        step: 20,
                        defaultValue: WritingPreferences.defaults.editorMaxWidth
                    )
                }

                SettingsSection(title: "Writing", colorScheme: colorScheme) {
                    SettingsRow(
                        title: "Text Alignment",
                        subtitle: "Horizontal alignment for draft paragraphs",
                        isModified: preferences.textAlignment != WritingPreferences.defaults.textAlignment,
                        onReset: { preferences.textAlignment = WritingPreferences.defaults.textAlignment }
                    ) {
                        Picker("", selection: $preferences.textAlignment) {
                            Text("Left").tag("left")
                            Text("Center").tag("center")
                            Text("Right").tag("right")
                            Text("Justified").tag("justified")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsRow(
                        title: "Reveal Drafts on Hover",
                        subtitle: "Show the drafts panel when the pointer reaches the left edge, hide it when you move away",
                        isModified: preferences.edgeRevealNotes != WritingPreferences.defaults.edgeRevealNotes,
                        onReset: { preferences.edgeRevealNotes = WritingPreferences.defaults.edgeRevealNotes }
                    ) {
                        Toggle("", isOn: $preferences.edgeRevealNotes)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    SettingsDivider(colorScheme: colorScheme)

                    SettingsRow(
                        title: "Wrap Code Lines",
                        subtitle: "Wrap long lines in code blocks to fit the editor width",
                        isModified: preferences.codeWordWrap != WritingPreferences.defaults.codeWordWrap,
                        onReset: { preferences.codeWordWrap = WritingPreferences.defaults.codeWordWrap }
                    ) {
                        Toggle("", isOn: $preferences.codeWordWrap)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                SettingsSection(title: "Appearance", colorScheme: colorScheme) {
                    SettingsRow(
                        title: "Color Scheme",
                        subtitle: "Match macOS or choose Light or Dark",
                        isModified: preferences.appearance != WritingPreferences.defaults.appearance,
                        onReset: { preferences.appearance = WritingPreferences.defaults.appearance }
                    ) {
                        Picker("", selection: $preferences.appearance) {
                            Text("System").tag("system")
                            Text("Light").tag("light")
                            Text("Dark").tag("dark")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }

                if hasModifiedSettings {
                    HStack {
                        Spacer()
                        Button {
                            let previous = preferences
                            NeatelleCore.resetWritingPreferences()
                            let defaults = WritingPreferences.load()
                            applyPreferencesWithUndo(from: previous, to: defaults, actionName: "Restore Defaults")
                        } label: {
                            Text("Restore All Defaults")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.primary.opacity(0.86))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background {
                                    Capsule(style: .continuous)
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                                }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(22)
            .background {
                EditorScrollerInstaller(isDark: colorScheme == .dark)
            }
        }
        .frame(width: 580, height: 540)
        .background(colorScheme == .dark ? Color(white: 0.09) : Color(white: 0.96))
        .onAppear {
            lastRecordedPreferences = preferences
            if cachedFontFamilies.isEmpty {
                cachedFontFamilies = NSFontManager.shared.availableFontFamilies.sorted()
            }
        }
        .onDisappear {
            cachedFontFamilies.removeAll(keepingCapacity: false)
            NeatelleCore.releaseIdleMemory()
        }
        .onChange(of: preferences) { _, newValue in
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
        undoManager.registerUndo(withTarget: UndoTargetToken.shared) { _ in
            MainActor.assumeIsolated {
                applyPreferencesWithUndo(from: current, to: previous, actionName: actionName)
            }
        }
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let colorScheme: ColorScheme
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.62))
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                content
            }
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.07), lineWidth: 0.5)
                    )
            }
        }
    }
}

private struct SettingsDivider: View {
    let colorScheme: ColorScheme

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.06))
            .frame(height: 0.5)
            .padding(.horizontal, 14)
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String
    let isModified: Bool
    let onReset: () -> Void
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.92))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.primary.opacity(0.48))
            }

            Spacer(minLength: 8)

            if isModified {
                Button("Reset", action: onReset)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .padding(.trailing, 2)
            }

            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

private struct SettingsStepperRow: View {
    let title: String
    let subtitle: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let defaultValue: Double
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsRow(
            title: title,
            subtitle: subtitle,
            isModified: value != defaultValue,
            onReset: { value = defaultValue }
        ) {
            HStack(spacing: 8) {
                Text(valueText)
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.75))
                    .frame(minWidth: 46, alignment: .trailing)

                HStack(spacing: 2) {
                    Button {
                        value = max(range.lowerBound, value - step)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(value <= range.lowerBound)

                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 0.5, height: 14)

                    Button {
                        value = min(range.upperBound, value + step)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(value >= range.upperBound)
                }
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                }
            }
        }
    }
}
