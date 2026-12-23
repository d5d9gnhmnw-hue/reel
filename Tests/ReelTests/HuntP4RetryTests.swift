import XCTest
@testable import Reel

/// Play on a film that failed tries it again.
@MainActor
final class HuntP4RetryTests: HuntP4Case {
    private func failThenBringBack(_ press: (PlayerModel) -> Void) async throws {
        let source = try clip()
        let film = try scratch().appendingPathComponent("film.mkv")
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(film)
        await wait { isFailed(model) }
        XCTAssertTrue(isFailed(model), "the missing file did not fail")
        try FileManager.default.copyItem(at: source, to: film)
        press(model)
        await wait { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.url?.lastPathComponent, "film.mkv")
    }

    func testPlayPauseTriesAFailedFilmAgain() async throws {
        try await failThenBringBack { $0.togglePlayPause() }
    }

    func testPlayTriesAFailedFilmAgain() async throws {
        try await failThenBringBack { $0.play() }
    }

    /// A drive that was pulled: Play must not run the clock with nothing to show, and works once the drive is back.
    func testPlayAfterAPulledDiskOpensTheFilmAgain() async throws {
        let source = try clip(seconds: 90)
        let work = try scratch()
        let volume = try XCTUnwrap(X5SmallVolume(megabytes: 60, in: work), "no disk image")
        defer { X5SmallVolume.run("/usr/bin/hdiutil", ["detach", volume.mount.path, "-force", "-quiet"]) }
        let film = volume.mount.appendingPathComponent("film.mkv")
        let next = volume.mount.appendingPathComponent("next.mkv")
        try FileManager.default.copyItem(at: source, to: film)
        try FileManager.default.copyItem(at: source, to: next)
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(film, playlist: Playlist.explicit([film, next]))
        await wait { model.status == .ready && model.currentTime > 7 }
        try reelSkipUnless(model.status == .ready && model.currentTime > 7, "the film did not start")
        volume.detach()
        await wait(20) { isFailed(model) }
        XCTAssertTrue(isFailed(model))

        model.togglePlayPause()   // the drive is still away: the card again, and no step to the next entry
        XCTAssertFalse(model.isPlaying, "Play pretends to play under the card")
        await wait { isFailed(model) }
        XCTAssertTrue(isFailed(model))
        XCTAssertEqual(model.url?.lastPathComponent, "film.mkv")

        XCTAssertEqual(X5SmallVolume.run("/usr/bin/hdiutil", ["attach", work.appendingPathComponent("X5Small.dmg").path,
                                                             "-mountpoint", volume.mount.path, "-nobrowse", "-quiet"]), 0)
        model.togglePlayPause()
        await wait { model.status == .ready && model.currentTime > 5 }
        XCTAssertEqual(model.status, .ready)
        XCTAssertGreaterThan(model.currentTime, 5, "it goes on near the place where it stopped")
    }
}
