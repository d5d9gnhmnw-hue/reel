import XCTest
@testable import Reel

/// Lane T bug hunt: things found while wiring the outputs, each with the test that failed first.
final class BugHuntT1Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func convert(burn: Int?, from: Double?, to: Double?) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Fixtures/subs-movtext.mp4")
        let out = Fixtures.dir.appendingPathComponent("hunt-t1-\(UUID().uuidString.prefix(6)).mov")
        var request = ConvertRequest(source: source, destination: out, preset: .editing)
        request.container = .mov
        request.burnSubtitle = burn
        request.from = from; request.to = to
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
        _ = try MediaConverter(request: request, info: info, plan: plan).run()
        return out
    }

    /// The first picture as 8-bit gray, 160 x 90.
    private func firstPicture(_ url: URL) throws -> [UInt8] {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-i", url.path, "-frames:v", "1", "-vf", "scale=160:90:flags=area,format=gray", "-f", "rawvideo", "-"]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return [UInt8](data)
    }

    /// Hunt attempt 1 (suspected, NOT a bug): does a subtitle drawn into a cut file show at the wrong time? The burner is asked about the time in the
    /// new file, but the cut keeps the source's clock through the filter graph, so a cut that starts at 3.2 s (inside the cue that shows 3.0 to 5.5 s)
    /// does start with the text. Kept as a guard.
    func testASubtitleDrawnIntoACutFileShowsAtTheTimeItHasInTheSource() throws {
        let plain = try convert(burn: nil, from: 3.2, to: 3.8)
        let burned = try convert(burn: 3, from: 3.2, to: 3.8)
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: burned) }
        let a = try firstPicture(plain), b = try firstPicture(burned)
        XCTAssertEqual(a.count, 160 * 90)
        XCTAssertEqual(b.count, 160 * 90)
        // The lower third carries the text.
        var sum = 0.0
        for y in 60..<90 { for x in 0..<160 { sum += abs(Double(a[y * 160 + x]) - Double(b[y * 160 + x])) } }
        let lower = sum / Double(30 * 160)
        print("HUNT-T1 lower-third difference with the subtitle drawn: \(lower)")
        XCTAssertGreaterThan(lower, 0.5, "the cue that is on screen at 3.2 s in the source is on screen at the start of the cut")
    }
}
