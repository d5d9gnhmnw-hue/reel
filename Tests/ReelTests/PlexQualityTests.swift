import CryptoKit
import XCTest
@testable import Reel

/// 4K, 1080p, 720p, SD: sorting and filtering a library of the server by them (the owner, Dec 28 2026).
final class PlexQualityTests: XCTestCase {
    private static let shows = PlexLibrary(id: "1", title: "Shows", kind: .show, changedAt: 1)

    private static func media(_ width: Int, _ height: Int) -> [String: Any] { ["id": 1, "width": width, "height": height, "Part": [["id": 1, "key": "/library/parts/1/1/file.mkv"]]] }

    private static let films: [[String: Any]] = [
        PXData.item(1, "Apple", ["Media": [media(1920, 1080)]]),
        PXData.item(2, "Birch", ["Media": [media(3840, 1600)]]),
        PXData.item(3, "Cedar", ["Media": [media(720, 576)], "viewCount": 1]),
        PXData.item(4, "Dahlia", ["Media": [media(3840, 2160), media(1920, 1080)], "viewCount": 1]),
        PXData.item(5, "Elm"),
        PXData.item(6, "Fern", ["Media": [["id": 1, "videoResolution": "720"]]]),
    ]

    private func store(_ server: PXData, _ disk: PlexDisk, _ library: PlexLibrary = PXData.library()) -> PlexTitleStore {
        PlexTitleStore(library: library, client: server, disk: disk, writesAfter: 0.05)
    }

    private func names(_ store: PlexTitleStore, _ sort: PlexSort = .title, _ show: PlexShow = .everything, _ quality: PlexQuality? = nil) async -> [String] {
        await store.arranged(sort, show: show, quality: quality).titles.map(\.title)
    }

    // MARK: What is 4K

    func testTheSizesAndTheServersWords() {
        let sizes: [(Int, Int, PlexQuality?)] = [(3840, 2160, .uhd), (3840, 1600, .uhd), (2880, 2160, .uhd), (7680, 4320, .uhd), (1920, 1080, .hd1080), (1920, 800, .hd1080), (1440, 1080, .hd1080),
                                                 (1280, 720, .hd720), (1280, 534, .hd720), (960, 720, .hd720), (720, 576, .sd), (640, 480, .sd),
                                                 (1080, 1920, .hd1080), (2160, 3840, .uhd), (720, 1280, .hd720), (576, 1024, .sd), (0, 0, nil), (-5, 0, nil)]
        for (width, height, quality) in sizes { XCTAssertEqual(PlexQuality(width: width, height: height), quality, "\(width) x \(height)") }
        for (word, quality) in [("4k", PlexQuality.uhd), ("4K", .uhd), ("8k", .uhd), ("1080", .hd1080), ("1080p", .hd1080), ("720", .hd720), ("576", .sd), ("480", .sd), ("sd", .sd)] {
            XCTAssertEqual(PlexQuality(word: word), quality, word)
        }
        for word in ["", "p", "hd", "-1", "0", "ultra"] { XCTAssertNil(PlexQuality(word: word), word) }
        XCTAssertEqual(PlexQuality.allCases.map(\.words), ["4K", "1080p", "720p", "SD"])
        // The page of a film says the same.
        XCTAssertEqual(PlexFilmWords.resolution(width: 3840, height: 1600), "4K")
        XCTAssertEqual(PlexFilmWords.resolution(width: 720, height: 576), "576p")
        XCTAssertEqual(PlexFilmWords.resolution(width: 576, height: 1024), "576p")
        XCTAssertEqual(PlexFilmWords.resolution(width: 0, height: 0), "")
    }

    func testATitleHasAllItsQualities() {
        let both: PlexQualities = [PlexQualities(.uhd), PlexQualities(.sd)]
        XCTAssertTrue(both.has(.uhd) && both.has(.sd) && !both.has(.hd1080))
        XCTAssertEqual(both.best, .uhd)
        XCTAssertNil(PlexQualities().best)
        XCTAssertEqual([PlexQualities(), .init(.sd), .init(.hd720), .init(.hd1080), .init(.uhd), both].map(\.rank), [0, 1, 2, 3, 4, 4])
        XCTAssertEqual(PlexQualities(rawValue: 0xF1), .init(.sd), "nothing else is ever in it")
    }

