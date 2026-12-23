import XCTest
@testable import Reel

/// Weekend lane X1 bug hunt: probes of the network, audio and subtitle/playlist features that shipped in 0.1.42.
final class WeekendX1Tests: XCTestCase {
    private let base = URL(fileURLWithPath: "/Users/test/Lists/list.m3u8")
    private let everythingExists: (URL) -> Bool = { _ in true }

    private func elapsed(_ body: () throws -> Void) rethrows -> Double {
        let start = Date()
        try body()
        return Date().timeIntervalSince(start)
    }

    // MARK: Playlists

    /// A hostile 1 MB EXTINF line of commas with one quote at the end must not make the reader quadratic.
    func testExtinfLineOfCommasReadsInBoundedTime() throws {
        let line = "#EXTINF:1," + String(repeating: ",", count: 30_000) + "\"\nfoo.mp4\n"
        let data = Data(("#EXTM3U\n" + line).utf8)
        var parsed: ParsedPlaylist?
        let seconds = try elapsed { parsed = try PlaylistFile.parse(data, fileExtension: "m3u", base: base, remote: false, exists: everythingExists) }
        XCTAssertLessThan(seconds, 2, "reading took \(seconds) s")
        XCTAssertEqual(parsed?.entries.count, 1)
    }

    /// A file name saved into a playlist must come back as the same file, in every format.
    func testOddFileNamesSurviveASaveAndReadForEveryFormat() throws {
        let names = ["Show:Pilot.mkv", "Star Trek: Voyager.mkv", "#1 Hit.mp4", "a\u{2028}b.mp4", "line\nbreak.mp4", " lead.mp4", "tab\tname.mp4", "x=y.mp4", "50% done.mp4", "é.mp4", "100;x.mp4", ";semi.mp4", "~tilde.mp4", "~/real.mp4", "C:drive.mp4"]
        let folder = URL(fileURLWithPath: "/Users/test/Lists")
        let playlist = folder.appendingPathComponent("out.m3u8")
        let all = Set(names.map { folder.appendingPathComponent($0).standardizedFileURL.path })
        for format in PlaylistFormat.allCases {
            for name in names {
                let item = PlaylistFile.Item(url: folder.appendingPathComponent(name), title: nil, duration: nil)
                let data = PlaylistFile.write([item], format: format, relativeTo: playlist)
                let back = try PlaylistFile.parse(data, fileExtension: format.fileExtension, base: playlist, remote: false, exists: { all.contains($0.standardizedFileURL.path) })
                XCTAssertEqual(back.entries.count, 1, "\(format.rawValue) \(name.debugDescription): entries")
                XCTAssertEqual(back.entries.first?.url?.path, item.url.standardizedFileURL.path, "\(format.rawValue) \(name.debugDescription)")
                XCTAssertEqual(back.entries.first?.isMissing, false, "\(format.rawValue) \(name.debugDescription) missing")
            }
        }
    }

    func testTitleWithLineSeparatorCannotInjectAnEntry() throws {
        let folder = URL(fileURLWithPath: "/Users/test/Lists")
        let playlist = folder.appendingPathComponent("out.m3u8")
        let items = [PlaylistFile.Item(url: folder.appendingPathComponent("a.mp4"), title: "Evil\u{2028}http://example.com/injected.ts", duration: nil)]
        let data = PlaylistFile.write(items, format: .m3u8, relativeTo: playlist)
        let back = try PlaylistFile.parse(data, fileExtension: "m3u8", base: playlist, remote: false, exists: everythingExists)
        XCTAssertEqual(back.entries.count, 1)
    }

    // MARK: XML

    func testEntityDeclarationAfterALongCommentIsStillRefused() {
        let pad = String(repeating: "x", count: 9000)
        let xml = "<?xml version=\"1.0\"?><!-- \(pad) --><!DOCTYPE rss [<!ENTITY a \"aaaaaaaaaa\">]><rss><channel><title>&a;</title></channel></rss>"
        XCTAssertThrowsError(try BoundedXML.parse(Data(xml.utf8)))
    }

