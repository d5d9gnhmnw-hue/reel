import CFFmpeg
import XCTest
@testable import Reel

/// The findings of the merge check of 1.0.5. Copies and x264 fixtures only: no hardware encode.
@MainActor
final class HuntMerge5Tests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        scratch = try X5.scratch("merge5")
    }

    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The last AC-3 packet of a part comes without a place and late: it belongs to the part its own track was in.
    func testTheSoundOfAJoinedRecordingKeepsItsPlace() throws {
        for (ext, tracks) in [("ts", 1), ("ts", 2), ("mpg", 2)] {
            let video = ext == "ts" ? Array(E1Joined.h264.dropLast(2)) : ["-c:v", "mpeg2video", "-b:v", "1M", "-g", "15"]
            let maps = ["-map", "0:v"] + (0..<tracks).flatMap { _ in ["-map", "1:a"] }
            let part = try Fixtures.make("merge5-\(tracks)ac3.\(ext)", maps + video + ["-c:a", "ac3"] + (ext == "mpg" ? ["-f", "dvd"] : []), seconds: 6)
            let demuxer = try Demuxer(url: try E1Joined.join("merge5-\(tracks)ac3-joined.\(ext)", [part, part, part]))
            demuxer.joinTimeline(readingThrough: true)
            var times: [Int: [Double]] = [:]
            while case .packet(let p) = demuxer.readPacket() {
                guard demuxer.codecParameters(p.streamIndex).pointee.codec_type == AVMEDIA_TYPE_AUDIO, p.pts != REEL_AV_NOPTS_VALUE,
                      let time = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)) else { continue }
                times[p.streamIndex, default: []].append(time)
            }
            XCTAssertEqual(times.count, tracks, "\(ext)")
            for (stream, t) in times {
                let steps = zip(t, t.dropFirst()).map { $1 - $0 }
                XCTAssertEqual(steps.filter { $0 < 0.005 }.count, 0, "\(ext) \(tracks) tracks, stream \(stream): packets on top of each other")
                XCTAssertLessThan(steps.max() ?? 99, 0.2, "\(ext) \(tracks) tracks, stream \(stream): a hole")
            }
        }
    }

    private func thrice() throws -> URL {
        let part = try E1Joined.part("merge5-part.ts", E1Joined.h264, offset: 0)
        return try E1Joined.join("merge5-thrice.ts", [part, part, part])
    }

    func testTheConversionQueuePlansWithTheJoinedLength() throws {
        let info = try ConversionQueue().prober(try thrice(), IOInterruptToken())
        XCTAssertGreaterThan(info.duration, 11)
    }

    func testTheClipSheetPlansWithThePlayersLength() async throws {
        let url = try thrice()
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        defer { model.close() }
        model.open(url)
        for _ in 0..<100 where !(model.status == .ready && model.duration > 10) { try await Task.sleep(for: .milliseconds(100)) }
        var context = model.convertContext(mode: .clip)
        context.clipStart = 8; context.clipEnd = 10
        let sheet = ConvertSheetModel(mode: .clip, source: url, context: context, defaults: ExportPreferences(defaults: MemoryDefaults()))
        await sheet.probe()
        XCTAssertGreaterThan(sheet.info?.duration ?? 0, 11)
        XCTAssertNil(try XCTUnwrap(sheet.plan()).blocker)
    }

    func testOneWrongTimeInALiveStreamDoesNotSetTheClockBackLater() throws {
        for wild in [5000.0, -3000.0] {
            var line = TimelineContinuity()
            let timeBase = AVRational(num: 1, den: 90_000)
            var last: Double?, worst = 0.0
            for i in 0..<(25 * 30) {
                let p = try XCTUnwrap(Packet())
                let t = 100 + Double(i) / 25 + (i == 100 ? wild : 0)
                p.pointer.pointee.pts = Int64(t * 90_000); p.pointer.pointee.dts = p.pointer.pointee.pts
                line.apply(p.pointer, timeBase: timeBase, leads: true)
                let out = Double(p.pts) / 90_000
                if i > 101, let last { worst = max(worst, last - out) }
                last = out
            }
            XCTAssertLessThan(worst, 0.5, "wrong time of \(wild) s")
        }
    }

    func testTheNextSongWaitsWhileTheKnobIsHeldAtTheEnd() throws {
        let urls = try (0..<2).map { i -> URL in
            let url = scratch.appendingPathComponent("t\(i).flac")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=\(300 + 100 * i):sample_rate=48000:duration=20", "-c:a", "flac", "-y", url.path])
            return url
        }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        let prefs = MusicPreferences.shared, saved = (prefs.gapless, prefs.crossfade)
        prefs.gapless = true; prefs.crossfade = 0
        defer { model.close(); (prefs.gapless, prefs.crossfade) = saved }
        model.open(urls[0], playlist: Playlist.explicit(urls))
        spin(10) { model.isPlaying && model.currentTime > 0.5 }
        model.seek(to: 13)
        spin(8) { model.music.gapless.prepared != nil }
        XCTAssertNotNil(model.music.gapless.prepared, "no next song queued")
        spin(1)
        model.beginScrub()
        for t in stride(from: 15.0, through: 18.8, by: 0.4) { model.scrub(to: t); spin(0.1) }
        spin(4)
        XCTAssertNotEqual(model.music.gapless.prepared?.engine.isPlaying, true, "the next song plays under the drag")
        model.scrub(to: 17); model.endScrub()
        spin(12) { model.url == urls[1] && model.status == .ready }
        XCTAssertEqual(model.url, urls[1])
        XCTAssertLessThan(model.engine?.currentTime ?? 99, 0.8, "the next song started without its beginning")
    }

    /// The same with a crossfade: it does not begin (and take the drag away) while the knob is held, and it still comes after the viewer lets go.
    func testACrossfadeWaitsWhileTheKnobIsHeld() throws {
        let urls = try (0..<2).map { i -> URL in
            let url = scratch.appendingPathComponent("x\(i).flac")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=\(300 + 100 * i):sample_rate=48000:duration=20", "-c:a", "flac", "-y", url.path])
            return url
        }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        let prefs = MusicPreferences.shared, saved = (prefs.gapless, prefs.crossfade)
        prefs.gapless = true; prefs.crossfade = 3
        defer { model.close(); (prefs.gapless, prefs.crossfade) = saved }
        model.open(urls[0], playlist: Playlist.explicit(urls))
        spin(10) { model.isPlaying && model.currentTime > 0.5 }
        model.seek(to: 11)
        spin(8) { model.music.gapless.prepared != nil }
        XCTAssertNotNil(model.music.gapless.prepared, "no next song queued")
        spin(1)
        model.beginScrub()
        for t in stride(from: 14.0, through: 15.8, by: 0.3) { model.scrub(to: t); spin(0.1) }
        spin(2.5)
        XCTAssertEqual(model.url, urls[0], "the next song came on under the drag")
        XCTAssertTrue(model.isScrubbing, "the drag was taken away")
        model.scrub(to: 12); model.endScrub()
        spin(12) { model.url == urls[1] && model.status == .ready }
        XCTAssertEqual(model.url, urls[1])
        XCTAssertEqual(model.music.gapless.lastJoin, "crossfade 3 s")
    }

    /// A big recording made of several parts: when its real length becomes known, the pictures over the timeline go up to that length too.
    func testHoverPicturesReachTheNewLength() throws {
        let part = try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10)
        let url = try E2.fresh(try E1Joined.join("merge5-big.ts", [part, part, part]))
        let gate = DispatchSemaphore(value: 0)
        TimelineMap.beforeRead = { if gate.wait(timeout: .now() + 20) == .success { gate.signal() } }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        defer { gate.signal(); TimelineMap.beforeRead = nil; model.close(); try? FileManager.default.removeItem(at: url) }
        model.open(url, playlist: Playlist.explicit([url]), autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertLessThan(model.duration, 20, "the length is not known yet")
        gate.signal()
        spin(20) { model.duration > 25 }
        XCTAssertGreaterThan(model.duration, 25)
        let pictures = try XCTUnwrap(model.thumbnailProvider)
        XCTAssertEqual(pictures.time(forKey: pictures.key(for: 25)), 25, accuracy: 1)
    }

    /// Sync Subtitles and subtitles from speech listen to the whole recording, not only to its first part.
    func testTheSpeechReaderKnowsTheJoinedLength() throws {
        XCTAssertGreaterThan(try SpeechAudioReader(url: try thrice(), sampleRate: 16_000).duration, 11)
    }

    /// A swipe that reached the end and is then called off: the film goes on from where it was.
    func testACalledOffSwipeAtTheEndPlaysOn() throws {
        let url = try Fixtures.make("merge5-swipe.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 8)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        defer { model.close() }
        model.open(url, playlist: Playlist.explicit([url]))
        spin(10) { model.isPlaying && model.currentTime > 0.5 }
        XCTAssertTrue(model.beginGestureScrub())
        let origin = model.gestureRuntime.scrubOrigin
        model.gestureScrub(by: 7.6 - origin)
        spin(6) { !model.isPlaying }
        XCTAssertFalse(model.isPlaying, "the film reached its end under the swipe")
        model.endGestureScrub(commit: false)
        spin(5) { model.isPlaying && model.currentTime > origin + 0.5 && model.currentTime < 6 }
        XCTAssertTrue(model.isPlaying, "the film stays paused")
        XCTAssertGreaterThan(model.currentTime, origin)
        XCTAssertLessThan(model.currentTime, 6)
    }
}
