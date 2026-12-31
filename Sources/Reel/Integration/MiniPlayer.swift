import AppKit

// View ▸ Mini Video Player: the same player window, made small and kept above other windows, parked in a corner of the screen.
//
// It is a state of the window, not a second window: the video layer, the engine and the control bar stay where they are (so nothing is rebuilt,
// no picture is re-created, nothing about playback changes), and leaving the mode puts the window back exactly where and how big it was.
// What it adds to Float on Top (which stays as it is): a small default size in the video's own shape, a remembered width and corner, a place on
// every Space and beside full-screen apps, and a refusal to be sized off the screen. The controls are the window's own bar, which already shows on
// hover and fits its buttons to the width (ControlBarLayout), so no button changes size or place when clicked.

/// Which corner of the screen the mini player parks in.
enum MiniCorner: String, CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
}

/// The arithmetic of the mini player: pure, so every case is a test. Rectangles use screen coordinates with the origin at the bottom left.
enum MiniPlayerLayout {
    static let minimumWidth: CGFloat = 240
    static let maximumWidth: CGFloat = 640
    static let defaultWidth: CGFloat = 320
    static let margin: CGFloat = 16
    static let defaultCorner = MiniCorner.bottomRight
    /// The window never takes more than this share of the screen's height or width.
    static let screenShare: CGFloat = 0.5

    /// A picture shape that is usable: positive, finite and not absurd (otherwise 16:9).
    static func sanitized(_ aspect: CGSize) -> CGSize {
        guard aspect.width.isFinite, aspect.height.isFinite, aspect.width > 0, aspect.height > 0 else { return CGSize(width: 16, height: 9) }
        let ratio = aspect.width / aspect.height
        return ratio < 0.2 || ratio > 8 ? CGSize(width: 16, height: 9) : aspect
    }

    /// The width to use: `requested` (or the default), kept between the least and most, and small enough that the height fits half the screen.
    static func width(requested: CGFloat?, aspect: CGSize, in screen: CGRect) -> CGFloat {
        let shape = sanitized(aspect)
        var width = requested.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? defaultWidth
        width = min(width, maximumWidth, screen.width * screenShare, screen.height * screenShare * shape.width / shape.height)
        return max(minimumWidth, width.rounded())
    }

    /// The window frame for `width` in the video's shape, parked at `corner` with the margin to the screen's edges.
    static func frame(width requested: CGFloat?, aspect: CGSize, corner: MiniCorner, in screen: CGRect) -> CGRect {
        let shape = sanitized(aspect)
        let width = self.width(requested: requested, aspect: shape, in: screen)
        let height = (width * shape.height / shape.width).rounded()
        let x = (corner == .topLeft || corner == .bottomLeft) ? screen.minX + margin : screen.maxX - margin - width
        let y = (corner == .bottomLeft || corner == .bottomRight) ? screen.minY + margin : screen.maxY - margin - height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// The corner a frame is nearest to (by its center), so a window dragged anywhere is remembered as the corner it was left closest to.
    static func corner(of frame: CGRect, in screen: CGRect) -> MiniCorner {
        let left = frame.midX < screen.midX, bottom = frame.midY < screen.midY
        switch (left, bottom) {
        case (true, true): return .bottomLeft
        case (true, false): return .topLeft
        case (false, true): return .bottomRight
        case (false, false): return .topRight
        }
    }

    /// The screen (visible area) holding most of `frame`; `main` when none does.
    static func screen(for frame: CGRect, among screens: [CGRect], main: CGRect) -> CGRect {
        var best = main, bestArea: CGFloat = 0
        for screen in screens {
            let overlap = screen.intersection(frame)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > bestArea { best = screen; bestArea = area }
        }
        return best
    }
}

extension Preferences {
    /// The width and corner the mini player was left with (kept apart from the normal window's remembered frame).
    var miniPlayerWidth: CGFloat? {
        get { (defaults.object(forKey: "miniPlayerWidth") as? Double).flatMap { (1...100_000).contains($0) ? CGFloat($0) : nil } }
        set { if let newValue { defaults.set(Double(newValue), forKey: "miniPlayerWidth") } else { defaults.removeObject(forKey: "miniPlayerWidth") } }
    }
    var miniPlayerCorner: MiniCorner {
        get { defaults.string(forKey: "miniPlayerCorner").flatMap(MiniCorner.init(rawValue:)) ?? MiniPlayerLayout.defaultCorner }
        set { defaults.set(newValue.rawValue, forKey: "miniPlayerCorner") }
    }
}

/// What the window looked like before the mini player, so leaving puts everything back.
struct MiniRestore {
    var frame: CGRect
    var level: NSWindow.Level
    var behavior: NSWindow.CollectionBehavior
    var minSize: NSSize
    var maxSize: NSSize
    var aspect: NSSize
}

@MainActor
extension PlayerWindowController {
    var isMini: Bool { miniRestore != nil }

    /// Whether the menu command can be used: a video with a picture (or a window already in the mini player, to leave it), not in full screen.
    var canToggleMini: Bool { isMini || (model.canResizeWindow && window != nil) }

