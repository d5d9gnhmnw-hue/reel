import XCTest
@testable import Reel

/// The saved place of a joined recording that lies behind the length the file gives for itself (three parts whose clocks all start at 0 say 10 seconds, and
/// last 30). The true length is known only when the recording has been read through; until then the place must neither be lost nor given up.
@MainActor
final class HuntE5PlaceTests: XCTestCase {
    private var copies: [URL] = []

    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }
    override func tearDown() {
        gate.open()
        TimelineMap.beforeRead = nil
        copies.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
    private func fresh(_ url: URL) throws -> URL { let copy = try E2.fresh(url); copies.append(copy); return copy }
    private func recording() throws -> URL {
        let part = try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10)
        return try fresh(try E1Joined.join("e5-thrice.ts", [part, part, part]))
    }
    private func model(place: Double, in url: URL) -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        preferences.resumePlayback = true
        preferences.savePosition(place, for: url, duration: 30)
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        return model
    }
    /// The drive gives nothing to whoever reads the recording through until the gate is opened (30 seconds at most).
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        func open() { lock.withLock { isOpen = true } }
        func wait() { let end = Date().addingTimeInterval(30); while !lock.withLock({ isOpen }), Date() < end { Thread.sleep(forTimeInterval: 0.002) } }
    }
    private var gate = Gate()
    private func holdReading() { gate = Gate(); TimelineMap.beforeRead = { [gate] in gate.wait() } }

    /// Opens the recording and stops at the moment it is ready, before it has been read through.
    private func open(_ url: URL, playing: Bool) -> PlayerModel {
        holdReading()
        let model = model(place: 15, in: url)
        model.open(url, playlist: Playlist.explicit([url]), autoplay: playing)
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertLessThan(model.duration, 12, "not read through yet")
        return model
    }

    /// Read through while the window is open: playback goes on at the saved place, and that is what is remembered.
    func testPlaybackGoesToTheSavedPlaceOnceTheLengthIsKnown() throws {
        for playing in [false, true] {
            let url = try recording(), name = playing ? "playing" : "paused"
            let model = open(url, playing: playing)
            XCTAssertEqual(model.preferences.savedPosition(for: url), 15, name)
            if playing { spin(10) { model.currentTime > 2 } }
            gate.open()
            spin(30) { model.duration > 25 }
            XCTAssertEqual(model.duration, 30, accuracy: 0.6, name)
            spin(1.5)
            XCTAssertEqual(model.isPlaying, playing, name)
            XCTAssertGreaterThan(model.currentTime, 14.9, name)
            XCTAssertLessThan(model.currentTime, 19, name)
            XCTAssertEqual(model.engine?.currentTime ?? 0, model.currentTime, accuracy: 0.6, name)
            model.shutdown()
            let saved = model.preferences.savedPosition(for: url) ?? 0
            XCTAssertGreaterThan(saved, 14.9, "\(name): the place is lost when the window closes")
            XCTAssertLessThan(saved, 19, name)
        }
    }

    /// Closed before it has been read through: the place stays as it was.
    func testClosingBeforeTheLengthIsKnownKeepsTheSavedPlace() throws {
        for playing in [false, true] {
            let url = try recording(), name = playing ? "playing" : "paused"
            let model = open(url, playing: playing)
            if playing { spin(10) { model.currentTime > 6 } } else { spin(0.5) }
            XCTAssertLessThan(model.duration, 12, name)
            model.shutdown()
            XCTAssertEqual(model.preferences.savedPosition(for: url), 15, name)
            gate.open()
        }
    }

    /// Whoever has gone somewhere else meanwhile stays there, and that is the place to remember.
    func testAViewerWhoHasMovedIsLeftAlone() throws {
        let url = try recording()
        let model = open(url, playing: false)
        // Back to the beginning: the one place of this file that is certain before it has been read through.
        model.seek(to: 0)
        gate.open()
        spin(30) { model.duration > 25 }
        spin(1)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.3)
        XCTAssertEqual(model.engine?.currentTime ?? 99, 0, accuracy: 0.3)
        model.shutdown()
        XCTAssertNil(model.preferences.savedPosition(for: url))

        // The timeline is still in hand when the length becomes known.
        let other = try recording()
        let dragging = open(other, playing: false)
        dragging.beginScrub()
        dragging.scrub(to: 0)
        gate.open()
        spin(30) { dragging.duration > 25 }
        spin(1)
        XCTAssertEqual(dragging.engine?.currentTime ?? 99, 0, accuracy: 0.3, "the picture was taken from under the pointer")
        dragging.scrub(to: 6)
        dragging.endScrub()
        spin(1)
        XCTAssertEqual(dragging.currentTime, 6, accuracy: 0.3)
        dragging.shutdown()
        XCTAssertEqual(dragging.preferences.savedPosition(for: other) ?? 0, 6, accuracy: 0.3)
    }

    /// Playback stands at 9 seconds of the first part when the length becomes known, and the reader is already in the second part, whose clock is the same
    /// again: the picture shown stays where it is, it does not jump ahead by the length of a part.
    func testThePlaceShownIsNotTheReadersPart() throws {
        let url = try recording()
        holdReading()
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        let part = try Int64(XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)) / 3
        while demuxer.lastPacketByte < part + 2_000_000, case .packet = demuxer.readPacket() {}
        XCTAssertGreaterThan(demuxer.lastPacketByte, part + 1_900_000)
        XCTAssertNil(demuxer.joinedTime(of: 9), "not read through yet")
        gate.open()
        spin(20) { demuxer.timeline?.wasReadThrough == true }
        XCTAssertEqual(demuxer.joinedTime(of: 9) ?? -1, 9, accuracy: 0.05)
        // The next jump, now on the one timeline, begins a new run.
        try demuxer.seek(to: 25)
        XCTAssertNil(demuxer.joinedTime(of: 25))
    }

    /// The reading ends in the very moment the window gets ready, between its look at the length and its look at the place.
    func testThePlaceHoldsWhenTheReadingEndsWhileTheWindowOpens() throws {
        let url = try recording()
        holdReading()
        let model = model(place: 15, in: url)
        nonisolated(unsafe) var readMeanwhile = false
        // The size of the picture is set right after the length.
        withObservationTracking { _ = model.naturalSize } onChange: {
            MainActor.assumeIsolated {
                guard model.status == .ready, let engine = model.engine as? HybridEngine, engine.awaitsTimeline else { return }
                self.gate.open()
                let end = Date().addingTimeInterval(10)
                while engine.awaitsTimeline, Date() < end { Thread.sleep(forTimeInterval: 0.005) }
                readMeanwhile = !engine.awaitsTimeline
            }
        }
        model.open(url, playlist: Playlist.explicit([url]), autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertTrue(readMeanwhile, "the test did not catch the moment")
        spin(10) { model.duration > 25 }
        spin(1.5)
        XCTAssertEqual(model.currentTime, 15, accuracy: 0.3)
        model.shutdown()
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? 0, 15, accuracy: 0.3)
    }

    /// The file is really shorter now than the place (it was replaced or cut): the place is given up, as for every other file.
    func testAPlaceBehindTheRealEndIsGivenUp() throws {
        let url = try fresh(try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10))
        let model = open(url, playing: false)
        gate.open()
        spin(20) { (model.engine as? HybridEngine)?.awaitsTimeline == false }
        spin(0.5)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.1)
        model.shutdown()
        XCTAssertNil(model.preferences.savedPosition(for: url))
    }
}
