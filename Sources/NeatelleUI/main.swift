import SwiftUI
import AppKit
import Foundation
import NeatelleCore

@main
struct NeatelleApp: App {
    init() {
        NeatelleCore.setUpdateMessageCallback(neatelleUpdateMessage)
        _ = NeatelleCore.runInstallerIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .systemServices) {
                Button("Check for Updates...") {
                    NeatelleCore.checkForUpdates()
                }
            }
        }
    }
}

struct ContentView: View {
    @State private var title = ""
    @State private var documentText = ""

    var body: some View {
        EditorView(title: $title, documentText: $documentText)
            .frame(minWidth: 700, minHeight: 480)
            .preferredColorScheme(.dark)
            .onAppear {
                NeatelleCore.initialize()
                if let titlePointer = NeatelleCore.title() {
                    title = String(cString: titlePointer)
                }
                if let bodyPointer = NeatelleCore.body() {
                    documentText = String(cString: bodyPointer)
                }
            }
            .onChange(of: title) { newValue in
                NeatelleCore.setTitle(newValue)
            }
            .onChange(of: documentText) { newValue in
                NeatelleCore.setBody(newValue)
            }
            .onDisappear {
                NeatelleCore.save()
            }
    }
}

struct EditorView: View {
    @Binding var title: String
    @Binding var documentText: String

    private let ink = Color(red: 0.86, green: 0.86, blue: 0.84)

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 8) {
                TextField("Untitled", text: $title)
                    .font(.custom("Menlo-Bold", size: 18))
                    .foregroundStyle(ink)
                    .textFieldStyle(.plain)
                    .padding(.bottom, 2)

                TextEditor(text: $documentText)
                    .font(.custom("Menlo-Regular", size: 15))
                    .lineSpacing(4)
                    .foregroundStyle(ink)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, -5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Document text")
            }
            .frame(width: min(geometry.size.width - 100, 760), height: geometry.size.height - 100, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 52)
            .background(Color.black)
        }
        .background(Color.black)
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
