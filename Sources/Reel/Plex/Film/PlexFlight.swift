import AppKit
import Observation
import QuartzCore

/// The poster's way between its place on the wall and its place on a page or in the look: one layer with the picture that is decoded already,
/// moved by Core Animation, so that it keeps the display's rate while the page is built. The wall is neither taken apart nor drawn again.
@MainActor
@Observable
final class PlexFlight {
    static let shared = PlexFlight()
    nonisolated static let out = 0.35, back = 0.28, fade = 0.15
    /// The part of the way on which poster and panel melt into each other.
    nonisolated static let melting = 0.08

    /// What goes along under the poster, exactly as large as it (the look's panel): the poster opens into it at the end of the way, or closes over it at the start.
    struct Under {
        let view: NSView
        let opens: Bool
    }

    /// Titles whose poster is in the air: their own place draws nothing meanwhile.
    private(set) var flying: Set<PlexItemID> = []
    /// Every time is multiplied by it: captures of a movement slow it down.
    @ObservationIgnored var pace = 1.0
    /// Tests set it; else the Mac's own setting.
    @ObservationIgnored var reduceMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @ObservationIgnored private var poster: (id: PlexItemID, layer: CALayer, under: Under?, turn: Int, done: () -> Void, start: CGRect)?
    @ObservationIgnored private var turns = 0

    /// Where the flying poster is now, in its window (tests, and a flight that is turned around).
    var frame: CGRect? {
        guard let poster else { return nil }
        // (Nothing of it was on the screen yet: it is still where it starts.)
        return poster.layer.presentation()?.frame ?? poster.start
    }

    /// `from` and `to` in the window's coordinates. false: nothing flies (Reduce Motion, or nothing to show): a short fade does instead.
    @discardableResult
    func fly(_ id: PlexItemID, image: CGImage?, from: CGRect, to: CGRect, in window: NSWindow, seconds: Double, radius: (from: CGFloat, to: CGFloat) = (6, 8), over under: Under? = nil, done: @escaping () -> Void = {}) -> Bool {
        let seconds = seconds * pace
        // Turned around in the middle: from where it is.
        let now = poster?.id == id ? frame : nil
        let opacity = now == nil ? nil : poster?.layer.presentation()?.opacity
        let panelOpacity = under?.view.layer?.presentation()?.opacity
        land()
        guard !reduceMotion(), let image, let stage = PlexFlightPane.of(window) else { done(); return false }
        let start = now ?? stage.convert(from, from: nil)
        let end = stage.convert(to, from: nil)
        turns += 1
        let turn = turns
        let layer = CALayer()
        layer.contents = image
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.cornerRadius = radius.to
        layer.frame = end
        stage.layer?.addSublayer(layer)
        poster = (id, layer, under, turn, done, start)
        flying.insert(id)
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        let move = CAAnimationGroup()
        let place = CABasicAnimation(keyPath: "position")
        place.fromValue = NSValue(point: NSPoint(x: start.midX, y: start.midY))
        let size = CABasicAnimation(keyPath: "bounds.size")
        size.fromValue = NSValue(size: start.size)
        let corner = CABasicAnimation(keyPath: "cornerRadius")
        corner.fromValue = radius.from
        for one in [place, size, corner] { (one.duration, one.timingFunction) = (seconds, timing) }
        move.animations = [place, size, corner]
        move.duration = seconds
        if let under {
            let melting = min(Self.melting * pace, seconds)
            move.animations?.append(Self.melt(from: under.opens ? 1 : opacity ?? 0, to: under.opens ? 0 : 1, at: under.opens ? seconds - melting : 0, melting))
            layer.opacity = under.opens ? 0 : 1
            // (Its shadow comes while the poster still covers it, and has gone when it is as small as the poster.)
            let shade = Self.melt(from: under.opens ? 0 : panelOpacity ?? 1, to: under.opens ? 1 : 0, at: under.opens ? 0 : melting, seconds - melting)
            Self.carry(under, from: start, to: end, seconds, timing, shade)
        }
        layer.add(move, forKey: "flight")
        // (A timer of our own and no completion block: that one is not called for a window that is not on screen.)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated { if self?.poster?.turn == turn { self?.land() } }
        }
        return true
    }

    private static func melt(from: Float, to: Float, at begin: Double, _ seconds: Double) -> CABasicAnimation {
        let melt = CABasicAnimation(keyPath: "opacity")
        (melt.fromValue, melt.toValue) = (from, to)
        (melt.beginTime, melt.duration, melt.fillMode) = (begin, seconds, .both)
        return melt
    }

    /// The panel stands where it belongs; only what is seen of it is moved and stretched. (It lies on a view of the same size as the pane, so both have the same coordinates.)
    private static func carry(_ under: Under, from: CGRect, to: CGRect, _ seconds: Double, _ timing: CAMediaTimingFunction, _ shade: CABasicAnimation) {
        guard let layer = under.view.layer else { return }
        let home = under.view.frame, anchor = layer.anchorPoint
        guard home.width > 0, home.height > 0 else { return }
        func way(_ place: CGRect) -> CATransform3D {
            let (across, up) = (place.width / home.width, place.height / home.height)
            let shift = CATransform3DMakeTranslation(place.minX + anchor.x * place.width - home.minX - anchor.x * home.width, place.minY + anchor.y * place.height - home.minY - anchor.y * home.height, 0)
            return CATransform3DScale(shift, across, up, 1)
        }
        let go = CABasicAnimation(keyPath: "transform")
        (go.fromValue, go.toValue) = (NSValue(caTransform3D: way(from)), NSValue(caTransform3D: way(to)))
        (go.duration, go.timingFunction) = (seconds, timing)
        let both = CAAnimationGroup()
        both.animations = [go, shade]
        both.duration = seconds
        // (A panel that closes stays small and unseen until it is taken away.)
        (both.fillMode, both.isRemovedOnCompletion) = (.forwards, under.opens)
        go.fillMode = .forwards
        layer.add(both, forKey: "flight")
    }

    /// The flight ends where it was going.
    func land() {
        guard let now = poster else { return }
        poster = nil
        if let under = now.under, under.opens { under.view.layer?.removeAnimation(forKey: "flight") }
        now.layer.removeFromSuperlayer()
        flying.remove(now.id)
        now.done()
    }

    /// Pictures of what was just hidden (the wall, the page's wide picture), laid over the window and faded out. Only their pictures: nothing is drawn again.
    func fadeAway(_ pictures: [(image: Any?, frame: CGRect, radius: CGFloat)], in window: NSWindow, seconds: Double = PlexFlight.fade, goesDown: Bool = false) {
        let seconds = seconds * pace
        guard !pictures.isEmpty, let stage = PlexFlightPane.of(window) else { return }
        let group = CALayer()
        group.frame = stage.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for one in pictures {
            let layer = CALayer()
            layer.contents = one.image
            layer.contentsGravity = .resizeAspectFill
            layer.masksToBounds = true
            layer.cornerRadius = one.radius
            layer.frame = stage.convert(one.frame, from: nil)
            // (The page's wide picture ends softly, and so does what is left of it.)
            if goesDown {
                let mask = CAGradientLayer()
                mask.frame = layer.bounds
                mask.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1)]
                mask.locations = [0, 0.3, 1]
                layer.mask = mask
            }
            group.addSublayer(layer)
        }
        group.opacity = 0
        // (Under the flying poster.)
        stage.layer?.insertSublayer(group, at: 0)
        CATransaction.commit()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.duration = seconds
        group.add(fade, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { group.removeFromSuperlayer() }
    }
}

