import AppKit
import SwiftUI

/// Keeps the number of rows the playlist's system List has drawn bounded. The List keeps every row it has drawn, so after a long scroll through
/// 20,000 rows the first keystrokes of a search dropped ~20,000 rows at once (790-940 ms). While scrolling has been idle for a moment and more than
/// `PlaylistPanelRows.idleRestartAbove` rows were drawn since the list started, this watcher starts the list afresh at the same place (the cost is
/// about one time-to-first-row, paid while nothing is happening). It then puts the scroll position back and, if the list had the keyboard, the focus;
/// the selection is the model's and the new list shows it. It never acts while a mouse button is down (a drag), a key was pressed a moment ago
/// (keyboard navigation), the pointer was dragged or the wheel turned a moment ago, a menu is open, or the window is not in front.
struct PlaylistIdleRestartWatcher: NSViewRepresentable {
    let rows: PlaylistPanelRows
    /// The version of the rows this list is built from (a change of it brings `updateNSView`).
    let version: Int
    let selection: () -> Set<URL>
    let regainFocus: () -> Void

    func makeNSView(context: Context) -> PlaylistIdleRestartView { PlaylistIdleRestartView(rows: rows, selection: selection, regainFocus: regainFocus) }
    func updateNSView(_ view: PlaylistIdleRestartView, context: Context) {
        view.regainFocus = regainFocus
        view.listShows(version)
    }
}

/// Where a list is, read before it is replaced.
struct PlaylistListPlace {
    var offset: CGFloat
    var visibleHeight: CGFloat
    var rowPitch: CGFloat
    var hadFocus: Bool
}

final class PlaylistIdleRestartView: NSView {
    private let rows: PlaylistPanelRows
    var regainFocus: () -> Void
    private let selection: () -> Set<URL>
    private var mouseMonitor: Any?
    private var shownVersion = -1
    private weak var scroll: NSScrollView?
    private var idleTimer: Timer?
    private var safetyTimer: Timer?
    private var turnObserver: CFRunLoopObserver?
    private var boundsObserver: NSObjectProtocol?
    private var watchStarted = Date()
    private var fullScreenTransition = false
    private var windowObservers: [NSObjectProtocol] = []

    /// How long scrolling must have been still, and how long since the last key / drag / wheel event, before the list may restart.
    static let idleDelay: TimeInterval = 0.4
    static let verbose = ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "2"
    static let quietSinceInput: CFTimeInterval = 0.6
    /// The longest a new list is waited for before giving up on putting the place back.
    static let giveUpAfter: TimeInterval = 1.5
    /// Core Animation commits what changed at order 2,000,000 at the end of a turn; this runs just ahead of it, after SwiftUI built the new list.
    static let observerOrder = 1_999_000

    init(rows: PlaylistPanelRows, selection: @escaping () -> Set<URL>, regainFocus: @escaping () -> Void) {
        self.rows = rows
        self.selection = selection
        self.regainFocus = regainFocus
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { attach() } else { detach() }
    }

    deinit { MainActor.assumeIsolated { detach() } }