    func toggleMiniPlayer() {
        if isMini { exitMiniPlayer() } else { enterMiniPlayer() }
    }

    func enterMiniPlayer(preferences: Preferences? = nil) {
        let preferences = preferences ?? Preferences.shared
        guard !isMini, let window, !window.styleMask.contains(.fullScreen), model.canResizeWindow else { return }
        miniRestore = MiniRestore(frame: window.frame, level: window.level, behavior: window.collectionBehavior, minSize: window.minSize,
                                  maxSize: window.maxSize, aspect: window.contentAspectRatio)
        let shape = miniShape()
        window.minSize = NSSize(width: MiniPlayerLayout.minimumWidth, height: (MiniPlayerLayout.minimumWidth * shape.height / shape.width).rounded())
        window.maxSize = NSSize(width: MiniPlayerLayout.maximumWidth, height: 10_000)
        window.contentAspectRatio = NSSize(width: shape.width, height: shape.height)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .managed]
        model.isMiniPlayer = true
        applyFloatOnTop()
        window.setFrame(miniFrame(shape: shape, width: preferences.miniPlayerWidth, corner: preferences.miniPlayerCorner), display: true, animate: window.isVisible)
        reassertMiniLimits(shape: shape)
        model.noteActivity()
    }

    func exitMiniPlayer() {
        guard let restore = miniRestore, let window else { return }
        rememberMiniPlace()
        miniRestore = nil
        model.isMiniPlayer = false
        window.minSize = restore.minSize
        window.maxSize = restore.maxSize
        window.collectionBehavior = restore.behavior
        window.contentAspectRatio = restore.aspect
        applyFloatOnTop()
        let screens = NSScreen.screens.map(\.visibleFrame)
        let main = NSScreen.main?.visibleFrame ?? screens.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // A frame that is still wholly on a screen comes back as it was: the clamp would raise a low window (a wide film) to its least height.
        let back = screens.contains { $0.contains(restore.frame) } ? restore.frame : WindowFrameMemory.clamp(restore.frame, screens: screens, main: main)
        window.setFrame(back, display: true, animate: window.isVisible)
        // Another video may have started meanwhile: the window keeps the place and width it had and takes the new picture's shape.
        let shape = model.displayNaturalSize
        if shape.width > 0, shape.height > 0, restore.aspect.height > 0, abs(shape.width / shape.height - restore.aspect.width / restore.aspect.height) > 0.01 {
            fit(to: shape, allowGrow: false)
        } else if shape.width <= 0, model.hasMedia {
            window.contentAspectRatio = .zero   // as for any window that shows something without a picture
        }
        model.noteActivity()
    }

    /// The picture's shape for the mini window (the video's own, rotation included).
    private func miniShape() -> CGSize {
        MiniPlayerLayout.sanitized(model.displayNaturalSize)
    }

    private func miniFrame(shape: CGSize, width: CGFloat?, corner: MiniCorner) -> CGRect {
        let screen = currentScreenFrame()
        return MiniPlayerLayout.frame(width: width, aspect: shape, corner: corner, in: screen)
    }

    private func currentScreenFrame() -> CGRect {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let main = NSScreen.main?.visibleFrame ?? screens.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        guard let window else { return main }
        return MiniPlayerLayout.screen(for: window.frame, among: screens, main: main)
    }

    /// Stores the width and nearest corner of the window as it is now.
    func rememberMiniPlace(preferences: Preferences? = nil) {
        let preferences = preferences ?? Preferences.shared
        guard isMini, let window, !window.styleMask.contains(.fullScreen) else { return }
        preferences.miniPlayerWidth = window.frame.width
        preferences.miniPlayerCorner = MiniPlayerLayout.corner(of: window.frame, in: currentScreenFrame())
    }

    /// A new video in the mini player (the next file of a playlist, a different shape): same width, same corner, the new picture's height.
    func refitMini() {
        guard isMini, let window, !window.styleMask.contains(.fullScreen) else { return }
        let shape = miniShape()
        let corner = MiniPlayerLayout.corner(of: window.frame, in: currentScreenFrame())
        window.minSize = NSSize(width: MiniPlayerLayout.minimumWidth, height: (MiniPlayerLayout.minimumWidth * shape.height / shape.width).rounded())
        window.contentAspectRatio = NSSize(width: shape.width, height: shape.height)
        window.setFrame(miniFrame(shape: shape, width: window.frame.width, corner: corner), display: true, animate: false)
        reassertMiniLimits(shape: shape)
    }

    /// Setting the frame lets the picture view's own (smaller) minimum replace the window's, so the Mini Video Player's limits are put back after it.
    private func reassertMiniLimits(shape: CGSize) {
        guard let window else { return }
        window.minSize = NSSize(width: MiniPlayerLayout.minimumWidth, height: (MiniPlayerLayout.minimumWidth * shape.height / shape.width).rounded())
        window.maxSize = NSSize(width: MiniPlayerLayout.maximumWidth, height: 10_000)
    }
}
