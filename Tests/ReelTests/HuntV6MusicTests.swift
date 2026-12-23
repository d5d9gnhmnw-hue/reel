import Observation
import XCTest
@testable import Reel

/// A crossfade counts from the moment it starts, not from when the next song has finished opening.
final class HuntV6MusicTests: HuntM1Case {
    private final class Stamp: @unchecked Sendable { var value: Date? }

    func testTheOldSongsFadeDoesNotEndLateByTheTimeOpeningTakes() async throws {
        handOver(gapless: true, crossfade: 4)
        let songs = [try tone("v6-a.flac", seconds: 10), try tone("v6-bb.flac", seconds: 10)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        // The first change of the window's address is the hand-over: opening is made to take a second from there.
        let switched = Stamp()
        withObservationTracking { _ = model.url } onChange: {
            switched.value = Date()
            Thread.sleep(forTimeInterval: 1)
        }
        await spin(20) { model.url == songs[1] && !model.music.gapless.fades.isEmpty }
        let fade = try XCTUnwrap(model.music.gapless.fades.last)
        let at = try XCTUnwrap(switched.value)
        XCTAssertLessThan(fade.began.timeIntervalSince(at), 0.1)
    }
}
