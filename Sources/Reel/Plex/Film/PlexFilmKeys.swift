import AppKit
import SwiftUI

/// The keys of a film's page (arrows: the film before and after; Return: play), and its hold on the window: the page learns which window it
/// is in, and when that comes to the front.
struct PlexFilmKeys: NSViewRepresentable {
    let step: @MainActor (Int, Bool) -> Void
    let play: @MainActor () -> Void
    let attached: @MainActor (NSWindow) -> Void
    let cameToFront: @MainActor () -> Void

    func makeNSView(context: Context) -> PlexFilmKeyView { PlexFilmKeyView() }

    func updateNSView(_ view: PlexFilmKeyView, context: Context) {
        (view.step, view.play, view.attached, view.cameToFront) = (step, play, attached, cameToFront)
    }

    static func dismantleNSView(_ view: PlexFilmKeyView, coordinator: ()) { view.leave() }
}

final class PlexFilmKeyView: NSView {
    var step: @MainActor (Int, Bool) -> Void = { _, _ in }
    var play: @MainActor () -> Void = {}
    var attached: @MainActor (NSWindow) -> Void = { _ in }
    var cameToFront: @MainActor () -> Void = {}
    private var front: NSObjectProtocol?
    private var isLeft = false

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !isLeft else { return }
        front = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cameToFront() }
        }
        // (After the window has taken the keys from the wall beneath. Not from somebody who is typing.)
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isLeft, let window = self.window else { return }
                    self.attached(window)
                    if !(window.firstResponder is NSText) { window.makeFirstResponder(self) }
                }
            }
        }
    }

    func leave() {
        isLeft = true
        if let front { NotificationCenter.default.removeObserver(front) }
        front = nil
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty {
            switch event.keyCode {
            case 123: step(-1, event.isARepeat)
            case 124: step(1, event.isARepeat)
            case 36, 76: if !event.isARepeat { play() }
            default: super.keyDown(with: event)
            }
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, event.keyCode == 36 || event.keyCode == 76, window?.firstResponder === self {
            play()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Says where a part of the page lies, in the window's coordinates, whenever that changes; between times it can be asked (`place`).
struct PlexAnchor: NSViewRepresentable {
    let moved: @MainActor (PlexAnchorView, CGRect, NSWindow) -> Void

    func makeNSView(context: Context) -> PlexAnchorView { PlexAnchorView() }
    func updateNSView(_ view: PlexAnchorView, context: Context) { view.moved = moved }
}

final class PlexAnchorView: NSView {
    var moved: @MainActor (PlexAnchorView, CGRect, NSWindow) -> Void = { _, _, _ in }
    /// nil: it is in no window any more.
    var place: CGRect? { window == nil || bounds.width <= 0 ? nil : convert(bounds, to: nil) }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); tell() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tell() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func setFrameOrigin(_ newOrigin: NSPoint) { super.setFrameOrigin(newOrigin); needsLayout = true }

    private func tell() {
        // (After the pass of layout that is under way: only then is the view where it stays.)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, let place = self.place else { return }
                self.moved(self, place, window)
            }
        }
    }
}
