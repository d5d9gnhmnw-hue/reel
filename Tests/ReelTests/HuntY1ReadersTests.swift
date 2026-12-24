import XCTest
@testable import Reel

/// Lane Y1: the second readers of a subtitle track.
final class HuntY1ReadersTests: XCTestCase {
    /// A track with two lines far apart, as a track of forced lines is: the read goes as far as it was asked to, not to the next line.
    func testATrackWithFewLinesIsNotReadToItsNextLine() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = try X5.scratch("y1subs")
        defer { try? FileManager.default.removeItem(at: folder) }
        let srt = folder.appendingPathComponent("two.srt"), url = folder.appendingPathComponent("forced.mkv")
        try "1\n00:00:05,000 --> 00:00:08,000\nfirst\n\n2\n00:00:55,000 --> 00:00:58,000\nlast\n".write(to: srt, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine", "-i", srt.path, "-t", "60", "-map", "0:v", "-map", "1:a", "-map", "2:s",
                       "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "2M", "-minrate", "2M", "-maxrate", "2M", "-bufsize", "1M",
                       "-x264-params", "nal-hrd=cbr", "-c:a", "aac", "-c:s", "srt", "-y", url.path])
        let stream = try XCTUnwrap(try Demuxer(url: url).info.subtitleStreams.first?.index)
        let cues = SubtitlePreread.cues(url: url, stream: stream, from: 0, to: 12)
        XCTAssertEqual(cues.compactMap(\.text), ["first"])
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertLessThan(Int(SubtitlePreread.lastBytesRead), size * 6 / 10, "read \(SubtitlePreread.lastBytesRead) of \(size)")
    }

    /// A jump far behind a line: the read begins where it was asked to, not at the line before.
    func testAJumpFarBehindALineDoesNotReadFromThatLine() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = try X5.scratch("y1far")
        defer { try? FileManager.default.removeItem(at: folder) }
        let srt = folder.appendingPathComponent("two.srt"), url = folder.appendingPathComponent("forced.mkv")
        try "1\n00:00:05,000 --> 00:00:08,000\nfirst\n\n2\n00:01:55,000 --> 00:01:58,000\nlast\n".write(to: srt, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-i", srt.path, "-t", "120", "-map", "0:v", "-map", "1:s",
                       "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "1M", "-minrate", "1M", "-maxrate", "1M", "-bufsize", "1M",
                       "-x264-params", "nal-hrd=cbr", "-c:s", "srt", "-y", url.path])
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let stream = try XCTUnwrap(try Demuxer(url: url).info.subtitleStreams.first?.index)
        for (from, to) in [(30.0, 60.0), (70.0, 100.0)] {
            _ = SubtitlePreread.cues(url: url, stream: stream, from: from, to: to)
            XCTAssertLessThan(Int(SubtitlePreread.lastBytesRead), size * 45 / 100, "\(from) to \(to): read \(SubtitlePreread.lastBytesRead) of \(size)")
        }
    }

    // MARK: A wrong picture time

    /// A film with a line every second, whose fourth cluster says it is two hours on.
    private func damagedWithLines(in folder: URL) throws -> (whole: URL, damaged: URL) {
        let srt = folder.appendingPathComponent("lines.srt"), url = folder.appendingPathComponent("lines.mkv")
        var text = ""
        for i in 0..<20 { text += "\(i + 1)\n00:00:\(String(format: "%02d", i)),100 --> 00:00:\(String(format: "%02d", i)),900\nline \(i)\n\n" }
        try text.write(to: srt, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-i", srt.path, "-t", "20", "-map", "0:v", "-map", "1:s", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                       "-pix_fmt", "yuv420p", "-c:s", "srt", "-cluster_time_limit", "500", "-y", url.path])
        return (url, try P1.damaged(url, cluster: 7, time: 7_200_000))
    }

    func testThePreReadGoesOnPastAWrongPictureTime() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = try X5.scratch("y1lines")
        defer { try? FileManager.default.removeItem(at: folder) }
        let films = try damagedWithLines(in: folder)
        let stream = try XCTUnwrap(try Demuxer(url: films.whole).info.subtitleStreams.first?.index)
        let whole = SubtitlePreread.cues(url: films.whole, stream: stream, from: 0, to: 15).count
        let damaged = SubtitlePreread.cues(url: films.damaged, stream: stream, from: 0, to: 15).count
        XCTAssertGreaterThan(damaged, whole - 4)
    }

    @MainActor
    func testTheLookAheadGoesOnPastAWrongPictureTime() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = try X5.scratch("y1lines")
        defer { try? FileManager.default.removeItem(at: folder) }
        let films = try damagedWithLines(in: folder)
        let stream = try XCTUnwrap(try Demuxer(url: films.whole).info.subtitleStreams.first?.index)
        var counts: [Int] = []
        for url in [films.whole, films.damaged] {
            let track = SubtitleTrack(), playhead = PlayheadBox()
            playhead.set(19)
            let reader = Task.detached { await SubtitleLookahead.run(url: url, stream: stream, from: 0, lead: 5, playhead: playhead, into: track) }
            let end = Date().addingTimeInterval(6)
            while Date() < end, track.cues(at: 18.5).isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            counts.append((0..<20).filter { !track.cues(at: Double($0) + 0.5).isEmpty }.count)
            reader.cancel()
            await reader.value
        }
        XCTAssertGreaterThan(counts[1], counts[0] - 4)
    }
}
