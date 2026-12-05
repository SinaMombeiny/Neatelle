import SwiftUI
import AppKit
import Foundation
import SNoteCore

@main
struct SNoteApp: App {
    init() {
        SNoteCore.setUpdateMessageCallback(snoteUpdateMessage)
        _ = SNoteCore.runInstallerIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .systemServices) {
                Button("Check for Updates...") {
                    SNoteCore.checkForUpdates()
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
            .overlay {
                TitlebarGlassAccessor()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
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

private struct TitlebarGlassAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> TitlebarGlassHostView {
        TitlebarGlassHostView()
    }

    func updateNSView(_ nsView: TitlebarGlassHostView, context: Context) {
        nsView.installGlassIfNeeded()
    }
}

private final class TitlebarGlassHostView: NSView {
    private weak var glassView: TrafficLightGlassView?

    override var intrinsicContentSize: NSSize {
        .zero
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            self?.installGlassIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        installGlassIfNeeded()
    }

    func installGlassIfNeeded() {
        guard let window,
              let closeButton = window.standardWindowButton(.closeButton),
              let parent = closeButton.superview
        else {
            return
        }

        let buttons = [
            closeButton,
            window.standardWindowButton(.miniaturizeButton),
            window.standardWindowButton(.zoomButton)
        ].compactMap { $0 }

        let glass: TrafficLightGlassView
        if let existing = glassView, existing.superview === parent {
            glass = existing
        } else {
            glass = TrafficLightGlassView()
            glass.material = .titlebar
            glass.blendingMode = .withinWindow
            glass.state = .followsWindowActiveState
            glass.wantsLayer = true
            glass.layer?.cornerRadius = 18
            glass.layer?.masksToBounds = true
            parent.addSubview(glass, positioned: .below, relativeTo: nil)
            glassView = glass
        }

        let buttonBounds = buttons
            .map { $0.convert($0.bounds, to: parent) }
            .reduce(NSRect.null) { $0.union($1) }
        guard !buttonBounds.isNull else { return }

        glass.frame = buttonBounds.insetBy(dx: -12, dy: -8)
    }
}

private final class TrafficLightGlassView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@_cdecl("SNoteUpdateMessage")
private func snoteUpdateMessage(_ title: UnsafePointer<CChar>?, _ message: UnsafePointer<CChar>?) {
    let alertTitle = title.map(String.init(cString:)) ?? "Update SNote"
    let alertMessage = message.map(String.init(cString:)) ?? "SNote could not complete the update."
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
