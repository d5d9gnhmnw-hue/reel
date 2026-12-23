import AppKit
import AVKit
import XCTest
@testable import Reel

// Lane F3, audit-INTERFACE finding 18 and audit-ENGINES finding 9. A stand-in takes the place of AVKit's controller: the real one opens a
// window on the screen.

@MainActor
private final class FakeController: PictureInPictureControlling {
    var isPictureInPictureActive = false
    var isPictureInPicturePossible = true
    var starts = 0, stops = 0, invalidations = 0
    weak var engine: AnyObject?
    func startPictureInPicture() { starts += 1; isPictureInPictureActive = true }
    func stopPictureInPicture() { stops += 1; isPictureInPictureActive = false }
    func invalidatePlaybackState() { invalidations += 1 }
}

@MainActor
final class HuntF3PictureInPictureTests: XCTestCase {
    private var made: [FakeController] = []
    private var possibleAtBirth = true

    private func rig() throws -> (PlayerModel, PictureInPicture, URL, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        let one = try Fixtures.make("f3-pip-one.mkv", args, seconds: 20), two = try Fixtures.make("f3-pip-two.mkv", args, seconds: 30)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let pip = PictureInPicture(model: model)
        pip.isSupported = { true }
        pip.hasPicture = { _ in true }   // no window here, so the layer never gets a place
        pip.makeController = { [unowned self] engine in
            let controller = FakeController()
            controller.engine = engine
            controller.isPictureInPicturePossible = possibleAtBirth
            made.append(controller)
            return controller
        }
        model.open(one, autoplay: false)
        return (model, pip, one, two)
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    func testPlayAndPauseReachTheSmallWindow() async throws {
        let (model, pip, _, _) = try rig()
        defer { model.shutdown() }
        await waitFor("ready") { model.status == .ready }
        pip.toggle()
        let controller = try XCTUnwrap(made.first)
        XCTAssertEqual(controller.starts, 1)
        var seen = controller.invalidations
        model.play()
        await waitFor("told of play") { controller.invalidations > seen }
        try await Task.sleep(for: .milliseconds(300))
        seen = controller.invalidations
        model.pause()
        await waitFor("told of pause") { controller.invalidations > seen }
    }

    func testTheSmallWindowFollowsThePlaylist() async throws {
        let (model, pip, _, two) = try rig()
        defer { model.shutdown() }
        await waitFor("ready") { model.status == .ready }
        pip.toggle()
        let first = try XCTUnwrap(made.first)
        model.open(two, autoplay: false)
        await waitFor("the old window is closed") { first.stops == 1 }
        await waitFor("a window on the new file") { made.count == 2 && made[1].starts == 1 }
        guard made.count == 2 else { return }
        XCTAssertTrue(made[1].engine === model.engine)
    }

    func testNothingOpensWhenTheSmallWindowWasNotUp() async throws {
        let (model, pip, _, two) = try rig()
        defer { model.shutdown() }
        await waitFor("ready") { model.status == .ready }
        pip.toggle(); pip.toggle()
        model.open(two, autoplay: false)
        await waitFor("ready again") { model.status == .ready && model.url == two }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].starts, 1)
    }

    func testTheFirstPressWaitsUntilItIsPossible() async throws {
        let (model, pip, _, _) = try rig()
        defer { model.shutdown() }
        await waitFor("ready") { model.status == .ready }
        possibleAtBirth = false
        pip.toggle()
        let controller = try XCTUnwrap(made.first)
        XCTAssertEqual(controller.starts, 0, "starting before it is possible does nothing")
        controller.isPictureInPicturePossible = true
        await waitFor("started") { controller.starts == 1 }
    }
}
