import Darwin
import Foundation
import XCTest
@testable import Reel

/// Security pass, lane SEC3: what Reel offers on the network and what it writes. Each test failed before its fix.
final class HuntSEC3OfferAndWriteTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-sec3-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: The stream server's places

    /// One device on the network gets a share of the server's places, never all of them: the viewers keep theirs.
    func testOneAddressGetsAShareOfThePlacesNotAllOfThem() {
        var admission = StreamAdmission<Int>(total: StreamServer.maximumConnections, perAddress: StreamServer.maximumPerAddress)
        var admitted = 0
        for id in 0..<StreamServer.maximumConnections where admission.admit(id, from: "192.168.1.66") { admitted += 1 }
        XCTAssertEqual(admitted, StreamServer.maximumPerAddress)
        XCTAssertLessThan(StreamServer.maximumPerAddress * 2, StreamServer.maximumConnections, "two such devices must still leave places")
        XCTAssertTrue(admission.admit(100, from: "192.168.1.20"), "a viewer at another address is kept out by one busy address")
        // A place given back can be taken again, by the same address too.
        admission.release(0)
        XCTAssertTrue(admission.admit(101, from: "192.168.1.66"))
        XCTAssertFalse(admission.admit(102, from: "192.168.1.66"))
        // The limit in all still holds.
        var other = 0
        for id in 200..<300 where admission.admit(id, from: "10.0.0.\(id)") { other += 1 }
        XCTAssertEqual(admission.count, StreamServer.maximumConnections)
        XCTAssertEqual(other, StreamServer.maximumConnections - StreamServer.maximumPerAddress - 1)
        // Without a share per address (a stream for this Mac only) one address may hold them all.
        var local = StreamAdmission<Int>(total: 24, perAddress: nil)
        XCTAssertEqual((0..<30).filter { local.admit($0, from: "127.0.0.1") }.count, 24)
        XCTAssertTrue(StreamServer.isLoopback("127.0.0.1"))
        XCTAssertFalse(StreamServer.isLoopback("192.168.1.5"))
    }

    /// The same over real connections: silent connections beyond one address's share are turned away at once, and the server still answers.
    func testSilentConnectionsFromOneAddressAreTurnedAwayBeyondItsShare() async throws {
        let store = StreamStore()
        store.setInitialization(Data(repeating: 1, count: 100))
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        defer { server.stop() }
        server.setPerAddressLimit(StreamServer.maximumPerAddress)
        var fds: [Int32] = []
        defer { fds.forEach { close($0) } }
        let extra = 4
        for _ in 0..<(StreamServer.maximumPerAddress + extra) {
            let fd = HuntX2StreamTests.connectRaw(port: server.port)
            XCTAssertGreaterThanOrEqual(fd, 0)
            fds.append(fd)
        }
        let deadline = Date().addingTimeInterval(5)
        while server.counters.refused < extra, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(server.counters.refused, extra, "one address holds more of the server's places than its share")
        // The places come back when the silent connections go.
        fds.forEach { close($0) }
        fds = []
        var answered = false
        for _ in 0..<40 where !answered {
            var request = URLRequest(url: server.pageURL!.appendingPathComponent("init.mp4"))
            request.timeoutInterval = 3
            if let (data, _) = try? await URLSession.shared.data(for: request), data.count == 100 { answered = true } else { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(answered)
    }

    // MARK: Names of recordings and conversions

    /// A title from outside (a station, a playlist entry, a tag) never makes a hidden file or a name that reads as another one.
    func testATitleFromOutsideMakesAVisiblePlainName() {
        XCTAssertEqual(ConvertNaming.sanitized(".evening news"), "evening news")
        XCTAssertEqual(ConvertNaming.sanitized(" .. ..config"), "config")
        XCTAssertEqual(ConvertNaming.sanitized("."), "Untitled")
        XCTAssertEqual(ConvertNaming.sanitized(".."), "Untitled")
        XCTAssertEqual(ConvertNaming.sanitized("..."), "Untitled")
        XCTAssertFalse(ConvertNaming.recordingBase(".station").hasPrefix("."))
        let marked = ConvertNaming.sanitized("Show\u{202E}gpj.exe\u{2066}x\u{200F}")
        XCTAssertEqual(marked, "Show gpj.exe x", "direction marks stay out of a name")
        // Ordinary names are untouched.
        for name in ["Movie", "Movie (2019) [1080p]", "Épisode 3 – été", "日本語のタイトル", "a.b.c", "Ab c"] { XCTAssertEqual(ConvertNaming.sanitized(name), name) }
    }

    /// However a title is written, the recording's name fits in a file name, keeps its date, and the file can be made.
    func testALongTitleInAnyScriptStillMakesAFile() throws {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let stacked = "e" + String(repeating: "\u{0301}", count: 400)
        for title in [String(repeating: "映", count: 300), String(repeating: family, count: 150), stacked, String(repeating: stacked, count: 3), String(repeating: "x", count: 300)] {
            let plain = ConvertNaming.sanitized(title)
            XCTAssertLessThanOrEqual(plain.utf16.count, ConvertNaming.nameUnits)
            XCTAssertFalse(plain.isEmpty)
            let base = ConvertNaming.recordingBase(title, date: date)
            XCTAssertNotNil(base.range(of: #" \d{4}-\d\d-\d\d at \d\d\.\d\d\.\d\d$"#, options: .regularExpression), "the date was cut off")
            XCTAssertEqual(ConvertNaming.sanitized(base + " part 02"), base + " part 02")
            let file = ConvertNaming.uniqueURL(in: scratch, base: base + " part 02", ext: "mkv")
            XCTAssertLessThanOrEqual(file.lastPathComponent.utf16.count, 255 - 40, "no room left for the hidden name a conversion writes under")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([1])), "a recording of this title could not be created")
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// A name that is a link leading nowhere is taken: a recording is never written through it to another place.
    func testANameThatIsALinkToNowhereIsNotHandedOut() throws {
        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let folder = scratch.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent("Show.mkv")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: elsewhere.appendingPathComponent("other.mkv").path)
        let given = ConvertNaming.uniqueURL(in: folder, base: "Show", ext: "mkv")
        XCTAssertNotEqual(given.lastPathComponent, "Show.mkv")
        XCTAssertEqual(given.lastPathComponent, "Show 2.mkv")
        XCTAssertTrue(ConvertNaming.isTaken(link))
        XCTAssertFalse(ConvertNaming.isTaken(folder.appendingPathComponent("Show 2.mkv")))
        // A name nothing holds is still given as it is, and an ordinary file still moves on to the next number.
        XCTAssertEqual(ConvertNaming.uniqueURL(in: folder, base: "Other", ext: "mkv").lastPathComponent, "Other.mkv")
        XCTAssertTrue(FileManager.default.createFile(atPath: folder.appendingPathComponent("Other.mkv").path, contents: Data()))
        XCTAssertEqual(ConvertNaming.uniqueURL(in: folder, base: "Other", ext: "mkv").lastPathComponent, "Other 2.mkv")
    }

    // MARK: Exported bookmarks

    /// A bookmark's name (offered from a chapter title inside the video) is text in the spreadsheet file, never something a spreadsheet works out.
    func testBookmarkNamesAreTextInASpreadsheetFile() {
        for start in ["=", "+", "-", "@"] {
            let name = start + "SUM(1,2)"
            let text = BookmarkExport.text([Bookmark(time: 5, name: name)], csv: true)
            let line = text.split(separator: "\n").last.map(String.init) ?? ""
            XCTAssertTrue(line.hasSuffix(",\"'\(name)\""), line)
        }
        let quoted = BookmarkExport.text([Bookmark(time: 5, name: "=A1&\"x\"")], csv: true)
        XCTAssertTrue(quoted.contains(",\"'=A1&\"\"x\"\"\""), quoted)
        // Ordinary names are written as before, in both kinds of file.
        let plain = BookmarkExport.text([Bookmark(time: 5, name: "Opening, part 1"), Bookmark(time: 9, name: nil)], csv: true)
        XCTAssertEqual(plain, "Time,Seconds,Name\n0:00:05,5.000,\"Opening, part 1\"\n0:00:09,9.000,\"\"\n")
        XCTAssertEqual(BookmarkExport.text([Bookmark(time: 5, name: "=x")], csv: false), "CHAPTER01=00:00:05.000\nCHAPTER01NAME==x\n")
    }
}
