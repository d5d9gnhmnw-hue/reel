import CFFmpeg
import XCTest
@testable import Reel

// MARK: - The AVI index check (audit ENGINES 13)

final class HuntE1AVICheckTests: XCTestCase {
    private func avi() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("e1-index.avi", ["-c:v", "mpeg4", "-b:v", "1M", "-c:a", "mp3"], seconds: 60)
    }

    /// A second open of the same unchanged file does not read its index again, and a changed one does.
    func testTheVerdictIsKept() throws {
        let url = try avi()
        let first = AVIIndexCheck.check(url)
        XCTAssertGreaterThan(first.checked, 500)
        var before = AVIIndexCheck.readCount
        XCTAssertEqual(AVIIndexCheck.check(url), first)
        XCTAssertEqual(AVIIndexCheck.readCount - before, 0, "nothing is read again")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        before = AVIIndexCheck.readCount
        _ = AVIIndexCheck.check(url)
        XCTAssertGreaterThan(AVIIndexCheck.readCount - before, 0, "a changed file is checked again")
    }

    /// The first check reads the index in one go and each sampled chunk once: no trip to the end of the file for every entry.
    func testTheFirstCheckReadsEachPlaceOnce() throws {
        let url = try avi()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-20)], ofItemAtPath: url.path)
        let before = AVIIndexCheck.readCount
        let verdict = AVIIndexCheck.check(url)
        XCTAssertNil(verdict.cutAt)
        XCTAssertLessThan(AVIIndexCheck.readCount - before, verdict.checked + 40, "\(verdict.checked) entries")
    }

    /// An open that was given up stops the check.
    func testACancelledOpenStopsTheCheck() throws {
        let url = try avi()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: url.path)
        let token = IOInterruptToken()
        token.cancel()
        let before = AVIIndexCheck.readCount
        XCTAssertNil(AVIIndexCheck.check(url, interrupt: token).cutAt)
        XCTAssertLessThan(AVIIndexCheck.readCount - before, 40)
    }
}

// MARK: - The subtitle pre-read after a seek (audit ENGINES 14)

final class HuntE1PrereadTests: XCTestCase {
    private func film() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = Fixtures.dir
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let srt = folder.appendingPathComponent("e1-subs.srt")
        // A cue every 5 s, and a long one that began before the target and is still showing there.
        var text = ""
        for i in 0..<12 { text += "\(i + 1)\n00:\(String(format: "%02d", i * 5 / 60)):\(String(format: "%02d", i * 5 % 60)),000 --> 00:\(String(format: "%02d", (i * 5 + 4) / 60)):\(String(format: "%02d", (i * 5 + 4) % 60)),000\nline \(i)\n\n" }
        text += "13\n00:00:29,000 --> 00:00:55,000\nlong one\n\n"
        try text.write(to: srt, atomically: true, encoding: .utf8)
        return try Fixtures.make("e1-subbed.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast",
                                                    "-pix_fmt", "yuv420p", "-b:v", "8M", "-minrate", "8M", "-maxrate", "8M", "-bufsize", "4M", "-x264-params", "nal-hrd=cbr", "-c:a", "aac", "-c:s", "srt",
                                                    // ffmpeg waits for every track; otherwise, now and then, it wrote the lines under the long one 15 s behind their pictures.
                                                    "-max_interleave_delta", "0"], seconds: 60)
    }

    /// A text track: the read stops at the seek target, and the cues that are showing there are all found.
    func testTheReadStopsAtTheTarget() throws {
        let url = try film()
        let demuxer = try Demuxer(url: url)
        let stream = try XCTUnwrap(demuxer.info.subtitleStreams.first?.index)
        let cues = SubtitlePreread.cues(url: url, stream: stream, from: 10, to: 40)
        let used = SubtitlePreread.lastBytesRead
        _ = SubtitlePreread.cues(url: url, stream: stream, from: 10, to: 40, settle: 0)
        let needed = SubtitlePreread.lastBytesRead
        let settled = { () -> Int64 in _ = SubtitlePreread.cues(url: url, stream: stream, from: 10, to: 40, settle: SubtitlePreread.settleSeconds); return SubtitlePreread.lastBytesRead }()
        print("E1-PREREAD bytes: engine \(used), no settle \(needed), 12 s settle \(settled)")
        XCTAssertLessThan(Double(used), Double(needed) * 1.08)
        XCTAssertEqual(cues.compactMap(\.text).sorted(), ["line 2", "line 3", "line 4", "line 5", "line 6", "line 7", "long one"])
    }
}

// MARK: - AV1 whose hardware decoding keeps failing (audit ENGINES 15)

final class HuntE1AV1Tests: XCTestCase {
    func testTheThirdFailedSessionDecodesInSoftware() throws {
        try reelSkipUnless(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_AV1) != nil, "this Mac has no hardware AV1 decoder")
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("e1-av1.mkv", ["-c:v", "libsvtav1", "-preset", "12", "-crf", "40", "-pix_fmt", "yuv420p", "-g", "15", "-svtav1-params", "lp=1", "-c:a", "libopus"], seconds: 6)
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                       frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true)
        demuxer.setActiveStreams([v.index])
        func decode(packets: Int) -> Int {
            var frames = 0, sent = 0
            while sent < packets, case .packet(let p) = demuxer.readPacket() {
                guard p.streamIndex == v.index else { continue }
                sent += 1
                _ = decoder.send(p)
                while case .frame = decoder.receive() { frames += 1 }
            }
            return frames
        }
        XCTAssertGreaterThan(decode(packets: 40), 10)
        XCTAssertEqual(decoder.decoderName, "av1")
        for _ in 0..<3 { decoder.reopenHardwareContext() }
        try demuxer.seek(to: 2)
        let frames = decode(packets: 60)
        XCTAssertEqual(decoder.decoderName, "libdav1d")
        XCTAssertGreaterThan(frames, 10, "pictures come again")
    }
}
