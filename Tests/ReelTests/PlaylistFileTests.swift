import XCTest
@testable import Reel

/// Playlist files: M3U / M3U8 / PLS / XSPF reading and writing, hostile input, nesting, and the playlist tools (sort, search, queue, stop after current).
final class PlaylistFileTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/Users/test/Lists/list.m3u8")
    private let everythingExists: (URL) -> Bool = { _ in true }
    private let nothingExists: (URL) -> Bool = { _ in false }

    private func parse(_ text: String, ext: String = "m3u8", remote: Bool = false, base: URL? = nil, exists: ((URL) -> Bool)? = nil) throws -> ParsedPlaylist {
        try PlaylistFile.parse(Data(text.utf8), fileExtension: ext, base: base ?? self.base, remote: remote, exists: exists ?? everythingExists)
    }

    // MARK: M3U

    func testExtendedM3UKeepsTitlesAndDurationsAndResolvesRelativePaths() throws {
        let list = try parse("#EXTM3U\n#EXTINF:123,First Episode\nshow/e1.mkv\n#EXTINF:-1,Second\n/Volumes/Media/e2.mp4\nplain.mp4\n")
        XCTAssertEqual(list.entries.count, 3)
        XCTAssertEqual(list.entries[0].title, "First Episode")
        XCTAssertEqual(list.entries[0].duration, 123)
        XCTAssertEqual(list.entries[0].url?.path, "/Users/test/Lists/show/e1.mkv")
        XCTAssertNil(list.entries[1].duration, "-1 means unknown")
        XCTAssertEqual(list.entries[1].url?.path, "/Volumes/Media/e2.mp4")
        XCTAssertNil(list.entries[2].title)
    }

    func testExtinfWithAttributesAndCommasInTheTitle() throws {
        let list = try parse("#EXTM3U\n#EXTINF:60 tvg-id=\"a,b\" group-title=\"News\",Hello, World\nhttp://example.com/a.ts\n")
        XCTAssertEqual(list.entries[0].duration, 60)
        XCTAssertEqual(list.entries[0].title, "Hello, World")
    }

    func testWindowsPathsAndBackslashesFindTheFileBesideThePlaylist() throws {
        let beside: (URL) -> Bool = { $0.path == "/Users/test/Lists/Show/e1.mkv" || $0.path == "/Users/test/Lists/e5.mkv" }
        let list = try parse("C:\\Media\\Show\\e1.mkv\r\nShow\\e1.mkv\r\n..\\gone\\e5.mkv\r\n", exists: beside)
        XCTAssertEqual(list.entries[0].url?.path, "/Users/test/Lists/Show/e1.mkv", "trailing folders found beside the playlist")
        XCTAssertEqual(list.entries[1].url?.path, "/Users/test/Lists/Show/e1.mkv")
        XCTAssertEqual(list.entries[2].url?.path, "/Users/test/Lists/e5.mkv", "the file name alone is the last resort")
        XCTAssertTrue(list.entries.allSatisfy { !$0.isMissing })
    }

    func testMissingFilesStayInTheListAsMissing() throws {
        let list = try parse("a.mkv\nb.mkv\n", exists: { $0.lastPathComponent == "a.mkv" })
        XCTAssertEqual(list.entries.map(\.isMissing), [false, true])
        XCTAssertEqual(list.entries[1].url?.lastPathComponent, "b.mkv")
    }

    func testFileURLsAndStreamsAndRefusedSchemes() throws {
        let list = try parse("file:///Users/test/My%20Movie.mkv\nhttps://example.com/live.ts\nrtsp://cam.local/stream\nftp://x/y.mkv\njavascript:alert(1)\nsmb://server/share/a.mkv\n")
        XCTAssertEqual(list.entries[0].url?.path, "/Users/test/My Movie.mkv")
        XCTAssertEqual(list.entries[1].url?.host, "example.com")
        XCTAssertEqual(list.entries[2].url?.scheme, "rtsp")
        for i in 3...5 { XCTAssertEqual(list.entries[i].blocked, .unsupportedAddress); XCTAssertNil(list.entries[i].url) }
    }

    func testAPlaylistFromTheWebNeverNamesFilesOnThisMac() throws {
        let remote = URL(string: "https://example.com/lists/a.m3u")!
        let list = try parse("file:///etc/passwd\n/etc/passwd\n~/Documents/secret.mkv\n../../etc/hosts\nclip.ts\n/live/b.ts\nhttps://other.example/c.ts\n",
                             ext: "m3u", remote: true, base: remote, exists: everythingExists)
        XCTAssertEqual(list.entries[0].blocked, .localFileFromRemotePlaylist)
        // A bare path from a web playlist is an address on the same web server, never a path on this Mac.
        for i in 1...3 { XCTAssertEqual(list.entries[i].url?.host, "example.com", "entry \(i)") }
        XCTAssertEqual(list.entries[4].url?.absoluteString, "https://example.com/lists/clip.ts")
        XCTAssertEqual(list.entries[5].url?.absoluteString, "https://example.com/live/b.ts", "a path on the same web server is a web address")
        XCTAssertEqual(list.entries[6].url?.host, "other.example")
        XCTAssertTrue(list.entries.compactMap(\.url).allSatisfy { !$0.isFileURL })
    }

    func testByteOrderMarksAndLegacyEncodings() throws {
        let utf8 = Data([0xEF, 0xBB, 0xBF]) + Data("#EXTM3U\n#EXTINF:5,Café\nc.mkv\n".utf8)
        XCTAssertEqual(try PlaylistFile.parse(utf8, fileExtension: "m3u8", base: base, remote: false, exists: everythingExists).entries[0].title, "Café")
        var utf16 = Data([0xFF, 0xFE]); utf16.append("#EXTM3U\n#EXTINF:5,Ünï\nc.mkv\n".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(try PlaylistFile.parse(utf16, fileExtension: "m3u", base: base, remote: false, exists: everythingExists).entries[0].title, "Ünï")
        let latin = "#EXTM3U\n#EXTINF:5,Caf\u{E9} cr\u{E8}me br\u{FB}l\u{E9}e\nc.mkv\n".data(using: .isoLatin1)!
        let parsed = try PlaylistFile.parse(latin, fileExtension: "m3u", base: base, remote: false, languages: ["fr"], exists: everythingExists)
        XCTAssertEqual(parsed.entries[0].title, "Café crème brûlée")
        let cyrillic = "#EXTM3U\n#EXTINF:5,Привет, мир\nc.mkv\n".data(using: .windowsCP1251)!
        XCTAssertEqual(try PlaylistFile.parse(cyrillic, fileExtension: "m3u", base: base, remote: false, languages: ["ru"], exists: everythingExists).entries[0].title, "Привет, мир")
    }

    func testAnHLSManifestIsAStreamNotAList() throws {
        let manifest = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg0.ts\n#EXT-X-ENDLIST\n"
        XCTAssertTrue(PlaylistFile.isHLSManifest(manifest))
        XCTAssertThrowsError(try parse(manifest)) { XCTAssertEqual($0 as? PlaylistFileError, .isStreamManifest) }
        XCTAssertFalse(PlaylistFile.isHLSManifest("#EXTM3U\n#EXTINF:6,a\na.mkv\n"))
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\nlow.m3u8\n"
        XCTAssertTrue(PlaylistFile.isHLSManifest(master))
    }

    func testOnDiskTheContentDecidesNotTheExtension() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-pl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let list = dir.appendingPathComponent("list.m3u8"), hls = dir.appendingPathComponent("stream.m3u8"), junk = dir.appendingPathComponent("junk.m3u")
        try "#EXTM3U\na.mkv\n".write(to: list, atomically: true, encoding: .utf8)
        try "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:6,\nseg.ts\n".write(to: hls, atomically: true, encoding: .utf8)
        try Data(repeating: 0x41, count: 100).write(to: junk)
        XCTAssertTrue(PlaylistFile.isPlaylistFile(list))
        XCTAssertFalse(PlaylistFile.isPlaylistFile(hls), "an HLS manifest keeps playing as a stream")
        XCTAssertTrue(PlaylistFile.isPlaylistFile(junk), "the extension says list; the parser will find nothing in it")
        XCTAssertFalse(PlaylistFile.isPlaylistFile(dir.appendingPathComponent("movie.mkv")))
    }

    // MARK: PLS and XSPF

    func testPLSOutOfOrderEntries() throws {
        let text = "[playlist]\nFile2=b.mkv\nTitle2=Beta\nLength2=30\nFile1=a.mkv\nTitle1=Alpha\nLength1=-1\nNumberOfEntries=2\nVersion=2\n"
        let list = try parse(text, ext: "pls")
        XCTAssertEqual(list.format, .pls)
        XCTAssertEqual(list.entries.map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(list.entries[1].duration, 30)
        XCTAssertNil(list.entries[0].duration)
    }

    func testXSPFReadsTracksTitlesAndMilliseconds() throws {
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <playlist version="1" xmlns="http://xspf.org/ns/0/"><title>Mix</title><trackList>
        <track><location>file:///Users/test/a%20b.mkv</location><title>Fine &amp; Dandy</title><duration>90500</duration></track>
        <track><location>https://example.com/s.ts</location></track>
        <track><location>rel/c.mkv</location></track></trackList></playlist>
        """
        let list = try parse(text, ext: "xspf")
        XCTAssertEqual(list.title, "Mix")
        XCTAssertEqual(list.entries.count, 3)
        XCTAssertEqual(list.entries[0].title, "Fine & Dandy")
        XCTAssertEqual(list.entries[0].duration, 90.5)
        XCTAssertEqual(list.entries[0].url?.path, "/Users/test/a b.mkv")
        XCTAssertEqual(list.entries[2].url?.path, "/Users/test/Lists/rel/c.mkv")
    }

    func testXSPFNeverReadsExternalEntities() throws {
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent("reel-xxe-\(UUID().uuidString).txt")
        try "TOP-SECRET-CONTENT".write(to: secret, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: secret) }
        let text = """
        <?xml version="1.0"?><!DOCTYPE playlist [<!ENTITY xxe SYSTEM "\(secret.absoluteString)">]>
        <playlist version="1"><trackList><track><location>a.mkv</location><title>&xxe;</title></track></trackList></playlist>
        """
        let list = try parse(text, ext: "xspf")
        XCTAssertFalse((list.entries.first?.title ?? "").contains("TOP-SECRET"))
    }

    // MARK: Hostile input

    func testSizeCountAndFieldCaps() throws {
        XCTAssertThrowsError(try PlaylistFile.parse(Data(count: PlaylistFile.maximumBytes + 1), fileExtension: "m3u", base: base, remote: false)) {
            XCTAssertEqual($0 as? PlaylistFileError, .tooLarge)
        }
        let many = (0..<(PlaylistFile.maximumEntries + 500)).map { "f\($0).mkv" }.joined(separator: "\n")
        let list = try parse(many)
        XCTAssertEqual(list.entries.count, PlaylistFile.maximumEntries)
        XCTAssertTrue(list.truncated)
        let long = try parse("#EXTM3U\n#EXTINF:5," + String(repeating: "x", count: 100_000) + "\na.mkv\n")
        XCTAssertLessThanOrEqual(long.entries[0].title?.count ?? 0, PlaylistFile.maximumFieldLength)
        let pls = try parse((0..<20_000).map { "File\($0 + 1)=f\($0).mkv" }.joined(separator: "\n"), ext: "pls")
        XCTAssertLessThanOrEqual(pls.entries.count, PlaylistFile.maximumEntries)
    }

    func testNestedPlaylistsAreFlattenedWithCyclesAndDepthBounded() throws {
        var files: [String: String] = [:]
        func url(_ n: String) -> URL { URL(fileURLWithPath: "/L/\(n)") }
        files["/L/top.m3u"] = "a.mkv\nsub.m3u\nloop.m3u\n"
        files["/L/sub.m3u"] = "b.mkv\ndeep1.m3u\n"
        files["/L/loop.m3u"] = "top.m3u\nc.mkv\n"
        files["/L/deep1.m3u"] = "deep2.m3u\nd1.mkv\n"
        files["/L/deep2.m3u"] = "deep3.m3u\nd2.mkv\n"
        files["/L/deep3.m3u"] = "deep4.m3u\nd3.mkv\n"
        files["/L/deep4.m3u"] = "d4.mkv\n"
        var visited = Set<String>(), budget = 100
        let list = try PlaylistFile.expand(url("top.m3u"), visited: &visited, budget: &budget,
                                           readFile: { files[$0.path].map { Data($0.utf8) } }, exists: everythingExists)
        let names = list.entries.compactMap { $0.url?.lastPathComponent }
        XCTAssertTrue(names.contains("a.mkv") && names.contains("b.mkv") && names.contains("c.mkv"))
        XCTAssertEqual(names.filter { $0 == "a.mkv" }.count, 1, "the cycle back to top.m3u adds nothing")
        XCTAssertFalse(names.contains("d4.mkv"), "nesting stops after \(PlaylistFile.maximumNesting) levels")
        XCTAssertGreaterThan(list.skippedNested, 0)
        XCTAssertFalse(names.contains { $0.hasSuffix(".m3u") })
    }

    func testTheEntryBudgetCoversNestedFilesToo() throws {
        let a = (0..<30).map { "a\($0).mkv" }.joined(separator: "\n")
        var visited = Set<String>(), budget = 20
        let files = ["/L/top.m3u": "sub.m3u\nz.mkv", "/L/sub.m3u": a]
        let list = try PlaylistFile.expand(URL(fileURLWithPath: "/L/top.m3u"), visited: &visited, budget: &budget, readFile: { files[$0.path].map { Data($0.utf8) } }, exists: everythingExists)
        XCTAssertLessThanOrEqual(list.entries.count, 20)
    }

    func testRandomGarbageNeverCrashesAnyParser() {
        var generator = SystemRandomNumberGenerator()
        let seeds = ["#EXTM3U\n#EXTINF:1,a\na.mkv\n", "[playlist]\nFile1=a\n", "<playlist><trackList><track><location>a</location></track></trackList></playlist>"]
        for i in 0..<1500 {
            var bytes = Array(seeds[i % 3].utf8)
            for _ in 0..<(1 + i % 12) where !bytes.isEmpty { bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            if i % 7 == 0 { bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &generator))) }
            for ext in ["m3u", "pls", "xspf"] { _ = try? PlaylistFile.parse(Data(bytes), fileExtension: ext, base: base, remote: i % 2 == 0, exists: nothingExists) }
        }
    }

    // MARK: Writing

    func testWritingAndReadingBackKeepsEverything() throws {
        let folder = URL(fileURLWithPath: "/Users/test/Lists/")
        let items = [PlaylistFile.Item(url: URL(fileURLWithPath: "/Users/test/Lists/show/Ep 1 & 2.mkv"), title: "Ep <1> & \"2\"", duration: 61.4),
                     PlaylistFile.Item(url: URL(fileURLWithPath: "/Volumes/Media/Épisode.mp4"), title: nil, duration: nil),
                     PlaylistFile.Item(url: URL(string: "https://example.com/live/a.ts?x=1&y=2")!, title: "Live", duration: nil)]
        for format in [PlaylistFormat.m3u8, .pls, .xspf] {
            let file = folder.appendingPathComponent("out." + format.fileExtension)
            let data = PlaylistFile.write(items, format: format, title: "Mix", relativeTo: file)
            let back = try PlaylistFile.parse(data, fileExtension: format.fileExtension, base: file, remote: false, exists: everythingExists)
            XCTAssertEqual(back.entries.count, 3, "\(format)")
            XCTAssertEqual(back.entries.map { $0.url?.absoluteString.removingPercentEncoding }, items.map { $0.url.absoluteString.removingPercentEncoding }, "\(format)")
            XCTAssertEqual(back.entries[0].title, "Ep <1> & \"2\"", "\(format)")
            XCTAssertEqual(back.entries[0].duration ?? 0, 61, accuracy: format == .xspf ? 0.5 : 1, "\(format)")
        }
        let text = String(decoding: PlaylistFile.write(items, format: .m3u8, relativeTo: URL(fileURLWithPath: "/Users/test/Lists/out.m3u8")), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("#EXTM3U\n"))
        XCTAssertTrue(text.contains("\nshow/Ep 1 & 2.mkv\n"), "a file inside the playlist's folder is written relative")
        XCTAssertTrue(text.contains("\n/Volumes/Media/Épisode.mp4\n"))
    }

    func testTitlesWithLineBreaksCannotInjectEntries() throws {
        let item = PlaylistFile.Item(url: URL(fileURLWithPath: "/a.mkv"), title: "Nice\n/etc/passwd\r#EXTINF:1,x", duration: 5)
        let data = PlaylistFile.write([item], format: .m3u8, relativeTo: nil)
        let back = try PlaylistFile.parse(data, fileExtension: "m3u8", base: base, remote: false, exists: everythingExists)
        XCTAssertEqual(back.entries.count, 1)
    }
}

/// Sort, search and the model-side tools of the playlist.
@MainActor
final class PlaylistToolsTests: XCTestCase {
    private func u(_ name: String, folder: String = "/L") -> URL { URL(fileURLWithPath: "\(folder)/\(name)") }
    private func makeModel() -> PlayerModel { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }

    func testEpisodeKeys() {
        XCTAssertEqual(PlaylistSort.episodeKey("Show S01E02 720p")?.episode, 2)
        XCTAssertEqual(PlaylistSort.episodeKey("show.s02e10")?.season, 2)
        XCTAssertEqual(PlaylistSort.episodeKey("Show 3x07")?.episode, 7)
        XCTAssertEqual(PlaylistSort.episodeKey("Season 2 Episode 5")?.season, 2)
        XCTAssertEqual(PlaylistSort.episodeKey("Episode 12")?.episode, 12)
        XCTAssertNil(PlaylistSort.episodeKey("Movie 1080p"))
    }

    func testNaturalEpisodeOrderPutsEpisode10AfterEpisode2AndKeepsTiesStable() {
        var g = SystemRandomNumberGenerator()
        let items = [u("Show S01E10.mkv"), u("Show S01E2.mkv"), u("Show S02E01.mkv"), u("Extras.mkv"), u("Show S01E1.mkv"), u("Bonus.mkv")]
        let sorted = PlaylistSort.sorted(items, by: .episode, facts: .init(), using: &g)
        XCTAssertEqual(sorted.map(\.lastPathComponent), ["Show S01E1.mkv", "Show S01E2.mkv", "Show S01E10.mkv", "Show S02E01.mkv", "Extras.mkv", "Bonus.mkv"])
    }

    func testNameAndDurationSortsAreStable() {
        var g = SystemRandomNumberGenerator()
        let items = [u("b 10.mkv"), u("a.mkv"), u("b 2.mkv"), u("c.mkv"), u("d.mkv")]
        XCTAssertEqual(PlaylistSort.sorted(items, by: .name, facts: .init(), using: &g).map(\.lastPathComponent), ["a.mkv", "b 2.mkv", "b 10.mkv", "c.mkv", "d.mkv"])
        var facts = PlaylistSort.Facts()
        let d: [String: Double] = ["a.mkv": 60, "b 2.mkv": 30, "c.mkv": 60]
        facts.duration = { d[$0.lastPathComponent] }
        let byDuration = PlaylistSort.sorted(items, by: .duration, facts: facts, using: &g).map(\.lastPathComponent)
        XCTAssertEqual(byDuration, ["b 2.mkv", "a.mkv", "c.mkv", "b 10.mkv", "d.mkv"], "ties keep their order; unknown durations go last in their old order")
    }

    func testShuffleOrderKeepsEveryFileOnce() {
        var g = SystemRandomNumberGenerator()
        let items = (0..<50).map { u("f\($0).mkv") }
        let shuffled = PlaylistSort.sorted(items, by: .shuffle, facts: .init(), using: &g)
        XCTAssertEqual(Set(shuffled), Set(items))
        XCTAssertNotEqual(shuffled, items)
    }

    func testSearchIgnoresCaseAccentsAndWidth() {
        let items = [u("Café Society.mkv"), u("RESUMÉ.mkv"), u("Ｗｉｄｅ.mkv"), u("other.mkv", folder: "/Shows/Naïve")]
        XCTAssertEqual(PlaylistSort.filter(items, query: "cafe").count, 1)
        XCTAssertEqual(PlaylistSort.filter(items, query: "resume").count, 1)
        XCTAssertEqual(PlaylistSort.filter(items, query: "wide").count, 1)
        XCTAssertEqual(PlaylistSort.filter(items, query: "naive").count, 1, "the folder counts too")
        XCTAssertEqual(PlaylistSort.filter(items, query: "  ").count, 4)
        XCTAssertEqual(PlaylistSort.filter(items, query: "society cafe").count, 1, "every word, in any order")
        XCTAssertEqual(PlaylistSort.filter(items, query: "zzz").count, 0)
    }

    func testSortAndUndoKeepThePlayingFileAndTheShuffleQueue() {
        let m = makeModel()
        let items = [u("c.mkv"), u("a.mkv"), u("b.mkv")]
        var list = Playlist.explicit(items); list.index = 1
        list.setShuffle(true)
        m.playlist = list
        let queue = m.playlist.shuffleQueue
        m.applyOrder(items.sorted { $0.path < $1.path }, undoTo: items)
        XCTAssertEqual(m.playlist.current, u("a.mkv"), "the playing file stays current")
        XCTAssertEqual(m.playlist.shuffleQueue, queue, "shuffle's queue is untouched")
        XCTAssertTrue(m.canUndoSort)
        m.undoPlaylistSort()
        XCTAssertEqual(m.playlist.items, items)
        XCTAssertEqual(m.playlist.current, u("a.mkv"))
        XCTAssertFalse(m.canUndoSort)
    }

    func testUndoSortSurvivesEditsMadeAfterwards() {
        let m = makeModel()
        let items = [u("c.mkv"), u("a.mkv"), u("b.mkv")]
        m.playlist = .explicit(items)
        m.applyOrder(items.sorted { $0.path < $1.path }, undoTo: items)
        m.playlist.items.removeAll { $0 == u("a.mkv") }
        m.playlist.items.append(u("z.mkv"))
        m.undoPlaylistSort()
        XCTAssertEqual(m.playlist.items, [u("c.mkv"), u("b.mkv"), u("z.mkv")])
    }

    func testQueueActionsNeverTouchThePlayingFile() {
        let m = makeModel()
        let items = (0..<5).map { u("f\($0).mkv") }
        m.playlist = .explicit(items)
        m.listPanel.selection = [items[1], items[3]]
        XCTAssertEqual(m.queueCandidates, [items[1], items[3]])
        m.addSelectionToQueue()
        XCTAssertEqual(m.playlist.items, [items[0], items[2], items[4], items[1], items[3]])
        XCTAssertEqual(m.playlist.current, items[0])
        m.listPanel.selection = [items[4]]
        m.playSelectionNext()
        XCTAssertEqual(m.playlist.items.first, items[0])
        XCTAssertEqual(m.playlist.items[1], items[4], "plays right after the current one")
    }

    func testPanelFilterKeepsTheListAndFollowsSearch() {
        let m = makeModel()
        m.playlist = .explicit([u("Alpha.mkv"), u("Beta.mkv"), u("Alphabet.mkv")])
        m.listPanel.filter = "alpha"
        XCTAssertEqual(m.visiblePlaylistItems.map(\.lastPathComponent), ["Alpha.mkv", "Alphabet.mkv"])
        XCTAssertEqual(m.playlist.count, 3, "searching never removes anything")
        m.listPanel.filter = ""
        XCTAssertEqual(m.visiblePlaylistItems.count, 3)
    }

    func testStopAfterCurrentMarkClearsItself() {
        let m = makeModel()
        XCTAssertFalse(m.stopAfterCurrentDidEnd())
        m.listPanel.stopAfter = u("a.mkv")
        XCTAssertFalse(m.stopAfterCurrentDidEnd(), "the mark is for another video: it clears and does nothing")
        XCTAssertNil(m.listPanel.stopAfter)
    }

    func testPlaylistFileSavedFromTheModelReadsBack() throws {
        let m = makeModel()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-plsave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = ["one.mkv", "two.mkv"].map { dir.appendingPathComponent($0) }
        files.forEach { FileManager.default.createFile(atPath: $0.path, contents: Data()) }
        m.playlist = .explicit(files)
        let out = dir.appendingPathComponent("saved.m3u8")
        try m.savePlaylist(as: .m3u8, to: out)
        let back = try PlaylistFile.parse(Data(contentsOf: out), fileExtension: "m3u8", base: out, remote: false)
        XCTAssertEqual(back.entries.compactMap { $0.url?.standardizedFileURL.path }, files.map { $0.standardizedFileURL.path })
        XCTAssertTrue(back.entries.allSatisfy { !$0.isMissing })
    }
}

/// A real stop: two short clips in a list, "Stop After Current" on the first, the second must not start.
@MainActor
final class StopAfterCurrentPlaybackTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func clip(_ name: String, seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: seconds)
    }

    func testStopsAtTheEndOfTheMarkedVideoOnlyOnce() throws {
        let first = try clip("h3-stop-a.mkv", seconds: 3), second = try clip("h3-stop-b.mkv", seconds: 3)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.autoAdvance = true
        let m = PlayerModel(preferences: prefs)
        m.open(first, playlist: .explicit([first, second]), autoplay: true)
        spin(8) { m.isPlaying && m.currentTime > 0.3 }
        m.toggleStopAfterCurrent()
        XCTAssertTrue(m.stopsAfterCurrent)
        spin(10) { !m.isPlaying && m.currentTime > 2.0 }
        XCTAssertEqual(m.url, first, "did not move on")
        XCTAssertFalse(m.isPlaying)
        XCTAssertFalse(m.stopsAfterCurrent, "the mark cleared itself")
        // Play again: this time the list moves on.
        m.seek(to: 0)
        m.togglePlayPause()
        spin(12) { m.url == second }
        XCTAssertEqual(m.url, second, "without the mark the next video follows")
        m.shutdown()
    }
}