    private func detach() {
        idleTimer?.invalidate(); idleTimer = nil
        stopWatching()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        for token in windowObservers { NotificationCenter.default.removeObserver(token) }
        windowObservers = []
        fullScreenTransition = false
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    // MARK: Finding the list, and putting the place back after a restart

    /// The scroll view of the playlist's List: the one that holds a table, inside the nearest ancestor that has one.
    static func findList(near view: NSView) -> NSScrollView? {
        var ancestor: NSView? = view.superview
        while let a = ancestor {
            if let s = tableScroll(in: a) { return s }
            ancestor = a.superview
        }
        return nil
    }

    private static func tableScroll(in view: NSView) -> NSScrollView? {
        if let s = view as? NSScrollView, s.documentView is NSTableView { return s }
        for sub in view.subviews { if let s = tableScroll(in: sub) { return s } }
        return nil
    }

    private func attach() {
        if Self.verbose { print("idle-restart: attach") }
        rows.watcher = self
        watchStarted = Date()
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated {
                    if let self, event.window === self.window { self.rows.versionAtMouseDown = self.rows.version }
                }
                return event
            }
        }
        // A window that is entering or leaving full screen is being rebuilt by the system: the list is left alone until it has settled.
        for (name, begins) in [(NSWindow.willEnterFullScreenNotification, true), (NSWindow.willExitFullScreenNotification, true),
                               (NSWindow.didEnterFullScreenNotification, false), (NSWindow.didExitFullScreenNotification, false)] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fullScreenTransition = begins }
            })
        }
        turn()
        // The list is built in the same update pass as this view, but maybe a moment after it: look at the end of every run-loop turn, ahead
        // of Core Animation's commit, so the place is back before the first picture of the new list is drawn.
        if scroll == nil || rows.isRestoringPlace { startWatching() }
    }

    private func startWatching() {
        guard turnObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Self.observerOrder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.turn() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        turnObserver = observer
        // The loop may sleep before the list exists: wake it every few milliseconds meanwhile.
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 0.004, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.turn() } }
    }

    private func stopWatching() {
        if let turnObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), turnObserver, .commonModes) }
        turnObserver = nil
        safetyTimer?.invalidate(); safetyTimer = nil
    }

    private func turn() {
        if scroll == nil, let found = Self.findList(near: self) { adopt(found) }
        if let found = scroll, let offset = rows.pendingRestoreOffset {
            if apply(offset: offset, scroll: found) { stopWatching() }
            else if Date().timeIntervalSince(watchStarted) > Self.giveUpAfter { rows.placeRestored(); stopWatching() }
        } else if scroll != nil { stopWatching() }
        else if Date().timeIntervalSince(watchStarted) > Self.giveUpAfter { rows.placeRestored(); stopWatching() }
    }

    private func adopt(_ found: NSScrollView) {
        if Self.verbose { print("idle-restart: adopted a list") }
        scroll = found
        found.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: found.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }
    }

    /// Scrolls the new list to where the old one was, once it is tall enough to be there.
    private func apply(offset: CGFloat, scroll found: NSScrollView) -> Bool {
        guard let table = found.documentView as? NSTableView else { return false }
        let visible = found.contentView.bounds.height
        let height = table.frame.height
        guard height >= offset + visible else { return false }
        found.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(offset, height - visible))))
        found.reflectScrolledClipView(found.contentView)
        if rows.takeRestoreFocus() { window?.makeFirstResponder(table); regainFocus() }
        rows.placeRestored()
        return true
    }

    func currentPlace() -> PlaylistListPlace? {
        guard let scroll, let table = scroll.documentView as? NSTableView, let window else { return nil }
        let pitch = table.numberOfRows > 1 ? table.rect(ofRow: 1).minY - table.rect(ofRow: 0).minY : PlaylistRow.height
        let responder = window.firstResponder as? NSView
        return PlaylistListPlace(offset: scroll.contentView.bounds.origin.y, visibleHeight: scroll.contentView.bounds.height, rowPitch: pitch,
                                 hadFocus: responder.map { $0 === table || $0.isDescendant(of: table) } ?? false)
    }

    // MARK: The highlighted row

    /// Rows are known by their place, so when the list changes under a selected file the table forgets that its row is selected, and the arrow
    /// keys would start from the top. Once the new rows are in, the table is told again.
    /// Asked for by the update that brings the rows into the list (also a list started afresh), never by the change of the rows: the table must not be
    /// told row numbers while it still has the old rows, or another file is selected.
    func listShows(_ version: Int) {
        guard version != shownVersion else { return }
        shownVersion = version
        showSelectionSoon(version, triesLeft: Int(Self.giveUpAfter / 0.05))
    }

    private func showSelectionSoon(_ version: Int, triesLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.showSelection(version, triesLeft: triesLeft) }
        }
    }

    private func showSelection(_ version: Int, triesLeft: Int) {
        guard version == shownVersion, version == rows.version else { return }
        // A list started afresh can take longer than one wait to get its table and rows (under load): look again, for a while.
        guard let table = scroll?.documentView as? NSTableView, table.numberOfRows == rows.rows.count else {
            if triesLeft > 0 { showSelectionSoon(version, triesLeft: triesLeft - 1) }
            return
        }
        let wanted = selection()
        guard !wanted.isEmpty else { return }
        let indexes = IndexSet(rows.rows.indices.filter { wanted.contains(rows.rows[$0]) })
        if !indexes.isEmpty, indexes != table.selectedRowIndexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
    }

    // MARK: Idle

    private func scrolled() {
        guard rows.drawnCount > PlaylistPanelRows.idleRestartAbove else { return }
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameIdle() }
        }
    }

    private func becameIdle() {
        if Self.verbose { print("idle-restart: idle; drawn \(rows.drawnCount) key \(window?.isKeyWindow ?? false) buttons \(NSEvent.pressedMouseButtons) key-age \(Self.secondsSince(.keyDown)) wheel-age \(Self.secondsSince(.scrollWheel))") }
        guard rows.drawnCount > PlaylistPanelRows.idleRestartAbove, let scroll, let window, window.isVisible, !window.isMiniaturized else { return }
        // Something is being done with the list or the mouse: try again a moment later.
        let editingText = window.firstResponder is NSText
        let busy = !Self.mayRestart(drawn: rows.drawnCount, mouseButtonsDown: NSEvent.pressedMouseButtons != 0, secondsSinceKey: Self.secondsSince(.keyDown),
                                    secondsSinceDrag: Self.secondsSince(.leftMouseDragged), secondsSinceWheel: Self.secondsSince(.scrollWheel), modalWindowOpen: NSApp.modalWindow != nil || NSApp.windows.contains { $0.isVisible && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue },
                                    editingText: editingText, fullScreenTransition: fullScreenTransition)
        if busy {
            idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameIdle() }
            }
            return
        }
        let table = scroll.documentView as? NSTableView
        // A new list is given the selected rows but not where a Shift selection started or which row the arrows go on from, and AppKit has no way
        // to say it: with several rows selected the list is left as it is.
        if (table?.numberOfSelectedRows ?? 0) > 1 { return }
        let hadFocus = table.map { t in
            guard let responder = window.firstResponder as? NSView else { return false }
            return responder === t || responder.isDescendant(of: t)
        } ?? false
        rows.restartList(keepingOffset: scroll.contentView.bounds.origin.y, regainFocus: hadFocus)
    }

    /// Whether the list may be started afresh now: it has drawn too many rows, and nothing is being done with it. A mouse button down is a drag or a
    /// click in progress, a recent key is keyboard navigation, a recent drag or wheel turn is scrolling that has not settled, a modal window blocks.
    static func mayRestart(drawn: Int, mouseButtonsDown: Bool, secondsSinceKey: CFTimeInterval, secondsSinceDrag: CFTimeInterval, secondsSinceWheel: CFTimeInterval,
                           modalWindowOpen: Bool, editingText: Bool = false, fullScreenTransition: Bool = false) -> Bool {
        !editingText && !fullScreenTransition && drawn > PlaylistPanelRows.idleRestartAbove && !mouseButtonsDown && secondsSinceKey >= quietSinceInput && secondsSinceDrag >= quietSinceInput
            && secondsSinceWheel >= idleDelay && !modalWindowOpen
    }

    private static func secondsSince(_ type: CGEventType) -> CFTimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
    }
}
