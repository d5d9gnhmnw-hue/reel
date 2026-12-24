import XCTest
@testable import Reel

/// Lane Y1: the next episodes of a series on a network share.
@MainActor
final class HuntY1FolderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y1share")
        for name in ["Episode 1.flac", "Episode 2.flac", "Episode 10.flac"] { _ = try Y1.sound(name, seconds: 30, in: scratch) }
        PlaylistImport.volumeIsLocalForTests = { _ in false }
    }

    override func tearDown() {
        PlaylistImport.volumeIsLocalForTests = nil
        DriveQuestions.beforeLook = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    func testTheNextEpisodesOfAShareAreQueued() throws {
        let preferences = Y1.preferences()
        preferences.queueNextEpisodes = true
        let model = Y1.model(preferences)
        defer { model.close() }
        model.open(scratch.appendingPathComponent("Episode 1.flac"))
        Y1.spin(30) { model.playlist.items.count == 3 }
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), ["Episode 1.flac", "Episode 2.flac", "Episode 10.flac"])
        XCTAssertTrue(model.canOpenNext)
    }

    func testNextStepsThroughAShareWhenNothingIsQueued() throws {
        let model = Y1.model()
        defer { model.close() }
        model.open(scratch.appendingPathComponent("Episode 2.flac"))
        Y1.spin(30) { model.canOpenNext && model.canOpenPrevious }
        XCTAssertTrue(model.canOpenNext)
        XCTAssertTrue(model.canOpenPrevious)
    }

    /// A share that does not answer the listing: the window goes on, and only the neighbors are missing.
    func testAShareThatSleepsCostsOnlyTheNeighbors() throws {
        let release = DispatchSemaphore(value: 0)
        let folder = scratch.lastPathComponent
        let asked = DispatchSemaphore(value: 0)
        DriveQuestions.beforeLook = { url in
            // The listing asks about the folder itself.
            guard url.lastPathComponent == folder, !Thread.isMainThread else { return }
            asked.signal()
            _ = release.wait(timeout: .now() + 60)
        }
        defer { release.signal() }
        let preferences = Y1.preferences()
        preferences.queueNextEpisodes = true
        let model = Y1.model(preferences)
        defer { model.close() }
        let first = scratch.appendingPathComponent("Episode 1.flac")
        model.open(first)
        XCTAssertTrue(Y1.ready(model, first))
        Y1.spin(20) { asked.wait(timeout: .now()) == .success }
        XCTAssertEqual(model.playlist.items.count, 1)
        release.signal()
        Y1.spin(30) { model.playlist.items.count == 3 }
        XCTAssertEqual(model.playlist.items.count, 3)
    }

    /// Shuffle Whole Albums reads the tags of every song: on a share that happens in the drive's line, and the click does not wait for it.
    func testShuffleByAlbumDoesNotWaitForASilentShare() throws {
        var songs: [URL] = []
        for album in ["Alpha", "Beta", "Gamma", "Delta"] {
            for track in 1...4 {
                let url = scratch.appendingPathComponent("album-\(album)-\(track).flac")
                try X5.ffmpeg(["-f", "lavfi", "-i", "sine=sample_rate=22050", "-t", "2", "-metadata", "ALBUM=\(album)", "-metadata", "TRACK=\(track)", "-y", url.path])
                songs.append(url)
            }
        }
        let release = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
        DriveQuestions.folderAsDrive = scratch.lastPathComponent
        defer { DriveQuestions.folderAsDrive = nil }
        let music = MusicPreferences.shared
        let saved = music.shuffleByAlbum
        music.shuffleByAlbum = true
        defer { music.shuffleByAlbum = saved }
        let model = Y1.model()
        defer { model.close() }
        model.open(songs[0], playlist: Playlist.explicit(songs), autoplay: false)
        XCTAssertTrue(Y1.ready(model, songs[0]))
        // The share falls silent: no song of it can be looked at.
        DriveQuestions.beforeLook = { url in
            guard url.lastPathComponent.hasPrefix("album-"), !Thread.isMainThread else { return }
            asked.signal()
            if release.wait(timeout: .now() + 60) == .success { release.signal() }
        }
        defer { release.signal() }
        model.toggleShuffle()
        XCTAssertTrue(model.playlist.isShuffled)
        var wasAsked = false
        Y1.spin(20) { wasAsked = wasAsked || asked.wait(timeout: .now()) == .success; return wasAsked }
        XCTAssertTrue(wasAsked, "the tags were not read in the drive's line")
        /// The rest of the current song's album aside, every album comes in one piece and in track order.
        func grouped() -> Bool {
            let names = model.playlist.shuffleQueue.map { $0.deletingPathExtension().lastPathComponent.components(separatedBy: "-") }
            let albums = names.map { $0[1] }
            let runs = albums.enumerated().filter { $0.offset == 0 || albums[$0.offset - 1] != $0.element }.count
            return runs == Set(albums).count && zip(names, names.dropFirst()).allSatisfy { $0.0[1] != $0.1[1] || $0.0[2] < $0.1[2] }
        }
        release.signal()
        Y1.spin(30) { grouped() }
        XCTAssertTrue(grouped(), "the order did not arrive: \(model.playlist.shuffleQueue.map(\.lastPathComponent))")
        XCTAssertEqual(model.playlist.shuffleQueue.count, songs.count - 1)
    }
}
