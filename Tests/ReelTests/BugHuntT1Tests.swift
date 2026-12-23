import XCTest
@testable import Reel

/// Lane T bug hunt: things found while wiring the outputs, each with the test that failed first.
final class BugHuntT1Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    /// The fixture with one more subtitle track (stream 6), which says nothing before 20 s. Drawn in, it sends the picture through the same stage and
    /// leaves nothing on it: that stage alone already changes this test picture's extreme colors, so a conversion without any subtitle is no measure.
    private func source() throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("hunt-t1-source.mp4"), late = Fixtures.dir.appendingPathComponent("hunt-t1-late.srt")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try "1\n00:00:20,000 --> 00:00:21,000\nNOTHING BEFORE\n".write(to: late, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-i", root.appendingPathComponent("Fixtures/subs-movtext.mp4").path, "-i", late.path, "-map", "0", "-map", "1", "-c", "copy", "-c:s:3", "mov_text", "-y", url.path])
        return url
    }

    private func convert(burn: Int?, from: Double?, to: Double?) throws -> URL {
        let source = try source()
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

    /// One picture (0 is the first) as 8-bit gray, 160 x 90.
    private func picture(_ number: Int, of url: URL) throws -> [UInt8] {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-i", url.path, "-frames:v", "1", "-vf", "select=eq(n\\,\(number)),scale=160:90:flags=area,format=gray", "-f", "rawvideo", "-"]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return [UInt8](data)
    }

    /// How much the lower third, which carries the text, differs between two files.
    private func difference(_ first: URL, _ second: URL, picture number: Int) throws -> Double {
        let a = try picture(number, of: first), b = try picture(number, of: second)
        XCTAssertEqual(a.count, 160 * 90)
        XCTAssertEqual(b.count, 160 * 90)
        guard a.count == b.count, a.count == 160 * 90 else { return .nan }
        var sum = 0.0
        for y in 60..<90 { for x in 0..<160 { sum += abs(Double(a[y * 160 + x]) - Double(b[y * 160 + x])) } }
        return sum / Double(30 * 160)
    }

    /// A subtitle drawn into a cut file shows at the time it has in the source. (Lane T suspected this and dropped it: its test took what the picture stage
    /// itself changes for the text. Lane P2 found the fault: the burner was asked about the time in the new file.) The track is silent at 0 to 0.5 s and at 2.5 to 3 s.
    /// A transport stream, whose clock starts at 1.4 s or later, is tested in HuntP2ConvertTests.
    func testASubtitleDrawnIntoACutFileShowsAtTheTimeItHasInTheSource() throws {
        let plain = try convert(burn: 6, from: 3.2, to: 3.8)
        let burned = try convert(burn: 3, from: 3.2, to: 3.8)
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: burned) }
        let lower = try difference(plain, burned, picture: 0)
        print("HUNT-T1 lower-third difference with the subtitle drawn: \(lower)")
        XCTAssertGreaterThan(lower, 0.5, "the cue that is on screen at 3.2 s in the source is on screen at the start of the cut")
    }

    /// The other way around: 0.7 s into this cut the source is silent (2.7 s), while the film has a line at its own 0.7 s.
    func testASubtitleOfTheFilmsStartIsNotDrawnIntoALaterCut() throws {
        let plain = try convert(burn: 6, from: 2, to: 3)
        let burned = try convert(burn: 3, from: 2, to: 3)
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: burned) }
        XCTAssertGreaterThan(try difference(plain, burned, picture: 6), 0.5, "the line that ends at 2.5 s is still there at 2.2 s")
        let silent = try difference(plain, burned, picture: 21)
        print("HUNT-T1 lower-third difference where nothing is said: \(silent)")
        XCTAssertLessThan(silent, 0.1, "a line from the start of the film is drawn into the cut")
    }
}
