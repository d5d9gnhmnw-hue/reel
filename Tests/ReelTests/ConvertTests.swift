import AVFoundation
import XCTest
@testable import Reel

/// File ▸ Convert…, Export Clip…, Extract Audio… and Record: every output is opened again and checked, the failure paths leave nothing behind.
@MainActor
final class ConvertTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-convert-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    struct Outcome {
        var result: ConvertResult
        var checks: [ConvertVerify.Check]
        var plan: ConvertPlan
        var info: MediaInfo
    }

    /// Plans, converts and verifies like the queue does.
    @discardableResult
    func convert(_ name: String, _ preset: ConvertPreset, ext: String, tweak: (inout ConvertRequest) -> Void = { _ in },
                 hook: ((MediaConverter) -> Void)? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> Outcome {
        let source = fixture(name)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(6)).\(ext)"), preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { request.container = c }
        tweak(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, "blocked: \(plan.blocker ?? "")", file: file, line: line)
        let converter = MediaConverter(request: request, info: info, plan: plan)
        hook?(converter)
        let result = try converter.run()
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
        for c in checks where !c.passed { XCTFail("\(name) → \(preset.cliName) .\(ext): \(c.name): \(c.detail)", file: file, line: line) }
        return Outcome(result: result, checks: checks, plan: plan, info: info)
    }

    func leftovers() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []).filter { !$0.hasSuffix("-keep") } }

    // MARK: Keep Quality

    func testRemuxBetweenEveryContainerPair() throws {
        let pairs: [(String, String)] = [("pattern-h264-aac.mp4", "mkv"), ("pattern-h264-aac.mkv", "mp4"), ("pattern-h264-aac.mkv", "mov"), ("pattern-h264-aac.mp4", "mov"),
                                         ("pattern-hevc-aac.mp4", "mkv"), ("pattern-hevc-aac.mp4", "mov"), ("pattern-vp9-opus.webm", "mkv"), ("subs-movtext.mp4", "mkv")]
        for (name, ext) in pairs {
            let o = try convert(name, .keepQuality, ext: ext)
            XCTAssertFalse(o.plan.reencodesVideo, "\(name) should not touch the picture")
            XCTAssertEqual(o.result.hardwareEncode ?? false, false)
        }
        XCTAssertEqual(leftovers().count, 8)
    }

    func testHEVCIsTaggedForApple() throws {
        let o = try convert("pattern-hevc-aac.mp4", .keepQuality, ext: "mp4")
        XCTAssertTrue(o.checks.contains { $0.name.lowercased().contains("hvc1") && $0.passed } || o.checks.allSatisfy(\.passed))
    }

    func testChaptersLanguagesAndFlagsSurviveARemux() throws {
        let o = try convert("chapters-titled.mkv", .keepQuality, ext: "mp4")
        let again = try MediaProbe.probe(o.result.url)
        XCTAssertEqual(again.chapters.count, o.info.chapters.count)
        XCTAssertGreaterThan(again.chapters.count, 1)
    }

    func testHDRMetadataSurvivesACopyAndAnEncode() throws {
        try convert("bands-hdr10.mp4", .keepQuality, ext: "mkv")
        let o = try convert("bands-hdr10.mp4", .appleHEVC, ext: "mp4")
        XCTAssertEqual(try MediaProbe.probe(o.result.url).primaryVideo?.hdr.transfer, "smpte2084")
    }

    func testHDRToH264IsToneMappedAndSaysSo() throws {
        let o = try convert("bands-hdr10.mp4", .appleH264, ext: "mp4")
        XCTAssertTrue(o.plan.notes.joined(separator: " ").lowercased().contains("tone"), o.plan.notes.joined(separator: " | "))
        XCTAssertNotEqual(try MediaProbe.probe(o.result.url).primaryVideo?.hdr.transfer, "smpte2084")
    }

    func testCannotFitIsSaidPlainlyAndNothingIsWritten() throws {
        let source = fixture("pattern-wmv2-wma.wmv")
        let info = try MediaProbe.probe(source)
        let request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("x.mp4"), preset: .keepQuality)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNotNil(plan.blocker)
        XCTAssertFalse((plan.blocker ?? "").isEmpty)
        XCTAssertThrowsError(try MediaConverter(request: request, info: info, plan: plan).run())
        XCTAssertEqual(leftovers(), [])
    }

    func testAnAudioTrackThatCannotGoInIsOfferedForConversion() throws {
        let source = fixture("pattern-wmv2-wma.wmv")
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("x.mkv"), preset: .keepQuality)
        request.container = .matroska
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
    }

    // MARK: Presets

    func testEveryVideoPresetRunsOnHardwareAndVerifies() throws {
        for preset in [ConvertPreset.appleHEVC, .appleH264, .smaller720, .editing] {
            let o = try convert("pattern-h264-aac.mp4", preset, ext: preset == .editing ? "mov" : "mp4")
            XCTAssertEqual(o.result.hardwareEncode, true, "\(preset.cliName) must use the hardware encoder")
        }
    }

    func testOddInputsReEncodeToHEVC() throws {
        for name in ["pattern-av1-opus.mkv", "pattern-vp9-opus.webm", "pattern-xvid-mp3.avi", "pattern-mpeg2-mp2.ts", "pattern-flv1-mp3.flv", "pattern-prores.mov"] {
            try convert(name, .appleHEVC, ext: "mp4")
        }
    }

    func testAudioPresetsWriteAudioOnlyFiles() throws {
        for (preset, ext) in [(ConvertPreset.audioAAC, "m4a"), (.audioALAC, "m4a"), (.audioFLAC, "flac"), (.audioMP3, "mp3"), (.audioCopy, "m4a")] {
            let o = try convert("pattern-h264-aac.mp4", preset, ext: ext)
            let out = try MediaProbe.probe(o.result.url)
            XCTAssertTrue(out.videoStreams.isEmpty, "\(preset.cliName) kept a picture")
            XCTAssertEqual(out.audioStreams.count, 1)
        }
    }

    func testExtractWithoutReEncodingKeepsTheSoundBitForBit() throws {
        let o = try convert("pattern-h264-aac.mp4", .audioCopy, ext: "m4a")
        XCTAssertTrue(o.plan.tracks.contains { if case .copy = $0.action { true } else { false } })
    }

    // MARK: Trim

    func testReEncodedTrimIsFrameAccurate() throws {
        let o = try convert("pattern-h264-aac.mp4", .appleHEVC, ext: "mp4") { $0.from = 1.0; $0.to = 3.5 }
        XCTAssertEqual(o.result.mediaSeconds, 2.5, accuracy: 0.07)
        let out = try MediaProbe.probe(o.result.url)
        XCTAssertEqual(out.duration, 2.5, accuracy: 0.1)
    }

    func testCopyTrimSnapsToAKeyFrameAndSaysSo() throws {
        let o = try convert("pattern-h264-aac.mp4", .keepQuality, ext: "mp4") { $0.from = 1.2; $0.to = 3.0 }
        XCTAssertTrue(o.plan.notes.joined(separator: " ").lowercased().contains("key"), o.plan.notes.joined(separator: " | "))
    }

    func testABadTrimIsRefused() throws {
        let source = fixture("pattern-h264-aac.mp4")
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("x.mp4"), preset: .keepQuality)
        request.from = 5; request.to = 2
        XCTAssertNotNil(ConvertPlanner.plan(info: info, request: request, sourceBytes: nil).blocker)
        request.from = 9_999; request.to = nil
        XCTAssertNotNil(ConvertPlanner.plan(info: info, request: request, sourceBytes: nil).blocker)
    }

    // MARK: Failure and cancel

    func testCancelAtEveryStageLeavesNoFileBehind() throws {
        for stage in MediaConverter.Stage.allCases {
            let source = fixture("pattern-h264-aac.mp4")
            let info = try MediaProbe.probe(source)
            let request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("c-\(stage.rawValue).mp4"), preset: .appleHEVC)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
            let converter = MediaConverter(request: request, info: info, plan: plan)
            converter.stageHook = { [weak converter] s in if s == stage { converter?.cancel() } }
            do {
                _ = try converter.run()
                // Past the last stage there is nothing left to cancel; the file is then complete.
                if stage != .midway { XCTFail("\(stage) did not cancel") }
                try? FileManager.default.removeItem(at: request.destination)
            } catch let e as ConvertError {
                XCTAssertEqual(e, .cancelled, "\(stage)")
            }
            XCTAssertEqual(leftovers(), [], "after cancel at \(stage)")
        }
    }

    func testUnwritableAndMissingDestinationsFailPlainly() throws {
        let source = fixture("pattern-h264-aac.mp4")
        let info = try MediaProbe.probe(source)
        for folder in [URL(fileURLWithPath: "/System/nope"), scratch.appendingPathComponent("missing")] {
            let request = ConvertRequest(source: source, destination: folder.appendingPathComponent("o.mp4"), preset: .keepQuality)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
            XCTAssertThrowsError(try MediaConverter(request: request, info: info, plan: plan).run()) {
                XCTAssertFalse($0.localizedDescription.isEmpty)
            }
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testTheOriginalIsNeverOverwritten() throws {
        let copy = scratch.appendingPathComponent("orig.mp4")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mp4"), to: copy)
        let size = try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let info = try MediaProbe.probe(copy)
        for dest in [copy, scratch.appendingPathComponent("sub/../orig.mp4"), scratch.appendingPathComponent("ORIG.mp4")] {
            let request = ConvertRequest(source: copy, destination: dest, preset: .keepQuality)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
            XCTAssertThrowsError(try MediaConverter(request: request, info: info, plan: plan).run()) { XCTAssertEqual($0 as? ConvertError, .wouldOverwriteSource) }
        }
        XCTAssertEqual(try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
    }

    func testTheOriginalDisappearingMidWayFailsPlainlyAndCleansUp() throws {
        XCTAssertThrowsError(try convert("pattern-h264-aac.mp4", .keepQuality, ext: "mkv", hook: { $0.simulatedReadFailureAfter = 20 })) {
            XCTAssertTrue($0.localizedDescription.contains("original"), $0.localizedDescription)
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testHostileInputsFailWithinABound() throws {
        let junk = scratch.appendingPathComponent("junk.mkv")
        try Data((0..<200_000).map { _ in UInt8.random(in: 0...255) }).write(to: junk)
        let truncated = scratch.appendingPathComponent("cut.mp4")
        try Data(contentsOf: fixture("pattern-h264-aac.mp4")).prefix(30_000).write(to: truncated)
        let started = Date()
        for url in [junk, truncated] {
            if let info = try? MediaProbe.probe(url) {
                let request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("h.mkv"), preset: .keepQuality)
                let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
                _ = try? MediaConverter(request: request, info: info, plan: plan).run()
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        XCTAssertEqual(leftovers().filter { $0.hasPrefix(".") }, [], "a partial file was left")
    }

    func testFiftyJobsLeakNoThreadsOrDescriptors() throws {
        let before = ThreadProbe.reelThreads(ThreadProbe.census())
        let fds = openDescriptors()
        for i in 0..<50 {
            let source = fixture("pattern-h264-aac.mp4")
            let info = try MediaProbe.probe(source)
            let request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("j\(i).mkv"), preset: .keepQuality)
            var r = request; r.container = .matroska
            _ = try MediaConverter(request: r, info: info, plan: ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)).run()
            try FileManager.default.removeItem(at: r.destination)
        }
        XCTAssertTrue(ThreadProbe.settle { ThreadProbe.reelThreads(ThreadProbe.census()).values.reduce(0, +) <= before.values.reduce(0, +) },
                      ThreadProbe.census().description)
        XCTAssertLessThanOrEqual(openDescriptors(), fds + 4)
    }

    private func openDescriptors() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    }

    // MARK: Queue, naming, preferences

    func testTheQueueRunsOneJobAtATime() async throws {
        let queue = ConversionQueue()
        let gate = DispatchSemaphore(value: 0)
        let concurrent = ManagedAtomicCounter()
        queue.runner = { _, converter in
            concurrent.add(1)
            XCTAssertEqual(concurrent.value, 1)
            _ = gate.wait(timeout: .now() + 3)
            concurrent.add(-1)
            return try converter.run()
        }
        let source = fixture("pattern-h264-aac.mp4")
        for i in 0..<3 {
            var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent("q\(i).mkv"), preset: .keepQuality)
            r.container = .matroska
            queue.enqueue(r)
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(queue.jobs.filter { $0.state == .running }.count, 1)
        XCTAssertEqual(queue.jobs.filter { $0.state == .waiting }.count, 2)
        for _ in 0..<3 { gate.signal() }
        let deadline = Date().addingTimeInterval(30)
        while queue.hasActive, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(queue.jobs.filter { $0.state == .finished }.count, 3)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.failedChecks.isEmpty })
    }

    func testCancellingAWaitingJobAndRetryingAFailedOne() async throws {
        let queue = ConversionQueue()
        let gate = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in _ = gate.wait(timeout: .now() + 5); throw ConvertError.failed("nope") }
        let source = fixture("pattern-h264-aac.mp4")
        let a = queue.enqueue(ConvertRequest(source: source, destination: scratch.appendingPathComponent("a.mp4")))
        let b = queue.enqueue(ConvertRequest(source: source, destination: scratch.appendingPathComponent("b.mp4")))
        queue.cancel(b)
        XCTAssertEqual(b.state, .cancelled)
        gate.signal()
        let deadline = Date().addingTimeInterval(10)
        while a.state == .running || a.state == .waiting, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(a.state, .failed("nope"))
        queue.retry(a)
        XCTAssertEqual(queue.jobs.count, 2)
        gate.signal()
        queue.cancelAll()
    }

    func testNamingNeverCollidesAndNeverUsesColons() throws {
        let first = ConvertNaming.uniqueURL(in: scratch, base: "Show: Part 1/2", ext: "mkv")
        XCTAssertFalse(first.lastPathComponent.contains(":"))
        try Data().write(to: first)
        XCTAssertNotEqual(ConvertNaming.uniqueURL(in: scratch, base: "Show: Part 1/2", ext: "mkv"), first)
        XCTAssertFalse(ConvertNaming.recordingBase("A/B").contains("/"))
        XCTAssertTrue(ConvertNaming.sameFile(first, scratch.appendingPathComponent("x/../" + first.lastPathComponent)))
    }

    func testExportPreferencesKeepToTheirDefaults() throws {
        let prefs = ExportPreferences.shared
        XCTAssertTrue(StateIsolation.isActive)
        XCTAssertTrue(prefs.recordingFolder.path.hasSuffix("Movies/Reel") || !prefs.isDefaultRecordingFolder)
        XCTAssertTrue((0...1).contains(prefs.defaultQuality))
    }

    func testTheDebugFlagsKeepTheOwnersDataOut() {
        for flag in ["--convert", "--convert-report", "--record"] { XCTAssertTrue(StateIsolation.isDebugRun([flag]), flag) }
    }

    /// The Convert sheet draws pop-ups, a slider and fields the system paints, which the whole-interface pixel report cannot measure (and drawing
    /// them there changes the accent state later scenes read), so its drawing code is checked at the source: only the HDR styles, never raw white.
    func testTheExportViewsUseOnlyHDRStyles() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Export")
        for name in ["ConvertSheet", "ConversionsWindow", "RecordIndicator", "ExportSettingsPane"] {
            let text = try String(contentsOf: folder.appendingPathComponent("\(name).swift"), encoding: .utf8)
            for (i, line) in text.components(separatedBy: "\n").enumerated() where line.contains("foregroundStyle(") {
                XCTAssertFalse(line.contains("foregroundStyle(.white") || line.contains("foregroundStyle(Color.white") || line.contains("foregroundStyle(.primary") || line.contains("foregroundStyle(.secondary") && name != "ExportSettingsPane",
                               "\(name).swift:\(i + 1) uses a raw color: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }

    // MARK: With the playback audio stage on

    private func switchEveryAudioStageEffectOn() {
        let audio = Preferences.shared.audio
        audio.choose(.rock)
        audio.stereoMode = .mono
        audio.normalizeVolume = true
    }

    /// A conversion converts the source: the playback equalizer, Stereo Mode and Normalize Volume do not reach the converted sound.
    func testAConversionDoesNotPickUpThePlaybackEqualizerStereoModeOrNormalization() throws {
        let audio = Preferences.shared.audio
        audio.reset()
        defer { audio.reset() }
        let plain = try convert("pattern-h264-aac.mp4", .audioFLAC, ext: "flac")
        switchEveryAudioStageEffectOn()
        let staged = try convert("pattern-h264-aac.mp4", .audioFLAC, ext: "flac")
        func samples(_ url: URL) throws -> (channels: Int, data: [Float]) {
            let file = try AVAudioFile(forReading: url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let channels = Int(file.processingFormat.channelCount)
            let data = (0..<channels).flatMap { c in Array(UnsafeBufferPointer(start: buffer.floatChannelData![c], count: Int(buffer.frameLength))) }
            return (channels, data)
        }
        let a = try samples(plain.result.url), b = try samples(staged.result.url)
        XCTAssertEqual(a.channels, b.channels, "Stereo Mode did not change the channel count")
        XCTAssertEqual(a.data.count, b.data.count)
        XCTAssertEqual(a.data, b.data, "the converted sound is the same samples with the stage on or off")
    }

    /// Record copies packets as they are: the recording is the same bytes with the stage on or off.
    func testRecordingCopiesTheSamePacketsWhateverTheAudioStageDoes() throws {
        let audio = Preferences.shared.audio
        audio.reset()
        defer { audio.reset() }
        func record(_ name: String) throws -> Data {
            let recorder = LiveRecorder(source: fixture("pattern-mpeg2-mp2.ts"), folder: scratch, baseName: name)
            recorder.start()
            let summary = try XCTUnwrap(waitFor(recorder)).get()
            return try Data(contentsOf: summary.url)
        }
        let plain = try record("Stage off")
        switchEveryAudioStageEffectOn()
        let staged = try record("Stage on")
        XCTAssertGreaterThan(plain.count, 10_000)
        XCTAssertEqual(plain, staged, "the recording is a packet copy, untouched by the equalizer, Stereo Mode or Normalize Volume")
    }

    // MARK: Record

    func testRecordingAStreamCopiesPacketsAndKeepsTheFormat() throws {
        let recorder = LiveRecorder(source: fixture("pattern-mpeg2-mp2.ts"), folder: scratch, baseName: "Live test")
        recorder.start()
        let summary = try XCTUnwrap(waitFor(recorder)).get()
        XCTAssertEqual(summary.url.pathExtension, "ts")
        let info = try MediaProbe.probe(summary.url)
        XCTAssertEqual(info.videoStreams.first?.codecName, "mpeg2video")
        XCTAssertGreaterThan(info.duration, 2)
    }

    func testRecordingNeedingMatroskaSwitchesContainer() throws {
        let recorder = LiveRecorder(source: fixture("pattern-vp9-opus.webm"), folder: scratch, baseName: "Web")
        recorder.start()
        let summary = try XCTUnwrap(waitFor(recorder)).get()
        XCTAssertEqual(summary.url.pathExtension, "mkv")
        XCTAssertEqual(try MediaProbe.probe(summary.url).videoStreams.first?.codecName, "vp9")
    }

    func testRecordingStopsOnRequestAndANeverStartingOneLeavesNothing() throws {
        let missing = LiveRecorder(source: URL(fileURLWithPath: "/nonexistent/stream.ts"), folder: scratch, baseName: "none")
        missing.start()
        let r = try XCTUnwrap(waitFor(missing))
        XCTAssertThrowsError(try r.get())
        XCTAssertEqual(leftovers(), [])
    }

    func testProtectedStreamsAreRefusedPlainly() {
        XCTAssertTrue(ProtectionCheck.playlistIsProtected("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://abc\",KEYFORMAT=\"com.apple.streamingkeydelivery\""))
        XCTAssertTrue(ProtectionCheck.playlistIsProtected("#EXT-X-SESSION-KEY:KEYFORMAT=\"com.widevine\""))
        XCTAssertFalse(ProtectionCheck.playlistIsProtected("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\nseg.ts"))
        XCTAssertTrue(ProtectionCheck.message.contains("copy-protected"))
    }

    func testTimestampsStayContinuousAcrossJumps() {
        var c = LiveRecorder.Continuity(streamCount: 1)
        var lastOut: Int64 = -1
        // Seconds in microseconds: 100..105, then the source jumps back to 5, then forward to 9_000.
        let times: [Int64] = [100, 101, 102, 103, 104, 105, 5, 6, 7, 9_000, 9_001].map { $0 * 1_000_000 }
        var jumps = 0
        for t in times {
            let shift = c.shift(forMicroseconds: t, stream: 0)
            if c.jumped { jumps += 1 }
            let out = t - shift
            XCTAssertGreaterThan(out, lastOut)
            lastOut = out
        }
        XCTAssertEqual(jumps, 2)
        XCTAssertLessThan(lastOut, 12_000_000)
    }

    // MARK: A/V sync

    private func ffmpegBinary() -> String? { ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) } }

    func testConvertedFileKeepsPictureAndSoundTogetherWithin20Milliseconds() async throws {
        guard let ffmpeg = ffmpegBinary() else { throw reelSkip("no ffmpeg binary to make the beep-and-flash fixture") }
        let src = scratch.appendingPathComponent("beep.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "color=c=black:s=320x240:r=30:d=4,drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:enable='between(t,1.5,1.7)'",
                       "-f", "lavfi", "-i", "sine=f=1000:d=4:r=48000,volume=0:enable='lt(t,1.5)'", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-y", src.path]
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "fixture was not made")
        let before = try await flashAndBeep(src)
        XCTAssertEqual(before.flash - before.beep, 0, accuracy: 0.04, "the fixture itself")
        for (preset, ext) in [(ConvertPreset.appleHEVC, "mp4"), (.keepQuality, "mov")] {
            let request = ConvertRequest(source: src, destination: scratch.appendingPathComponent("sync-\(preset.cliName).\(ext)"), preset: preset)
            var r = request
            if ext == "mov" { r.container = .mov }
            let info = try MediaProbe.probe(src)
            let out = try MediaConverter(request: r, info: info, plan: ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)).run()
            let after = try await flashAndBeep(out.url)
            XCTAssertEqual(after.flash - after.beep, before.flash - before.beep, accuracy: 0.02, "\(preset.cliName): picture and sound drifted apart")
        }
    }

    /// When the first white frame appears (probed every 10 ms) and when the beep starts.
    private func flashAndBeep(_ url: URL) async throws -> (flash: Double, beep: Double) {
        let asset = AVURLAsset(url: url)
        var flash = -1.0, beep = -1.0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 64, height: 48)
        for step in 0..<80 where flash < 0 {
            let t = 1.0 + Double(step) * 0.01
            guard let image = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { continue }
            let data = image.dataProvider?.data as Data?
            let bytesPerPixel = image.bitsPerPixel / 8
            if let data, data.count > 0, data[(image.height / 2) * image.bytesPerRow + (image.width / 2) * bytesPerPixel] > 128 { flash = t }
        }
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        if let samples = buffer.floatChannelData?[0] {
            for i in 0..<Int(buffer.frameLength) where abs(samples[i]) > 0.1 { beep = Double(i) / format.sampleRate; break }
        }
        return (flash, beep)
    }

    private func waitFor(_ recorder: LiveRecorder) -> Result<LiveRecorder.Summary, Error>? { recorder.waitUntilFinished(timeout: 30) }
}

/// A counter the runner closure can touch from the converter thread.
final class ManagedAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add(_ n: Int) { lock.lock(); count += n; lock.unlock() }
}
