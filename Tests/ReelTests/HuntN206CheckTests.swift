import AppKit
import XCTest
@testable import Reel

/// The check of N206: the player window dragged by its edges, zoomed while narrow, remembered. Films as in HuntN206Tests.
@MainActor
final class HuntN206CheckTests: HuntN206Room {
    private var saved: CGRect?
    override func setUp() async throws { saved = Preferences.shared.savedWindowFrame }
    override func tearDown() async throws { Preferences.shared.savedWindowFrame = saved; Preferences.shared.rememberWindow = false }

    /// Stands between the window and its controller and counts what AppKit asks.
    final class Spy: NSObject, NSWindowDelegate {
        let real: PlayerWindowController
        var asked = 0, live = 0
        init(_ real: PlayerWindowController) { self.real = real }
        override func responds(to s: Selector!) -> Bool { super.responds(to: s) || real.responds(to: s) }
        override func forwardingTarget(for s: Selector!) -> Any? { real }
        func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize { asked += 1; return real.windowWillResize(sender, to: frameSize) }
        func windowWillStartLiveResize(_ notification: Notification) { live += 1 }
    }
    enum Edge: String, CaseIterable { case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight }

    /// A drag of an edge by hand, made of this process's own events (the pointer on the screen does not move).
    func drag(_ w: NSWindow, _ edge: Edge, dx: CGFloat, dy: CGFloat) {
        // Now and then the made-up press is lost (1 in about 200; the edge then moves by nothing or by one point): asked again.
        let before = w.frame
        for _ in 1...3 where abs(w.frame.width - before.width) + abs(w.frame.height - before.height) < 2 { dragOnce(w, edge, dx: dx, dy: dy) }
    }
    private func dragOnce(_ w: NSWindow, _ edge: Edge, dx: CGFloat, dy: CGFloat) {
        // Never a click on the green button: that would take the owner's screen.
        w.collectionBehavior = [.fullScreenNone, .managed]
        guard w.frame.width > 230, w.frame.height > 120 else { return XCTFail("too small to be dragged safely: \(w.frame)") }
        let f = w.frame, i: CGFloat = 1
        var p = NSPoint(x: f.width / 2, y: f.height / 2)
        switch edge {
        case .left: p.x = i
        case .right: p.x = f.width - i
        case .top: p.y = f.height - i
        case .bottom: p.y = i
        case .topLeft: p = NSPoint(x: i, y: f.height - i)
        case .topRight: p = NSPoint(x: f.width - i, y: f.height - i)
        case .bottomLeft: p = NSPoint(x: i, y: i)
        case .bottomRight: p = NSPoint(x: f.width - i, y: i)
        }
        while NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true) != nil {}
        func event(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent {
            let plain = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                           eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
            guard type == .leftMouseDragged, let cg = plain.cgEvent else { return plain }
            // A drag that says it moved: AppKit passes over one that did not, and asks only at the end.
            cg.setIntegerValueField(.mouseEventDeltaX, value: dx < 0 ? -4 : 4); cg.setIntegerValueField(.mouseEventDeltaY, value: dy < 0 ? 4 : -4)
            return NSEvent(cgEvent: cg) ?? plain
        }
        var step = 0
        let timer = Timer(timeInterval: 0.012, repeats: true) { me in
            MainActor.assumeIsolated {
                step += 1
                // The button's coming up is told again and again until AppKit's own loop has let go: a drag may not hold up a whole run.
                // The place on the screen, told in the window's present coordinates.
                let k = min(1, CGFloat(step) / 12)
                let at = NSPoint(x: f.minX + p.x + dx * k - w.frame.minX, y: f.minY + p.y + dy * k - w.frame.minY)
                NSApp.postEvent(event(step < 14 ? .leftMouseDragged : .leftMouseUp, at), atStart: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common); RunLoop.main.add(timer, forMode: .eventTracking)
        w.sendEvent(event(.leftMouseDown, p))
        // Near the picture a gesture may hold the press back: the drag then begins a moment later, and the button must still come up.
        let start = up()
        while step < 40, up() - start < 3 {
            if let e = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
        }
        timer.invalidate()
        // The last event the app has seen is the button coming up, as after any drag.
        NSApp.postEvent(event(.leftMouseUp, p), atStart: false)
        while NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true) != nil {}
    }

    private let own = NSRect(x: 300, y: 250, width: 960, height: 540)
    /// Every edge and corner inward and outward: the picture's shape holds, and the drag did something.
    private func holdsItsShape(_ r: U206Room, _ shape: CGFloat, _ what: String, edges: [Edge] = Edge.allCases, file: StaticString = #filePath, line: UInt = #line) {
        for edge in edges {
            for inward in [true, false] {
                r.window.setFrame(NSRect(x: 400, y: 300, width: (500 * shape).rounded(), height: 500), display: true)
                let before = r.window.frame, k: CGFloat = inward ? 70 : -70
                let left = [.left, .topLeft, .bottomLeft].contains(edge), top = [.top, .topLeft, .topRight].contains(edge)
                drag(r.window, edge, dx: left ? k : -k, dy: top ? -k : k)
                let f = r.window.frame
                XCTAssertGreaterThan(abs(f.width - before.width) + abs(f.height - before.height), 20, "\(what) \(edge): the drag moved the edge", file: file, line: line)
                XCTAssertEqual(f.width / f.height, shape, accuracy: 0.02, "\(what) \(edge) \(inward ? "in" : "out"): \(before.size) -> \(f.size)", file: file, line: line)
            }
        }
    }
    func testAFilmKeepsItsShapeAtEveryEdgeAfterMusic() throws {
        let few = [Edge.right, .bottom, .topLeft]   // one of each kind; all eight are dragged above
        let r = room(); defer { r.end() }
        try show(r, "a.mkv"); holdsItsShape(r, 16.0 / 9, "a film alone")
        try playMusic(r)
        try show(r, "c.mkv"); holdsItsShape(r, 4.0 / 3, "4:3 after music")
        try playMusic(r); r.model.setStandardMusicSize()
        try show(r, "a.mkv"); holdsItsShape(r, 16.0 / 9, "after the music window's size", edges: few)
        // Music in the Mini Player, out, and a film.
        r.window.collectionBehavior = [.fullScreenPrimary, .managed]
        r.controller.enterMiniPlayer(preferences: r.prefs); r.watch(0.3)
        try playMusic(r)
        r.controller.exitMiniPlayer(); r.watch(0.4)
        try show(r, "b.mkv"); holdsItsShape(r, 16.0 / 9, "after music in the Mini Player", edges: few)
        // A film that starts in the Mini Player after music there.
        r.controller.enterMiniPlayer(preferences: r.prefs); r.watch(0.3)
        try playMusic(r); try show(r, "c.mkv")
        r.controller.exitMiniPlayer(); r.watch(0.4)
        holdsItsShape(r, 4.0 / 3, "a film that began in the Mini Player after music", edges: few)
        // Full screen left with the film's shape, music before.
        try playMusic(r)
        r.controller.isFullScreenForFitting = { true }
        try show(r, "a.mkv")
        r.controller.isFullScreenForFitting = { false }
        r.controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: r.window)); r.watch(0.5)
        holdsItsShape(r, 16.0 / 9, "after full screen", edges: few)
    }
    func testARestoredWindowKeepsTheFilmsShapeAfterMusic() throws {
        Preferences.shared.savedWindowFrame = own
        let r = U206Room(.automatic, frame: nil, remember: true); defer { r.end() }
        try playMusic(r)
        XCTAssertEqual(r.window.frame.width, own.width, accuracy: 1)
        try show(r, "a.mkv"); holdsItsShape(r, 16.0 / 9, "restored, after music")
    }
    /// Music leaves the window free: an edge moves alone.
    func testAMusicWindowIsFree() throws {
        let r = room(); defer { r.end() }
        try show(r, "a.mkv"); try playMusic(r)
        r.window.setFrame(own, display: true); r.watch(0.2)
        drag(r.window, .right, dx: 120, dy: 0)
        XCTAssertEqual(r.window.frame.height, own.height, accuracy: 1)
        XCTAssertEqual(r.window.frame.width, own.width + 120, accuracy: 16)
        drag(r.window, .bottom, dx: 0, dy: 101)
        XCTAssertEqual(r.window.frame.width, own.width + 120, accuracy: 16)
        XCTAssertLessThan(r.window.frame.height, own.height - 80)
    }
    /// The same with music as the first thing in the window.
    func testAWindowThatOnlyPlayedMusicIsFree() throws {
        let r = room(); defer { r.end() }
        try playMusic(r)
        r.window.setFrame(own, display: true); r.watch(0.2)
        for edge in Edge.allCases { drag(r.window, edge, dx: 40, dy: 40); XCTAssertTrue(r.window.frame.height.isFinite, "\(edge)") }
    }
    // MARK: The width, with Zoom in between

    private func wide(remember: Bool = false) -> U206Room { room(width: 1500, height: 844, x: 60, y: 100, remember: remember) }
    /// The first wide film, at a size that the screen does not decide about: the Dock changes its height by a point or two when other programs come and go.
    private func begin(_ r: U206Room) throws { try show(r, "a.mkv"); r.window.setFrame(NSRect(x: 60, y: 130, width: 1400, height: 788), display: true); r.watch(0.1) }
    func testZoomAndBackWhileNarrow() throws {
        for middle in ["p.mkv", "c.mkv"] {
            let r = wide(); defer { r.end() }
            try begin(r)
            let own = r.window.frame
            try show(r, middle)
            let narrow = r.window.frame
            r.window.performZoom(nil); r.watch(0.5)
            let zoomed = r.window.frame
            r.window.performZoom(nil); r.watch(0.5)
            XCTAssertEqual(r.window.frame.width, narrow.width, accuracy: 2, "the second Zoom goes back")
            try show(r, "b.mkv")
            U206.say("CHECK \(middle) zoom and back: \(own.size) \(narrow.size) \(zoomed.size) -> \(r.window.frame)")
            XCTAssertEqual(r.window.frame.width, own.width, accuracy: 2, "\(middle): Zoom and back again changed nothing")
        }
    }
    func testZoomWhileNarrowAndTheNextFilm() throws {
        for middle in ["p.mkv", "c.mkv"] {
            let r = wide(); defer { r.end() }
            try begin(r)
            let own = r.window.frame
            try show(r, middle)
            r.window.performZoom(nil); r.watch(0.5)
            let zoomed = r.window.frame
            try show(r, "b.mkv")
            U206.say("CHECK \(middle) zoomed, next film: \(own.size) \(zoomed.size) -> \(r.window.frame)")
            XCTAssertGreaterThanOrEqual(r.window.frame.width, own.width - 2, "\(middle): as large as possible, and then a small window")
        }
    }
    /// Zoom on a film: its shape stays, a second Zoom goes back, and what is remembered is right.
    func testZoomOnAFilm() throws {
        for name in ["a.mkv", "c.mkv", "p.mkv"] {
            let r = room(); defer { r.end() }
            try show(r, name)
            let before = r.window.frame
            r.window.performZoom(nil); r.watch(0.5)
            let zoomed = r.window.frame
            XCTAssertEqual(zoomed.width / zoomed.height, before.width / before.height, accuracy: 0.02)
            XCTAssertGreaterThan(zoomed.height, before.height + 50)
            r.window.performZoom(nil); r.watch(0.5)
            XCTAssertEqual(r.window.frame.width, before.width, accuracy: 2)
            XCTAssertEqual(r.window.frame.minX, before.minX, accuracy: 2)
            XCTAssertEqual(r.window.frame.minY, before.minY, accuracy: 2)
        }
    }

    // MARK: What a hand does

    func testARealDragWhileNarrowCounts() throws {
        let r = wide(); defer { r.end() }
        try begin(r); try show(r, "p.mkv")
        drag(r.window, .bottomRight, dx: -90, dy: 160); r.watch(0.2)
        let hand = r.window.frame.width
        XCTAssertLessThan(hand, 470)
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, hand, accuracy: 2)
    }
    /// Drawn smaller and then larger again, back to the narrow width and beyond it: the hand's width counts.
    func testARealDragLargerCounts() throws {
        for more in [90.0, 125.0] {
            let r = wide(); defer { r.end() }
            try begin(r); try show(r, "p.mkv")
            let spy = Spy(r.controller); r.window.delegate = spy; defer { r.window.delegate = r.controller }
            drag(r.window, .bottomRight, dx: -90, dy: 160); r.watch(0.2)
            drag(r.window, .bottomRight, dx: more, dy: -more * 16 / 9); r.watch(0.2)
            let hand = r.window.frame.width
            XCTAssertGreaterThan(spy.asked, 10, "AppKit asked during the drag, not only at its end")
            try show(r, "b.mkv")
            U206.say("CHECK dragged smaller and larger, \(spy.asked) questions: \(hand) -> \(r.window.frame.width)")
            XCTAssertEqual(r.window.frame.width, hand, accuracy: 2)
        }
    }
    /// AppKit asks the same question for Zoom, Fill and the tiling, and when the window goes to full screen: that is no hand.
    func testAQuestionWithoutADragIsNoHand() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let own = r.window.frame.width
        try show(r, "p.mkv")
        _ = r.controller.windowWillResize(r.window, to: r.window.screen!.frame.size)
        r.controller.isFullScreenForFitting = { true }
        try show(r, "b.mkv")
        r.controller.isFullScreenForFitting = { false }
        r.controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: r.window)); r.watch(0.6)
        XCTAssertEqual(r.window.frame.width, own, accuracy: 2)
    }
    func testADraggedMiniPlayerDoesNotTouchTheWidth() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let own = r.window.frame.width
        try show(r, "p.mkv")
        r.controller.enterMiniPlayer(preferences: r.prefs); r.watch(0.4)
        try show(r, "b.mkv")
        drag(r.window, .topLeft, dx: -80, dy: 45); r.watch(0.2)
        r.controller.exitMiniPlayer(); r.watch(0.5)
        XCTAssertEqual(r.window.frame.width, own, accuracy: 2)
    }

    // MARK: What is remembered

    /// The window is remembered as it stood, when no tall film made it narrow.
    func testAFilmOfTheSameShapeIsRememberedAsItStands() throws {
        for how in ["Fit to Screen", "Zoom"] {
            Preferences.shared.savedWindowFrame = nil
            let r = wide(remember: true)
            try show(r, "a.mkv")
            if how == "Zoom" { r.window.performZoom(nil) } else { r.controller.fitToScreen() }
            r.watch(0.5)
            let large = r.window.frame
            try show(r, "b.mkv")
            r.window.setFrameOrigin(NSPoint(x: r.window.frame.maxX > 1700 ? 100 : 350, y: r.window.frame.minY)); r.watch(0.2)
            let left = r.window.frame
            r.end()
            let kept = try XCTUnwrap(Preferences.shared.savedWindowFrame)
            let again = U206Room(.automatic, frame: nil, remember: true); defer { again.end() }
            try show(again, "b.mkv")
            U206.say("CHECK \(how) \(large), next film, moved \(left): kept \(kept), next start \(again.window.frame)")
            XCTAssertEqual(again.window.frame.width, left.width, accuracy: 2, "\(how): the window comes back as it was left")
            XCTAssertEqual(again.window.frame.minX, left.minX, accuracy: 2, how)
        }
    }
    /// A tall film, moved to a corner, closed there: the next start stands on the screen, and ten rounds do not carry it off.
    func testMovedNarrowClosedAndOpenedTenTimes() throws {
        Preferences.shared.savedWindowFrame = NSRect(x: 100, y: 120, width: 1500, height: 844)
        var frames: [CGRect] = []
        for turn in 0..<10 {
            let r = U206Room(.automatic, frame: nil, remember: true)
            try show(r, "p.mkv")
            let screen = r.window.screen!.visibleFrame
            if turn == 0 { r.window.setFrameOrigin(NSPoint(x: screen.maxX - r.window.frame.width, y: screen.minY)); r.watch(0.1) }
            if turn % 2 == 1 { try show(r, "b.mkv") }
            XCTAssertTrue(onScreen(r.window.frame, r), "\(turn): \(r.window.frame)")
            frames.append(r.window.frame)
            r.end()
        }
        U206.say("CHECK ten starts: \(frames)")
        XCTAssertEqual(frames[9].width, 1500, accuracy: 2)
        XCTAssertEqual(frames[9].minX, frames[1].minX, accuracy: 2)
        XCTAssertEqual(frames[9].minY, frames[1].minY, accuracy: 2)
        XCTAssertEqual(frames[8].minX, frames[2].minX, accuracy: 2)
    }
    /// Wide, 4:3, tall and very wide in turn: ten rounds, the same place.
    func testFourShapesTenRounds() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        r.window.orderOut(nil)   // no animation then
        let start = r.window.frame
        for _ in 1...10 {
            for size in [CGSize(width: 1440, height: 1080), CGSize(width: 1080, height: 1920), CGSize(width: 2390, height: 1000), CGSize(width: 1000, height: 1000), CGSize(width: 1920, height: 1080)] {
                r.controller.fit(to: size, allowGrow: false)
                XCTAssertTrue(onScreen(r.window.frame, r))
            }
        }
        U206.say("CHECK four shapes: \(start) -> \(r.window.frame)")
        XCTAssertEqual(r.window.frame.minX, start.minX, accuracy: 1)
        XCTAssertEqual(r.window.frame.minY, start.minY, accuracy: 1)
        XCTAssertEqual(r.window.frame.width, start.width, accuracy: 1)
    }
}
