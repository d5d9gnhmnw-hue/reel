import XCTest
@testable import Reel

/// A copy of the generated DVD fixture whose title table says the title has two angles. This proves how a title with angles is read and listed; it does
/// NOT prove angle switching, which needs interleaved angle data a real multi-angle disc has.
final class DiscAngleTests: XCTestCase {
    func testATitleTableWithTwoAnglesIsListedWithTwoAnglesAndStillPlays() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("Fixtures/disc/dvd-basic")
        if !FileManager.default.fileExists(atPath: source.path) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", "dvd"]
            try p.run(); p.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "could not build dvd-basic")
        DiscGuard.helperExecutable = nil
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("disc-angles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.copyItem(at: source, to: work)
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] {
            let file = work.appendingPathComponent("VIDEO_TS/\(name)")
            var data = try Data(contentsOf: file)
            // The title table (sector 1): 8-byte header, then per title: playback type, number of angles.
            XCTAssertEqual(data[2048 + 8 + 1], 1, "the generated title has one angle before the edit")
            data[2048 + 8 + 1] = 2
            try data.write(to: file)
        }
        let dvd = try XCTUnwrap(DiscDetector.detect(work))
        let titles = DiscRouter.titles(of: dvd)
        XCTAssertEqual(titles.first?.angleCount, 2)
        XCTAssertTrue(titles.first?.detailLine.contains("2 angles") == true)
        let demuxer = try Demuxer(url: work)
        var packets = 0
        while packets < 2000, case .packet = demuxer.readPacket() { packets += 1 }
        XCTAssertGreaterThan(packets, 50, "a title that announces angles still plays its one stream of data")
    }
}
