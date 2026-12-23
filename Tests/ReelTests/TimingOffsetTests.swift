import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Subtitle delay, audio delay, per-video memory and subtitle style.
@MainActor
final class TimingOffsetTests: XCTestCase {
    private func makePrefs(remember: Bool = true) -> Preferences {
        let name = "reel.timing.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        let prefs = Preferences(defaults: defaults)
        prefs.rememberTracks = remember
        prefs.carrySeriesChoices = false   // these tests are about a file's own memory; carrying between episodes is in SeriesMemoryTests
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        return prefs
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func srt() throws -> URL {
        let url = Fixtures.dir.appendingPathComponent("timing-\(UUID().uuidString).srt")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try "1\n00:00:01,000 --> 00:00:03,000\nHello timing\n\n2\n00:00:04,000 --> 00:00:06,000\nSecond line\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func mkv(_ name: String = "timing-ac3.mkv", audio: String = "ac3") throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", audio], seconds: 8)
    }

    private func mp4() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sub = try srt()
        return try Fixtures.make("timing-native.mp4", ["-i", sub.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast",
                                                        "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "mov_text"], seconds: 8)
    }

    private func ready(_ model: PlayerModel) {
        spin(10) { model.status == .ready }
    }

    // MARK: - Text, steps, limits

    func testStepsStayOnTheGridAndTheMenuTextMatches() {
        let model = PlayerModel(preferences: makePrefs())
        XCTAssertEqual(PlayerModel.subtitleDelayText(0), "Subtitle Delay: 0.0 s")
        XCTAssertEqual(PlayerModel.subtitleDelayText(0.3), "Subtitle Delay: +0.3 s")
        XCTAssertEqual(PlayerModel.subtitleDelayText(-1.5), "Subtitle Delay: -1.5 s")
        XCTAssertEqual(PlayerModel.audioDelayText(0.05), "Audio Delay: +0.05 s")
        XCTAssertEqual(PlayerModel.audioDelayText(-0.15), "Audio Delay: -0.15 s")
        XCTAssertEqual(PlayerModel.audioDelayText(0), "Audio Delay: 0.00 s")
        // 0.1 + 0.1 + 0.1 is not 0.3 in floating point; the grid keeps it exact.
        var value = 0.0
        for _ in 0..<3 { value = PlayerModel.snapped(value + PlayerModel.subtitleStep, step: PlayerModel.subtitleStep) }
        XCTAssertEqual(value, 0.3)
        var audio = 0.0
        for _ in 0..<7 { audio = PlayerModel.snapped(audio - PlayerModel.audioStep, step: PlayerModel.audioStep) }
        XCTAssertEqual(audio, -0.35)
        XCTAssertEqual(model.subtitleDelayMenuText, "Subtitle Delay: 0.0 s")
        XCTAssertEqual(AudioDelayBox.clamped(99), AudioDelayBox.limit)
        XCTAssertEqual(AudioDelayBox.clamped(-99), -AudioDelayBox.limit)
        XCTAssertEqual(AudioDelayBox.clamped(.nan), 0)
    }

    // MARK: - Audio delay moves the timestamps

    /// Decoded PCM and compressed Dolby buffers: the shift moves start, end and the buffer's own timestamps by the exact amount.
    func testShiftedBuffersMoveByExactlyTheRequestedAmount() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        for (file, audio) in [("timing-ac3.mkv", "ac3"), ("timing-aac.mkv", "aac")] {
            let url = try mkv(file, audio: audio)
            let demuxer = try Demuxer(url: url)
            let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
            demuxer.setActiveStreams([stream])
            let parameters = demuxer.codecParameters(stream)
            let decoder: any AudioSampleSource = audio == "ac3"
                ? DolbyPassthroughDecoder(parameters: parameters, timeBase: demuxer.timeBase(stream), startOffsetSeconds: 0)
                : try AudioDecoder(parameters: parameters, timeBase: demuxer.timeBase(stream), startOffsetSeconds: 0, preferStereo: false)
            var outputs: [AudioDecoder.Output] = []
            while outputs.count < 12, case .packet(let packet) = demuxer.readPacket() {
                guard packet.streamIndex == stream else { continue }
                _ = decoder.send(packet)
                while case .sample(let o) = decoder.receive() { outputs.append(o) }
            }
            XCTAssertGreaterThanOrEqual(outputs.count, 6, file)
            for delay in [0.35, -0.15, 0.05, 5.0] {
                for original in outputs {
                    let moved = original.shifted(by: delay)
                    XCTAssertEqual((moved.start - original.start).seconds, delay, accuracy: 1e-9, "\(file) start")
                    XCTAssertEqual((moved.end - original.end).seconds, delay, accuracy: 1e-9, "\(file) end")
                    let pts = CMSampleBufferGetPresentationTimeStamp(moved.sampleBuffer)
                    XCTAssertEqual((pts - CMSampleBufferGetPresentationTimeStamp(original.sampleBuffer)).seconds, delay, accuracy: 1e-9, "\(file) buffer pts")
                    XCTAssertEqual(pts, moved.start, "\(file): the Output and its buffer agree")
                    XCTAssertEqual(CMSampleBufferGetNumSamples(moved.sampleBuffer), CMSampleBufferGetNumSamples(original.sampleBuffer))
                    XCTAssertEqual(CMSampleBufferGetDuration(moved.sampleBuffer), CMSampleBufferGetDuration(original.sampleBuffer), "duration unchanged")
                    XCTAssertEqual(CMSampleBufferGetTotalSampleSize(moved.sampleBuffer), CMSampleBufferGetTotalSampleSize(original.sampleBuffer))
                    XCTAssertTrue(moved.sampleBuffer.isValid)
                }
            }
            // Zero is the identity, and a run stays gapless after the shift.
            XCTAssertEqual(outputs[0].shifted(by: 0).start, outputs[0].start)
            let moved = outputs.map { $0.shifted(by: 0.35) }
            for i in 1..<moved.count { XCTAssertEqual(moved[i].start, moved[i - 1].end, "\(file): gapless at \(i)") }
        }
    }

    private func firstAudio(_ file: URL, options: EngineOptions, delay: Double) throws -> (engine: HybridEngine, first: Double) {
        let engine = try HybridEngine(url: file, options: options)
        engine.audioDelay = delay   // before load: no restart, just the setting
        engine.load()
        spin(8) { engine.firstAudioTimestamp != nil }
        return (engine, try XCTUnwrap(engine.firstAudioTimestamp, "no audio buffer reached the renderer"))
    }

    /// Through the real engine: the first buffer the audio renderer receives sits exactly `delay` later on the clock,
    /// on the system-decoder Dolby path and on the libavcodec PCM path.
    func testEngineQueuesAudioLaterOrEarlierByTheDelay() throws {
        let dolby = try mkv()
        let pcm = try mkv("timing-aac.mkv", audio: "aac")
        let cases: [(String, URL, EngineOptions)] = [("Dolby system path", dolby, EngineOptions()),
                                                     ("Dolby decoded to PCM", dolby, EngineOptions(hardwareDecoding: true, downmixToStereo: true)),
                                                     ("AAC PCM", pcm, EngineOptions())]
        for (name, url, options) in cases {
            let base = try firstAudio(url, options: options, delay: 0)
            base.engine.shutdown()
            XCTAssertLessThan(abs(base.first), 0.1, name)
            let later = try firstAudio(url, options: options, delay: 0.35)
            XCTAssertEqual(later.first - base.first, 0.35, accuracy: 0.0005, "\(name): +0.35 s")
            later.engine.shutdown()
            let more = try firstAudio(url, options: options, delay: 1.2)
            XCTAssertEqual(more.first - base.first, 1.2, accuracy: 0.0005, "\(name): +1.2 s")
            more.engine.shutdown()
            // Earlier: buffers that would land before the start are dropped, so the first one starts at most one buffer before 0.
            let earlier = try firstAudio(url, options: options, delay: -0.2)
            XCTAssertLessThan(earlier.first, 0.05, name)
            XCTAssertGreaterThan(earlier.first, -0.1, "\(name): a buffer straddling zero")
            earlier.engine.shutdown()
        }
    }

    /// Changing the delay during playback restarts the audio at the current position and lands the new buffers on the shifted clock.
    func testChangingTheDelayWhilePlayingRestartsAudioAtTheNewOffset() throws {
        let engine = try HybridEngine(url: try mkv(), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.audioBuffers > 0 }
        engine.play()
        spin(5) { engine.currentTime > 1.5 }
        let before = engine.currentTime
        engine.audioDelay = 0.5
        spin(5) { (engine.firstAudioTimestamp ?? 0) > before - 0.2 }
        let first = try XCTUnwrap(engine.firstAudioTimestamp)
        // The restart began near where playback was, and its first audio buffer is 0.5 s later than that.
        XCTAssertEqual(first - 0.5, before, accuracy: 0.6)
        XCTAssertGreaterThan(first, before)
        XCTAssertEqual(engine.audioDelay, 0.5)
        engine.audioDelay = 0.5   // same value: no restart
        spin(0.2)
        XCTAssertEqual(try XCTUnwrap(engine.firstAudioTimestamp), first)
        engine.shutdown()
    }

    // MARK: - Subtitle delay

    func testExternalSubtitleCuesAppearShiftedByTheOffset() throws {
        let prefs = makePrefs()
        prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs)
        model.open(try mkv(), autoplay: false)
        ready(model)
        model.loadSubtitleFile(try srt())
        spin(5) { model.activeExternalSubtitleID != nil }
        XCTAssertNotNil(model.activeExternalSubtitleID)

        func text(at time: Double) -> String? {
            model.refreshCues(at: time)
            return model.activeCues.first?.text
        }
        XCTAssertNil(model.subtitleDelayUnavailableReason)
        XCTAssertEqual(text(at: 1.2), "Hello timing")
        XCTAssertNil(text(at: 3.2))

        // Later by 0.5 s: the cue 1.0–3.0 now shows 1.5–3.5.
        model.setSubtitleDelay(0.5)
        XCTAssertEqual(model.subtitleDelay, 0.5)
        XCTAssertNil(text(at: 1.2))
        XCTAssertEqual(text(at: 1.6), "Hello timing")
        XCTAssertEqual(text(at: 3.2), "Hello timing")
        XCTAssertNil(text(at: 3.6))

        // Earlier by 0.5 s: 0.5–2.5.
        model.setSubtitleDelay(-0.5)
        XCTAssertEqual(text(at: 0.6), "Hello timing")
        XCTAssertNil(text(at: 2.6))
        XCTAssertEqual(text(at: 4.0), "Second line", "the second cue 4.0–6.0 now shows 3.5–5.5")
        XCTAssertNil(text(at: 5.6))

        // Reset puts everything back.
        model.resetSubtitleDelay()
        XCTAssertEqual(model.subtitleDelay, 0)
        XCTAssertEqual(text(at: 1.2), "Hello timing")
        XCTAssertEqual(text(at: 5.6), "Second line")
        model.shutdown()
    }

    func testEmbeddedSubtitlesShiftInTheExtendedEngine() throws {
        let prefs = makePrefs()
        prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs)
        let url = try mp4()
        model.open(url, autoplay: false)
        ready(model)
        XCTAssertEqual(model.engineKind, .extended)
        spin(5) { model.engine?.embeddedSubtitles?.count ?? 0 > 0 }
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first?.id)
        XCTAssertNil(model.subtitleDelayUnavailableReason)
        let track = try XCTUnwrap(model.engine?.embeddedSubtitles)
        spin(5) { track.count >= 1 }
        model.setSubtitleDelay(0.8)
        model.refreshCues(at: 1.2)
        XCTAssertTrue(model.activeCues.isEmpty, "1.0–3.0 now shows 1.8–3.8")
        model.refreshCues(at: 2.0)
        XCTAssertEqual(model.activeCues.first?.text, "Hello timing")
        model.shutdown()
    }

    func testNativeEngineExplainsWhatItCannotShift() throws {
        let prefs = makePrefs()
        prefs.engineMode = .native
        let model = PlayerModel(preferences: prefs)
        model.open(try mp4(), autoplay: false)
        ready(model)
        XCTAssertEqual(model.engineKind, .native)

        // Audio: AVPlayer has no supported audio delay, so the control is off with a reason and nothing is faked.
        XCTAssertNotNil(model.audioDelayUnavailableReason)
        model.nudgeAudioDelay(by: 3)
        XCTAssertEqual(model.audioDelay, 0)
        XCTAssertNil(model.engine as? HybridEngine)

        // Built-in subtitles are drawn by AVFoundation: off with a reason. A subtitle file is drawn by Reel and shifts.
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first?.id)
        XCTAssertNotNil(model.selectedEmbeddedSubtitleID)
        XCTAssertNotNil(model.subtitleDelayUnavailableReason)
        model.nudgeSubtitleDelay(by: 2)
        XCTAssertEqual(model.subtitleDelay, 0)
        model.loadSubtitleFile(try srt())
        spin(5) { model.activeExternalSubtitleID != nil }
        XCTAssertNil(model.subtitleDelayUnavailableReason)
        model.nudgeSubtitleDelay(by: 2)
        XCTAssertEqual(model.subtitleDelay, 0.2)
        model.refreshCues(at: 1.1)
        XCTAssertTrue(model.activeCues.isEmpty, "1.0–3.0 now shows 1.2–3.2")
        model.refreshCues(at: 1.3)
        XCTAssertEqual(model.activeCues.first?.text, "Hello timing")
        model.shutdown()
    }

    // MARK: - Per-video memory

    func testDelaysAreRememberedPerVideoAndResetForANewOne() throws {
        let prefs = makePrefs()
        prefs.engineMode = .extended
        let a = try mkv()
        let b = try mkv("timing-other.mkv")
        let model = PlayerModel(preferences: prefs)
        model.open(a, autoplay: false)
        ready(model)
        model.setSubtitleDelay(0.7)
        model.setAudioDelay(-0.25)
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.subtitleDelay, 0.7)
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.audioDelay, -0.25)
        model.shutdown()

        // A new video starts clean.
        let next = PlayerModel(preferences: prefs)
        next.open(b, autoplay: false)
        XCTAssertEqual(next.subtitleDelay, 0)
        XCTAssertEqual(next.audioDelay, 0)
        ready(next)
        XCTAssertNil(prefs.rememberedTracks(for: b), "a video that never had a delay stores nothing")
        // Opening another file in the same window resets too.
        next.open(a, autoplay: false)
        XCTAssertEqual(next.subtitleDelay, 0.7)
        XCTAssertEqual(next.audioDelay, -0.25)
        ready(next)
        // The remembered audio delay reached the engine.
        XCTAssertEqual((next.engine as? HybridEngine)?.audioDelay, -0.25)
        next.open(b, autoplay: false)
        XCTAssertEqual(next.subtitleDelay, 0)
        XCTAssertEqual(next.audioDelay, 0)
        ready(next)
        XCTAssertEqual((next.engine as? HybridEngine)?.audioDelay, 0)
        // Reset removes the stored value.
        next.open(a, autoplay: false)
        ready(next)
        next.resetSubtitleDelay()
        XCTAssertNil(prefs.rememberedTracks(for: a)?.subtitleDelay)
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.audioDelay, -0.25)
        next.shutdown()
    }

    func testNothingIsStoredWhenRememberingIsOff() throws {
        let prefs = makePrefs(remember: false)
        prefs.engineMode = .extended
        let a = try mkv()
        let model = PlayerModel(preferences: prefs)
        model.open(a, autoplay: false)
        ready(model)
        model.setSubtitleDelay(0.3)
        XCTAssertEqual(model.subtitleDelay, 0.3, "still applies to this playback")
        XCTAssertNil(prefs.rememberedTracks(for: a))
        model.shutdown()
    }

    func testOlderRememberedEntriesStillDecode() throws {
        let old = #"{"audio":{"kind":"off"}}"#.data(using: .utf8)!
        let entry = try JSONDecoder().decode(RememberedTracks.self, from: old)
        XCTAssertNil(entry.subtitleDelay)
        XCTAssertNil(entry.audioDelay)
        var withDelays = entry
        withDelays.subtitleDelay = -1.5
        let round = try JSONDecoder().decode(RememberedTracks.self, from: JSONEncoder().encode(withDelays))
        XCTAssertEqual(round, withDelays)
    }

    // MARK: - Style

    func testStylePreferencesPersistAndClamp() {
        let name = "reel.style.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        let prefs = Preferences(defaults: defaults)
        XCTAssertEqual(prefs.subtitleStyle, SubtitleStyle())
        XCTAssertEqual(prefs.subtitleStyle.background, .box)
        prefs.subtitleTextColor = .yellow
        prefs.subtitleBackground = .outline
        prefs.subtitleBottomMargin = 0.25
        let again = Preferences(defaults: defaults)
        XCTAssertEqual(again.subtitleStyle, SubtitleStyle(textColor: .yellow, background: .outline, bottomMargin: 0.25))
        defaults.set(9.0, forKey: "subtitleBottomMargin")
        defaults.set("nonsense", forKey: "subtitleTextColor")
        let clamped = Preferences(defaults: defaults)
        XCTAssertEqual(clamped.subtitleBottomMargin, SubtitleStyle.marginRange.upperBound)
        XCTAssertEqual(clamped.subtitleTextColor, .white)
    }
}
