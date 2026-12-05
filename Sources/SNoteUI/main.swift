import SwiftUI
import SNoteCore

@main
struct SNoteApp: App {
    init() {
        _ = SNoteUpdater.runInstallerIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .systemServices) {
                Button("Update SNote") {
                    SNoteUpdater.shared.checkForUpdates()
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
                SNoteCore.initialize()
                if let titlePointer = SNoteCore.title() {
                    title = String(cString: titlePointer)
                }
                if let bodyPointer = SNoteCore.body() {
                    documentText = String(cString: bodyPointer)
                }
            }
            .onChange(of: title) { newValue in
                SNoteCore.setTitle(newValue)
            }
            .onChange(of: documentText) { newValue in
                SNoteCore.setBody(newValue)
            }
            .onDisappear {
                SNoteCore.save()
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
