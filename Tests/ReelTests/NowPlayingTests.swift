import MediaPlayer
import XCTest
@testable import Reel

/// Records what would reach the system, so no test ever touches the real Now Playing center or media keys.
@MainActor
private final class FakeSystem: NowPlayingPublishing, RemoteCommandSurface {
    var published: [(info: [String: Any], state: MPNowPlayingPlaybackState)] = []
    var clears = 0
    var handler: (@MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus)?
    var configured: (skip: Double, next: Bool, previous: Bool, rates: [Float])?

    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) { published.append((info, state)) }
    func clear() { clears += 1 }
    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) { self.handler = handler }
    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) { configured = (skipInterval, canNext, canPrevious, rates) }

    var last: [String: Any]? { published.last?.info }
    func double(_ key: String) -> Double? { (last?[key] as? NSNumber)?.doubleValue }
}

@MainActor
final class NowPlayingTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run tools/make-chapter-fixtures.sh")
        return url
    }

    private func prefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.queueNextEpisodes = false
        p.autoAdvance = false
        return p
    }

    private func ready(_ name: String, playlist: Playlist? = nil, preferences: Preferences? = nil) throws -> PlayerModel {
        let model = PlayerModel(preferences: preferences ?? prefs())
        model.open(try fixture(name), playlist: playlist, autoplay: false)
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        return model
    }

    private func make() -> (NowPlayingController, FakeSystem) {
        let fake = FakeSystem()
        return (NowPlayingController(center: fake, commands: fake), fake)
    }

    func testTheSharedControllerIsInertWhileTestsRun() {
        // PlayerModel talks to `.shared`; under test it must be the null one (the owner is never set by a real publish).
        XCTAssertTrue(StateIsolation.isActive)
    }

    func testPublishesTitleDurationElapsedAndRate() throws {
        let (controller, fake) = make()
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        controller.attach(model)
        XCTAssertEqual(fake.last?[MPMediaItemPropertyTitle] as? String, model.title)
        XCTAssertEqual(fake.double(MPMediaItemPropertyPlaybackDuration) ?? 0, model.duration, accuracy: 0.01)
        XCTAssertEqual(fake.double(MPNowPlayingInfoPropertyPlaybackRate), 0, "paused: the card's own clock stops")
        XCTAssertEqual(fake.published.last?.state, .paused)
        model.seek(to: 17)
        controller.update(for: model)
        XCTAssertEqual(fake.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) ?? 0, 17, accuracy: 0.01)
        XCTAssertEqual(fake.last?[MPMediaItemPropertyArtist] as? String, "Chapter Without Luck", "the current chapter rides along")
        model.rate = 1.5
        model.play()
        let end = Date().addingTimeInterval(5)
        while !model.isPlaying, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        controller.update(for: model)
        XCTAssertEqual(fake.published.last?.state, .playing)
        XCTAssertEqual(fake.double(MPNowPlayingInfoPropertyPlaybackRate) ?? 0, 1.5, accuracy: 0.001)
        model.pause()
    }

    func testElapsedIsClampedIntoTheFile() throws {
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        let info = NowPlayingController.info(for: model, artwork: nil)
        let elapsed = (info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue ?? -1
        XCTAssertTrue(elapsed >= 0 && elapsed <= model.duration)
    }

    func testRemoteCommandsDriveTheOwningWindow() throws {
        let preferences = prefs()
        preferences.skipInterval = 10
        let (controller, fake) = make()
        let model = try ready("chapters-titled.mkv", preferences: preferences)
        defer { model.shutdown() }
        controller.attach(model)
        XCTAssertEqual(fake.configured?.skip, 10, "the card offers the app's own skip interval")
        XCTAssertEqual(fake.configured?.rates ?? [], PlayerModel.rateSteps)
        XCTAssertEqual(controller.handle(.skipForward), .success)
        XCTAssertEqual(model.currentTime, 10, accuracy: 0.01)
        XCTAssertEqual(controller.handle(.skipBackward), .success)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01)
        XCTAssertEqual(controller.handle(.position(25)), .success)
        XCTAssertEqual(model.currentTime, 25, accuracy: 0.01)
        XCTAssertEqual(fake.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) ?? 0, 25, accuracy: 0.01, "published right after the seek")
        XCTAssertEqual(controller.handle(.position(.nan)), .commandFailed)
        XCTAssertEqual(controller.handle(.rate(2)), .success)
        XCTAssertEqual(model.rate, 2)
        XCTAssertEqual(controller.handle(.rate(0)), .commandFailed)
        XCTAssertEqual(controller.handle(.play), .success)
        let end = Date().addingTimeInterval(5)
        while !model.isPlaying, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(controller.handle(.toggle), .success)
        while model.isPlaying, Date() < Date().addingTimeInterval(0.001), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(controller.handle(.pause), .success)
    }

    func testNextAndPreviousTrackFollowThePlaylist() throws {
        // Copies in a folder of their own: the fixture folder has other media next to these two.
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-nowplaying-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("a.mkv"), b = folder.appendingPathComponent("b.mkv")
        try FileManager.default.copyItem(at: try fixture("chapters-titled.mkv"), to: a)
        try FileManager.default.copyItem(at: try fixture("chapters-single.mkv"), to: b)
        let (controller, fake) = make()
        let model = PlayerModel(preferences: prefs())
        model.open(a, playlist: .explicit([a, b]), autoplay: false)
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready)
        defer { model.shutdown() }
        controller.attach(model)
        XCTAssertEqual(fake.configured?.next, true)
        XCTAssertEqual(fake.configured?.previous, false)
        XCTAssertEqual(controller.handle(.previousTrack), .noActionableNowPlayingItem)
        XCTAssertEqual(controller.handle(.nextTrack), .success)
        XCTAssertEqual(model.url, b)
        let loaded = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < loaded { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        controller.update(for: model)
        XCTAssertEqual(fake.configured?.next, false)
        XCTAssertEqual(fake.configured?.previous, true)
        XCTAssertEqual(controller.handle(.nextTrack), .noActionableNowPlayingItem)
    }

    func testOnlyTheMostRecentPlayerOwnsNowPlaying() throws {
        let (controller, fake) = make()
        let first = try ready("chapters-titled.mkv"), second = try ready("chapters-single.mkv")
        defer { first.shutdown(); second.shutdown() }
        controller.attach(first)
        controller.attach(second)
        XCTAssertTrue(controller.owner === first, "a window that merely opened does not take over")
        let count = fake.published.count
        controller.update(for: second)
        XCTAssertEqual(fake.published.count, count, "a paused non-owner publishes nothing")
        // Starting playback in the second window takes ownership.
        second.play()
        let end = Date().addingTimeInterval(5)
        while !second.isPlaying, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        controller.update(for: second)
        XCTAssertTrue(controller.owner === second)
        XCTAssertEqual(controller.handle(.position(3)), .success)
        XCTAssertEqual(second.currentTime, 3, accuracy: 0.5)
        XCTAssertEqual(first.currentTime, 0, accuracy: 0.01, "commands never reach the old owner")
        // Closing the non-owner leaves the card; closing the owner clears it.
        controller.detach(first)
        XCTAssertEqual(fake.clears, 0)
        controller.detach(second)
        XCTAssertEqual(fake.clears, 1)
        XCTAssertNil(controller.owner)
        XCTAssertEqual(controller.handle(.play), .noActionableNowPlayingItem)
    }

    func testWakeRepublishesTheCurrentPosition() throws {
        let (controller, fake) = make()
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        controller.attach(model)
        model.seek(to: 12)
        let count = fake.published.count
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertGreaterThan(fake.published.count, count)
        XCTAssertEqual(fake.double(MPNowPlayingInfoPropertyElapsedPlaybackTime) ?? 0, 12, accuracy: 0.5)
    }
}
