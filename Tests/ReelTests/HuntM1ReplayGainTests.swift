import XCTest
@testable import Reel

/// Lane M1 bug hunt: Settings ▸ Audio ▸ Music "Volume leveling uses" (track or album gain) must reach the song that plays and the
/// songs that have been played before.
@MainActor
final class HuntM1ReplayGainTests: HuntM1Case {
    private var savedMode = ReplayGainInfo.Mode.track

    override func setUp() async throws {
        try await super.setUp()
        savedMode = MusicPreferences.shared.replayGainMode
    }

    override func tearDown() async throws {
        MusicPreferences.shared.replayGainMode = savedMode
        try await super.tearDown()
    }

    private func taggedSong(_ name: String) throws -> URL {
        try tone(name, seconds: 6, codec: ["-metadata", "REPLAYGAIN_TRACK_GAIN=-9.00 dB", "-metadata", "REPLAYGAIN_ALBUM_GAIN=-3.00 dB", "-c:a", "flac"])
    }

    private func normalizingModel() -> PlayerModel {
        let model = makeModel()
        model.preferences.audio.normalizeVolume = true
        model.preferences.rememberTracks = true
        return model
    }

    func testChangingTheModeReachesTheSongThatPlays() async throws {
        MusicPreferences.shared.replayGainMode = .track
        let model = normalizingModel(); defer { model.shutdown() }
        model.open(try taggedSong("rg-live.flac"), autoplay: false)
        await spin(10) { model.audioStage.estimate?.source == .tag }
        let track = try XCTUnwrap(model.audioStage.estimate?.lufs)
        MusicPreferences.shared.replayGainMode = .album
        await spin(5) { abs((model.audioStage.estimate?.lufs ?? track) - track) > 1 }
        XCTAssertEqual(try XCTUnwrap(model.audioStage.estimate?.lufs), track - 6, accuracy: 0.1, "the album gain is 6 dB higher")
    }

    func testASongPlayedBeforeFollowsTheModeChosenNow() async throws {
        MusicPreferences.shared.replayGainMode = .track
        let song = try taggedSong("rg-again.flac")
        let model = normalizingModel(); defer { model.shutdown() }
        model.open(song, autoplay: false)
        await spin(10) { model.audioStage.estimate?.source == .tag }
        let track = try XCTUnwrap(model.audioStage.estimate?.lufs)
        model.close()
        MusicPreferences.shared.replayGainMode = .album
        model.open(song, autoplay: false)
        await spin(10) { model.status == .ready && model.audioStage.estimate != nil }
        await spin(1)
        XCTAssertEqual(try XCTUnwrap(model.audioStage.estimate?.lufs), track - 6, accuracy: 0.1)
    }
}
