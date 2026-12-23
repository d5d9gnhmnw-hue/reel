import XCTest
@testable import Reel

/// Cloud files are not fetched by the welcome screen; a missing drive does not shorten the saved playlist.
@MainActor
final class HuntP4StorageTests: HuntP4Case {
    func testNoPictureAndNoLengthProbeForAFileThatIsOnlyInTheCloud() async throws {
        let film = try scratch().appendingPathComponent("cloud.mkv")
        try FileManager.default.copyItem(at: clip(), to: film)
        let original = CloudFile.flags
        defer { CloudFile.flags = original }
        let path = film.path
        CloudFile.flags = { $0.hasSuffix(path) ? UInt32(SF_DATALESS) : original($0) }
        let thumbnails = ContinueWatchingThumbnails(directory: try scratch())
        let item = ContinueWatchingItem(url: film, position: 3, duration: 8)
        let away = await thumbnails.image(for: item)
        XCTAssertNil(away, "making the picture reads the file, which downloads it")

        let prefs = preferences()
        prefs.savePosition(6, for: film, duration: nil)
        let store = ContinueWatchingStore(preferences: prefs, thumbnails: thumbnails)
        await store.refreshAndWait()
        await wait(2) { store.probeCount > 0 }
        XCTAssertEqual(store.probeCount, 0)

        CloudFile.flags = original
        await store.refreshAndWait()
        await wait { store.probeCount > 0 }
        XCTAssertEqual(store.probeCount, 1, "asked again once it is on the Mac")
        let here = await thumbnails.image(for: item)
        XCTAssertNotNil(here)
    }

    func testRestoringWithoutTheDriveKeepsTheSavedList() async throws {
        let folder = try scratch()
        let files = ["a.mkv", "b.mkv"].map { folder.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        let ghost = URL(fileURLWithPath: "/Volumes/P4Gone/ghost.mkv")
        let saved = try XCTUnwrap(PlaylistStore.encode(Playlist.explicit([files[0], ghost, files[1]])))
        let prefs = preferences()
        prefs.savedPlaylistData = saved
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.restoreSavedPlaylist()
        await wait { !model.playlist.items.isEmpty }
        XCTAssertEqual(model.playlist.items.count, 2)
        XCTAssertEqual(prefs.savedPlaylistData, saved)
    }
}

/// The spinner says when the wait is for a file that is only in the cloud.
@MainActor
final class HuntP4CloudOpenTests: HuntP4Case {
    func testOpeningACloudFileIsMarkedAndTheNextOpenIsNot() async throws {
        let film = try clip()
        let original = CloudFile.flags
        defer { CloudFile.flags = original }
        CloudFile.flags = { $0 == film.path ? UInt32(SF_DATALESS) : original($0) }
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(film)
        await wait { model.isDownloadingFromCloud }
        XCTAssertTrue(model.isDownloadingFromCloud)
        CloudFile.flags = original
        model.open(film)
        XCTAssertFalse(model.isDownloadingFromCloud)
    }
}
