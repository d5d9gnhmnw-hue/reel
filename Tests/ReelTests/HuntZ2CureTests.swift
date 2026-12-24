import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane Z2, after the check: the walk of a huge folder, the new keys, a folder beside a playlist, marks on an open film, the low welcome window.
@MainActor
final class HuntZ2CureTests: XCTestCase {
    private var base = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HuntZ2X-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        DriveQuestions.beforeLook = nil
        PlaylistImport.maxFolderEntries = 200_000
        try? FileManager.default.removeItem(at: base)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(60)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func file(_ path: String, _ text: String = "x") throws -> URL {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testTheWalkOfAFolderWithoutMediaEnds() throws {
        XCTAssertEqual(PlaylistImport.maxFolderEntries, 200_000)
        for n in 0..<100 { _ = try file("tree/n\(n).txt") }
        let lock = NSLock()
        nonisolated(unsafe) var looked = 0
        DriveQuestions.beforeLook = { _ in lock.lock(); looked += 1; lock.unlock() }
        PlaylistImport.maxFolderEntries = 20
        XCTAssertTrue(PlaylistImport.mediaFiles(in: base.appendingPathComponent("tree")).isEmpty)
        XCTAssertEqual(lock.withLock { looked }, 20)
    }

    func testAKeyTheViewerAlreadyUsesStaysTheirs() {
        for (key, id) in [("=", "Subtitles ▸ Larger"), ("-", "Subtitles ▸ Smaller"), ("0", "Subtitles ▸ Default Size")] {
            let defaults = MemoryDefaults()
            let binding = ShortcutBinding(key: key, flags: [.option])
            ShortcutOverrides(defaults: defaults).set(binding, for: "Window ▸ Library", default: .none)
            let now = ShortcutOverrides(defaults: defaults)
            XCTAssertEqual(now.override(for: "Window ▸ Library"), binding)
            XCTAssertEqual(now.override(for: id), ShortcutBinding.none, "\(id) gives the key up")
        }
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent) }

    private func parsedList(_ text: String) throws -> ParsedPlaylist {
        var visited = Set<String>(), budget = PlaylistFile.maximumEntries
        return try PlaylistFile.expand(try file("list.m3u", text), languages: [], visited: &visited, budget: &budget)
    }

    func testAFolderChosenWithAPlaylistIsHandedOnWhole() throws {
        _ = try file("Bonus/a.mp4"); _ = try file("Bonus/b.mp4"); _ = try file("film.mp4")
        let bonus = base.appendingPathComponent("Bonus")
        let list = try parsedList("#EXTM3U\nfilm.mp4\n")
        XCTAssertEqual(names(PlayerModel.notNamed(in: list, [bonus])), ["Bonus"], "one list, not a window for each file")
        XCTAssertEqual(names(PlayerModel.notNamed(in: nil, [bonus])), ["Bonus"])
    }

    func testAFolderTheListNamesInPartGivesTheRest() throws {
        _ = try file("Songs/a.mp4"); _ = try file("Songs/b.mp4")
        let songs = base.appendingPathComponent("Songs")
        XCTAssertEqual(names(PlayerModel.notNamed(in: try parsedList("#EXTM3U\nSongs/a.mp4\n"), [songs])), ["b.mp4"])
        XCTAssertEqual(names(PlayerModel.notNamed(in: try parsedList("#EXTM3U\nSongs/a.mp4\nSongs/b.mp4\n"), [songs])), [])
    }

