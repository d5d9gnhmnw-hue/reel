import AppKit
import XCTest
@testable import Reel

/// Three faults the hunt through every command found (REVIEWS/CM206.md): a step back from the end, a step as the viewer's own pause, and a key that is held.
@MainActor
final class HuntCM207Tests: XCTestCase {
    private func film(_ kind: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir.appendingPathComponent("cm207"), withIntermediateDirectories: true)
        return try Fixtures.make("cm207/film." + kind, ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
    }
    private func room(_ kind: String) throws -> U206Room {
        let r = U206Room(.automatic)
        r.open(try film(kind), autoplay: true, settle: 0.3)
        return r
    }

    /// The end was reached, some pictures back, Play: it goes on from the picture that is seen, in both engines.
    func testPlayGoesOnFromThePictureSteppedBackToAtTheEnd() throws {
        for kind in ["mkv", "mp4"] {
            let r = try room(kind); defer { r.end() }
            r.model.seek(to: 3.4); K6.spin(8) { r.model.reachedEnd && !r.model.isPlaying }
            XCTAssertTrue(r.model.reachedEnd, kind)
            for _ in 0..<12 { r.model.stepFrame(forward: false); r.watch(0.1) }
            r.watch(0.4)
            let place = r.model.currentTime
            XCTAssertLessThan(place, r.model.duration - 0.25, kind)
            XCTAssertGreaterThan(place, 2, kind)
            r.model.togglePlayPause(); r.watch(0.25)
            XCTAssertGreaterThan(r.model.currentTime, place - 0.1, "\(kind): the film starts over")
        }
    }
    /// Without a step the end is the end: Play begins again.
    func testPlayAtTheEndStillStartsOver() throws {
        let r = try room("mkv"); defer { r.end() }
        r.model.seek(to: 3.6); K6.spin(8) { r.model.reachedEnd && !r.model.isPlaying }
        r.model.togglePlayPause(); K6.spin(3) { r.model.currentTime < 2 && r.model.isPlaying }
        XCTAssertLessThan(r.model.currentTime, 2)
    }
    /// What starts a film by itself (a reconnect, a drive that is back, the end of a wait) asks `pausedByViewer`: a step stops the film as Pause does, and Play takes it back.
    func testAStepIsTheViewersOwnPause() throws {
        let r = try room("mkv"); defer { r.end() }
        XCTAssertFalse(r.model.pausedByViewer)
        r.model.stepFrame(forward: true); r.watch(0.2)
        XCTAssertTrue(r.model.pausedByViewer)
        XCTAssertFalse(r.model.isPlaying)
        XCTAssertFalse(r.model.playIsWanted)
        r.model.togglePlayPause(); r.watch(0.2)
        XCTAssertFalse(r.model.pausedByViewer)
        XCTAssertTrue(r.model.playIsWanted)
    }

    /// The menu is asked by every repeat of a key: only the press itself counts for what switches between two states.
    func testAHeldKeyIsOnePress() throws {
        func take(_ again: Bool) -> Bool {
            NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                             characters: " ", charactersIgnoringModifiers: " ", isARepeat: again, keyCode: 49)!, atStart: true)
            // (Taken from the queue, so that it is the application's current event.)
            _ = NSApp.nextEvent(matching: .keyDown, until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
            return MenuTitles.isHeldKey
        }
        _ = NSApplication.shared
        XCTAssertFalse(take(false), "the press")
        XCTAssertTrue(take(true), "the key is still down")
        XCTAssertFalse(take(false), "the next press")
        // Another event (a click on the menu item) is no held key, and is not asked for something it does not have.
        NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: true)
        _ = NSApp.nextEvent(matching: .applicationDefined, until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
        XCTAssertFalse(MenuTitles.isHeldKey)
    }
}
