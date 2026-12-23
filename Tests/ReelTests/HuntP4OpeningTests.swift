import XCTest
@testable import Reel

/// What a drop or an open does with things that are not films, and with folders.
@MainActor
final class HuntP4OpeningTests: HuntP4Case {
    private func files(_ names: [String], in folder: URL) throws -> [URL] {
        try names.map { name in
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("not a film".utf8).write(to: url)
            return url
        }
    }

    func testAPictureOrTextFileIsNotTakenOverAFilm() throws {
        let odd = try files(["notes.txt", "paper.pdf", "photo.png", "photo.jpg", "page.html", "stuff.zip"], in: scratch())
        for url in odd {
            XCTAssertNil(WindowManager.dropPlan(for: [url], windowHasMedia: true), url.lastPathComponent)
            XCTAssertEqual(WindowManager.dropPlan(for: [url], windowHasMedia: false)?.media, [url], "an empty window still tries \(url.lastPathComponent)")
        }
        for url in try files(["VIDEO.bin", "noextension", "movie.part"], in: scratch()) {
            XCTAssertEqual(WindowManager.dropPlan(for: [url], windowHasMedia: true)?.media, [url], url.lastPathComponent)
        }
    }

    func testDroppingATextFileLeavesTheFilmAlone() async throws {
        let film = try clip()
        let note = try files(["notes.txt"], in: scratch())[0]
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(film)
        await wait { model.status == .ready }
        XCTAssertFalse(WindowManager.shared.drop([note], on: model))
        XCTAssertEqual(model.url?.lastPathComponent, film.lastPathComponent)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.hud?.text, "There is nothing to play in what was dropped")
    }

    func testAFolderOfEpisodesOpensAndDropsAsOneList() throws {
        let folder = try scratch().appendingPathComponent("Season 1", isDirectory: true)
        _ = try files(["E2.mkv", "E10.mkv", "cover.txt"], in: folder)
        XCTAssertEqual(OpenLook.of([folder]).media.map(\.lastPathComponent), ["E2.mkv", "E10.mkv"])
        XCTAssertEqual(DropLook.of([folder]).media.map(\.lastPathComponent), ["E2.mkv", "E10.mkv"])
        XCTAssertEqual(WindowManager.dropPlan(for: [folder], windowHasMedia: true)?.media.count, 2)
    }

    func testAnEmptyFolderAndAPackageGiveNothing() throws {
        let work = try scratch()
        let empty = work.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let app = work.appendingPathComponent("Some.app", isDirectory: true)
        _ = try files(["Contents/Resources/intro.mp4"], in: app)
        for url in [empty, app] {
            XCTAssertNil(WindowManager.dropPlan(for: [url], windowHasMedia: true), url.lastPathComponent)
            XCTAssertEqual(OpenLook.of([url]).media, [], url.lastPathComponent)
        }
    }

    func testOpeningAFolderMakesOneWindowEvenWithSeparateWindowsChosen() async throws {
        let film = try clip()
        let folder = try scratch().appendingPathComponent("Season", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: film, to: folder.appendingPathComponent("E1.mkv"))
        try FileManager.default.copyItem(at: film, to: folder.appendingPathComponent("E2.mkv"))
        let was = Preferences.shared.openMultipleAsPlaylist
        Preferences.shared.openMultipleAsPlaylist = false
        defer { Preferences.shared.openMultipleAsPlaylist = was; closeWindows() }
        closeWindows()
        WindowManager.shared.open([folder])
        await wait { WindowManager.shared.controllers.first?.model.status == .ready }
        XCTAssertEqual(WindowManager.shared.controllers.count, 1)
        XCTAssertEqual(WindowManager.shared.controllers.first?.model.playlist.items.map(\.lastPathComponent), ["E1.mkv", "E2.mkv"])
    }

    func testOpeningAnEmptyFolderSaysSoAndGivesAWindow() async throws {
        let empty = try scratch().appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { closeWindows() }
        closeWindows()
        WindowManager.shared.current = nil
        WindowManager.shared.open([empty])
        await wait(3) { WindowManager.shared.current?.hud != nil }
        XCTAssertEqual(WindowManager.shared.controllers.count, 1)
        XCTAssertEqual(WindowManager.shared.current?.hud?.text, "There is nothing to play in this folder")
    }

    /// An empty folder says so in the front window; what that window is opening, or the card it shows, stays.
    func testAnEmptyFolderLeavesTheFilmThatIsOpening() async throws {
        let film = try clip()
        let work = try scratch()
        let empty = work.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        closeWindows()
        defer { closeWindows() }
        let model = WindowManager.shared.newWindow().model
        model.isMuted = true
        model.openHoldForTests = { try? await Task.sleep(for: .seconds(1)) }
        model.open(film)
        XCTAssertEqual(model.status, .loading)
        WindowManager.shared.open([empty])
        await wait(3) { model.hud != nil }
        XCTAssertEqual(model.hud?.text, "There is nothing to play in this folder")
        await wait(6) { model.status == .ready }
        XCTAssertEqual(model.status, .ready, "the film that was opening is gone")

        model.openHoldForTests = nil
        model.openNetworkStream(URL(string: "http://127.0.0.1:9/film.ts")!)
        model.failLoad("The stream ended")
        WindowManager.shared.open([empty])
        XCTAssertEqual(model.status, .failed("The stream ended"), "the card is gone")
    }

    func testAMIDIFileIsNotTakenOverAFilm() throws {
        for url in try files(["song.mid", "song.midi"], in: scratch()) {
            XCTAssertNil(WindowManager.dropPlan(for: [url], windowHasMedia: true), url.lastPathComponent)
            XCTAssertEqual(WindowManager.dropPlan(for: [url], windowHasMedia: false)?.media, [url], "an empty window still says why it cannot play")
        }
    }

    func testClosingEmptiesWhatTheMenusShow() async throws {
        let film = try clip()
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(film)
        await wait { model.status == .ready && !model.audioTracks.isEmpty }
        XCTAssertFalse(model.audioTracks.isEmpty)
        model.chapters = [ChapterInfo(start: 0, end: 1, title: "One")]
        model.close()
        XCTAssertEqual(model.chapters, [])
        XCTAssertEqual(model.audioTracks, [])
        XCTAssertEqual(model.embeddedSubtitleTracks, [])
        XCTAssertEqual(model.externalSubtitles, [])
        XCTAssertNil(model.activeExternalSubtitleID)
    }
}
