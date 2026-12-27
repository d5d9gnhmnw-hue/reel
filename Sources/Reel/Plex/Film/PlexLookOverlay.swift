import AppKit
import Observation
import SwiftUI

/// The look over a window (design 8): Space lifts the poster to the middle, Space, Escape or a click beside it puts it back, the arrows go
/// on through the wall beneath. It asks the server nothing but what it shows, and tells it nothing.
@MainActor
final class PlexLookOverlay: NSView {
    static let width: CGFloat = 760, share: CGFloat = 0.86
    nonisolated static let outTime = 0.22, backTime = 0.18
    /// A held key passes films by: the server is asked for the one it stops at.
    static var rest = Duration.milliseconds(150)

    let model: PlexFilmModel
    private weak var host: PlexWindow?
    private weak var grid: PlexWallGrid?
    private let shade = CALayer()
    private let panel = NSView()
    private var loading: Task<Void, Never>?
    /// What had the keys: it has them again afterward.
    private weak var before: NSResponder?
    private var keys: NSKeyValueObservation?
    private(set) var isClosing = false

    static func current(in window: NSWindow) -> PlexLookOverlay? {
        window.contentView?.superview?.subviews.compactMap { $0 as? PlexLookOverlay }.first { !$0.isClosing }
    }

    /// The closure the wall gets for Space (design 8).
    static func toggle(_ title: PlexTitle, in window: PlexWindow) {
        if let shown = current(in: window) { shown.close() } else { open(title, in: window) }
    }

    @discardableResult
    static func open(_ title: PlexTitle, in window: PlexWindow) -> PlexLookOverlay? {
        guard current(in: window) == nil, let desk = window.house.desk, let content = window.contentView, let frame = content.superview else { return nil }
        let catalog = PlexCommands.catalog(window)
        let model = PlexFilmModel(desk: desk, catalog: catalog, id: title.id)
        // (A title that is not on this wall, from a card elsewhere: the arrows then have nowhere to go.)
        if model.known == nil { model.adopt(title) }
        let overlay = PlexLookOverlay(model: model, window: window, frame: content.frame)
        overlay.grid = PlexWallSpot.wall(window, catalog)
        frame.addSubview(overlay, positioned: .above, relativeTo: content)
        if let stage = PlexFlightPane.of(window) { frame.addSubview(stage, positioned: .above, relativeTo: overlay) }
        overlay.appear()
        return overlay
    }

    private init(model: PlexFilmModel, window: PlexWindow, frame: CGRect) {
        self.model = model
        host = window
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        shade.backgroundColor = CGColor(gray: 0, alpha: 0.6)
        shade.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        shade.frame = bounds
        layer?.addSublayer(shade)
        let view = PlexWindow.lit(PlexLook(model: model, isStale: { [weak window] in window?.house.isStale ?? true }) { [weak self] in self?.play() }, light: window.light)
        view.sizingOptions = []
        view.autoresizingMask = [.width, .height]
        panel.wantsLayer = true
        panel.shadow = NSShadow()
        panel.layer?.shadowOpacity = 0.45
        panel.layer?.shadowRadius = 40
        panel.layer?.shadowOffset = CGSize(width: 0, height: -12)
        panel.frame = panelFrame
        view.frame = panel.bounds
        panel.addSubview(view)
        addSubview(panel)
    }

    required init?(coder: NSCoder) { nil }

    var panelFrame: CGRect {
        var wide = min(Self.width, bounds.width * Self.share)
        var tall = wide * 9 / 16
        if tall > bounds.height - 40 { tall = max(0, bounds.height - 40); wide = tall * 16 / 9 }
        return CGRect(x: (bounds.width - wide) / 2, y: (bounds.height - tall) / 2, width: wide, height: tall).integral
    }

    override func layout() {
        super.layout()
        panel.frame = panelFrame
        panel.layer?.shadowPath = CGPath(roundedRect: panel.bounds, cornerWidth: 20, cornerHeight: 20, transform: nil)
    }

    override var acceptsFirstResponder: Bool { true }

    private func appear() {
        guard let window = host else { return }
        layoutSubtreeIfNeeded()
        if let grid, let index = model.index, grid.cursorIndex != index { grid.select(index) }
        before = window.firstResponder
        window.makeFirstResponder(self)
        watch(window)
        let target = convert(panel.frame, to: nil)
        let seconds = Self.outTime
        var flew = false
        if let from = spot, let image = model.poster {
            // (The panel is there from the start, under the poster, so that nothing shows through when the poster has opened into it.)
            flew = PlexFlight.shared.fly(model.id, image: image, from: from, to: target, in: window, seconds: seconds, radius: (6, 20), over: .init(view: panel, opens: true))
        }
        if !flew { panel.alphaValue = 0; reveal() }
        fade(shade, from: 0, to: 1, flew ? seconds : PlexFlight.fade)
        load(after: .zero)
    }

