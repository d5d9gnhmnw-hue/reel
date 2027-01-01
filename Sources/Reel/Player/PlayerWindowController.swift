import AppKit
import SwiftUI

/// The AppKit window around a player: sizes itself to the video, hides its
/// title bar together with the controls, and forwards full-screen state.
@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    let model: PlayerModel
    private var eventMonitor: Any?
    private var didFitOnce = false
    /// The window opened at a remembered size; the first video only adjusts its height.
    private var restoredFrame = false
    private var terminateObserver: Any?
    /// The picture shape asked for while in full screen (a new aspect ratio, or the next file of a playlist), applied on exit.
    private var pendingFit: (size: CGSize, allowGrow: Bool)?
    /// The window is narrower than the person had it only because a tall picture reached the screen's height: the frame it got, and the one it had before.
    private var narrowed: (got: NSRect, had: NSRect)?
    /// The frame the person gave the window. While it is narrow for a tall picture only, that is the one from before (around the window's
    /// present place, if it was moved meanwhile). Zoom and Fill keep it so: the window is as tall as before or taller. A smaller size, or one
    /// drawn by hand, counts at once.
    private var chosenFrame: NSRect {
        guard let window else { return .zero }
        let now = window.frame
        guard let narrowed, now.height > narrowed.got.height - 1.5, now.width < narrowed.had.width else { return now }
        if abs(now.midX - narrowed.got.midX) < 1.5, abs(now.maxY - narrowed.got.maxY) < 1.5 { return narrowed.had }
        return NSRect(x: now.midX - narrowed.had.width / 2, y: now.midY - narrowed.had.height / 2, width: narrowed.had.width, height: narrowed.had.height)
    }
    private func noteNarrowing(from chosen: NSRect, byHeight: Bool) {
        guard let now = window?.frame else { return }
        // Only for a picture of a taller shape than the window had: with the same shape the window's present size is its size.
        let taller = now.width / now.height < chosen.width / chosen.height - 0.01
        narrowed = byHeight && taller && now.width < chosen.width - 1.5 ? (now, chosen) : nil
    }
    /// Whether the window is in full screen (replaced in tests; the window cannot be taken full screen headlessly).
    lazy var isFullScreenForFitting: () -> Bool = { [weak self] in self?.window?.styleMask.contains(.fullScreen) == true }
    private(set) lazy var pictureInPicture = PictureInPicture(model: model)
    private(set) lazy var gestures = PlayerGestureRouter(model: model)
    /// Hides or shows the pointer (replaced in tests, which must not touch the real one).
    /// The system brings the pointer back by itself at the next movement, over any window, so nothing has to be balanced.
    var setPointerHidden: (Bool) -> Void = { NSCursor.setHiddenUntilMouseMoves($0) }
    lazy var isKeyForPointer: () -> Bool = { [weak self] in self?.window?.isKeyWindow == true }
    lazy var pointerIsInWindow: () -> Bool = { [weak self] in
        guard let window = self?.window else { return false }
        return window.frame.contains(NSEvent.mouseLocation)
    }
    /// An edge of the window is being dragged (replaced in tests, which cannot drag).
    lazy var isLiveResizing: () -> Bool = { [weak self] in self?.window?.inLiveResize == true }
    /// Set while the window is the mini player (View ▸ Mini Video Player): what to put back on leaving. See Integration/MiniPlayer.swift.
    var miniRestore: MiniRestore?

    init(model: PlayerModel) {
        self.model = model
        let window = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.isMovableByWindowBackground = true
        window.backgroundColor = .black
        window.minSize = NSSize(width: 320, height: 200)
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.animationBehavior = .documentWindow
        window.acceptsMouseMovedEvents = true
        window.appearance = NSAppearance(named: .darkAqua)
        super.init(window: window)
        window.leastSize = { [weak self, weak window] in
            guard let self, let window, !self.isMini, !window.styleMask.contains(.fullScreen) else { return nil }
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1920, height: 1080)
            return WindowFrameMemory.leastSize(aspect: window.contentAspectRatio, screen: screen)
        }
        // Statistics are read only for a window somebody can see (the same rule as the HDR readout's, HDRDisplayWatcher.canBeSeen).
        var seenOnScreen = false
        model.windowCanBeSeen = { [weak window] in
            guard let window else { return false }
            let onScreen = window.occlusionState.contains(.visible)
            if onScreen { seenOnScreen = true }
            return !window.isMiniaturized && !NSApp.isHidden && window.isVisible && (onScreen || !seenOnScreen)
        }
        let hosting = NSHostingView(rootView: PlayerRootView(model: model))
        // The window's own limits (320 × 200; the Mini Video Player's 240 wide) are the rule: the picture view must not replace them with its own.
        hosting.sizingOptions = []
        window.contentView = hosting
        window.delegate = self
        window.center()
        restoreRememberedFrame()
        model.windowController = self
        updateTitle()
        applyFloatOnTop()
        observeControls()
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            // Quitting does not close windows, so nothing else would remember the window or the place in the video.
            MainActor.assumeIsolated { self?.saveFrame(); self?.model.saveResumePoint() }
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .scrollWheel, .leftMouseDragged, .keyDown, .magnify, .smartMagnify, .swipe]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // 360 video: dragging, scrolling, pinching and the arrow keys look around (PlayerWindowController+Projection).
            if self.handleProjectionEvent(event) { return nil }
            switch event.type {
            case .scrollWheel, .magnify, .smartMagnify, .swipe: if self.handleGesture(event) { return nil }
            default: break
            }
            // Only a scroll is activity; a pinch or swipe that was not used passes on untouched.
            if event.type == .magnify || event.type == .smartMagnify || event.type == .swipe { return event }
            // Escape peels off one layer: the playlist panel closes before full screen exits.
            if event.type == .keyDown {
                // A DVD menu with buttons owns the arrow keys and Return; every other key, and every key after the menu, is the player's.
                if self.model.handleDiscMenuKey(event) { return nil }
                if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty, self.model.handleEscape() { return nil }
                if Self.isSystemFullScreenKey(event) { self.toggleFullScreen(); return nil }
                return event
            }
            self.model.noteActivity()
            return event
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    var playerWindow: PlayerWindow? { window as? PlayerWindow }

    /// The Mac's own full-screen keys, ⌃⌘F and the Globe key with F; the menu item has plain F, which a shortcut may replace.
    static func isSystemFullScreenKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "f" else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift, .function])
        return flags == [.command, .control] || flags == [.function]
    }

    /// Gives a scroll, pinch, smart-magnify or swipe to the gesture router with what only the window knows. True when it was used.
    func handleGesture(_ event: NSEvent) -> Bool {
        guard let window else { return false }
        let editing = (window.firstResponder as? NSTextView)?.isEditable == true
        let context = PlayerGestureRouter.Context(isKeyWindow: window.isKeyWindow, isTextEditing: editing, mouseButtonsDown: NSEvent.pressedMouseButtons != 0)
        let used = gestures.handle(event, context: context)
        if used { model.noteActivity() }
        return used
    }

    func show() {
        cascadeIfNeeded()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func cascadeIfNeeded() {
        guard let window else { return }
        let others = WindowManager.shared.controllers.compactMap(\.window).filter { $0 !== window && $0.isVisible }
        if let last = others.last {
            let origin = NSPoint(x: last.frame.minX + 28, y: last.frame.maxY - 28 - window.frame.height)
            window.setFrameOrigin(origin)
            window.setFrame(Self.clamped(window.frame), display: false)
        }
    }

    // MARK: - Remembered frame

    private static func visibleFrames() -> (all: [CGRect], main: CGRect) {
        let all = NSScreen.screens.map(\.visibleFrame)
        return (all, NSScreen.main?.visibleFrame ?? all.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
    }

    private static func clamped(_ frame: CGRect) -> CGRect {
        let screens = visibleFrames()
        return WindowFrameMemory.clamp(frame, screens: screens.all, main: screens.main)
    }

    private func restoreRememberedFrame() {
        guard let window, Preferences.shared.rememberWindow, let saved = Preferences.shared.savedWindowFrame else { return }
        window.setFrame(Self.clamped(saved), display: false)
        restoredFrame = true
    }

    private func saveFrame() {
        guard let window, Preferences.shared.rememberWindow, !isMini, !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        Preferences.shared.savedWindowFrame = chosenFrame
    }

    func updateTitle() {
        window?.title = model.title
        // The title bar asks the file's drive for the icon: not before the drive has answered, and not again for the same file.
        let file = model.driveWait == nil && model.url?.isFileURL == true ? model.url : nil
        if window?.representedURL != file { window?.representedURL = file }
    }

    /// Called once the engine knows the picture size.
    func mediaDidLoad() {
        updateTitle()
        ActivityDonation.shared.refresh(for: model)
        let size = model.displayNaturalSize
        guard size.width > 0, size.height > 0 else {
            window?.contentAspectRatio = .zero
            if model.isAudioOnly, !didFitOnce, !restoredFrame { setContentSize(NSSize(width: 640, height: 360)); didFitOnce = true }
            return
        }
        if restoredFrame, !didFitOnce, !isFullScreenForFitting() { fitRestored(to: size) } else { fit(to: size, allowGrow: !didFitOnce && !restoredFrame, animated: false) }
        didFitOnce = true
    }

    /// First video in a window that opened at the remembered size: keep width and position, follow the aspect ratio in height.
    private func fitRestored(to size: CGSize) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.contentAspectRatio = NSSize(width: size.width, height: size.height)
        let chrome = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100)).height - 100
        let screens = Self.visibleFrames()
        let screen = screens.all.max { a, b in
            let ia = a.intersection(window.frame), ib = b.intersection(window.frame)
            return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
        } ?? screens.main
        let chosen = window.frame
        var frame = WindowFrameMemory.fitHeight(window.frame, aspect: size, chrome: chrome, screen: screen)
        let least = WindowFrameMemory.raised(frame.size, aspect: size, screen: screen.size)
        if least != frame.size { frame = CGRect(x: max(screen.minX, min(frame.minX, screen.maxX - least.width)), y: max(screen.minY, frame.maxY - least.height), width: least.width, height: least.height) }
        window.setFrame(frame, display: true, animate: false)
        noteNarrowing(from: chosen, byHeight: true)
    }

    /// Sizes the window to the video's aspect ratio: pixel size when it fits, otherwise the largest fit on screen.
    /// Not `animated` when a film was just opened: the animation holds the main thread for a third of a second, and the film is black for as long.
    func fit(to size: CGSize, allowGrow: Bool, animated: Bool = true) {
        guard let window else { return }
        if isMini { refitMini(); return }
        // The window cannot be reshaped in full screen: remember the shape and apply it when the window comes back.
        guard !isFullScreenForFitting() else { pendingFit = (size, allowGrow); return }
        pendingFit = nil
        window.contentAspectRatio = NSSize(width: size.width, height: size.height)
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let maxSize = NSSize(width: screen.width * 0.9, height: screen.height * 0.9)
        var target = size
        let chosen = chosenFrame
        if !allowGrow {
            // Keep the user's chosen width; only the aspect ratio changes.
            let width = chosen.width
            target = CGSize(width: width, height: width * size.height / size.width)
        }
        let scale = min(1, maxSize.width / target.width, maxSize.height / target.height)
        setContentSize(NSSize(width: (target.width * scale).rounded(), height: (target.height * scale).rounded()),
                       around: NSPoint(x: chosen.midX, y: chosen.midY), animated: animated)
        noteNarrowing(from: chosen, byHeight: maxSize.height / target.height < min(1, maxSize.width / target.width))
    }

    func setScale(_ factor: CGFloat) {
        let size = model.displayNaturalSize
        // The mini player has its own size; a command that set another would be remembered as that size.
        guard size.width > 0, !isMini else { return }
        // A size larger than the screen keeps the picture's shape.
        let screen = (window?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let scale = min(factor, screen.width / size.width, screen.height / size.height)
        let chosen = chosenFrame
        setContentSize(NSSize(width: size.width * scale, height: size.height * scale))
        noteNarrowing(from: chosen, byHeight: screen.height / size.height < min(factor, screen.width / size.width))
    }

    func fitToScreen() {
        let size = model.displayNaturalSize
        guard size.width > 0, let window, !isMini else { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let scale = min(screen.width / size.width, screen.height / size.height)
        let chosen = chosenFrame
        setContentSize(NSSize(width: size.width * scale, height: size.height * scale))
        noteNarrowing(from: chosen, byHeight: screen.height / size.height < screen.width / size.width)
    }

    /// Keeps the window's center, or puts it `around` another.
    func setContentSize(_ size: NSSize, around: NSPoint? = nil, animated: Bool = true) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let asked = NSSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
        // The window's own `minSize` does not hold once a film shows (the picture view's empty minimum replaces it), so the least size is kept here.
        let clamped = isMini ? NSSize(width: max(window.minSize.width, asked.width), height: max(window.minSize.height, asked.height))
            : WindowFrameMemory.raised(asked, aspect: window.contentAspectRatio, screen: screen.size)
        let center = around ?? NSPoint(x: window.frame.midX, y: window.frame.midY)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: clamped))
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        // Keep it on screen.
        frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        frame.origin.y = max(screen.minY, min(frame.origin.y, screen.maxY - frame.height))
        window.setFrame(frame, display: true, animate: animated && window.isVisible)
    }

    /// The system's own switch (replaced in tests, which must not take over the screen).
    lazy var performFullScreenToggle: () -> Void = { [weak self] in self?.window?.toggleFullScreen(nil) }
    func toggleFullScreen() {
        // The mini player's limits, level and place on every Space do not belong in full screen: it becomes the normal window first.
        if isMini { exitMiniPlayer() }
        performFullScreenToggle()
    }

    func applyFloatOnTop() {
        window?.level = Preferences.shared.floatOnTop || isMini ? .floating : .normal
    }

    // MARK: - Title bar follows the controls

    private func observeControls() {
        withObservationTracking {
            _ = model.controlsVisible
            _ = model.hasMedia
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.applyChromeVisibility()
                self.observeControls()
            }
        }
    }

    private func applyChromeVisibility() {
        guard let window else { return }
        let visible = model.controlsVisible || !model.hasMedia
        let titlebar = window.standardWindowButton(.closeButton)?.superview?.superview
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ReelA11y.current.reduceMotion ? 0 : 0.25
            titlebar?.animator().alphaValue = visible ? 1 : 0
        }
        updatePointer(controlsShown: visible)
    }

    /// In full screen the pointer goes away with the controls, but only while this window is the one in use and the pointer is over it.
    func updatePointer(controlsShown: Bool) {
        guard isFullScreenForFitting() else { return }
        setPointerHidden(!controlsShown && isKeyForPointer() && pointerIsInWindow())
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) { setPointerHidden(false) }

    func windowDidBecomeKey(_ notification: Notification) {
        WindowManager.shared.current = model
        ActivityDonation.shared.refresh(for: model)
        // A sheet or another app showed the pointer; with the controls still hidden nothing else would take it away again.
        updatePointer(controlsShown: model.controlsVisible || !model.hasMedia)
    }

    func windowWillClose(_ notification: Notification) {
        saveFrame()
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
        setPointerHidden(false)
        model.shutdown()
        ActivityDonation.shared.retire(model)
        WindowManager.shared.remove(self)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        model.isFullScreen = true
        model.noteActivity()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        model.isFullScreen = false
        if let pending = pendingFit { fit(to: pending.size, allowGrow: pending.allowGrow) }
        setPointerHidden(false)
        model.controlsVisible = true
        model.scheduleHide()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if Preferences.shared.pauseWhenMinimized { model.pause() }
    }

    /// The Mini Video Player's width limits are kept here as well: the window system lets the content's own (empty) minimum replace the window's
    /// after a layout pass, which would let the mini window be dragged down to nothing.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        // A drag by hand: from here on the window's size is the person's. (AppKit asks for Zoom, Fill and the tiling as well: those are no drag.)
        if !isMini, NSApp.currentEvent?.type == .leftMouseDragged { narrowed = nil }
        guard isMini else {
            // The least size, while an edge is dragged. (Zoom, Fill and the tiling make large windows; whoever else resizes asks `minSize`.)
            guard isLiveResizing(), !sender.styleMask.contains(.fullScreen), let screen = (sender.screen ?? NSScreen.main)?.visibleFrame else { return frameSize }
            let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
            let raised = WindowFrameMemory.raised(content, aspect: sender.contentAspectRatio, screen: screen.size)
            return raised == content ? frameSize : sender.frameRect(forContentRect: NSRect(origin: .zero, size: raised)).size
        }
        let width = min(max(frameSize.width, MiniPlayerLayout.minimumWidth), MiniPlayerLayout.maximumWidth)
        guard width != frameSize.width else { return frameSize }
        let ratio = sender.contentAspectRatio
        guard ratio.width > 0 else { return NSSize(width: width, height: frameSize.height) }
        let content = NSSize(width: width, height: (width * ratio.height / ratio.width).rounded())
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }

    func windowDidResize(_ notification: Notification) {
        model.noteActivity()
        rememberMiniPlace()
    }

    func windowDidMove(_ notification: Notification) {
        rememberMiniPlace()
    }
}

/// Lets clicks on the (transparent) title area still reach the video view.
final class PlayerWindow: NSWindow {
    /// The least size of the normal window for the film it shows (nil while it is the Mini Video Player, which keeps its own).
    var leastSize: (() -> NSSize?)?
    /// `minSize` reads zero once a film shows (something inside AppKit replaces it), and whoever resizes by another way than dragging the edge
    /// asks for it: so the answer is worked out here.
    override var minSize: NSSize {
        get { leastSize?() ?? super.minSize }
        set { super.minSize = newValue }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    /// A shape of zero frees the window, but AppKit then divides by it in Zoom and throws, which ends the app. The step size is what
    /// frees it properly (each of the two takes the other's place; the shape still reads zero).
    override var contentAspectRatio: NSSize {
        didSet { if contentAspectRatio.width <= 0 || contentAspectRatio.height <= 0 { contentResizeIncrements = NSSize(width: 1, height: 1) } }
    }
}
