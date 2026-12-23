import CoreGraphics
import Foundation
import XCTest
import QuickLookPoster

// Lane U: the picture reader inside the Quick Look extensions (thumbnail and preview). The extensions themselves are not launched here (that would
// register them with the system); the bundle test is tools/check-bundle.sh. These tests cover everything that decides what a Finder thumbnail shows.
final class QuickLookPosterTests: XCTestCase {
    private func fixture(_ name: String, _ args: [String], seconds: Double = 20) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, args, seconds: seconds)
    }

    private func scratch(_ name: String, _ contents: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testEveryContainerGivesAPictureOfTheRightShape() throws {
        let cases: [(String, [String])] = [
            ("ql-a.mkv", ["-c:v", "mpeg4", "-c:a", "aac"]),
            ("ql-b.webm", ["-c:v", "libvpx", "-b:v", "300k", "-g", "30", "-c:a", "libopus"]),
            ("ql-c.avi", ["-c:v", "mpeg4", "-c:a", "libmp3lame"]),
            ("ql-d.ts", ["-c:v", "mpeg2video", "-c:a", "mp2"]),
            ("ql-e.flv", ["-c:v", "flv", "-c:a", "mp3", "-ar", "44100"]),
        ]
        for (name, args) in cases {
            let url: URL
            do { url = try fixture(name, args) } catch { continue }  // an encoder this ffmpeg lacks skips only its own case
            let poster = try PosterExtractor.poster(for: url)
            XCTAssertEqual(poster.image.width * 9, poster.image.height * 16, accuracy: 40, "\(name) keeps the 16:9 shape")
            XCTAssertEqual(poster.videoSize, CGSize(width: 320, height: 180), name)
            XCTAssertGreaterThan(poster.seconds, 0.5, "\(name): the picture is from inside the video, not its first frame")
            XCTAssertLessThan(poster.seconds, 6, name)
            XCTAssertLessThan(poster.elapsed, 3, "\(name) took too long")
            XCTAssertLessThanOrEqual(poster.packetsRead, PosterExtractor.packetLimit)
        }
    }

    func testThePictureIsNotBlackAndIsScaledDown() throws {
        let url = try fixture("ql-pixels.mkv", ["-c:v", "mpeg4", "-c:a", "aac"])
        let poster = try PosterExtractor.poster(for: url, maxDimension: 160)
        XCTAssertLessThanOrEqual(max(poster.image.width, poster.image.height), 160)
        let data = poster.image.dataProvider?.data as Data?
        XCTAssertNotNil(data)
        let bytes = [UInt8](data ?? Data())
        XCTAssertGreaterThan(Set(bytes.prefix(4000)).count, 8, "the test pattern has many colors; an all-black result would have one")
    }

    func testRefusalsNameTheirReason() throws {
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(string: "https://example.com/a.mkv")!)) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(string: "rtsp://example.com/live")!)) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(fileURLWithPath: "/nonexistent/folder/a.mkv"))) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(fileURLWithPath: "/dev/null"))) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(fileURLWithPath: "/tmp"))) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
        XCTAssertThrowsError(try PosterExtractor.poster(for: URL(fileURLWithPath: "/dev/zero"))) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
    }

    /// A text file wearing a video name, or a list that points at other files, must never be followed.
    func testListsAndTextAreNeverFollowed() throws {
        let concat = try scratch("ql-list.mkv", "ffconcat version 1.0\nfile '/etc/passwd'\n")
        XCTAssertThrowsError(try PosterExtractor.poster(for: concat)) { error in
            let failure = error as? PosterExtractor.Failure
            XCTAssertTrue(failure == .openFailed || { if case .notAllowedContainer = failure { return true } else { return false } }(), "\(error)")
        }
        let playlist = try scratch("ql-list.m3u8", "#EXTM3U\n#EXTINF:5,x\nfile:///etc/hosts\nhttp://127.0.0.1:1/x.ts\n")
        XCTAssertThrowsError(try PosterExtractor.poster(for: playlist))
        let sdp = try scratch("ql-stream.sdp", "v=0\no=- 0 0 IN IP4 127.0.0.1\ns=x\nc=IN IP4 127.0.0.1\nt=0 0\nm=video 5004 RTP/AVP 96\na=rtpmap:96 H264/90000\n")
        XCTAssertThrowsError(try PosterExtractor.poster(for: sdp))
        let garbage = try scratch("ql-garbage.mkv", String(repeating: "not a video ", count: 2000))
        XCTAssertThrowsError(try PosterExtractor.poster(for: garbage))
    }

    func testASoundFileAndATruncatedFileFailCleanly() throws {
        let audio = try fixture("ql-audio.mkv", ["-vn", "-c:a", "aac"], seconds: 5)
        XCTAssertThrowsError(try PosterExtractor.poster(for: audio)) { XCTAssertEqual($0 as? PosterExtractor.Failure, .noVideo) }
        let whole = try fixture("ql-whole.mkv", ["-c:v", "mpeg4", "-c:a", "aac"])
        let data = try Data(contentsOf: whole)
        let cut = Fixtures.dir.appendingPathComponent("ql-cut.mkv")
        try data.prefix(data.count / 3).write(to: cut)
        // Either a picture from what is there or a named failure; never a crash or a hang.
        let started = Date()
        _ = try? PosterExtractor.poster(for: cut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        let tiny = Fixtures.dir.appendingPathComponent("ql-tiny.mkv")
        try data.prefix(40).write(to: tiny)
        XCTAssertThrowsError(try PosterExtractor.poster(for: tiny))
        let empty = Fixtures.dir.appendingPathComponent("ql-empty.mkv")
        try Data().write(to: empty)
        XCTAssertThrowsError(try PosterExtractor.poster(for: empty)) { XCTAssertEqual($0 as? PosterExtractor.Failure, .notALocalFile) }
    }

    func testTheTimeLimitStopsALongRead() throws {
        let url = try fixture("ql-limit.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 60)
        let started = Date()
        // A limit far below what decoding needs ends the read at the limit (or a picture arrives first); either way it is quick.
        _ = try? PosterExtractor.poster(for: url, timeLimit: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testManyAtOnceAllFinish() throws {
        let url = try fixture("ql-many.mkv", ["-c:v", "mpeg4", "-c:a", "aac"])
        let group = DispatchGroup()
        let lock = NSLock()
        var good = 0
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async {
                if (try? PosterExtractor.poster(for: url, maxDimension: 128)) != nil { lock.lock(); good += 1; lock.unlock() }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(good, 8)
    }
}
