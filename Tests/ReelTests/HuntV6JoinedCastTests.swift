import XCTest
@testable import Reel

/// Streaming (and casting) a recording whose clock starts over: the length is that of the joined recording, as the player shows it.
@MainActor
final class HuntV6JoinedCastTests: XCTestCase {
    /// Three parts of 4 s whose clocks all start at 0: the file's own length says 4 s.
    private func joined(_ name: String) throws -> URL {
        let part = try E1Joined.part("v6-part.ts", E1Joined.h264, offset: 0)
        return try E1Joined.join(name, [part, part, part])
    }

    private func spin(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func model() -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        return model
    }

    func testTheWindowsOwnRecordingIsStreamedWithItsJoinedLength() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let url = try joined("v6-own.ts")
        XCTAssertEqual(try MediaProbe.probe(url).duration, 4, accuracy: 1, "the fixture: the container names one part")
        let model = model(); defer { model.shutdown() }
        model.open(url)
        await spin(15) { model.status == .ready && model.duration > 11 }
        XCTAssertEqual(model.duration, 12, accuracy: 1)
        let state = model.streamState
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model, startAt: 0)
        defer { state.stopSession() }
        XCTAssertTrue(state.isActive, state.failure ?? "")
        XCTAssertEqual(state.sourceDuration, 12, accuracy: 1)
    }

    func testTheNextRecordingInTheQueueGetsItsJoinedLengthBesideTheStream() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let url = try joined("v6-next.ts")
        let model = model(); defer { model.shutdown() }
        model.open(try Fixtures.make("v6-short.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"]))
        await spin(15) { model.status == .ready }
        let state = model.streamState
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model, startAt: 0, file: url)
        defer { state.stopSession() }
        XCTAssertTrue(state.isActive, state.failure ?? "")
        await spin(10) { state.sourceDuration > 11 }
        XCTAssertEqual(state.sourceDuration, 12, accuracy: 1)
    }
}
