import AppKit
import SwiftUI

// Interface HDR for the title of a window. The title bar belongs to macOS and lies outside the window's content; its text field ends at SDR white whatever
// color it is given. While the interface is raised, Reel therefore draws the same words in the same place, above the field, and makes the field itself
// transparent. The field stays where it is: the title bar keeps its layout, and a click with ⌘ on the title of a film still shows its folders. With the
// interface inactive nothing of this is there and the system's title shows; so it does in a light window, whose title is black and has nothing to raise.
//
// `HDRDisplayWatcher` has one of these for its window, so every window with Reel's interface gets it. If a later macOS builds its title bar differently and no
// title is found, the system's own title simply stays.

@MainActor
final class HDRWindowTitle {
    private weak var window: NSWindow?
    private var hdr = HDRInterface.off
    private weak var field: NSTextField?
    private var cover: HDRTitleCover?
    private var changes: [NSKeyValueObservation] = []
    private var tokens: [NSObjectProtocol] = []

    /// The words drawn above SDR white right now; nil while the system's title shows (for the tests).
    var shown: String? { cover?.superview == nil ? nil : cover?.text }

    isolated deinit { detach() }

    func attach(_ window: NSWindow?) {
        guard window !== self.window else { return }
        detach()
        // A panel of the system with something of Reel's in it keeps its own title.
        guard let window, !(window is NSSavePanel) else { return }
        self.window = window
        // The title bar has the new words, or the new look, a moment after the window.
        let later: @Sendable () -> Void = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } } }
        changes = [window.observe(\.title) { _, _ in later() }, window.observe(\.effectiveAppearance) { _, _ in later() }]
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didDeminiaturizeNotification] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.update() } })
        }
        update()
    }

    func show(_ hdr: HDRInterface) {
        guard hdr != self.hdr else { return }
        self.hdr = hdr
        update()
    }

    private func detach() {
        changes = []
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens = []
        uncover()
        window = nil
    }

    /// The system's title again.
    private func uncover() {
        cover?.removeFromSuperview()
        cover = nil
        field?.alphaValue = 1
        field = nil
    }

    /// `again`: how often the title may still be looked for (a toolbar builds its title a moment after the window is there).
    private func update(again: Int = 5) {
        guard hdr.isActive, let window, window.titleVisibility == .visible, !window.title.isEmpty, window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
              let bar = window.standardWindowButton(.closeButton)?.superview else { uncover(); return }
        guard let field = Self.titleField(in: bar, title: window.title) else {
            uncover()
            if again > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in MainActor.assumeIsolated { if self?.cover == nil { self?.update(again: again - 1) } } } }
            return
        }
        if field !== self.field { self.field?.alphaValue = 1; self.field = field }
        let cover = self.cover ?? HDRTitleCover()
        self.cover = cover
        if cover.superview !== bar {
            cover.frame = bar.bounds
            cover.autoresizingMask = [.width, .height]
            bar.addSubview(cover)
        }
        // A plain title bar dims its title while another window is in front. macOS dims a toolbar's title too, but the setting is for all the time.
        cover.show(field, hdr: hdr, dimsBehind: window.toolbar == nil)
        field.alphaValue = 0
    }

    /// The text field with the window's title: in the title bar itself, or in the toolbar in it.
    private static func titleField(in bar: NSView, title: String) -> NSTextField? {
        var queue = [bar]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let field = view as? NSTextField, field.stringValue == title, !field.isHiddenOrHasHiddenAncestor { return field }
            if !(view is HDRTitleCover) { queue += view.subviews }
        }
        return nil
    }
}

/// Lies over the title bar, takes no clicks, and draws the title where the system's own is.
private final class HDRTitleCover: NSView {
    private weak var field: NSTextField?
    private var host: NSHostingView<HDRTitleText>?
    private var move: NSObjectProtocol?
    private(set) var text = ""

    isolated deinit { if let move { NotificationCenter.default.removeObserver(move) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { true }

    func show(_ field: NSTextField, hdr: HDRInterface, dimsBehind: Bool) {
        if field !== self.field {
            self.field = field
            if let move { NotificationCenter.default.removeObserver(move) }
            // The title moves when the picture of the file comes beside it, and grows with the window.
            field.postsFrameChangedNotifications = true
            move = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: field, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.needsLayout = true } }
        }
        text = field.stringValue
        let view = HDRTitleText(title: text, font: field.font ?? .titleBarFont(ofSize: 0), hdr: hdr, dimsBehind: dimsBehind)
        if let host {
            host.rootView = view
        } else {
            let made = NSHostingView(rootView: view)   // HDR-exempt: the title has the interface of its window, whose request it shares
            made.sizingOptions = []
            made.safeAreaRegions = []
            addSubview(made)
            host = made
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let field, field.window === window, let host else { host?.isHidden = true; return }
        host.isHidden = false
        host.frame = convert(field.bounds, from: field)
    }
}

private struct HDRTitleText: View {
    let title: String
    let font: NSFont
    let hdr: HDRInterface
    let dimsBehind: Bool
    @Environment(\.appearsActive) private var isInFront

    /// Behind another window the title is gray. As a solid gray: the system's see-through one would mix with the dark bar and lose half of its brightness.
    private var color: HDRForeground { isInFront || !dimsBehind ? .hdrPrimary : .hdrGray(0.62) }

    var body: some View {
        Text(title)
            .font(Font(font))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 2)   // the text field's own margin
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .environment(\.hdrInterface, hdr)
    }
}