    func testXSPFWithNestedEntitiesReadsInBoundedTime() throws {
        var dtd = "<!ENTITY l0 \"lol\">"
        for i in 1..<10 { dtd += "<!ENTITY l\(i) \"" + String(repeating: "&l\(i - 1);", count: 10) + "\">" }
        let xml = "<?xml version=\"1.0\"?><!DOCTYPE playlist [\(dtd)]><playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\"><trackList><track><location>http://example.com/a.ts</location><title>&l9;</title></track></trackList></playlist>"
        let seconds = elapsed { _ = try? PlaylistFile.parse(Data(xml.utf8), fileExtension: "xspf", base: base, remote: false, exists: everythingExists) }
        XCTAssertLessThan(seconds, 3, "took \(seconds) s")
    }

    // MARK: Redaction

    func testCommonSecretQueryNamesAreHidden() {
        for name in ["X-Plex-Token", "auth_token", "api-key", "access-token", "jwt", "hdnts", "Policy", "sid", "client_secret", "refresh_token", "id_token", "apiToken", "Authorization", "%74oken"] {
            let url = URL(string: "https://example.com/feed.xml?\(name)=SECRETVALUE123&show=1")!
            XCTAssertFalse(NetworkSource.redacted(url).contains("SECRETVALUE123"), "\(name) is shown: \(NetworkSource.redacted(url))")
            XCTAssertFalse(NetworkSource.redactLogLine("GET \(url.absoluteString) failed").contains("SECRETVALUE123"), "\(name) is logged")
        }
    }

    func testNonSecretQueryValuesStayVisibleAndTheInfoPanelHidesTokens() throws {
        let url = URL(string: "https://example.com/feed.xml?show=1&lang=en&token=abc")!
        XCTAssertEqual(NetworkSource.redacted(url), "https://example.com/feed.xml?show=1&lang=en&token=hidden")
        XCTAssertEqual(NetworkSource.redactLogLine("open https://u:p@example.com/a?x=1&Sig=zzz&y=2 failed"), "open https://example.com/a?x=1&Sig=hidden&y=2 failed")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Views/MediaInfoView.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("info.url.absoluteString"), "the info panel shows a stream address with its token")
    }

    func testXSPFWithAnEntityDefinitionIsRefusedAndOtherXMLInUTF16TooIsChecked() {
        let xspf = "<?xml version=\"1.0\"?>\n<!DOCTYPE playlist [<!ENTITY a \"b\">]><playlist version=\"1\"><trackList></trackList></playlist>"
        let wide = Data([0xFF, 0xFE]) + (xspf.data(using: .utf16LittleEndian) ?? Data())
        XCTAssertTrue(BoundedXML.declaresEntities(wide), "an entity in a UTF-16 document is found")
        XCTAssertFalse(BoundedXML.declaresEntities(Data("<rss><channel><title>ok</title></channel></rss>".utf8)))
    }

    // MARK: Playlist tools

    @MainActor
    func testAFileThatWasMissingAndIsBackIsNotSkipped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("x1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("back.mp4")
        PlaylistMetadata.shared.declare([file: .init(title: nil, duration: nil, isMissing: true)])
        try Data("x".utf8).write(to: file)
        let model = PlayerModel()
        XCTAssertFalse(model.isUnavailableInPlaylist(file), "the file is on the disk now")
    }

    // MARK: Encodings

    func testUTF16WithAMarkAndADanglingByteStillReadsAsUTF16() {
        var bytes: [UInt8] = [0xFF, 0xFE]
        for u in "1\n00:00:01,000 --> 00:00:02,000\nHello world\n".utf16 { bytes.append(UInt8(u & 0xFF)); bytes.append(UInt8(u >> 8)) }
        bytes.append(0x0A)   // a cut-off file: one stray byte at the end
        let decoded = SubtitleEncodingDetector.decode(Data(bytes))
        XCTAssertTrue(decoded.text.contains("Hello world"), "got: \(decoded.text.prefix(60))")
    }
}
