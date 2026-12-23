import XCTest
@testable import Reel

/// Audio round-up: DTS and TrueHD decoded with correct layouts and a plain statistics sentence, the per-video Downmix choice, and the audio delay of the output device.
@MainActor
final class AudioChoicesTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-y"] + args
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0, let made = args.last { try? FileManager.default.removeItem(atPath: made) }   // not a whole file
    }

    /// A short movie with 5.1 sound in the given codec.
    private static var made = Set<String>()
    private func surroundMovie(_ name: String, codec: String, container: String = "mkv") throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        // Made under another name and moved when it is whole: a file left half-written (by a run that was stopped) is never taken for the sample.
        if !Self.made.contains(name) {
            let part = Fixtures.dir.appendingPathComponent("making-" + name)
            try? FileManager.default.removeItem(at: part)
            try? FileManager.default.removeItem(at: url)
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                        "-af", "pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                        "-c:a", codec, "-strict", "-2", "-t", "3", part.path])
            if FileManager.default.fileExists(atPath: part.path) { try FileManager.default.moveItem(at: part, to: url); Self.made.insert(name) }
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "this ffmpeg could not make a \(codec) fixture")
        return url
    }

    private func prefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.engineMode = .extended
        p.resumePlayback = false
        p.rememberTracks = true
        return p
    }

    private func ready(_ url: URL, _ preferences: Preferences) -> PlayerModel {
        let model = PlayerModel(preferences: preferences)
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready && model.engine is HybridEngine }
        return model
    }

    // MARK: DTS and TrueHD

    func testDTSDecodesToSixChannelsWithTheRightLayoutAndTheStatisticsSentenceSaysSo() throws {
        let url = try surroundMovie("choices-dts51.mkv", codec: "dca")
        let probe = try AudioOutputTests.probe(url)
        XCTAssertEqual(probe.channels, 6)
        XCTAssertEqual(SurroundLayout.tagName(probe.tag), "MPEG 5.1 A", "DTS 5.1 keeps its six channels in the layout the renderer places them by")
        XCTAssertGreaterThan(probe.samples.count, 48000)
        let info = try MediaProbe.probe(url)
        let stream = try XCTUnwrap(info.audioStreams.first)
        XCTAssertEqual(stream.codecName, "dts")
        let facts = AudioInfo.Facts(codec: stream.codecName, displayName: stream.codecDisplayName, profile: stream.profile, channels: stream.channels,
                                    layout: stream.channelLayout, sampleRate: stream.sampleRate, bitDepth: stream.audioBitDepth)
        XCTAssertEqual(AudioInfo.handling(facts), "DTS decoded here; this output does not accept DTS pass-through")
        XCTAssertTrue(AudioInfo.info(facts).contains("48 kHz"), AudioInfo.info(facts))
        XCTAssertTrue(AudioInfo.info(facts).contains("6 channels"))
    }

    func testTrueHDDecodesWithSixChannelsAndTheSameKindOfSentence() throws {
        let url = try surroundMovie("choices-truehd51.mkv", codec: "truehd")
        let probe = try AudioOutputTests.probe(url)
        XCTAssertEqual(probe.channels, 6)
        XCTAssertGreaterThan(probe.samples.count, 48000)
        let stream = try XCTUnwrap(try MediaProbe.probe(url).audioStreams.first)
        let facts = AudioInfo.Facts(codec: stream.codecName, displayName: stream.codecDisplayName, profile: stream.profile, channels: stream.channels,
                                    layout: stream.channelLayout, sampleRate: stream.sampleRate, bitDepth: stream.audioBitDepth)
        XCTAssertEqual(AudioInfo.handling(facts), "Dolby TrueHD decoded here; this output does not accept Dolby TrueHD pass-through")
    }

    func testAnOutputThatAdvertisesDTSIsStillToldTheTruth() {
        var device = AudioOutputDevice(uid: "fake-receiver", name: "Test Receiver")
        device.encodedFormats = [.ac3, .dts]
        let facts = AudioInfo.Facts(codec: "dts", displayName: "DTS", profile: "DTS", channels: 6, layout: "5.1(side)", sampleRate: 48000, bitDepth: 24, device: device)
        let text = AudioInfo.handling(facts)
        XCTAssertEqual(text, "DTS decoded here; Reel does not send DTS untouched, even to Test Receiver")
    }

    func testDolbyDigitalAndPlainCodecsGetTheirOwnSentences() {
        var f = AudioInfo.Facts(codec: "ac3", displayName: "Dolby Digital", profile: nil, channels: 6, layout: "5.1(side)", sampleRate: 48000, bitDepth: 0, decodedBySystem: true)
        XCTAssertTrue(AudioInfo.handling(f).hasPrefix("Dolby Digital handed to the system"))
        f.decodedBySystem = false
        XCTAssertEqual(AudioInfo.handling(f), "Dolby Digital decoded to PCM here")
        f = AudioInfo.Facts(codec: "aac", displayName: "AAC", profile: "LC", channels: 2, layout: "stereo", sampleRate: 44100, bitDepth: 0)
        XCTAssertEqual(AudioInfo.handling(f, downmix: "Night Downmix"), "decoded to PCM here · Night Downmix")
        XCTAssertEqual(AudioInfo.info(f), "44.1 kHz · stereo · 2 channels")
    }

    // MARK: Downmix per video

    func testTheDownmixChoiceReachesTheEngineIsRememberedAndComesBack() throws {
        let url = try surroundMovie("choices-ac3.mkv", codec: "ac3")
        let preferences = prefs()
        let model = ready(url, preferences)
        XCTAssertTrue(model.engine is HybridEngine)
        XCTAssertNil(model.downmixUnavailableReason)
        model.setDownmixMode(.surroundCompatible)
        XCTAssertEqual((model.engine as? HybridEngine)?.downmixMode, .surroundCompatible)
        XCTAssertEqual(preferences.rememberedTracks(for: url)?.downmix, "surroundCompatible")
        spin(3)
        let stats = model.engine?.statistics()
        XCTAssertEqual(stats?.audioDownmix, "Dolby Surround-Compatible Stereo")
        XCTAssertTrue(stats?.audioPath?.contains("Dolby Surround-Compatible Stereo is on") == true || stats?.audioPath?.contains("PCM") == true, stats?.audioPath ?? "nil")
        model.shutdown()

        let again = ready(url, preferences)
        XCTAssertEqual(again.downmixMode, .surroundCompatible, "remembered with the file")
        XCTAssertEqual((again.engine as? HybridEngine)?.downmixMode, .surroundCompatible)
        again.setDownmixMode(.automatic)
        XCTAssertNil(preferences.rememberedTracks(for: url)?.downmix)
        again.shutdown()
    }

    func testNightDownmixTurnsNightModeOnForThatVideoOnly() throws {
        let url = try surroundMovie("choices-night.mkv", codec: "ac3")
        let model = ready(url, prefs())
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertFalse(engine.enhancementBox.nightMode)
        model.setDownmixMode(.night)
        XCTAssertTrue(engine.enhancementBox.nightMode, "Night Downmix evens out the loudness")
        XCTAssertFalse(model.preferences.nightMode, "the Night Mode setting itself is untouched")
        model.setDownmixMode(.stereo)
        XCTAssertFalse(engine.enhancementBox.nightMode)
        model.shutdown()
    }

    func testAStereoTrackSaysWhyThereIsNothingToFold() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try surroundMovie("choices-stereo.mkv", codec: "aac")   // 6 channels in aac works; make it stereo below
        _ = url
        let stereo = Fixtures.dir.appendingPathComponent("choices-stereo-only.mkv")
        if !FileManager.default.fileExists(atPath: stereo.path) {
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "3", stereo.path])
        }
        let model = ready(stereo, prefs())
        XCTAssertEqual(model.downmixUnavailableReason, "This audio track has no surround channels to fold")
        model.setDownmixMode(.night)
        XCTAssertEqual(model.downmixMode, .automatic, "nothing changes when there is nothing to fold")
        model.shutdown()
    }

    // MARK: Delay per output device

    func testADeviceDelayIsKeptPerDeviceClampedAndPersisted() {
        let defaults = MemoryDefaults()
        let audio = AudioSettings(defaults: defaults)
        XCTAssertEqual(audio.deviceDelay(for: "builtin"), 0)
        audio.setDeviceDelay(0.15, for: "bluetooth-1")
        audio.setDeviceDelay(99, for: "bluetooth-2")
        XCTAssertEqual(audio.deviceDelay(for: "bluetooth-1"), 0.15, accuracy: 0.0001)
        XCTAssertEqual(audio.deviceDelay(for: "bluetooth-2"), 5, "the same limit as the delay of a video")
        XCTAssertEqual(audio.deviceDelay(for: "builtin"), 0, "another device keeps its own")
        XCTAssertEqual(AudioSettings(defaults: defaults).deviceDelay(for: "bluetooth-1"), 0.15, accuracy: 0.0001, "remembered across launches")
        audio.setDeviceDelay(0, for: "bluetooth-1")
        XCTAssertNil(audio.deviceDelays["bluetooth-1"], "zero is not stored")
        audio.setDeviceDelay(.nan, for: "x")
        XCTAssertEqual(audio.deviceDelay(for: "x"), 0)
    }

    func testTheEngineGetsTheSumOfTheVideoDelayAndTheDeviceDelayAndTheStatisticsShowBoth() throws {
        let url = try surroundMovie("choices-delay.mkv", codec: "ac3")
        let preferences = prefs()
        let model = ready(url, preferences)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertNil(model.audioDelayStatistics, "no delay, no row")
        model.setAudioDelay(0.2)
        var device = AudioOutputDevice(uid: "test-bluetooth", name: "Test Bluetooth Speaker")
        device.isDefault = true
        preferences.audio.setDeviceDelay(0.15, for: device.uid)
        model.adoptOutputDeviceDelay(for: device)
        XCTAssertEqual(model.deviceAudioDelay, 0.15, accuracy: 0.0001)
        XCTAssertEqual(engine.audioDelay, 0.35, accuracy: 0.0001, "video +0.20 and output +0.15")
        XCTAssertEqual(preferences.rememberedTracks(for: url)?.audioDelay ?? 0, 0.2, accuracy: 0.0001, "only the video's own delay is remembered with the video")
        let line = try XCTUnwrap(model.audioDelayStatistics)
        XCTAssertTrue(line.contains("video +0.20 s") && line.contains("+0.15 s") && line.hasSuffix("= +0.35 s"), line)
        // The other device: its own delay (none), the sum goes back to the video's.
        model.adoptOutputDeviceDelay(for: AudioOutputDevice(uid: "builtin", name: "Speakers"))
        XCTAssertEqual(engine.audioDelay, 0.2, accuracy: 0.0001)
        model.shutdown()
    }
}
