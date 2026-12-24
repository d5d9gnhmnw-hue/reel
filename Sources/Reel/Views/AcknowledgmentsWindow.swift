import AppKit
import SwiftUI

/// Help ▸ Acknowledgments: the libraries in this copy of Reel and their license texts, as tools/make-acknowledgments.py
/// wrote them into the app when it was built.
@MainActor
enum AcknowledgmentsWindow {
    private static var window: NSWindow?

    /// A build without the file (`swift run`, the tests) says so.
    static func text(in bundle: Bundle = .main) -> String {
        if let url = bundle.url(forResource: "Acknowledgments", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty { return text }
        return "This build carries no license texts. The file is written when the app is built with build-app.sh."
    }

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "Acknowledgments"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: ScrollingText(text: text()).reelHDREnvironment())
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 620, height: 520)
        panel.contentView = host
        panel.contentMinSize = NSSize(width: 420, height: 320)
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil }
        }
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// A text view, not a SwiftUI Text: the license texts are a few thousand lines.
    static func scrollingText(_ text: String) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 620, height: 520)
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.textContainerInset = NSSize(width: 16, height: 16)
            view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            view.textColor = .labelColor
            view.string = text
        }
        return scroll
    }

    /// The text as part of a window with Interface HDR: AppKit draws it, so it is raised as a whole and its background lies behind it.
    private struct ScrollingText: View {
        let text: String

        var body: some View {
            LicenseText(text: text)
                .hdrControl()
                .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private struct LicenseText: NSViewRepresentable {
        let text: String

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = AcknowledgmentsWindow.scrollingText(text)
            scroll.drawsBackground = false
            (scroll.documentView as? NSTextView)?.drawsBackground = false
            return scroll
        }

        func updateNSView(_ nsView: NSScrollView, context: Context) {}
    }
}