    func testAnEmptyFolderChosenWithAPlaylistIsHandedOnToBeSaid() throws {
        let empty = base.appendingPathComponent("Empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertEqual(names(PlayerModel.notNamed(in: nil, [empty])), ["Empty"])
    }

    func testAMarkOnAnOpenFilmHoldsUntilTheViewerMovesOn() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg")
        let made = try Fixtures.make("z2-cure-200.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 200)
        let films = base.appendingPathComponent("films")
        try FileManager.default.createDirectory(at: films, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: made, to: films.appendingPathComponent("film.mkv"))
        let prefs = Preferences(defaults: MemoryDefaults())
        let library = LibraryModel(store: LibraryStore(directory: base.appendingPathComponent("s")), history: LibraryHistory(directory: base.appendingPathComponent("h")),
                                   durations: LibraryDurations(directory: base.appendingPathComponent("c")), posters: LibraryPosters(directory: base.appendingPathComponent("c/P")),
                                   preferences: prefs, defaults: MemoryDefaults(), facts: LibraryFactsStore(directory: base.appendingPathComponent("c")),
                                   smartFolders: SmartFolderStore(directory: base.appendingPathComponent("s")), exclusions: LibraryExclusions(directory: base.appendingPathComponent("s")))
        library.open()
        defer { library.close() }
        XCTAssertEqual(library.addFolder(films), .added)
        await waitUntil { library.flatIDs.count == 1 }
        let id = try XCTUnwrap(library.flatIDs.first), url = URL(fileURLWithPath: id)
        let player = PlayerModel(preferences: prefs)
        defer { player.shutdown() }
        library.openPlayers = { [player] }
        player.open(url, autoplay: false)
        await waitUntil { player.status == .ready }
        player.seek(to: 48)
        await waitUntil { player.currentTime > 47 }
        func progress() async -> LibraryEntry.Progress? {
            await library.deriveNow()
            return library.groups.flatMap(\.items).first?.progress
        }
        for watched in [true, false] {
            if watched { library.markWatched([id]) } else { library.markUnwatched([id]) }
            player.saveResumePoint()
            XCTAssertNil(prefs.savedPosition(for: url), "where it stands is not written back")
            player.seek(to: 60)   // not yet 30 seconds further
            await waitUntil { player.currentTime > 59 }
            player.saveResumePoint()
            XCTAssertNil(prefs.savedPosition(for: url))
            player.seek(to: 48)
            await waitUntil { player.currentTime < 49 }
        }
        library.markWatched([id])
        player.close()
        let mark = await progress()
        XCTAssertEqual(mark, .watched, "closing the window keeps the mark")
        XCTAssertNil(prefs.savedPosition(for: url))

        // Moved on by more than 30 seconds: the viewer is watching it again, and the place is kept as ever.
        player.open(url, autoplay: false)
        await waitUntil { player.status == .ready }
        library.markWatched([id])
        player.seek(to: 45)
        await waitUntil { player.currentTime > 44 }
        player.saveResumePoint()
        XCTAssertEqual(prefs.savedPosition(for: url) ?? 0, 45, accuracy: 2)

        // Marked in the credits: playing on to the window's closing keeps the mark, going back to watch again does not.
        player.seek(to: 155)
        await waitUntil { player.currentTime > 154 }
        library.markWatched([id])
        player.seek(to: 188)
        await waitUntil { player.currentTime > 187 }
        player.saveResumePoint()
        XCTAssertNil(prefs.savedPosition(for: url), "the credits playing on do not take the mark back")
        player.seek(to: 100)
        await waitUntil { player.currentTime < 101 }
        player.saveResumePoint()
        XCTAssertEqual(prefs.savedPosition(for: url) ?? 0, 100, accuracy: 2)
    }

    /// The welcome window with Continue Watching cards in low windows: nothing may reach the edges (the page has 40 points above and below).
    func testALowWelcomeWindowIsNotCutOff() async throws {
        let names = ["Harbor Lights.mp4", "Desert Crossing.mkv", "Northern Rail.mp4"]
        let prefs = Preferences(defaults: MemoryDefaults())
        for name in names {
            let url = try file("placeholders/\(name)")
            prefs.savePosition(600, for: url, duration: 3000)
        }
        let model = PlayerModel(preferences: prefs)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        let host = NSHostingView(rootView: ZStack { Color.black; WelcomeView(model: model) }.preferredColorScheme(.dark))
        window.contentView = host
        window.orderBack(nil)

        /// The first and last rows that show something, and the height, in points.
        func drawn() throws -> (first: Int, last: Int, height: Int) {
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = max(1, rep.pixelsHigh / Int(host.bounds.height))
            let rows = stride(from: 0, to: rep.pixelsHigh, by: scale).filter { y in
                stride(from: 0, to: rep.pixelsWide, by: scale).contains { x in (rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0) > 0.2 }
            }
            return ((rows.first ?? 0) / scale, (rows.last ?? 0) / scale, rep.pixelsHigh / scale)
        }
        // The cards come once the files have been looked for.
        let end = Date().addingTimeInterval(60)
        while try drawn().last - drawn().first < 330, Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThan(try drawn().last - drawn().first, 330, "the cards show in a window with room")
        for (width, height) in [(320, 200), (320, 260), (480, 270)] {
            window.setContentSize(NSSize(width: width, height: height))
            try await Task.sleep(for: .milliseconds(100))
            let now = try drawn()
            XCTAssertGreaterThanOrEqual(now.first, 20, "\(width)x\(height): cut at the top")
            XCTAssertLessThanOrEqual(now.last, now.height - 20, "\(width)x\(height): cut at the bottom")
        }
    }
}