    private func reveal() {
        guard !isClosing else { return }
        NSAnimationContext.runAnimationGroup { group in
            group.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    private var spot: CGRect? {
        guard let grid, let index = model.index else { return nil }
        return PlexWallSpot.poster(index, on: grid)
    }

    private func fade(_ layer: CALayer, from: Float, to: Float, _ seconds: Double) {
        layer.opacity = to
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.duration = seconds * PlexFlight.shared.pace
        layer.add(animation, forKey: "fade")
    }

    private func load(after rest: Duration) {
        loading?.cancel()
        loading = Task { [model] in
            if rest > .zero { try? await Task.sleep(for: rest) }
            guard !Task.isCancelled else { return }
            await model.load {
                try? await Task.sleep(for: Self.rest)
                if !Task.isCancelled { model.readyNeighbors() }
            }
        }
    }

    /// Another place in the window, or no server any more: the look belongs to what it was opened on.
    private func watch(_ window: PlexWindow) {
        withObservationTracking { _ = (window.navigation.place, window.house.showsServer) } onChange: { [weak self] in
            Task { @MainActor in self?.close(flying: false) }
        }
        // A search begins (Command-F, or a click into the field): it is the wall beneath that is searched.
        keys = window.observe(\.firstResponder) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.host?.firstResponder is NSText { self.close(flying: false) } } }
        }
    }

    func close(flying: Bool = true) {
        guard !isClosing else { return }
        isClosing = true
        keys = nil
        loading?.cancel()
        guard let window = host else { removeFromSuperview(); return }
        if window.firstResponder === self { window.makeFirstResponder(grid?.window === window && window.isOnWall ? grid : (before as? NSView)?.window === window ? before : nil) }
        let from = convert(panel.frame, to: nil)
        var seconds = PlexFlight.fade
        if flying, let to = spot, let image = model.poster,
           PlexFlight.shared.fly(model.id, image: image, from: from, to: to, in: window, seconds: Self.backTime, radius: (20, 6), over: .init(view: panel, opens: false)) {
            seconds = Self.backTime
        } else {
            PlexFlight.shared.land()
            NSAnimationContext.runAnimationGroup { group in
                group.duration = seconds
                panel.animator().alphaValue = 0
            }
        }
        fade(shade, from: shade.presentation()?.opacity ?? 1, to: 0, seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds * PlexFlight.shared.pace) { MainActor.assumeIsolated { self.removeFromSuperview() } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { isClosing ? nil : super.hitTest(point) }

    override func mouseDown(with event: NSEvent) {
        if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }

    override func scrollWheel(with event: NSEvent) {}

    // MARK: Keys

    /// The arrows go on through the wall; the panel stays.
    func move(_ move: PlexWallSelection.Move, held: Bool = false) {
        guard let grid, let catalog = model.catalog else { return }
        grid.go(move, shift: false)
        guard let index = grid.cursorIndex, let title = catalog.title(at: index), title.id != model.id else { return }
        PlexFlight.shared.land()
        panel.alphaValue = 1
        model.isHeld = held
        model.go(to: title, at: index)
        load(after: held ? Self.rest : .zero)
    }

    private func play(from start: PlexStart = .resume) {
        guard let title = model.title, model.mayStart(isStale: host?.house.isStale ?? true) else { return }
        if model.version != nil {
            PlexFilmPlay.play(model, from: start)
        } else {
            // (The server has not said what the file is yet: the player asks for it.)
            PlexPlayer.play([PlexPlayable(item: title.id, title: title.title, duration: model.duration)], from: start, server: model.desk.server.id)
        }
        close(flying: false)
    }

    private func openPage() {
        guard let window = host, let title = model.title else { return }
        close(flying: false)
        PlexCommands.open(title, in: window)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        if flags == .command {
            if event.keyCode == 36 || event.keyCode == 76 { play() } else { super.keyDown(with: event) }
            return
        }
        guard flags.isEmpty else { super.keyDown(with: event); return }
        let moves: [UInt16: PlexWallSelection.Move] = [123: .left, 124: .right, 126: .up, 125: .down, 115: .home, 119: .end, 116: .pageUp, 121: .pageDown]
        if let move = moves[event.keyCode] { self.move(move, held: event.isARepeat); return }
        switch event.keyCode {
        case 49, 53: if !event.isARepeat { close() }
        case 36, 76: openPage()
        default: break   // A letter is not meant for the wall behind.
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]) == .command, event.keyCode == 36 || event.keyCode == 76, window?.firstResponder === self {
            play()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { close() }
}
