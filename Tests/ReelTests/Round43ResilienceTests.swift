import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Round 43 (lane G, "H6"): resilience and hardware. Damaged files play on, a file with nothing in it says so in one sentence,
/// an AVI with a damaged index is repaired by leaving the index out, a hardware decoder is not given frame threads, and the corpus
/// and hardware reports judge what they print.
@MainActor
final class Round43ResilienceTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func write(_ data: Data, _ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    // MARK: Damage tolerance

    func testToleranceSkipsDamageUntilTheRunIsHopeless() {
        var damage = DamageTolerance()
        for _ in 0..<(DamageTolerance.consecutiveLimit - 1) { XCTAssertEqual(damage.failure(REEL_AVERROR_INVALIDDATA), .skip) }
        damage.success()
        for _ in 0..<(DamageTolerance.consecutiveLimit - 1) { XCTAssertEqual(damage.failure(REEL_AVERROR_INVALIDDATA), .skip, "a good frame in between starts the count again") }
        XCTAssertEqual(damage.failure(REEL_AVERROR_INVALIDDATA), .fatal, "400 failures in a row with nothing decodable is the end")
        XCTAssertEqual(damage.skipped, 2 * (DamageTolerance.consecutiveLimit - 1) + 1)
    }

    func testOutOfMemoryIsNeverSkipped() {
        var damage = DamageTolerance()
        XCTAssertEqual(damage.failure(DamageTolerance.outOfMemory), .fatal)
    }

    func testDamageSummaryIsPlainAndOnlyAppearsWhenSomethingWasDropped() {
        let counter = DamageCounter()
        XCTAssertNil(counter.summary)
        counter.addVideo(); counter.addAudio(2); counter.addRead()
        XCTAssertEqual(counter.summary, "1 damaged picture, 2 damaged sound packets, 1 unreadable stretch skipped")
        counter.setNote("The AVI index is damaged; playing without it")
        XCTAssertTrue(try XCTUnwrap(counter.summary).hasPrefix("The AVI index is damaged"))
    }

    /// Reproduced before the fix with the corpus (report1: "Audio decoding failed: Invalid data found when processing input" ended
    /// damaged-ts-dropped-packets.ts at 0.3 s). A transport stream with about 1 packet in 60 gone plays on.
    func testTransportStreamWithLostPacketsPlaysOnInsteadOfFailing() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let clean = try Fixtures.make("r43-clean.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-f", "mpegts"], seconds: 8)
        let data = try Data(contentsOf: clean)
        var kept = Data()
        var index = 0
        var offset = 0
        while offset + 188 <= data.count {
            if index < 60 || index % 60 != 0 { kept.append(data.subdata(in: offset..<offset + 188)) }
            index += 1
            offset += 188
        }
        let damaged = try write(kept, "r43-lost-packets.ts")
        let events = Events()
        let engine = try HybridEngine(url: damaged, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(8) { events.failure != nil || (engine.currentTime > 5 && engine.diagnostics.videoFrames > 10) }
        XCTAssertNil(events.failure, "damage must not end playback: \(String(describing: events.failure))")
        XCTAssertGreaterThan(engine.currentTime, 3, "the clock must keep moving past the damage")
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 10, "pictures must come back (2 in 6 s before the hardware decoder was rebuilt or replaced)")
        XCTAssertGreaterThan(engine.diagnostics.audioBuffers, 20)
        XCTAssertNotNil(engine.statistics().damageSkipped, "the statistics say what was dropped")
        engine.shutdown()
    }

    func testTransportStreamWithRandomByteDamagePlaysOn() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let clean = try Fixtures.make("r43-clean.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-f", "mpegts"], seconds: 8)
        var data = try Data(contentsOf: clean)
        var seeded = SplitMix(seed: 4201)
        for _ in 0..<120 {
            let i = Int(seeded.next() % UInt64(data.count * 6 / 10)) + data.count / 5
            data[i] = UInt8(truncatingIfNeeded: seeded.next())
        }
        let damaged = try write(data, "r43-flipped.ts")
        let events = Events()
        let engine = try HybridEngine(url: damaged, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(6) { events.failure != nil || engine.currentTime > 4 }
        XCTAssertNil(events.failure)
        XCTAssertGreaterThan(engine.currentTime, 3)
        engine.shutdown()
    }

    // MARK: Nothing playable

    func testAHeaderOnlyMP4FailsWithOnePlainSentence() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let full = try Fixtures.make("r43-faststart.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart"], seconds: 8)
        let data = try Data(contentsOf: full)
        // Cut inside the first bytes of the media: the headers (and so the duration) are there, no picture or sound is.
        let mdat = try XCTUnwrap(data.range(of: Data("mdat".utf8))).lowerBound
        let cut = try write(data.prefix(mdat + 12), "r43-header-only.mp4")
        let events = Events()
        let engine = try HybridEngine(url: cut, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(6) { events.failure != nil }
        let failure = try XCTUnwrap(events.failure, "a file with no media in it must say so, not sit there ready")
        let sentence = FailureWording.plain(for: failure.localizedDescription, fileExists: true)
        XCTAssertEqual(sentence, ResilienceWording.nothingToPlay)
        XCTAssertTrue(CorpusReport.isPlainSentence(sentence))
        engine.shutdown()
    }

    func testSeekingPastTheEndOfACutShortFileIsNotAFailure() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let full = try Fixtures.make("r43-cut-mkv.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 8)
        let data = try Data(contentsOf: full)
        let url = try write(data.prefix(data.count / 2), "r43-cut-half.mkv")
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(4) { engine.diagnostics.videoFrames > 0 }
        engine.seek(to: 7)
        engine.play()
        spin(2)
        XCTAssertNil(events.failure, "playing something first, a seek beyond the cut is just the end")
        engine.shutdown()
    }

    // MARK: AVI index

    private func makeAVI(_ name: String) throws -> URL {
        try Fixtures.make(name, ["-c:v", "mpeg4", "-g", "30", "-c:a", "libmp3lame", "-f", "avi"], seconds: 6)
    }

    func testAnAVIWithAGoodIndexIsTrusted() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try makeAVI("r43-good.avi")
        let verdict = AVIIndexCheck.check(url)
        XCTAssertNil(verdict.cutAt)
        XCTAssertGreaterThan(verdict.checked, 10)
        XCTAssertEqual(verdict.mismatched, 0)
    }

    func testOtherContainersAreNotAVIs() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let mkv = try Fixtures.make("r43-plain.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], seconds: 2)
        XCTAssertEqual(AVIIndexCheck.check(mkv), AVIIndexCheck.Verdict())
        XCTAssertEqual(AVIIndexCheck.check(URL(fileURLWithPath: "/nonexistent/none.avi")), AVIIndexCheck.Verdict())
    }

    /// Reproduced before the fix with the corpus: damaged-avi-garbage-index.avi showed 5 pictures in 3 seconds and no sound.
    func testAnAVIWithADamagedIndexPlaysWithoutIt() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var data = try Data(contentsOf: try makeAVI("r43-source.avi"))
        let idx = try XCTUnwrap(data.range(of: Data("idx1".utf8), options: .backwards)).lowerBound
        var seeded = SplitMix(seed: 4202)
        for i in (idx + 8)..<min(data.count, idx + 8 + 16 * 40) { data[i] = UInt8(truncatingIfNeeded: seeded.next()) }
        let url = try write(data, "r43-bad-index.avi")
        let verdict = AVIIndexCheck.check(url)
        XCTAssertEqual(verdict.cutAt, Int64(idx), "the table starts at the idx1 header and must be cut off there")
        XCTAssertGreaterThan(verdict.mismatched, 0)

        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(5) { engine.currentTime > 3 }
        XCTAssertNil(events.failure)
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 60, "pictures must keep coming (5 in 3 s before the repair)")
        XCTAssertGreaterThan(engine.diagnostics.audioBuffers, 20, "and so must the sound")
        XCTAssertNotNil(engine.statistics().damageSkipped, "the statistics say the index was left out")
        engine.shutdown()
    }

    func testAnAVIWithZeroedIndexAndOneCutOffAreTreatedAsNoIndex() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var data = try Data(contentsOf: try makeAVI("r43-source.avi"))
        let idx = try XCTUnwrap(data.range(of: Data("idx1".utf8), options: .backwards)).lowerBound
        let truncated = try write(data.prefix(idx), "r43-no-index.avi")
        XCTAssertNil(AVIIndexCheck.check(truncated).cutAt, "no index at all is libavformat's own business")
        for i in (idx + 8)..<data.count { data[i] = 0 }
        let zeroed = try write(data, "r43-zeroed-index.avi")
        XCTAssertNotNil(AVIIndexCheck.check(zeroed).cutAt)
        for url in [truncated, zeroed] {
            let events = Events()
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.delegate = events
            engine.load()
            engine.play()
            spin(5) { engine.currentTime > 2 }
            XCTAssertNil(events.failure, url.lastPathComponent)
            XCTAssertGreaterThan(engine.currentTime, 1.5, url.lastPathComponent)
            engine.shutdown()
        }
    }

    // MARK: Hardware decoding start

    /// Reproduced before the fix: with frame threading (18 threads on this Mac) a 1 fps video showed no picture for 5+ seconds.
    func testALowFrameRateHardwareDecodedVideoShowsItsFirstPicturesAtOnce() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("r43-1fps.mkv", ["-vf", "fps=1", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 8)
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions(hardwareDecoding: true))
        engine.delegate = events
        engine.load()
        engine.play()
        spin(3) { engine.diagnostics.videoFrames >= 2 && engine.currentTime > 1.2 }
        XCTAssertGreaterThanOrEqual(engine.diagnostics.videoFrames, 2, "two pictures within three seconds of pressing play")
        XCTAssertGreaterThan(engine.currentTime, 1.0)
        XCTAssertNil(events.failure)
        engine.shutdown()
    }

    func testLowFrameRateHardwareDecodersRunOnOneThreadAndOthersKeepTheirThreads() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("r43-threads.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.primaryVideo).index
        let hardware = try VideoDecoder(parameters: demuxer.codecParameters(index), timeBase: demuxer.timeBase(index), frameRate: 1, startOffsetSeconds: 0, hardware: true)
        let normal = try VideoDecoder(parameters: demuxer.codecParameters(index), timeBase: demuxer.timeBase(index), frameRate: 30, startOffsetSeconds: 0, hardware: true)
        let software = try VideoDecoder(parameters: demuxer.codecParameters(index), timeBase: demuxer.timeBase(index), frameRate: 30, startOffsetSeconds: 0, hardware: false)
        XCTAssertEqual(hardware.threadCount, 1, "frame threads would hold back as many pictures as there are threads")
        XCTAssertGreaterThan(software.threadCount, 1)
        XCTAssertGreaterThan(normal.threadCount, 1, "a normal frame rate keeps its threads (the hardware decoder fed from several threads)")
    }

    // MARK: A growing file

    func testAFileThatIsStillBeingWrittenOpensAndPlaysWhatIsThere() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let full = try Fixtures.make("r43-grow-source.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-f", "mpegts"], seconds: 10)
        let data = try Data(contentsOf: full)
        let growing = Fixtures.dir.appendingPathComponent("r43-growing.ts")
        try data.prefix(data.count / 3 / 188 * 188).write(to: growing)
        let remaining = data.suffix(from: data.count / 3 / 188 * 188)
        let handle = try FileHandle(forWritingTo: growing)
        try handle.seekToEnd()
        let queue = DispatchQueue(label: "r43.writer")
        let chunk = max(188, remaining.count / 8 / 188 * 188)
        queue.async {
            var offset = remaining.startIndex
            while offset < remaining.endIndex {
                let end = min(remaining.endIndex, offset + chunk)
                try? handle.write(contentsOf: remaining[offset..<end])
                offset = end
                Thread.sleep(forTimeInterval: 0.25)
            }
            try? handle.close()
        }
        let events = Events()
        let engine = try HybridEngine(url: growing, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(5) { engine.currentTime > 2 }
        XCTAssertNil(events.failure)
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 30)
        engine.seek(to: 1)
        spin(1.5) { engine.currentTime > 1.5 }
        XCTAssertNil(events.failure)
        engine.shutdown()
        queue.sync {}
    }


    // MARK: Edges

    /// A ten-thousand-entry playlist: building it, shuffling, stepping through it, removing a thousand entries and inserting two
    /// thousand all finish in a fraction of a second and the whole thing stays small.
    func testATenThousandEntryPlaylistIsQuick() {
        let urls = (0..<10_000).map { URL(fileURLWithPath: "/tmp/reel-r43/clip-\($0).mkv") }
        let started = Date()
        var list = Playlist.explicit(urls)
        XCTAssertEqual(list.count, 10_000)
        var seeded = SplitMix(seed: 4203)
        list.setShuffle(true, using: &seeded)
        for _ in 0..<2_000 { _ = list.advance(using: &seeded) }
        list.setShuffle(false)
        _ = list.insert((0..<2_000).map { URL(fileURLWithPath: "/tmp/reel-r43/added-\($0).mkv") }, at: 5_000)
        _ = list.remove(Set(urls.prefix(1_000)))
        list.jump(to: urls[9_999])
        XCTAssertEqual(list.count, 11_000)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3.0, "10,000 entries took \(elapsed) s")
        XCTAssertLessThan(MemoryLayout<URL>.size * list.count, 10_000_000)
    }

    // MARK: Words and reports

    func testTheFailureCardKnowsTheNewSentences() {
        XCTAssertEqual(FailureWording.plain(for: "This file has no picture or sound that can be played. It may be cut short or damaged.", fileExists: true), ResilienceWording.nothingToPlay)
        XCTAssertEqual(FailureWording.plain(for: "Reading stopped: Input/output error", fileExists: true), ResilienceWording.driveGone)
        XCTAssertEqual(FailureWording.plain(for: ResilienceWording.driveGone, fileExists: true), ResilienceWording.driveGone)
        for sentence in [ResilienceWording.nothingToPlay, ResilienceWording.driveGone] { XCTAssertTrue(CorpusReport.isPlainSentence(sentence)) }
        XCTAssertTrue(ResilienceWording.isDriveGone(code: -5))
        XCTAssertFalse(ResilienceWording.isDriveGone(code: REEL_AVERROR_INVALIDDATA))
    }

    func testTheCorpusReportJudgesWhatItPrints() {
        let good = "CORPUS open=ready engine=extended dur=8.0 openms=150 cpu=4 ended=no frames=280 mem=40 pausedcpu=0.5 played=3.0 seeks=4/4 wanted=3.0 blank=no msg=\"\""
        XCTAssertTrue(CorpusReport.judge(name: "a", line: good).passed)
        XCTAssertEqual(CorpusReport.judge(name: "a", line: good).verdict, "plays")
        let stuck = good.replacingOccurrences(of: "played=3.0", with: "played=0.0")
        XCTAssertFalse(CorpusReport.judge(name: "b", line: stuck).passed, "a clock that does not move is a problem")
        let seeks = good.replacingOccurrences(of: "seeks=4/4", with: "seeks=2/4")
        XCTAssertFalse(CorpusReport.judge(name: "c", line: seeks).passed, "seeks that never land are a hang")
        let busy = good.replacingOccurrences(of: "pausedcpu=0.5", with: "pausedcpu=80")
        XCTAssertFalse(CorpusReport.judge(name: "d", line: busy).passed, "a core spinning while paused")
        let blank = good.replacingOccurrences(of: "frames=280", with: "frames=0").replacingOccurrences(of: "blank=no", with: "blank=yes")
        XCTAssertFalse(CorpusReport.judge(name: "e", line: blank).passed)
        let nativeBlank = blank.replacingOccurrences(of: "engine=extended", with: "engine=native")
        XCTAssertTrue(CorpusReport.judge(name: "f", line: nativeBlank).passed, "the system player does not count frames")
        let refusedPlain = "CORPUS open=failed engine=- dur=0.0 openms=90 msg=\"Cannot Open\""
        XCTAssertTrue(CorpusReport.judge(name: "g", line: refusedPlain).passed, "the card turns this into a plain sentence")
        XCTAssertEqual(CorpusReport.judge(name: "g", line: refusedPlain).verdict, "refused")
        XCTAssertFalse(CorpusReport.isPlainSentence("Video decoding failed (-1094995529): Invalid data"))
        XCTAssertFalse(CorpusReport.isPlainSentence(""))
        XCTAssertTrue(CorpusReport.isPlainSentence("Reel does not recognize this file as a video or audio file."))
    }

    func testTheHardwareSampleMatrixCoversTheCodecsReelOpens() {
        let ids = HardwareReport.samples.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for needed in ["h264-8-420", "h264-10-420", "hevc-10-420", "hevc-12-444", "av1-8", "av1-10", "vp9-p0", "vp9-p2", "vp8", "mpeg2", "mpeg4-asp",
                       "prores-proxy", "prores-4444xq", "dnxhr-hq", "mjpeg", "ffv1", "vc1", "theora"] {
            XCTAssertTrue(ids.contains(needed), needed)
        }
        XCTAssertNotNil(HardwareReport.samples.first { $0.id == "vc1" }?.cannotMake, "a codec that cannot be generated says why instead of being skipped silently")
    }

    func testTheHardwareReportParsesAndPrintsARow() {
        let line = "HARDWARE cpu=3 dropped=0 engine=extended fps=24.1 gpu=\"12% (idle 10%)\" label= late=0 output=\"yuv420p → 420v\" path=\"VideoToolbox (hardware)\" probe=hardware realtime=yes verdict=measured zerocopy=yes"
        let fields = HardwareReport.parse(line)
        XCTAssertEqual(fields["path"], "VideoToolbox (hardware)")
        XCTAssertEqual(fields["gpu"], "12% (idle 10%)")
        XCTAssertEqual(fields["output"], "yuv420p → 420v")
        let row = HardwareReport.tableLine(HardwareReport.Row(sample: HardwareReport.samples[0], height: 1080, fields: fields, forced: false))
        XCTAssertTrue(row.contains("| VideoToolbox (hardware) | yes | hardware | 3% |"), row)
        let missing = HardwareReport.tableLine(HardwareReport.Row(sample: HardwareReport.samples.last!, height: 2160, fields: ["verdict": "no sample: nothing"], forced: false))
        XCTAssertTrue(missing.contains("no sample: nothing"))
    }

    func testTheSystemProbeConfirmsTheMediaEngineDecodesHEVC() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("r43-probe.mp4", ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-tag:v", "hvc1", "-c:a", "aac"], seconds: 1)
        let answer = await VideoToolboxProbe.hardwareDecode(of: url)
        try reelSkipUnless(answer.hasPrefix("hardware") || answer.hasPrefix("no hardware"), "unexpected probe answer: \(answer)")
        // This Mac (and any Apple silicon Mac) has an HEVC hardware decoder; an answer of "no hardware decoder" would be a Mac without one.
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { XCTAssertTrue(answer.hasPrefix("hardware"), answer) }
    }
}

/// A small seeded generator so the damage in the tests is the same on every run.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
