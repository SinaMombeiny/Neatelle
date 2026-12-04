import SwiftUI
import SNoteCore
import AppKit
import QuartzCore

@main
struct SNoteApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
    }
}

struct ContentView: View {
    @State private var title = ""
    @State private var documentText = ""
    @State private var pendingSave: Task<Void, Never>?
    @State private var isReady = false

    var body: some View {
        EditorView(
            title: $title,
            documentText: $documentText,
            isReady: isReady
        )
        .frame(minWidth: 700, minHeight: 480)
        .preferredColorScheme(.dark)
        .background(WindowAccessor())
        .onAppear {
            SNoteCore.initialize()
            if let titlePointer = SNoteCore.title() {
                title = String(cString: titlePointer)
            }
            if let bodyPointer = SNoteCore.body() {
                documentText = String(cString: bodyPointer)
            }

            DispatchQueue.main.async {
                withAnimation(.easeInOut(duration: 0.9)) {
                    isReady = true
                }
            }
        }
        .onChange(of: title) { newValue in
            SNoteCore.setTitle(newValue)
            scheduleSave()
        }
        .onChange(of: documentText) { newValue in
            SNoteCore.setBody(newValue)
            scheduleSave()
        }
        .onDisappear {
            pendingSave?.cancel()
            SNoteCore.save()
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task {
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            SNoteCore.save()
        }
    }
}

struct EditorView: View {
    @Binding var title: String
    @Binding var documentText: String
    let isReady: Bool

    private let ink = Color(red: 0.86, green: 0.86, blue: 0.84)
    private let caret = NSColor(calibratedRed: 0.48, green: 0.91, blue: 0.82, alpha: 1)

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 8) {
                TextField("Untitled", text: $title)
                    .font(.custom("Menlo-Bold", size: 18))
                    .foregroundStyle(ink)
                    .textFieldStyle(.plain)
                    .padding(.bottom, 2)

                SoftTextEditor(
                    text: $documentText,
                    font: NSFont(name: "Menlo-Regular", size: 15)
                        ?? .monospacedSystemFont(ofSize: 15, weight: .regular),
                    textColor: NSColor(calibratedWhite: 0.86, alpha: 1),
                    caretColor: caret
                )
                .padding(.horizontal, -5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(isReady ? 1 : 0)
                .animation(.easeInOut(duration: 0.9), value: isReady)
                .accessibilityLabel("Document text")
            }
            .frame(
                width: min(geometry.size.width - 100, 760),
                height: geometry.size.height - 100,
                alignment: .topLeading
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 52)
            .background(Color.black)
        }
        .background(Color.black)
    }
}

private struct SoftTextEditor: NSViewRepresentable {
    @Binding var text: String
    let font: NSFont
    let textColor: NSColor
    let caretColor: NSColor

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(
            containerSize: NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        )
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let textView = SoftCaretTextView(frame: .zero, textContainer: textContainer)
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = font
        textView.textColor = textColor
        textView.insertionPointColor = caretColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 0, height: 5)
        textView.setAccessibilityLabel("Document text")

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textView.typingAttributes[.paragraphStyle] = paragraph
        if !text.isEmpty {
            textView.textStorage?.addAttribute(
                .paragraphStyle,
                value: paragraph,
                range: NSRange(location: 0, length: (text as NSString).length)
            )
        }

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? SoftCaretTextView else { return }

        textView.font = font
        textView.textColor = textColor
        textView.insertionPointColor = caretColor
        guard textView.string != text else { return }

        let oldSelection = textView.selectedRange()
        textView.string = text
        let newLength = (text as NSString).length
        let location = min(oldSelection.location, newLength)
        textView.setSelectedRange(NSRange(location: location, length: 0))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        weak var textView: NSTextView?

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if text.wrappedValue != textView.string {
                text.wrappedValue = textView.string
            }
        }
    }
}

private final class SoftCaretTextView: NSTextView {
    private var caretLayer: CALayer?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        installCaretLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installCaretLayer()
    }

    private func installCaretLayer() {
        wantsLayer = true
        guard let rootLayer = layer else { return }
        rootLayer.isGeometryFlipped = isFlipped

        let layer = CALayer()
        layer.opacity = 0
        layer.cornerRadius = 1
        rootLayer.addSublayer(layer)
        caretLayer = layer
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn: Bool) {
        guard let caretLayer else {
            super.drawInsertionPoint(in: rect, color: color, turnedOn: turnedOn)
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caretLayer.frame = NSRect(
            x: rect.minX,
            y: rect.minY,
            width: max(rect.width, 1.5),
            height: rect.height
        )
        caretLayer.backgroundColor = color.cgColor
        CATransaction.commit()

        let currentOpacity = caretLayer.presentation()?.opacity ?? caretLayer.opacity
        let targetOpacity: Float = turnedOn ? 1 : 0
        caretLayer.removeAnimation(forKey: "softCaretFade")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = currentOpacity
        fade.toValue = targetOpacity
        fade.duration = 0.22
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        caretLayer.add(fade, forKey: "softCaretFade")
        caretLayer.opacity = targetOpacity
    }
}

private struct WindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()

        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.backgroundColor = NSColor.black
            window.isOpaque = true
        }

        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
