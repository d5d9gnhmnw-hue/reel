import AppKit
import XCTest
@testable import Reel

/// Merge check of 1.0.8: what the updater says never holds up a film and is not used up where nobody can see it. No Sparkle object is started.
@MainActor
final class HuntM8UpdateTests: XCTestCase {
    /// The alert waits for OK in a run loop of its own. Started inside a task it kept the main queue from everything else: a film opened meanwhile stayed at "opening".
    func testTheMainQueueGoesOnBehindTheAlertOfACopyThatCannotUpdate() async {
        let controller = UpdateController()
        controller.announcePause = .milliseconds(20)
        var served = false, over = false
        controller.tellPlace = { _, _ in
            DispatchQueue.main.async { served = true }
            let end = Date().addingTimeInterval(1)
            while !served, Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
            over = true
            XCTAssertTrue(served, "the main queue stood still behind the alert")
        }
        controller.scheduledCheckEnded(domain: "SUSparkleErrorDomain", code: 1003)
        let end = Date().addingTimeInterval(10)
        while !over, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(over, "nothing was said")
    }

    /// A sheet lies over the middle of the window, where the message is; it is said only once.
    func testTheMessageWaitsUntilASheetIsClosed() {
        _ = NSApplication.shared
        let controller = UpdateController()
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        UpdateController.wire(controller) { [model] in [model] }
        model.isPresentingSheet = true
        XCTAssertFalse(controller.announce("news"))
        XCTAssertNil(model.hud)
        model.isPresentingSheet = false
        XCTAssertTrue(controller.announce("news"))
        XCTAssertEqual(model.hud?.text, "news")
    }
}
