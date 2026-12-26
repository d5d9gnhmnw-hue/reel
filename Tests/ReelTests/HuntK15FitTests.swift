import CFFmpeg
import Foundation
import XCTest
@testable import Reel

/// Lane K15, what fits where: 7.1 sound (X1), what Matroska refuses (D7), Deinterlace Automatic of a single job (D8), and two small ones (D9, D10).
final class HuntK15FitTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("k15-fit") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// The level of each channel of a file's sound, in the order they are stored (0 to 1), mixed by nobody.
    private func levels(_ url: URL, channels: Int) throws -> [Double] {
        let raw = scratch.appendingPathComponent("levels-\(UUID().uuidString.prefix(8)).raw")
        try X5.ffmpeg(["-i", url.path, "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "s16le", "-y", raw.path])
        let data = try Data(contentsOf: raw)
        var sums = [Double](repeating: 0, count: channels), count = 0
        data.withUnsafeBytes { bytes in
            let samples = bytes.bindMemory(to: Int16.self)
            count = samples.count / channels
            for n in 0..<count * channels { let v = Double(samples[n]) / 32768; sums[n % channels] += v * v }
        }
        return sums.map { ($0 / Double(max(1, count))).squareRoot() }
    }

    private func surround(_ layout: String, only channel: String, codec: String = "pcm_s16le", _ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=2", "-f", "lavfi", "-i", "sine=440:d=2:r=48000,volume=2,pan=\(layout)|\(channel)=c0", "-map", "0:v", "-map", "1:a",
                       "-c:v", "libx264", "-c:a", codec, "-y", url.path])
        return url
    }

    // MARK: X1

    /// Apple Lossless has no 7.1 with side speakers: that sound was folded into the back ones, and the note said nothing.
    func testSevenOneSoundKeepsEveryChannel() throws {
        for (stored, container, codec) in [("pcm_s16le", OutputContainer.mp4, "flac"), ("flac", .mov, "pcm_s24le")] {
            let source = try surround("7.1", only: "SL", codec: stored, "seven-\(stored).mkv")
            let wanted = try levels(source, channels: 8)
            XCTAssertGreaterThan(wanted[6], 0.05, "the fixture sounds in side left")
            let made = try K15.convert(source, .keepQuality, container, to: scratch.appendingPathComponent("seven.\(container.fileExtension)"))
            XCTAssertEqual(made.failed.map(\.name), [])
            let info = try MediaProbe.probe(made.result.url)
            XCTAssertEqual(info.audioStreams.map(\.codecName), [codec])
            XCTAssertEqual(info.audioStreams.first?.channelLayout, "7.1")
            let got = try levels(made.result.url, channels: 8)
            for n in 0..<8 { XCTAssertEqual(got[n], wanted[n], accuracy: 0.001, "channel \(n) in \(container)") }
            XCTAssertTrue(made.plan.notes.contains { $0.contains(codec == "flac" ? "FLAC" : "uncompressed") }, "\(made.plan.notes)")
            if container == .mov { XCTAssertGreaterThan(made.plan.estimatedBytes, 2_000_000, "uncompressed sound is large, and the disk space is checked with this") }
        }
    }

    /// What Apple Lossless holds stays Apple Lossless, and every channel stays where it was.
    func testSoundAppleLosslessHoldsStaysAppleLossless() throws {
        for (layout, channel, index) in [("stereo", "FR", 1), ("5.1", "LFE", 3)] {
            let source = try surround(layout, only: channel, "\(layout).mkv")
            let made = try K15.convert(source, .keepQuality, .mp4, to: scratch.appendingPathComponent("\(layout).mp4"))
            let info = try MediaProbe.probe(made.result.url)
            XCTAssertEqual(info.audioStreams.map(\.codecName), ["alac"], layout)
            let channels = layout == "stereo" ? 2 : 6
            let wanted = try levels(source, channels: channels), got = try levels(made.result.url, channels: channels)
            XCTAssertGreaterThan(wanted[index], 0.05)
            for n in 0..<channels { XCTAssertEqual(got[n], wanted[n], accuracy: 0.001, "\(layout), channel \(n)") }
        }
        func action(_ layout: String, _ channels: Int, _ container: OutputContainer) -> String? {
            var a = StreamInfo(index: 0, kind: .audio, codecName: "pcm_s16le")
            a.channels = channels; a.channelLayout = layout
            if case .encodeAudio(let e) = ConvertPlanner.audioAction(a, preset: .keepQuality, container: container, stereoOnly: false).0 { return e.encoder }
            return nil
        }
        for (layout, n) in [("mono", 1), ("stereo", 2), ("3.0", 3), ("4.0", 4), ("5.0(side)", 5), ("5.1(side)", 6), ("6.1", 7), ("7.1(wide)", 8)] { XCTAssertEqual(action(layout, n, .mp4), "alac", layout) }
        XCTAssertEqual(action("quad", 4, .mp4), "flac", "four corners are not left, right, center and back")
    }

    func testAudioOnlyAppleLosslessMixesSevenOneAndSaysSo() throws {
        let made = try K15.convert(try surround("7.1", only: "SL", "only.mkv"), .audioALAC, to: scratch.appendingPathComponent("only.m4a"))
        XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.first?.channelLayout, "5.1")
        XCTAssertTrue(made.plan.notes.contains { $0.contains("5.1") && $0.contains("FLAC") }, "\(made.plan.notes)")
        let got = try levels(made.result.url, channels: 6)
        XCTAssertGreaterThan(got[4], 0.03, "side left is heard in the left surround")
        XCTAssertLessThan(got[5], 0.001)
    }

    // MARK: D7

    /// Teletext and a closed-caption track have no place in Matroska: they are left out with the reason, and the picture and sound are copied.
    func testASubtitleMatroskaRefusesIsLeftOut() throws {
        for (name, codec, reason) in [("cc-teletext.ts", "dvb_teletext", "Teletext cannot go in Matroska (MKV)"), ("cc-c608.mov", "eia_608", "Closed Captions cannot go in Matroska (MKV)"),
                                      ("bitmap-xsub.avi", "xsub", "XSUB cannot go in Matroska (MKV)")] {
            let source = X5.fixture(name)
            let made = try K15.convert(source, .keepQuality, .matroska, to: scratch.appendingPathComponent("\(name).mkv"))
            let before = try MediaProbe.probe(source), after = try MediaProbe.probe(made.result.url)
            XCTAssertEqual(after.streams.map(\.codecName), before.streams.map(\.codecName).filter { $0 != codec }, name)
            XCTAssertTrue(made.plan.tracks.contains { $0.action == .drop(reason) }, "\(made.plan.tracks.map(\.action))")
            XCTAssertFalse(made.plan.notes.contains { $0.contains("Matroska (MKV) keeps them") }, "\(made.plan.notes)")
        }
    }

    /// The reason given for MP4 and MOV was untrue: neither of these is made of pictures.
    func testTheReasonForMP4NamesTheKind() {
        XCTAssertEqual(ContainerFit.subtitleFit("dvb_teletext", in: .mp4), .no("Teletext cannot go in MP4"))
        XCTAssertEqual(ContainerFit.subtitleFit("eia_608", in: .mov), .no("Closed Captions cannot go in QuickTime (MOV)"))
        XCTAssertEqual(ContainerFit.subtitleFit("hdmv_pgs_subtitle", in: .mp4), .no("picture-based subtitles cannot go in MP4"))
    }

    /// The sound of a Blu-ray and of a DVD: Matroska takes neither as it is. It becomes FLAC, which keeps every channel.
    func testDiscSoundBecomesFLACInMatroska() throws {
        let bluray = scratch.appendingPathComponent("disc.m2ts"), dvd = scratch.appendingPathComponent("disc.vob")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=440:d=2:r=48000,volume=2,pan=7.1|SR=c0", "-c:a", "pcm_bluray", "-f", "mpegts", "-mpegts_m2ts_mode", "1", "-y", bluray.path])
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=440:d=2:r=48000,volume=2,pan=stereo|FR=c0", "-c:a", "pcm_dvd", "-f", "vob", "-y", dvd.path])
        for (source, channels, index) in [(bluray, 8, 7), (dvd, 2, 1)] {
            let wanted = try levels(source, channels: channels)
            XCTAssertGreaterThan(wanted[index], 0.05)
            for (preset, ext) in [(ConvertPreset.audioCopy, "mka"), (.keepQuality, "mkv")] {
                let made = try K15.convert(source, preset, .matroska, to: scratch.appendingPathComponent("disc.\(ext)"))
                XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.map(\.codecName), ["flac"], "\(source.lastPathComponent) to .\(ext)")
                let got = try levels(made.result.url, channels: channels)
                for n in 0..<channels { XCTAssertEqual(got[n], wanted[n], accuracy: 0.001, "channel \(n)") }
                XCTAssertTrue(made.plan.notes.contains { $0.contains("converted to FLAC") }, "\(made.plan.notes)")
            }
        }
    }

    /// Sound that MOV refuses is converted instead of ending the copy as the file is started.
    func testSoundAMOVRefusesIsConverted() throws {
        for (codec, becomes) in [("flac", "alac"), ("libopus", "aac")] {
            let source = scratch.appendingPathComponent("\(codec).mkv")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=2", "-f", "lavfi", "-i", "sine=d=2:r=48000", "-ac", "2", "-c:v", "libx264", "-c:a", codec, "-y", source.path])
            let made = try K15.convert(source, .keepQuality, .mov, to: scratch.appendingPathComponent("\(codec).mov"))
            XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.map(\.codecName), [becomes])
            XCTAssertEqual(try K15.convert(source, .keepQuality, .mp4, to: scratch.appendingPathComponent("\(codec).mp4")).plan.tracks.map(\.action), [.copy, .copy], "MP4 takes it as before")
        }
    }

    /// The plan and the writer must agree: every codec FFmpeg knows is put into a Matroska file once.
    func testThePlanAgreesWithTheMatroskaWriter() throws {
        let file = scratch.appendingPathComponent("header.mkv").path
        var wronglyRefused: [String] = [], wronglyPlanned: [String] = [], tried = 0
        var descriptor = avcodec_descriptor_next(nil)
        while let d = descriptor {
            defer { descriptor = avcodec_descriptor_next(d) }
            guard [AVMEDIA_TYPE_VIDEO, AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_SUBTITLE].contains(d.pointee.type) else { continue }
            let name = String(cString: d.pointee.name)
            var oc: UnsafeMutablePointer<AVFormatContext>?
            guard avformat_alloc_output_context2(&oc, nil, "matroska", file) >= 0, let oc else { return XCTFail("no writer") }
            defer { if oc.pointee.pb != nil { avio_closep(&oc.pointee.pb) }; avformat_free_context(oc) }
            let stream = try XCTUnwrap(avformat_new_stream(oc, nil)), par = stream.pointee.codecpar!
            par.pointee.codec_type = d.pointee.type
            par.pointee.codec_id = d.pointee.id
            par.pointee.width = 64; par.pointee.height = 64
            par.pointee.sample_rate = 48000; par.pointee.bits_per_coded_sample = 16; par.pointee.block_align = 4
            if d.pointee.type == AVMEDIA_TYPE_AUDIO { av_channel_layout_default(&par.pointee.ch_layout, 2) }
            stream.pointee.time_base = AVRational(num: 1, den: 1000)
            XCTAssertGreaterThanOrEqual(avio_open(&oc.pointee.pb, file, AVIO_FLAG_WRITE), 0)
            let written = avformat_write_header(oc, nil) >= 0
            tried += 1
            let fits: Bool
            switch d.pointee.type {
            case AVMEDIA_TYPE_VIDEO: fits = ContainerFit.videoFits(name, in: .matroska)
            case AVMEDIA_TYPE_AUDIO: fits = ContainerFit.audioFits(name, in: .matroska)
            default: fits = ContainerFit.subtitleFit(name, in: .matroska) == .copy
            }
            if written, !fits, name != "mov_text", name != "text" { wronglyRefused.append(name) }
            if !written, fits { wronglyPlanned.append(name) }
        }
        XCTAssertGreaterThan(tried, 300)
        XCTAssertEqual(wronglyRefused, [], "the writer takes these, the plan does not")
        // These are refused here only because the empty track has no setup data (or pixel format) to go with them.
        XCTAssertEqual(Set(wronglyPlanned).subtracting(Self.needSetupData), [], "the plan copies these, the writer refuses")
    }
    static let needSetupData: Set<String> = ["h264", "hevc", "vvc", "theora", "vorbis", "flac", "aac", "adpcm_ms", "adpcm_ima_wav", "arib_caption", "alac", "rawvideo"]

    /// A live program cannot be recorded again: a subtitle must not stop it.
    func testARecordingAsMatroskaLeavesOutTeletext() throws {
        for name in ["cc-teletext.ts", "cc-c608.mov"] {
            let recorder = LiveRecorder(source: X5.fixture(name), folder: scratch, baseName: "rec-\(name)", container: "mkv")
            recorder.start()
            let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 40) ?? recorder.stop(timeout: 10), "the recorder hangs")
            let summary = try result.get()
            let before = try MediaProbe.probe(X5.fixture(name)), after = try MediaProbe.probe(summary.url)
            XCTAssertEqual(after.streams.map(\.codecName), before.streams.filter { $0.kind != .subtitle }.map(\.codecName), name)
            XCTAssertEqual(after.duration, before.duration - (name == "cc-teletext.ts" ? 0.54 : 0), accuracy: 0.2, "\(name) (its teletext begins half a second before the rest)")
        }
    }

    // MARK: D8

    /// The job of the Convert sheet is told to look only at what the sheet found; when that was forgotten, the combing was encoded for good.
    @MainActor
    func testASingleJobLooksForInterlacingItself() async throws {
        struct Stop: Error {}
        let copy = scratch.appendingPathComponent("interlaced.mkv")
        try FileManager.default.copyItem(at: X5.fixture("interlaced-h264-1080i.mkv"), to: copy)
        let model = ConvertSheetModel(mode: .convert, source: copy)
        model.preset = .appleH264
        await model.probe()
        XCTAssertEqual(model.currentPlan?.videoEncode?.deinterlace, true)
        // The same as 64 other files since: the verdict is kept under the file's date.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5000)], ofItemAtPath: copy.path)
        let queue = ConversionQueue()
        queue.runner = { _, _ in throw Stop() }
        var request = model.request(destination: scratch.appendingPathComponent("out.mp4"))
        request.source = URL(fileURLWithPath: copy.path)   // (a URL remembers the date it was asked for before)
        XCTAssertNil(InterlaceDetector.cachedVerdict(video: try XCTUnwrap(model.info?.primaryVideo), url: request.source), "it is forgotten")
        let job = queue.enqueue(request)
        let end = Date().addingTimeInterval(20)
        while !job.state.isFinal || job.plan == nil, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(job.plan?.videoEncode?.deinterlace, true)
    }

    /// Two titles of one disc have the same path; each keeps its own verdict.
    func testTheVerdictOfADiscTitleIsItsOwn() throws {
        let copy = scratch.appendingPathComponent("title.mkv")
        try FileManager.default.copyItem(at: X5.fixture("interlaced-h264-1080i.mkv"), to: copy)
        let info = try MediaProbe.probe(copy), video = try XCTUnwrap(info.primaryVideo)
        let third = try XCTUnwrap(URL(string: copy.absoluteString + "#title=3")), second = try XCTUnwrap(URL(string: copy.absoluteString + "#title=2"))
        XCTAssertNotNil(InterlaceDetector.detect(video: video, url: third))
        XCTAssertNotNil(InterlaceDetector.cachedVerdict(video: video, url: third))
        XCTAssertNil(InterlaceDetector.cachedVerdict(video: video, url: second))
        XCTAssertNotNil(KeyPictureGap.measure(url: third, info: info))
        XCTAssertNotNil(KeyPictureGap.cached(third, info: info))
        XCTAssertNil(KeyPictureGap.cached(second, info: info))
    }

    // MARK: D9, D10

    func testASoundPresetWithAFixedRateHasNoQualitySlider() {
        var a = StreamInfo(index: 0, kind: .audio, codecName: "flac")
        a.channels = 2; a.sampleRate = 48000
        let info = MediaInfo(url: URL(fileURLWithPath: "/tmp/a.flac"), container: "flac", containerLongName: "FLAC", duration: 60, bitRate: 0, title: nil, streams: [a], chapters: [])
        for preset in ConvertPreset.allCases where preset.isAudioOnly {
            let rates = [0.1, 0.9].map { quality -> Int64 in
                var request = ConvertRequest(source: URL(fileURLWithPath: "/tmp/a.flac"), destination: URL(fileURLWithPath: "/tmp/b"), preset: preset)
                request.quality = quality
                return ConvertPlanner.plan(info: info, request: request).estimatedBytes
            }
            XCTAssertEqual(rates[0], rates[1], "\(preset)")
            XCTAssertFalse(preset.usesQualitySlider, "\(preset)")
        }
        for preset in [ConvertPreset.appleHEVC, .appleH264, .smaller1080, .smaller720] { XCTAssertTrue(preset.usesQualitySlider) }
    }

    func testAPictureStageErrorHasWords() {
        for error in [ColorStage.StageError.noBuffer, .noContext, .renderFailed] {
            XCTAssertFalse(error.localizedDescription.contains("StageError"), error.localizedDescription)
        }
    }
}
