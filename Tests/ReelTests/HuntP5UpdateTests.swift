import AppKit
import XCTest
@testable import Reel

/// Lane P5: an update that was found while a film played is said once, and a copy that cannot update itself says so. No Sparkle object is started.
@MainActor
final class HuntP5UpdateTests: XCTestCase {
    private var controller = UpdateController()
    private var said: [String] = []
    private var alerts: [String] = []
    private var visible = true

    override func setUp() async throws {
        controller = UpdateController()
        said = []; alerts = []; visible = true
        controller.announcePause = .milliseconds(20)
        controller.announce = { [unowned self] text in said.append(text); return visible }
        controller.tellPlace = { [unowned self] title, text in alerts.append(title + " " + text) }
        controller.askSparkle = { _ in }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Films opened by double-click and Command-Q every time: the changed menu title was all there was.
    func testAHeldBackUpdateIsSaidOnceAsSoonAsItCanBeSeen() {
        visible = false
        controller.noteWaiting("1.0.7")
        XCTAssertEqual(said, [], "not at once: the film says where it resumed")
        spin(5) { said.count >= 3 }
        XCTAssertGreaterThanOrEqual(said.count, 3, "it waits for its turn")
        visible = true
        let before = said.count
        spin(5) { said.count > before }
        spin(0.3)
        XCTAssertEqual(said.count, before + 1, "said once")
        XCTAssertEqual(said.last, "Reel 1.0.7 is available: choose Reel ▸ Update to Reel 1.0.7")
        XCTAssertEqual(controller.waitingVersion, "1.0.7", "the menu item stays")
        XCTAssertEqual(alerts, [], "no window over a film")
    }

    func testNothingIsSaidOnceThePersonAskedForTheUpdate() {
        controller.noteWaiting("1.0.7")
        controller.checkForUpdates()
        spin(0.3)
        XCTAssertEqual(said, [])
    }

    func testTheMessageWaitsForTheFilmAndForAnotherMessage() {
        _ = NSApplication.shared
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        UpdateController.wire(controller) { [model] in [model] }
        model.flash(symbol: "play.fill", text: "Resumed at 12:30", duration: 60)
        XCTAssertFalse(controller.announce("news"))
        XCTAssertEqual(model.hud?.text, "Resumed at 12:30")
        model.clearFlash(symbol: "play.fill")
        XCTAssertTrue(controller.announce("news"))
        XCTAssertEqual(model.hud?.text, "news")
        UpdateController.wire(controller) { [] }
        XCTAssertFalse(controller.announce("news"), "no window, nobody to tell")
    }

    func testACopyOnTheDiskImageSaysOnceThatItCannotUpdate() {
        for (domain, code) in [("SUSparkleErrorDomain", 1001), ("SUSparkleErrorDomain", 2001), ("NSURLErrorDomain", 1003)] {
            controller.scheduledCheckEnded(domain: domain, code: code)
        }
        spin(0.2)
        XCTAssertEqual(alerts, [], "every other end of the daily check stays silent")
        controller.scheduledCheckEnded(domain: "SUSparkleErrorDomain", code: 1005)
        controller.scheduledCheckEnded(domain: "SUSparkleErrorDomain", code: 1003)
        spin(5) { !alerts.isEmpty }
        spin(0.3)
        XCTAssertEqual(alerts, ["Reel cannot update itself from here. Quit Reel, drag it to the Applications folder and open it there."])
        XCTAssertEqual(said, [])
    }

    func testWhileAFilmPlaysThatIsAShortMessage() {
        controller.scheduledCheckEnded(domain: "SUSparkleErrorDomain", code: 1003)
        controller.isPlaying = { true }   // the film that was opened together with Reel
        spin(5) { !said.isEmpty }
        spin(0.3)
        XCTAssertEqual(said, ["Reel cannot update itself from here. Quit Reel, drag it to the Applications folder and open it there."])
        XCTAssertEqual(alerts, [])
    }

    /// The name Sparkle calls: a method Swift exports under another one would never run.
    func testSparkleFindsTheMethod() {
        XCTAssertTrue(controller.responds(to: NSSelectorFromString("updater:didFinishUpdateCycleForUpdateCheck:error:")))
    }
}
