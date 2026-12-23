import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// The other readers of a joined recording (finding 6 of the check of lane E1) use the player's times.
final class HuntE2ReaderTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        folder = Fixtures.dir.appendingPathComponent("e2-readers-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { TimelineMap.beforeRead = nil; try? FileManager.default.removeItem(at: folder) }

    private func clip(_ source: URL, from: Double?, to: Double?, preset: ConvertPreset = .keepQuality) throws -> (url: URL, checks: [ConvertVerify.Check]) {
        var request = ConvertRequest(source: source, destination: folder.appendingPathComponent("\(UUID().uuidString.prefix(6)).mp4"), preset: preset)
        request.container = .mp4
        request.from = from; request.to = to; request.isClip = from != nil || to != nil
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return (result.url, ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds))
    }

    private func pictures(_ url: URL) throws -> (count: Int, first: Double, last: Double) {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        while times.count < 10_000, case .packet(let p) = demuxer.readPacket() {
            if p.streamIndex == video, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(video)) { times.append(t) }
        }
        return (times.count, times.min() ?? 0, times.max() ?? 0)
    }

    /// Clips cut where the player says: in the second part of a joined recording, at the joined time.
    func testAClipOfTheSecondPartIsCutAtTheShownTimes() throws {
        for url in [try E1Joined.forward(), try E1Joined.backward()] {
            for preset in [ConvertPreset.keepQuality, .appleH264] {
                let made = try clip(url, from: 5, to: 7, preset: preset)
                let found = try pictures(made.url)
                let name = "\(url.lastPathComponent) \(preset.rawValue)"
                // A copy starts at the key picture before (one a second here), so it is between 2 and 3 s long.
                XCTAssertGreaterThanOrEqual(found.count, 55, name)
                XCTAssertLessThanOrEqual(found.count, 95, name)
                XCTAssertLessThan(found.last - found.first, 3.2, name)
                XCTAssertEqual(made.checks.filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [], name)
            }
        }
    }

    /// The whole of a joined recording converted: its length is the two parts together, and the check after it agrees.
    func testConvertingAWholeJoinedRecordingPassesItsChecks() throws {
        for url in [try E1Joined.forward(), try E1Joined.backward()] {
            let made = try clip(url, from: nil, to: nil)
            let found = try pictures(made.url)
            XCTAssertEqual(found.count, 240, accuracy: 4, url.lastPathComponent)
            XCTAssertLessThan(found.last - found.first, 8.5, url.lastPathComponent)
            XCTAssertEqual(made.checks.filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [], url.lastPathComponent)
        }
    }

    func testGeneratedSubtitlesHearTheJoinedTimeline() throws {
        let reader = try SpeechAudioReader(url: try E1Joined.forward(), sampleRate: 16000)
        try reader.begin(at: 0)
        var starts: [Double] = []
        while let chunk = reader.next() { starts.append(chunk.start) }
        XCTAssertFalse(starts.isEmpty)
        XCTAssertEqual(starts.first ?? 9, 0, accuracy: 0.3)
        XCTAssertLessThan(starts.max() ?? 999, 8.5, "\(starts)")
    }

    func testAGIFOfTheSecondPartIsMadeFromThosePictures() throws {
        var options = GifExporter.Options()
        options.start = 5; options.end = 7; options.width = 160; options.frameRate = 10
        let result = try GifExporter(source: try E1Joined.forward(), destination: folder.appendingPathComponent("a.gif"), options: options).run()
        XCTAssertEqual(result.frames, 20, accuracy: 1)
    }

    /// The DVB fixture twice over, the second with a clock 500 s later: its two pictures are at 0 and 2 s of each part.
    private func joinedDVB() throws -> (url: URL, part: Double) {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/bitmap-dvbsub.ts")
        let later = try Fixtures.transcode(source, to: "e2-dvb-later.ts", ["-map", "0", "-c", "copy", "-output_ts_offset", "500"])
        let url = try E1Joined.join("e2-dvb-joined.ts", [source, later])
        let one = try Demuxer(url: source)
        one.joinTimeline(readingThrough: true)
        let whole = try Demuxer(url: url)
        whole.joinTimeline(readingThrough: true)
        return (url, (whole.joinedDuration ?? 0) / 2)
    }

    private func dvbStream(_ url: URL) throws -> Int { try XCTUnwrap(try Demuxer(url: url).info.subtitleStreams.first?.index) }

    /// Teletext is text, and Translate, Sync and the second subtitle read it through this.
    func testEmbeddedSubtitlesOfAJoinedRecordingAreOnTheShownTimes() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cc-teletext-pages.ts")
        // Both parts written by the same muxer, as two recordings of one channel are.
        let first = try Fixtures.transcode(source, to: "e2-ttx-first.ts", ["-map", "0", "-c", "copy"])
        let later = try Fixtures.transcode(source, to: "e2-ttx-later.ts", ["-map", "0", "-c", "copy", "-output_ts_offset", "500"])
        let url = try E1Joined.join("e2-ttx-joined.ts", [first, later])
        let one = try SubtitleFile.loadEmbedded(of: first, streamIndex: try dvbStream(first)).filter { !$0.isClear }
        let cues = try SubtitleFile.loadEmbedded(of: url, streamIndex: try dvbStream(url)).filter { !$0.isClear }
        let joined = try Demuxer(url: url)
        joined.joinTimeline(readingThrough: true)
        let length = try XCTUnwrap(joined.joinedDuration)
        XCTAssertEqual(cues.count, one.count * 2, accuracy: 1)
        XCTAssertLessThan(cues.map(\.start).max() ?? 999, length, "\(cues.map(\.start)) of \(length)")
    }

    func testSubtitlesBurnedIntoAJoinedRecordingAreOnTheShownTimes() throws {
        let joined = try joinedDVB()
        let burner = try SubtitleBurner.load(url: joined.url, streamIndex: try dvbStream(joined.url), style: ConvertSubtitleStyle(), interrupt: IOInterruptToken())
        let offset = try Demuxer(url: joined.url).startOffsetSeconds
        XCTAssertNotNil(burner.overlay(at: offset + joined.part + 0.5, size: CGSize(width: 720, height: 576)), "nothing drawn in the second part")
    }

    /// Captions: the sidecar that Export Captions writes, and the clip's check for which channels a stretch carries.
    func testCaptionsOfAJoinedRecordingAreOnTheShownTimes() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
        let captions = fixtures.appendingPathComponent("cc-h264.ts")
        let later = try Fixtures.transcode(captions, to: "e2-cc-later.ts", ["-map", "0", "-c", "copy", "-output_ts_offset", "500"])
        let url = try E1Joined.join("e2-cc-joined.ts", [captions, later])
        let one = try CaptionReader.read(url: captions, field: 0).cues
        let both = try CaptionReader.read(url: url, field: 0).cues
        let joined = try Demuxer(url: url)
        joined.joinTimeline(readingThrough: true)
        let length = try XCTUnwrap(joined.joinedDuration)
        XCTAssertEqual(both.count, one.count * 2, accuracy: 1)
        XCTAssertLessThan(both.map(\.start).max() ?? 999, length, "\(both.map(\.start))")

        let plain = fixtures.appendingPathComponent("cc-none.ts")
        let first = try Fixtures.transcode(plain, to: "e2-none.ts", ["-map", "0", "-c", "copy", "-output_ts_offset", "0"])
        let mixed = try E1Joined.join("e2-cc-mixed.ts", [first, later])
        let probe = try Demuxer(url: mixed)
        probe.joinTimeline(readingThrough: true)
        let part = try XCTUnwrap(probe.timeline?.all.last?.start)
        XCTAssertFalse(CaptionDetector.scan(url: mixed, from: part + 0.5)?.channels.isEmpty ?? true, "no captions found in the second part")
    }

    /// A stream started at a time the player showed.
    func testAStreamStartsAtTheShownTime() throws {
        let url = try E1Joined.forward()
        let store = StreamStore()
        let producer = FileStreamProducer(url: url, plan: StreamPlan.make(info: try Demuxer(url: url).info), store: store, startAt: 6, paced: false)
        producer.start(); defer { producer.stop() }
        XCTAssertTrue(producer.waitUntilFinished(timeout: 60))
        XCTAssertNil(producer.stats.failure)
        // From the key picture at 6 s to the end at 8 s.
        XCTAssertGreaterThan(producer.stats.producedSeconds, 1.5)
        XCTAssertLessThan(producer.stats.producedSeconds, 3)
    }
}
