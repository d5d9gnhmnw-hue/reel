import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Exactly the level that was chosen, in every window, at all times; and the numbers that prove it.
final class HuntHDR1SettingTests: HDR1Case {
    override func setUp() async throws {
        try await super.setUp()
        HDRRequestCheck.workingStep = .quiet
    }

    override func tearDown() async throws {
        HDRRequestCheck.workingStep = .quiet
        HDRDisplayWatcher.checkDelay = 2
        HDRInterface.simulatedLive = nil
        try await super.tearDown()
    }

    private func request(in window: NSWindow) -> HDRRequestView? {
        var queue = [window.contentView].compactMap { $0 }
        while let view = queue.popLast() {
            if let found = view as? HDRRequestView { return found }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// Windows of every sort (the rest is measured at Maximum, with the same code).
    private var some: [Kind] {
        let names = ["Player, welcome", "Go to Time", "Log", "What's New", "Acknowledgments", "Equalizer", "Keyboard Shortcuts"]
        return Self.kinds.filter { names.contains($0.name) }
    }

    func testSubtleReachesItsOwnPeak() throws { try check(some, at: .subtle, look: ", Subtle") }
    func testBrightReachesItsOwnPeak() throws { try check(some, at: .bright, look: ", Bright") }

    // MARK: At all times

    /// No fade and no moment at normal white: the picture a window has before anything else ran is already at the peak.
    func testAWindowIsAtThePeakFromItsFirstFrame() throws {
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Text("First frame").foregroundStyle(.hdrWhite).frame(width: 300, height: 80).background(.black).reelHDREnvironment())
        window.orderFrontRegardless()
        XCTAssertEqual(try HDR1Light.read(window).peak, 4, accuracy: 0.1)
    }

    /// Reduce Motion, Reduce Transparency, Increase Contrast and Differentiate Without Color once switched Subtle and Bright off.
    func testNoSystemSettingTurnsItDown() throws {
        let all = ReelA11y(reduceMotion: true, reduceTransparency: true, increaseContrast: true, differentiateWithoutColor: true)
        for kind in some.prefix(3) {
            for (strength, peak) in [(InterfaceHDRStrength.subtle, 1.6), (.bright, 2.5), (.maximum, 4)] {
                XCTAssertEqual(Double(try read(kind, strength, a11y: all).peak), peak, accuracy: peak * 0.05, "\(kind.name) at \(strength)")
            }
        }
    }

    /// Low Power Mode cannot be switched here, so this reads the code: nothing in the interface's brightness asks for it, or for an accessibility setting.
    func testNothingInTheMachineryAsksForASystemSetting() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Views")
        for file in ["HDRAccent.swift", "HDRRequest.swift", "HDRControls.swift", "HDRStyle.swift"] {
            let text = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            for word in ["isLowPowerModeEnabled", "\\.reelA11y", "accessibilityReduce", "accessibilityDisplayShould"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
    }

    /// One change of the setting reaches every open window.
    func testChangingTheSettingChangesEveryOpenWindow() throws {
        ReelA11y.forced = ReelA11y(reduceTransparency: true)
        Preferences.shared.interfaceHDR = .off
        let kinds = Self.kinds.filter { ["Player, welcome", "What's New", "Acknowledgments"].contains($0.name) }
        var open: [(Kind, NSWindow)] = []
        defer { open.forEach { $0.0.close(); $0.1.close() } }
        for kind in kinds { open.append((kind, try XCTUnwrap(try kind.open(self)))) }
        XCTAssertTrue(open.allSatisfy { HDR1Light.requests(in: $0.1).isEmpty })
        Preferences.shared.interfaceHDR = .bright
        for (kind, window) in open {
            XCTAssertTrue(wait(upTo: 5) { HDR1Light.living(in: window).contains { abs($0.contentsHeadroom - 2.5) < 0.001 } }, "\(kind.name) asks for the new level")
        }
        spin(0.3)
        for (kind, window) in open {
            let peak = try HDR1Light.read(window).peak
            XCTAssertGreaterThan(peak, 1.7, "\(kind.name) is drawn at the new level")
            XCTAssertLessThan(peak, 2.6, kind.name)
        }
    }

    /// The film keeps its own light: white in an SDR film is white.
    func testTheFilmsPictureStaysAsItIs() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("hdr1-white.mkv", ["-c:v", "mpeg4", "-c:a", "aac", "-vf", "drawbox=color=white:t=fill"], seconds: 20)
        var middle: [Float] = []
        for strength in [InterfaceHDRStrength.off, .maximum] {
            Preferences.shared.interfaceHDR = strength
            let controller = PlayerWindowController(model: model())
            let window = try XCTUnwrap(controller.window)
            window.orderFrontRegardless()
            defer { controller.model.shutdown(); window.close() }
            controller.model.open(film, autoplay: true)
            XCTAssertTrue(wait(upTo: 40) { controller.model.isPlaying && controller.model.currentTime > 0.3 })
            controller.model.pause()
            spin(0.5)
            let picture = try HDR1Light.read(window)
            // Down the middle, above the control bar and its shade.
            middle.append((0..<picture.height / 3).map { picture.top($0 * picture.width + picture.width / 2) }.max() ?? 0)
        }
        try reelSkipUnless(middle[0] > 0.5, "the film's picture cannot be read here")
        XCTAssertEqual(middle[0], middle[1], accuracy: 0.02)
        XCTAssertLessThanOrEqual(middle[1], 1.02)
    }

    // MARK: The request costs nothing

    /// Nothing is drawn while nothing changes, and nobody can click on it.
    func testTheRequestIsDrawnOnceAndTakesNoClicks() throws {
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        defer { controller.model.shutdown(); window.close() }
        XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: window).isEmpty })
        spin(1)
        let view = try XCTUnwrap(request(in: window)), before = view.draws
        XCTAssertGreaterThan(before, 0)
        XCTAssertLessThanOrEqual(before, 4)
        spin(4)
        XCTAssertEqual(view.draws, before, "the request was drawn again although nothing changed")
        let content = try XCTUnwrap(window.contentView)
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: content.superview)
        XCTAssertFalse(content.hitTest(point) is HDRRequestView)
        XCTAssertLessThanOrEqual(view.frame.width, 2)
    }

    /// After sleep, full screen, the Dock and a move to another display the request is drawn again and the display is asked again; once for each, not more.
    func testTheRequestComesBackAfterSleepFullScreenTheDockAndAnotherDisplay() throws {
        let kind = try XCTUnwrap(Self.kinds.first { $0.name == "Player, welcome" })
        let window = try XCTUnwrap(try kind.open(self))
        defer { kind.close() }
        let watcher = try XCTUnwrap(HDRDisplayWatcher.open.first { $0.window === window })
        let request = try XCTUnwrap(watcher.request)
        XCTAssertTrue(wait { request.isAlive && request.draws > 0 })
        let events: [(NSNotification.Name, () -> Void)] = [NSWindow.didDeminiaturizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                                                           NSWindow.didChangeScreenNotification].map { name in (name, { NotificationCenter.default.post(name: name, object: window) }) }
            + [(NSWorkspace.didWakeNotification, { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared) })]
        for (name, happens) in events {
            let before = request.draws
            happens()
            XCTAssertTrue(wait { request.draws > before }, "\(name.rawValue): not drawn again")
            XCTAssertNotEqual(watcher.check.outcome, .idle, name.rawValue)
            XCTAssertTrue(request.isAlive, name.rawValue)
            XCTAssertFalse(HDR1Light.living(in: window).isEmpty, name.rawValue)
            let drawn = request.draws
            spin(0.3)
            XCTAssertEqual(request.draws, drawn, "\(name.rawValue): drawn more than once")
        }
    }

    /// Between "on" and "off" of the request nothing can be seen: every pixel of it is as bright as its neighborhood, but for one part in fifty.
    func testNobodySeesTheRequest() throws {
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Color.black.frame(width: 200, height: 100).reelHDREnvironment())
        window.orderFrontRegardless()
        XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: window).isEmpty })
        spin(0.3)
        XCTAssertLessThan(try HDR1Light.read(window).peak, 0.02)
    }

    // MARK: A stronger request when there is no answer

    private final class Display {
        var live = 1.0, potential = 4.0, seen = true
        var answersTo: HDRRequestStep?
        var asked: [HDRRequestStep] = []
    }

    private func check(_ display: Display, lasting: TimeInterval = 10) -> HDRRequestCheck {
        HDRRequestCheck(delay: 0.05, lasting: lasting, read: { .init(live: display.live, potential: display.potential, isSeen: display.seen) },
                        ask: { step in display.asked.append(step); if let answer = display.answersTo { display.live = step.rawValue >= answer.rawValue ? 4 : 1 } })
    }

    func testAnAnswerToTheFirstRequestIsEnough() {
        let display = Display(); display.answersTo = .quiet
        let check = check(display)
        check.begin()
        XCTAssertTrue(wait { check.outcome == .answered })
        spin(0.3)
        XCTAssertEqual(display.asked, [.quiet])
    }

    func testEveryStepOnceThenQuietAndNoEndlessLoop() {
        let display = Display()
        let check = check(display)
        check.begin()
        XCTAssertTrue(wait { check.outcome == .unanswered })
        XCTAssertEqual(display.asked, [.quiet, .whole, .solid, .quiet], "the step that can be seen is the last")
        for _ in 0..<20 { check.noteReading(); spin(0.02) }
        XCTAssertEqual(display.asked.count, 4, "it goes on by itself")
        // Another display, another setting or another window: everything may be tried again.
        check.begin()
        XCTAssertTrue(wait { check.outcome == .unanswered })
        XCTAssertEqual(display.asked.count, 8)
    }

    /// The stronger request is kept only when the display falls back without it, and then other windows start with it.
    func testTheStepThatWorkedIsTheFirstOneForTheNextWindow() {
        let display = Display(); display.answersTo = .whole
        let first = check(display)
        first.begin()
        XCTAssertTrue(wait { first.outcome == .answered })
        XCTAssertEqual(display.asked, [.quiet, .whole, .quiet, .whole])
        XCTAssertEqual(HDRRequestCheck.workingStep, .whole)
        display.asked = []; display.live = 1
        let second = check(display)
        second.begin()
        XCTAssertTrue(wait { second.outcome == .answered })
        XCTAssertEqual(display.asked, [.whole])
    }

    func testTheVisibleStepIsKeptOnlyWhenNothingElseWorks() {
        let display = Display(); display.answersTo = .solid
        let check = check(display)
        check.begin()
        XCTAssertTrue(wait { check.outcome == .answered })
        XCTAssertEqual(display.asked, [.quiet, .whole, .solid, .quiet, .solid])
        XCTAssertEqual(HDRRequestCheck.workingStep, .solid)
    }

    /// The display answers the first request, but the check has gone on by then: it goes back, and nothing stronger stays.
    func testALateAnswerGoesBackToTheQuietRequest() {
        for late in [HDRRequestStep.whole, .solid] {
            let display = Display()
            let check = check(display)
            check.begin()
            XCTAssertTrue(wait { check.step == late })
            display.live = 4
            XCTAssertTrue(wait { check.outcome == .answered })
            XCTAssertEqual(display.asked.last, .quiet)
            XCTAssertEqual(check.step, .quiet)
            XCTAssertEqual(HDRRequestCheck.workingStep, .quiet, "other windows start with what nobody sees")
        }
    }

    /// A display that goes down slowly: the quiet request seemed enough at first, and the stronger one comes back as soon as it was not.
    func testAStrongerRequestComesBackWhenTheDisplayFallsLater() {
        let display = Display()
        let check = check(display)
        check.begin()
        XCTAssertTrue(wait { check.step == .whole })
        display.live = 4
        XCTAssertTrue(wait { check.outcome == .answered })
        display.asked = []
        display.answersTo = .whole
        display.live = 1
        check.noteReading()
        XCTAssertTrue(wait { check.outcome == .answered && display.live > 1 })
        XCTAssertEqual(display.asked, [.whole])
        XCTAssertEqual(HDRRequestCheck.workingStep, .whole)
    }

    /// The bug itself: a film raised the display, and when it ended the display went back although the window still asks.
    func testWhenTheFilmEndsTheRequestIsLookedAtAgain() {
        let display = Display(); display.live = 4
        let check = check(display)
        check.begin()
        XCTAssertTrue(wait { check.outcome == .answered })
        XCTAssertEqual(display.asked, [.quiet])
        display.answersTo = .whole
        display.live = 1
        check.noteReading()
        XCTAssertTrue(wait { check.outcome == .answered && display.live > 1 })
        XCTAssertEqual(display.asked, [.quiet, .quiet, .whole, .quiet, .whole])
    }

    func testAnAnswerThatKeepsGoingAwayIsNotChasedForever() {
        let display = Display()
        let check = check(display)
        display.live = 4
        check.begin()
        for _ in 0..<60 {
            wait(upTo: 0.2) { check.outcome == .answered }
            display.live = 1
            check.noteReading()
            display.live = 4
            spin(0.01)
        }
        XCTAssertLessThan(display.asked.count, 20)
    }

    func testAWindowNobodySeesWaits() {
        let display = Display(); display.seen = false
        let check = check(display)
        check.begin()
        spin(0.4)
        XCTAssertEqual(display.asked, [.quiet])
        XCTAssertEqual(check.outcome, .waiting)
        display.seen = true
        check.noteReading()
        XCTAssertTrue(wait { check.outcome == .unanswered })
    }

    /// The same in a real window: the layers of the last step cover the window, then it is quiet again, and the log and the reports say so.
    func testAWindowWithoutAnAnswerAsksMoreStronglyAndSaysSo() throws {
        HDRInterface.simulatedLive = 1
        HDRDisplayWatcher.checkDelay = 0.3
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Unanswered"
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Color.black.frame(width: 300, height: 200).reelHDREnvironment())
        window.orderFrontRegardless()
        XCTAssertTrue(wait(upTo: 5) { request(in: window)?.step == .whole }, "the second step")
        let view = try XCTUnwrap(request(in: window))
        XCTAssertTrue(wait(upTo: 5) { view.layer?.sublayers?.contains { ($0 as? CAMetalLayer)?.bounds.size == CGSize(width: 300, height: 200) } == true || view.step != .whole })
        XCTAssertTrue(wait(upTo: 5) { request(in: window)?.step == .solid }, "the third step")
        XCTAssertTrue(wait(upTo: 5) { HDRWindowStatus.all.first { $0.name == "Unanswered" }?.outcome == .unanswered })
        XCTAssertEqual(view.step, .quiet)
        XCTAssertTrue(view.isAlive, "it still asks")
        let log = LogStore.shared.snapshot().filter { $0.subsystem == "Interface HDR" }.map(\.message)
        XCTAssertTrue(log.contains { $0.contains("asking again, over the whole window with a visible point") }, "\(log)")
        XCTAssertTrue(log.contains { $0.hasSuffix("asking again, over the whole window") }, "\(log)")
        XCTAssertTrue(log.contains { $0.contains("no extended range to any request") }, "\(log)")
        let line = try XCTUnwrap(DiagnosticReport.interfaceHDR().first { $0.contains("Unanswered") })
        XCTAssertTrue(line.contains("asks for 4.0×, display gives 1.0× of 4.0×"), line)
        XCTAssertTrue(line.contains("request alive (small and nearly transparent, no answer), film not playing"), line)
        // The display changes: asked again from the start.
        HDRInterface.simulatedLive = 4
        displayChanged(to: 4)
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        XCTAssertTrue(wait(upTo: 5) { HDRWindowStatus.all.first { $0.name == "Unanswered" }?.outcome == .answered })
    }

    // MARK: Numbers

    func testTheLineUnderThePickerSaysWhatTheDisplayGives() {
        XCTAssertEqual(HDRDisplayReading(strength: .maximum, potential: 8, live: 8).sentence, "This display gives the interface 8.0 times normal white right now.")
        XCTAssertEqual(HDRDisplayReading(strength: .bright, potential: 8, live: 8).sentence, "This display gives the interface 2.5 times normal white right now.")
        XCTAssertEqual(HDRDisplayReading(strength: .maximum, potential: 8, live: 1).sentence, "This display could go brighter, but gives normal white right now.")
        XCTAssertEqual(HDRDisplayReading(strength: .maximum, potential: 1, live: 1).sentence, "This display has no HDR, so the interface is drawn at normal white.")
        XCTAssertEqual(HDRDisplayReading(strength: .off, potential: 8, live: 8).sentence, "Off: the interface is drawn at normal white.")
        XCTAssertEqual(HDRDisplayReading(strength: .maximum, potential: 8, live: 6).summary, "Maximum · 6.0× now, up to 8.0×")
    }

    /// Always one line of the same height, whatever it says, in the width the pane has.
    func testTheLineNeverChangesTheLayout() {
        var sizes: Set<String> = []
        for reading in [HDRDisplayReading(strength: .off, potential: 8, live: 1), .init(strength: .maximum, potential: 1, live: 1), .init(strength: .maximum, potential: 16, live: 16),
                        .init(strength: .subtle, potential: 8, live: 1)] {
            let host = NSHostingView(rootView: HDRDisplayLine().environment(\.hdrDisplay, reading).fixedSize(horizontal: false, vertical: true).frame(width: 540))
            sizes.insert("\(host.fittingSize)")
            let words = NSHostingView(rootView: Text(reading.sentence).font(.footnote).monospacedDigit().fixedSize())
            XCTAssertLessThan(words.fittingSize.width, 540, reading.sentence)
        }
        XCTAssertEqual(sizes.count, 1, "\(sizes)")
    }

    /// Every open window has a line in the report; a file's name is never in it.
    func testTheReportHasALineForEveryOpenWindow() throws {
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        WhatsNewWindow.show()
        defer { controller.model.shutdown(); window.close(); NSApp.windows.first { $0.title == "What's New in Reel" }?.close() }
        XCTAssertTrue(wait(upTo: 5) { Set(HDRWindowStatus.all.filter(\.isAlive).map(\.name)).isSuperset(of: ["Player", "What's New in Reel"]) })
        XCTAssertTrue(HDRWindowStatus.all.allSatisfy { !$0.isFilmPlaying })
        try play(controller.model, "hdr1-secret-name.mkv")
        XCTAssertTrue(wait(upTo: 20) { controller.model.isPlaying })
        let status = try XCTUnwrap(HDRWindowStatus.all.first { $0.name == "Player" })
        XCTAssertTrue(status.isFilmPlaying)
        XCTAssertEqual(status.asked, 4)
        let lines = DiagnosticReport.interfaceHDR().joined(separator: "\n") + HDRInterfaceReport.text()
        XCTAssertFalse(lines.contains("hdr1-secret-name"), lines)
        XCTAssertTrue(lines.contains("film playing"))
        XCTAssertTrue(lines.contains("Interface HDR: Maximum"))
    }
}