/// The glass pane the flights happen on: over everything in the window, never in the way of the pointer.
final class PlexFlightPane: NSView {
    /// Above the window's content and under its toolbar. (Beside the content view, not in it: a split view would take it for a column.)
    static func of(_ window: NSWindow) -> PlexFlightPane? {
        guard let content = window.contentView, let frame = content.superview else { return nil }
        if let known = frame.subviews.compactMap({ $0 as? PlexFlightPane }).first { return known }
        let stage = PlexFlightPane(frame: content.frame)
        stage.autoresizingMask = [.width, .height]
        stage.wantsLayer = true
        frame.addSubview(stage, positioned: .above, relativeTo: content)
        return stage
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Where a poster lies on the wall that is there, in the window's coordinates; nil when it is not in view.
@MainActor
enum PlexWallSpot {
    static func wall(_ window: NSWindow, _ catalog: PlexCatalog?) -> PlexWallGrid? {
        catalog.flatMap { PlexCommands.wall(in: window.contentView, of: $0) }
    }

    static func poster(_ index: Int, on grid: PlexWallGrid) -> CGRect? {
        guard index >= 0, index < grid.geometry.count else { return nil }
        let cell = grid.geometry.frame(index)
        let poster = CGRect(x: cell.minX, y: cell.minY, width: grid.geometry.posterWidth, height: grid.geometry.posterHeight)
        return seen(on: grid).intersects(poster) ? place(poster, on: grid) : nil
    }

    /// A hidden scroll view gives up its inset under the toolbar, and what it holds slides up by as much: that is how far it is off now.
    private static func lost(_ grid: PlexWallGrid) -> CGFloat {
        guard let window = grid.window, let scroll = grid.enclosingScrollView else { return 0 }
        return max(0, window.frame.height - window.contentLayoutRect.maxY - scroll.contentInsets.top)
    }

    /// Where a part of the wall lies in the window when the wall is seen.
    private static func place(_ part: CGRect, on grid: PlexWallGrid) -> CGRect { grid.convert(part, to: nil).offsetBy(dx: 0, dy: -lost(grid)) }

    /// What the wall shows when it is seen. Asked of its scroll view: the wall beneath a page is hidden, and a hidden view says it shows nothing.
    static func seen(on grid: PlexWallGrid) -> CGRect { (grid.enclosingScrollView?.documentVisibleRect ?? grid.visibleRect).offsetBy(dx: 0, dy: -lost(grid)) }

    /// The pictures and words of what the wall shows, for the fade over the page that replaces it.
    static func pictures(on grid: PlexWallGrid, without index: Int?) -> [(image: Any?, frame: CGRect, radius: CGFloat)] {
        var found: [(Any?, CGRect, CGFloat)] = []
        for (at, cell) in grid.cells {
            guard seen(on: grid).intersects(grid.geometry.frame(at)) else { continue }
            let box = grid.geometry.frame(at)
            if at != index, let spot = poster(at, on: grid) { found.append((cell.picture.contents, spot, 6)) }
            if cell.words.contents != nil {
                let words = cell.words.frame.offsetBy(dx: box.minX, dy: box.minY)
                found.append((cell.words.contents, place(words, on: grid), 0))
            }
        }
        return found
    }
}