    // MARK: Films

    func testFilmsAreSortedAndFilteredByQuality() async throws {
        let server = PXData.server(PXData.World(Self.films)), store = store(server, PXData.disk(self))
        var found = await names(store, .quality)
        XCTAssertEqual(found, ["Birch", "Dahlia", "Apple", "Fern", "Cedar", "Elm"], "the best first, by name among equals, what is not known last")
        found = await names(store, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Birch", "Dahlia"])
        found = await names(store, .title, .everything, .hd1080)
        XCTAssertEqual(found, ["Apple", "Dahlia"], "a film that is there twice is in both")
        found = await names(store, .title, .everything, .hd720)
        XCTAssertEqual(found, ["Fern"], "the server's word, where it gives no size")
        found = await names(store, .title, .everything, .sd)
        XCTAssertEqual(found, ["Cedar"])
        found = await names(store, .title, .unwatched, .uhd)
        XCTAssertEqual(found, ["Birch"])
        found = await names(store)
        XCTAssertEqual(found.count, 6)
        XCTAssertEqual(server.asked.count, 1, "sorting and filtering ask nobody")
        XCTAssertFalse(server.asked[0].query["excludeElements"]!.contains("Media"))
        let known = await store.arranged(.quality, show: .everything, quality: nil).qualities
        XCTAssertEqual(known, .known)
    }

    func testTheQualityIsKeptOnDiskAndThroughAnAnswerAboutMarks() async throws {
        let world = PXData.World(Self.films), server = PXData.server(world), disk = PXData.disk(self)
        _ = await store(server, disk).arranged(.title, show: .everything)
        _ = await PXData.until { await PlexTitleStoreFile.exists(disk, server) }
        let second = store(server, disk), before = server.asked.count
        var found = await names(second, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Birch", "Dahlia"])
        XCTAssertEqual(server.asked.count, before, "from disk")
        // The answer about marks leaves the files out, and the quality stays.
        for number in 1...6 { world.change(number, ["Media": []]) }
        world.change(2, ["viewCount": 1])
        await second.seen(["1", "2", "3", "4"].map { PlexItemID($0)! })
        found = await names(second, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Birch", "Dahlia"])
        found = await names(second, .title, .unwatched, .uhd)
        XCTAssertEqual(found, [], "and the mark is new")
    }

    /// The file as Reel 2.0 and 2.0.1 wrote it.
    private func oldFile(_ titles: [PlexTitle], marks: [PlexItemID: PlexHandMark], owner: String) -> Data {
        var out = PlexBytes()
        out.add(UInt32(0x5258_5054)); out.add(UInt16(1)); out.add(owner); out.add(Int64(1)); out.add(UInt8(1)); out.add(UInt32(titles.count))
        for title in titles {
            var one = PlexBytes()
            one.add(title)
            out.data.append(one.data.dropLast())
        }
        out.add(UInt32(marks.count))
        for (id, mark) in marks { out.add(id.raw); out.add(mark.watched); out.add(mark.place.bitPattern); out.add(mark.when.bitPattern) }
        out.data.append(contentsOf: SHA256.hash(data: out.data))
        return out.data
    }

    func testTheListOfAnOlderReelIsThereAtOnceWithItsMarksAndTheServerIsAskedForTheRest() async throws {
        let server = PXData.server(PXData.World(Self.films)), disk = PXData.disk(self), door = PXData.Door(), reply = server.reply
        server.reply = { one in try await door.pass(); return try await reply(one) }
        let id = PlexItemID("1")!, name = PlexDisk.name([server.server.raw, "1"])
        let mark = PlexHandMark(watched: .yes, place: 0, when: Date().timeIntervalSince1970)
        let old = [PlexTitle(id: id, title: "Apple", sortTitle: "Apple", watched: .yes), PlexTitle(id: PlexItemID("2")!, title: "Birch", sortTitle: "Birch")]
        disk.write(oldFile(old, marks: [id: mark], owner: name), server.server, name, .titles, generation: disk.generation(server.server))
        let read = try XCTUnwrap(PlexTitleFile.read(oldFile(old, marks: [id: mark], owner: name), owner: name))
        XCTAssertEqual(read.titles, old)
        XCTAssertEqual(read.marks, [id: mark])
        XCTAssertFalse(read.complete)

        let store = store(server, disk)
        var found = await names(store)
        XCTAssertEqual(found, ["Apple", "Birch"], "before the server has answered")
        let waiting = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(waiting.titles.count, 0)
        XCTAssertEqual(waiting.qualities, .looking)
        door.isOpen = true
        _ = await PXData.until { await self.names(store, .title, .everything, .uhd) == ["Birch", "Dahlia"] }
        found = await names(store, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Birch", "Dahlia"])
        let apple = await store.arranged(.title, show: .everything).titles.first
        XCTAssertEqual(apple?.watched, .yes, "the mark that was not sent yet still holds")
    }

    // MARK: Shows

    /// Three shows; the episodes say what they are there in. "broken": the episodes are not answered.
    private final class ShowServer: @unchecked Sendable {
        let lock = NSLock()
        var broken = false, stamp = 1, total: Int?
        var sizes: [Int: [(Int, Int)]] = [10: [(1920, 1080), (1280, 720)], 11: [(3840, 2160), (1920, 1080)], 12: [(720, 480)]]

        func answer(_ one: PXData.Asked) throws -> Data {
            try lock.withLock {
                if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Shows", "type": "show", "contentChangedAt": stamp]]]) }
                if one.query["type"] == "2" {
                    let shows = sizes.keys.sorted().map { PXData.item($0, "Show \($0)", ["type": "show", "leafCount": 2]) }
                    return PXData.json(["Metadata": Array(shows.dropFirst(one.start ?? 0)), "totalSize": shows.count])
                }
                if broken { throw PlexError.noNetwork }
                let all = sizes.sorted { $0.key < $1.key }.flatMap { show, sizes in
                    sizes.enumerated().map { at, size in
                        PXData.item(show * 100 + at, "Part \(at)", ["type": "episode", "grandparentRatingKey": "\(show)", "parentIndex": 1, "index": at + 1, "Media": [PlexQualityTests.media(size.0, size.1)]])
                    }
                }
                return PXData.json(["Metadata": Array(all.dropFirst(one.start ?? 0)), "totalSize": total ?? all.count])
            }
        }
        func change(_ body: (ShowServer) -> Void) { lock.withLock { body(self) } }
    }

    private func episodeQuestions(_ server: PXData) -> Int { server.asked.count { $0.query["type"] == "4" } }

    func testShowsHaveWhatTheirEpisodesHaveAndTheEpisodesAreReadOnlyWhenSomebodyAsks() async throws {
        let world = ShowServer(), server = PXData(), disk = PXData.disk(self)
        server.reply = { try world.answer($0) }
        let store = store(server, disk, Self.shows)
        var found = await names(store)
        XCTAssertEqual(found, ["Show 10", "Show 11", "Show 12"])
        XCTAssertEqual(episodeQuestions(server), 0, "nobody has asked for a quality")
        let first = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(first.qualities, .looking)
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        found = await names(store, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Show 11"])
        found = await names(store, .title, .everything, .hd1080)
        XCTAssertEqual(found, ["Show 10", "Show 11"])
        found = await names(store, .quality)
        XCTAssertEqual(found, ["Show 11", "Show 10", "Show 12"])
        XCTAssertEqual(episodeQuestions(server), 1)

        // The next start has it from disk.
        let second = self.store(server, disk, Self.shows)
        let kept = await second.arranged(.title, show: .everything, quality: .sd)
        XCTAssertEqual(kept.titles.map(\.title), ["Show 12"])
        XCTAssertEqual(kept.qualities, .known)
        XCTAssertEqual(episodeQuestions(server), 1)

        // An episode came in 4K and one went: read again, and what is gone is gone.
        world.change { $0.stamp = 2; $0.sizes = [10: [(3840, 2160), (1280, 720)], 11: [(1920, 1080)], 12: [(720, 480)]] }
        await second.check()
        _ = await PXData.until { let now = await second.arranged(.title, show: .everything, quality: .uhd); return now.qualities == .known && now.titles.map(\.title) == ["Show 10"] }
        found = await names(second, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Show 10"])
        XCTAssertEqual(episodeQuestions(server), 2)
    }

    func testAServerThatDoesNotSayItIsAskedAgainOnlyAfterAWhileOrWhenItIsBack() async throws {
        let world = ShowServer(), server = PXData()
        server.reply = { try world.answer($0) }
        world.change { $0.broken = true }
        let store = store(server, PXData.disk(self), Self.shows)
        _ = await store.arranged(.title, show: .everything, quality: .uhd)
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .unknown }
        for _ in 0..<20 { _ = await store.arranged(.title, show: .everything, quality: .uhd) }
        XCTAssertEqual(episodeQuestions(server), 1, "no endless asking")
        world.change { $0.broken = false }
        await store.check()
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let found = await names(store, .title, .everything, .uhd)
        XCTAssertEqual(found, ["Show 11"])
    }

    func testATotalThatIsTooHighIsNoHole() async throws {
        let world = ShowServer(), server = PXData()
        server.reply = { try world.answer($0) }
        world.change { $0.total = 900 }
        let store = store(server, PXData.disk(self), Self.shows)
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let known = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(known.qualities, .known)
        XCTAssertEqual(known.titles.map(\.title), ["Show 11"])
    }

    /// A mark from the Watch page reads no library that nobody has opened.
    func testAMarkAloneReadsNoLibrary() async throws {
        let server = PXData.server(PXData.World(Self.films)), store = store(server, PXData.disk(self))
        await store.set(.yes, place: 0, of: [PlexItemID("1")!])
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(server.asked.count, 0)
        let found = await names(store)
        XCTAssertEqual(found.count, 6, "and it is read when somebody opens it")
    }

    /// The questions as a server gets them, asked of the stand-in.
    func testTheStandInUnderstandsTheQuestions() async throws {
        var options = PlexStandIn.Options()
        options.media = [try await PXSeam.fixture("chapters-titled.mkv")]
        let standIn = try PlexStandIn(options), transport = PlexURLTransport()
        defer { transport.close(); standIn.stop() }
        let client = try await PXNet.client(standIn, transport: transport).0, disk = PXData.disk(self)
        for library in try await PlexQueries(client: client, disk: disk).libraries() {
            let store = PlexTitleStore(library: library, client: client, disk: disk)
            _ = await PXData.until { let now = await store.arranged(.quality, show: .everything, quality: nil); return now.qualities == .known && !now.titles.isEmpty }
            let all = await store.arranged(.quality, show: .everything, quality: nil)
            XCTAssertEqual(all.qualities, .known, library.title)
            XCTAssertFalse(all.titles.isEmpty)
            var classes = 0
            for quality in PlexQuality.allCases { classes += await store.arranged(.title, show: .everything, quality: quality).titles.count }
            XCTAssertGreaterThan(classes, 0, library.title)
        }
    }

    // MARK: The window

    @MainActor func testTheCatalogKeepsTheQualityThroughAnotherOrder() async {
        let catalog = PlexCatalog(store: PlexSampleStore((0..<60).map(PlexSample.film)))
        func wait(_ yes: () -> Bool) async { for _ in 0..<500 where !yes() { try? await Task.sleep(for: .milliseconds(10)) }; XCTAssertTrue(yes()) }
        catalog.arrange(.title, show: .everything, quality: .uhd)
        await wait { catalog.version > 0 }
        let count = catalog.count, version = catalog.version
        XCTAssertTrue((1..<60).contains(count))
        XCTAssertTrue((0..<count).allSatisfy { catalog.title(at: $0)?.quality.has(.uhd) == true })
        catalog.arrange(.year, show: .everything)
        await wait { catalog.version > version }
        XCTAssertEqual(catalog.quality, .uhd)
        XCTAssertEqual(catalog.count, count)
    }

    @MainActor func testTheWordsOfTheWindow() {
        XCTAssertEqual(PlexWindow.count(38, kind: .movie, show: .everything, quality: .uhd), "38 films in 4K")
        XCTAssertEqual(PlexWindow.count(1, kind: .show, show: .unwatched, quality: .hd1080), "1 unwatched show in 1080p")
        XCTAssertEqual(PlexWallWords.nothing(.everything, quality: .uhd), "Nothing in 4K here.")
        XCTAssertEqual(PlexWallWords.nothing(.unwatched, quality: .sd), "Nothing unwatched in SD here.")
        XCTAssertEqual(PlexWallWords.nothing(.inProgress, quality: .hd720), "Nothing in progress in 720p.")
        XCTAssertEqual(PlexWallWords.nothing(.everything, search: "harbor", quality: .uhd), "Nothing found.")
        XCTAssertEqual(PlexWallWords.nothing(.everything, quality: .uhd, known: .looking), "Looking for titles in 4K…")
        XCTAssertEqual(PlexWallWords.nothing(.everything, quality: .uhd, known: .unknown), "The quality could not be read from the server. Choose \(PlexFeature.shortName) ▸ Load Again to try once more.")
        var film = PlexSample.film(1)
        film.quality = [PlexQualities(.uhd), PlexQualities(.hd1080)]
        XCTAssertEqual(PlexWallWords.label(film, sort: .quality), "4K")
        (film.year, film.watched) = (1998, .yes)
        XCTAssertEqual(PlexWallWords.second(film, quality: true), "4K · 1998  ✓")
        XCTAssertEqual(PlexWallWords.second(film, quality: false), "1998  ✓", "only when the wall is sorted by it")
        (film.year, film.watched) = (0, .no)
        XCTAssertEqual(PlexWallWords.second(film, quality: true), "4K")
        var show = PlexSample.show(2)
        (show.watched, show.quality) = (.partly(left: 128), PlexQualities(.hd1080))
        XCTAssertEqual(PlexWallWords.second(show, quality: true), "1080p · 128 left")
        let wide = (PlexWallWords.second(show, quality: true) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        XCTAssertLessThan(wide, 108, "it fits under the smallest poster")
        XCTAssertEqual(PlexWallWords.second(show, quality: false), "128 unwatched")
        film.quality = []
        film.year = 1998
        XCTAssertEqual(PlexWallWords.second(film, quality: true), "1998", "not known: nothing is claimed")
        XCTAssertEqual(PlexWallWords.label(film, sort: .quality), "—")
        XCTAssertEqual(PlexSort.quality.words, "Quality")
    }

    /// Both pages with posters use the words of the wall. (Their pictures are looked at with `--snapshot`.)
    func testWatchAndSearchShowTheirTitlesLikeTheWall() throws {
        let plex = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Plex")
        for file in ["Watch/PlexWatchViews.swift", "Find/PlexSearchCells.swift"] {
            let text = try String(contentsOf: plex.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("PlexPosterWords(line: .title)") && text.contains("PlexPosterWords(line: .under)"), file)
        }
    }

    @MainActor func testWindowsSavedByAnOlderReelAreStillRead() throws {
        var window = PlexRestoration.Window(frame: "", place: .watch)
        window.quality = .hd1080
        let data = try JSONEncoder().encode(window)
        XCTAssertEqual(try JSONDecoder().decode(PlexRestoration.Window.self, from: data).quality, .hd1080)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["quality"] = nil
        XCTAssertNil(try JSONDecoder().decode(PlexRestoration.Window.self, from: JSONSerialization.data(withJSONObject: old)).quality)
    }
}

/// Whether the list has been written.
private enum PlexTitleStoreFile {
    static func exists(_ disk: PlexDisk, _ server: PXData) async -> Bool {
        disk.read(server.server, PlexDisk.name([server.server.raw, "1"]), .titles, limit: PlexDisk.titlesLimitEach) != nil
    }
}
