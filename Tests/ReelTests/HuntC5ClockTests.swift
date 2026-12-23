import XCTest
@testable import Reel

/// Copied pictures that say only when they are decoded: a DVD title whose clock starts again (both directions), and H.264 in AVI.
final class HuntC5ClockTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("c5clock")
        DiscGuard.helperExecutable = nil
        DiscSelection.clearAll()
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func disc(_ strip: String, _ jump: String) throws -> URL {
        let made = scratch.appendingPathComponent("dvd-\(strip)-\(jump)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", X5.fixture("disc/make-clock-disc.py").path, X5.fixture("disc/dvd-basic").path, made.path, strip, jump]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return made
    }

    private func convert(_ source: URL, _ name: String, _ preset: ConvertPreset, _ container: OutputContainer, from: Double? = nil) throws -> URL {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent(name), preset: preset)
        request.container = container
        request.from = from
        request.isClip = from != nil
        let info = try MediaProbe.probe(source, sharesNetworkSession: false)
        return try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
    }

    /// The time of each picture in the order a decoder hands them out.
    private func shown(_ url: URL, _ entry: String = "frame=pts_time") throws -> [Double] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", entry, "-of", "csv=p=0", url.path]
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { $0.split(separator: ",").first.flatMap { Double($0) } }
    }

    private func checkCopy(_ strip: String, _ jump: String) throws {
        let want = try shown(X5.fixture("disc/dvd-basic/VIDEO_TS/VTS_01_1.VOB"), "packet=size").count
        let made = try convert(try disc(strip, jump), "\(strip)-\(jump).mkv", .keepQuality, .matroska)
        let times = try shown(made)
        let what = "\(strip) \(jump)"
        XCTAssertEqual(times.count, want, what)
        XCTAssertEqual(zip(times, times.dropFirst()).filter { $1 < $0 }.count, 0, "\(what): pictures out of order")
        XCTAssertLessThan(try MediaProbe.probe(made).duration, 20, "\(what): a picture was given another part's time")
        XCTAssertLessThan(zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0, 0.5, "\(what): a hole")
    }

    func testACopyOfADiscWithSparseTimesKeepsItsOrder() throws { try checkCopy("strip", "none") }
    func testACopyAcrossAClockThatStartsAgainHigherKeepsItsLength() throws { try checkCopy("strip", "high") }
    func testACopyAcrossAClockThatStartsAgainLowerKeepsItsOrder() throws { try checkCopy("strip", "low") }

    /// One short hardware encode: the last nine seconds of the title.
    func testADiscAcrossAClockRestartIsReencodedOnItsOwnTimeline() throws {
        let made = try convert(try disc("strip", "high"), "high.mp4", .appleH264, .mp4, from: 3.5)
        XCTAssertLessThan(try MediaProbe.probe(made).duration, 12)
        XCTAssertEqual(try shown(made).filter { $0 > 20 }.count, 0, "pictures a thousand seconds late")
    }

    private func h264AVI() throws -> URL {
        let avi = scratch.appendingPathComponent("b.avi")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=2", "-c:v", "libx264", "-preset", "medium", "-bf", "2", "-g", "25", "-pix_fmt", "yuv420p", "-y", avi.path])
        return avi
    }

    func testACopyOfH264InAnAVIIsRefused() throws {
        XCTAssertThrowsError(try convert(try h264AVI(), "b.mkv", .keepQuality, .matroska), "it was copied with its pictures out of order") {
            XCTAssertTrue($0.localizedDescription.contains("when its pictures are shown"), $0.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("b.mkv").path))
    }

    func testARecordingOfH264InAnAVIIsRefused() throws {
        let folder = scratch.appendingPathComponent("rec")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: try h264AVI(), folder: folder, baseName: "avi")
        recorder.start()
        let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 30), "hang")
        guard case .failure(let error) = result else { return XCTFail("recorded with its pictures out of order: \(result)") }
        XCTAssertTrue(error.localizedDescription.contains("when its pictures are shown"), error.localizedDescription)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
