import XCTest
@testable import Reel

/// Found when the lanes of 1.0.4 were read together: an album folder dropped with its playlist, and a disc menu in a playlist that is converted.
@MainActor
final class HuntMerge4Tests: XCTestCase {
    private var folder: URL!
    private var manager: WindowManager { WindowManager.shared }

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-m4-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(folder)
        manager.controllers.map { $0 }.forEach { $0.window?.close() }
    }

    override func tearDown() { manager.controllers.map { $0 }.forEach { $0.window?.close() } }

    @discardableResult
    private func write(_ name: String, _ text: String = "x") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Everything in an album folder is selected and dropped on the picture: the songs, their list and the cover.
    func testAnAlbumDroppedWithItsPlaylistPlaysOnce() async throws {
        let songs = try ["1.mp3", "2.mp3", "3.mp3"].map { try write($0) }
        let list = try write("album.m3u", "1.mp3\n2.mp3\n3.mp3\n")
        let extras = [try write("cover.jpg"), try write("album.nfo")]
        let model = manager.newWindow().model
        model.openPlaylistFile(list, droppedWith: songs + extras)
        await wait(5) { model.url != nil }
        await wait(0.5)
        XCTAssertEqual(manager.controllers.count, 1, "the songs play from the list, not in a second window too")
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), ["1.mp3", "2.mp3", "3.mp3"])
    }

    func testAVideoTheListDoesNotNameStillOpens() async throws {
        let song = try write("1.mp3"), film = try write("film.mkv")
        let list = try write("album.m3u", "1.mp3\n")
        let model = manager.newWindow().model
        model.openPlaylistFile(list, droppedWith: [song, film])
        await wait(5) { manager.controllers.count == 2 && model.url != nil }
        XCTAssertEqual(manager.controllers.map { $0.model.url?.lastPathComponent }, ["1.mp3", "film.mkv"])
    }

    /// Nothing in the list can play: what was dropped with it does, in this window.
    func testSongsDroppedWithAnEmptyListPlay() async throws {
        let song = try write("1.mp3"), list = try write("album.m3u", "# nothing\n")
        let model = manager.newWindow().model
        model.openPlaylistFile(list, droppedWith: [song])
        await wait(5) { model.url != nil }
        XCTAssertEqual(model.url?.lastPathComponent, "1.mp3")
        XCTAssertEqual(manager.controllers.count, 1)
    }

    /// A menu has no end, so converting one would never finish: Convert Playlist takes the disc's film instead.
    func testConvertPlaylistTakesTheFilmOfADiscNotItsMenu() {
        let disc = URL(fileURLWithPath: "/tmp/DISC", isDirectory: true), film = URL(fileURLWithPath: "/tmp/film.mkv")
        let second = DiscSelection.url(disc, choosing: 2)
        XCTAssertEqual(ConvertSheetPresenter.batchSources([DiscSelection.menuURL(disc, .root), film, second]), [DiscSelection.url(disc, choosing: nil, explicitMain: true), film, second])
        // Named, not bare: a bare address is the menu again when Settings open discs at their menu.
        XCTAssertEqual(ConvertSheetPresenter.batchSources([DiscSelection.menuURL(disc, .title)]).first?.fragment, "title=main")
    }
}
