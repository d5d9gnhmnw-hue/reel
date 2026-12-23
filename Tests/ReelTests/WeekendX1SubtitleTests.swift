import XCTest
@testable import Reel

/// Weekend lane X1: subtitle text, encodings and hostile files.
final class WeekendX1SubtitleTests: XCTestCase {
    private let srt = "1\n00:00:01,000 --> 00:00:02,000\nHello world\n\n"

    func testForcedUTF16ReadsFilesWithoutAMarkInEitherByteOrder() {
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let data = srt.data(using: encoding)!
            let decoded = SubtitleEncodingDetector.decode(data, forced: .utf16)
            XCTAssertTrue(decoded.text.contains("Hello world"), "\(encoding) read as: \(decoded.text.prefix(30))")
        }
    }

    func testForcedUTF16ReadsFilesWithAMarkAndALongDanglingByte() {
        var data = Data([0xFF, 0xFE]) + srt.data(using: .utf16LittleEndian)!
        data.append(0x0A)
        XCTAssertTrue(SubtitleEncodingDetector.decode(data, forced: .utf16).text.contains("Hello world"))
    }

    func testForcedEncodingsNeverCrashOnAnyBytes() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let data = Data((0..<Int.random(in: 0...300, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) })
            for encoding in SubtitleTextEncoding.all { _ = SubtitleEncodingDetector.decode(data, forced: encoding) }
            _ = SubtitleEncodingDetector.decode(data, languages: ["ru", "ja"])
        }
    }

    func testAHugeSubtitleFileLoadsInBoundedTime() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        var text = ""
        text.reserveCapacity(15_000_000)
        for i in 0..<60_000 { text += "\(i + 1)\n00:00:\(String(format: "%02d", i % 60)),000 --> 00:00:\(String(format: "%02d", i % 60)),500\nline \(i) <b>bold</b>\n\n" }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("x1-huge-\(UUID().uuidString).srt")
        try Data(text.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let start = Date()
        _ = try? SubtitleFile.load(url)
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    func testOnlineAddressesAndFilesAreChecked() {
        for bad in ["https://evilopensubtitles.com/a", "https://opensubtitles.com.evil.com/a", "http://www.opensubtitles.com/a", "https://user@www.opensubtitles.com/a", "file:///etc/passwd"] {
            XCTAssertFalse(OpenSubtitlesClient.isAllowedDownload(URL(string: bad)!), bad)
        }
        XCTAssertTrue(OpenSubtitlesClient.isAllowedDownload(URL(string: "https://dl.opensubtitles.com/a")!))
        XCTAssertFalse(OpenSubtitlesClient.looksLikeText(Data([0x50, 0x4B, 3, 4])))
    }
}

/// Playlist tools against huge lists and names.
final class WeekendX1PlaylistToolTests: XCTestCase {
    func testSortAndSearchOnAHugeListWithHugeNamesAreFast() {
        let long = String(repeating: "Season 1 Episode ", count: 5000)
        var urls = (0..<5000).map { URL(fileURLWithPath: "/m/Show S01E\(String(format: "%04d", 5000 - $0)) \($0).mkv") }
        urls.append(URL(fileURLWithPath: "/m/\(long).mkv".prefix(250).description))
        let start = Date()
        var generator = SystemRandomNumberGenerator()
        for sort in PlaylistSort.allCases { _ = PlaylistSort.sorted(urls, by: sort, facts: PlaylistSort.Facts(), using: &generator) }
        _ = PlaylistSort.filter(urls, query: "show 00 mkv")
        _ = PlaylistSort.episodeKey(String(repeating: "S1", count: 200_000) + "E")
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testDuplicatesInAPlaylistFileAreListedOnce() throws {
        let data = Data("#EXTM3U\na.mp4\na.mp4\nb.mp4\n".utf8)
        let parsed = try PlaylistFile.parse(data, fileExtension: "m3u", base: URL(fileURLWithPath: "/x/l.m3u"), remote: false, exists: { _ in true })
        XCTAssertEqual(Playlist.explicit(parsed.entries.compactMap(\.url)).count, 2)
    }
}

/// Every redirect of an online subtitle request is checked like the first request.
final class WeekendX1RedirectTests: XCTestCase {
    private func decision(from: String, to: String) -> Bool {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URLRequest(url: URL(string: from)!))
        let response = HTTPURLResponse(url: URL(string: from)!, statusCode: 302, httpVersion: nil, headerFields: ["Location": to])!
        var allowed = false
        OpenSubtitlesClient.RedirectGuard().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: URL(string: to)!)) { allowed = $0 != nil }
        return allowed
    }

    func testRedirectsStayOnTheServiceOverHTTPS() {
        XCTAssertTrue(decision(from: "https://dl.opensubtitles.com/a", to: "https://cdn.opensubtitles.com/b"), "another host of the service is the same rule as the first request")
        XCTAssertTrue(decision(from: "https://api.opensubtitles.com/a", to: "https://api.opensubtitles.com/b"))
        for bad in ["http://dl.opensubtitles.com/b", "https://evilopensubtitles.com/b", "https://opensubtitles.com.evil.com/b", "https://user@dl.opensubtitles.com/b", "file:///etc/hosts", "https://example.com/b"] {
            XCTAssertFalse(decision(from: "https://dl.opensubtitles.com/a", to: bad), bad)
        }
    }
}
