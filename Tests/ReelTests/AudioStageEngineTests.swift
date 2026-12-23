import AVFoundation
import AudioToolbox
import CFFmpeg
import CoreMedia
import Darwin
import XCTest
@testable import Reel

/// The audio stage inside the two real audio paths: the extended engine's decoder (libavcodec PCM) and the native engine's tap, with generated
/// fixtures (ffmpeg), plus the loudness scan on real files, the audio-thread audit and the pass-through / output-device logic.
final class AudioStageEngineTests: XCTestCase {
    static let rate = 48_000.0

    /// A stereo file: `left` and `right` are ffmpeg aeval expressions of t.
    func stereoFile(_ name: String, left: String, right: String, ext: String = "wav", codec: [String] = ["-c:a", "pcm_f32le"], seconds: Double = 4, extra: [String] = []) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                                          "aevalsrc='\(left)|\(right)':channel_layout=stereo:sample_rate=48000:duration=\(seconds)"] + codec + extra + [url.path])
        try reelSkipUnless(ok && FileManager.default.fileExists(atPath: url.path), "ffmpeg could not build \(name)")
        return url
    }

    func controls(_ stereo: StereoMode = .stereo, _ eq: EqualizerCurve = .flat, normalize: Bool = false, gain: Double? = nil) -> AudioEnhancementBox {
        let box = AudioEnhancementBox()
        box.stage.apply(stereoMode: stereo, equalizer: eq, normalize: normalize, passThrough: false)
        if let gain { box.stage.setNormalization(gainDB: gain) }
        return box
    }

    static func level(_ samples: [Float], channels: Int, channel: Int, from: Double = 1, to: Double = 3) -> Double {
        AudioDynamicsTests.level(samples, channels: channels, channel: channel, from: Int(from * rate), to: min(Int(to * rate), samples.count / channels))
    }

    func tapRead(_ url: URL, box: AudioEnhancementBox?) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                       AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 2]
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        if let box { output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box) }
        return try await ReaderSupport.floatSamples(from: output, reader: reader)
    }

    // MARK: Equalizer, both paths

    func testTheEqualizerReachesTheExtendedDecoderAndMatchesTheReference() throws {
        let tone = "0.1*sin(2*PI*440*t)"
        let url = try stereoFile("stage-tone", left: tone, right: tone)
        let plain = try AudioOutputTests.probe(url)
        let curve = EqualizerCurve(enabled: true, preampDB: -2, gains: [0, 0, 0, 6, 6, 0, 0, 0, 0, 0])
        let processed = try AudioOutputTests.probe(url, enhancement: controls(.stereo, curve))
        XCTAssertEqual(processed.samples.count, plain.samples.count)
        let gain = Self.level(processed.samples, channels: 2, channel: 0) - Self.level(plain.samples, channels: 2, channel: 0)
        XCTAssertEqual(gain, curve.response(at: 440, sampleRate: Self.rate), accuracy: 0.1)
    }

    func testTheNativeTapMatchesTheExtendedPathWithinATenthOfADecibel() async throws {
        let tone = "0.1*sin(2*PI*440*t)"
        let url = try stereoFile("stage-tone-aac", left: tone, right: tone, ext: "m4a", codec: ["-c:a", "aac", "-b:a", "192k"])
        let curve = EqualizerPreset.rock.curve
        let box = controls(.stereo, curve)
        let plainTap = try await tapRead(url, box: nil)
        let tapped = try await tapRead(url, box: box)
        XCTAssertEqual(tapped.count, plainTap.count)
        let tapGain = Self.level(tapped, channels: 2, channel: 0) - Self.level(plainTap, channels: 2, channel: 0)
        let plainExt = try AudioOutputTests.probe(url)
        let extended = try AudioOutputTests.probe(url, enhancement: controls(.stereo, curve))
        let extendedGain = Self.level(extended.samples, channels: 2, channel: 0) - Self.level(plainExt.samples, channels: 2, channel: 0)
        XCTAssertEqual(tapGain, extendedGain, accuracy: 0.1, "tap \(tapGain) dB, decoder \(extendedGain) dB")
        XCTAssertEqual(tapGain, curve.response(at: 440, sampleRate: Self.rate), accuracy: 0.15)
    }

    func testStereoModesThroughBothPaths() async throws {
        let url = try stereoFile("stage-lonly", left: "0.2*sin(2*PI*440*t)", right: "0", ext: "m4a", codec: ["-c:a", "aac", "-b:a", "192k"])
        for (mode, leftSilent, rightSilent) in [(StereoMode.stereo, false, true), (.swap, true, false), (.right, true, true), (.left, false, false), (.mono, false, false)] {
            let box = controls(mode)
            let decoded = try AudioOutputTests.probe(url, enhancement: box)
            let tapped = try await tapRead(url, box: controls(mode))
            for (name, samples) in [("decoder", decoded.samples), ("tap", tapped)] {
                let l = Self.level(samples, channels: 2, channel: 0), r = Self.level(samples, channels: 2, channel: 1)
                XCTAssertEqual(l < -70, leftSilent, "\(mode.title) \(name): left \(l) dB")
                XCTAssertEqual(r < -70, rightSilent, "\(mode.title) \(name): right \(r) dB")
                if mode == .mono { XCTAssertEqual(l, r, accuracy: 0.05, name); XCTAssertEqual(l, -14 - 6.02, accuracy: 0.3, "mono halves a one-sided signal") }
            }
        }
    }

    func testEverythingOffThroughTheDecoderIsBitIdenticalToNoStage() throws {
        let tone = "0.3*sin(2*PI*997*t)"
        let url = try stereoFile("stage-bypass", left: tone, right: "0.2*sin(2*PI*220*t)")
        let without = try AudioOutputTests.probe(url)
        let with = try AudioOutputTests.probe(url, enhancement: AudioEnhancementBox())
        XCTAssertEqual(with.samples.map(\.bitPattern), without.samples.map(\.bitPattern))
        // The same with the stage's own switches present but flat/stereo/off.
        let flat = try AudioOutputTests.probe(url, enhancement: controls(.stereo, EqualizerCurve(enabled: true)))
        XCTAssertEqual(flat.samples.map(\.bitPattern), without.samples.map(\.bitPattern))
    }

    func testEverythingOffThroughTheTapIsBitIdentical() async throws {
        let url = try stereoFile("stage-bypass-aac", left: "0.3*sin(2*PI*997*t)", right: "0.2*sin(2*PI*220*t)", ext: "m4a", codec: ["-c:a", "aac", "-b:a", "192k"])
        let (plain, tapped) = try await ReaderSupport.wholeReadings({ try await self.tapRead(url, box: nil) },
                                                                    { try await self.tapRead(url, box: self.controls(.stereo, EqualizerCurve(enabled: true))) })
        XCTAssertEqual(tapped.count, plain.count)
        let differing = zip(tapped, plain).enumerated().filter { $0.element.0.bitPattern != $0.element.1.bitPattern }
        XCTAssertEqual(differing.count, 0, "first difference at \(differing.first?.offset ?? -1): \(differing.first?.element ?? (0, 0))")
    }

    func testTheTapIsInstalledForTheNewSwitchesAndPassThroughTurnsThemOff() {
        let box = AudioEnhancementBox()
        XCTAssertFalse(box.isActive)
        box.stage.apply(stereoMode: .mono, equalizer: .flat, normalize: false, passThrough: false)
        XCTAssertTrue(box.isActive)
        box.stage.apply(stereoMode: .stereo, equalizer: EqualizerPreset.rock.curve, normalize: false, passThrough: false)
        XCTAssertTrue(box.isActive)
        box.stage.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false)
        XCTAssertTrue(box.isActive)
        box.nightMode = true
        box.stage.apply(stereoMode: .swap, equalizer: EqualizerPreset.rock.curve, normalize: true, passThrough: true)
        XCTAssertFalse(box.isActive, "while passing through nothing may touch the samples, and Dolby stays compressed")
        XCTAssertFalse(box.enhancementsOn)
    }

    // MARK: Normalization on real files

    func testTheScannerReadsTagsWithoutScanning() throws {
        let url = try stereoFile("stage-tagged", left: "0.05*sin(2*PI*997*t)", right: "0.05*sin(2*PI*997*t)", ext: "flac", codec: ["-c:a", "flac"], seconds: 3,
                                 extra: ["-metadata", "REPLAYGAIN_TRACK_GAIN=-6.50 dB"])
        let result = try LoudnessScanner(url: url, streamIndex: nil).run()
        XCTAssertEqual(result.tag?.lufs ?? 0, -18 + 6.5, accuracy: 1e-6)
        XCTAssertEqual(result.tag?.source, "ReplayGain tag")
        XCTAssertTrue(result.blocks.isEmpty, "a tagged file is not scanned")
    }

    func testTheScannerMeasuresAShortFileWhole() throws {
        // 997 Hz at -23 dBFS on both channels = -23 LUFS.
        let a = pow(10, -23.0 / 20)
        let tone = "\(a)*sin(2*PI*997*t)"
        let url = try stereoFile("stage-r128", left: tone, right: tone, ext: "flac", codec: ["-c:a", "flac"], seconds: 30)
        let result = try LoudnessScanner(url: url, streamIndex: nil).run()
        XCTAssertNil(result.tag)
        XCTAssertEqual(result.scannedSeconds, 30, accuracy: 1)
        XCTAssertEqual(Loudness.integrated(result.blocks) ?? 0, -23, accuracy: 0.2)
    }

    func testTheScannerSamplesALongFileWithinItsBudgetAndStaysAccurate() throws {
        // 20 minutes of a steady -20 LUFS tone: 12 stretches of 15 s, never more than the budget, and fast.
        let a = pow(10, -20.0 / 20)
        let tone = "\(a)*sin(2*PI*997*t)"
        let url = try stereoFile("stage-long", left: tone, right: tone, ext: "flac", codec: ["-c:a", "flac"], seconds: 1200)
        let scanner = try LoudnessScanner(url: url, streamIndex: nil)
        let result = scanner.run()
        XCTAssertLessThanOrEqual(result.scannedSeconds, LoudnessScanner.budgetSeconds + 5)
        XCTAssertGreaterThan(result.scannedSeconds, 100)
        XCTAssertEqual(Loudness.integrated(result.blocks) ?? 0, -20, accuracy: 0.2)
        XCTAssertLessThan(result.elapsed, 30, "a bounded scan is quick")
        print("scan of 20 minutes: \(String(format: "%.2f", result.elapsed)) s for \(Int(result.scannedSeconds)) s of sound")
    }

    func testACancelledScanStopsAtOnce() throws {
        let tone = "0.1*sin(2*PI*997*t)"
        let url = try stereoFile("stage-cancel", left: tone, right: tone, ext: "flac", codec: ["-c:a", "flac"], seconds: 600)
        let token = IOInterruptToken()
        let scanner = try LoudnessScanner(url: url, streamIndex: nil, interrupt: token)
        token.cancel()
        let result = scanner.run()
        XCTAssertLessThan(result.scannedSeconds, 20)
    }

    // MARK: The audio thread

    /// Counts the allocations the stage makes on its thread (the same audit as `--audio-stage-report`). A debug build allocates inside unspecialized
    /// generic iterators, so the proof is only valid optimized; the release run of the report is saved with the round's notes.
    func testTheStageAllocatesNothingOnTheAudioThread() throws {
        #if DEBUG
        throw reelSkip("allocation audit is only meaningful in an optimized build: run Reel --audio-stage-report from a release build")
        #else
        let audit = try XCTUnwrap(AudioStageReport.allocationAudit(), "malloc_logger is not exported on this system")
        for (label, count) in audit { XCTAssertEqual(count, 0, "\(label) allocated \(count) times on the audio thread") }
        #endif
    }

    func testTheAudioThreadNeverWaitsForTheSettingsLock() {
        let controls = AudioStageControls()
        // While the main thread holds the lock, the audio thread's try returns nil at once instead of waiting.
        let started = Date()
        var got = 0, missed = 0
        controls.holdForTesting {
            for _ in 0..<1000 { if controls.trySnapshot() == nil { missed += 1 } else { got += 1 } }
        }
        XCTAssertEqual(missed, 1000)
        XCTAssertEqual(got, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertNotNil(controls.trySnapshot())
    }

    func testSeekResetsTheFiltersAndTheMeter() {
        let box = AudioEnhancementBox()
        box.stage.apply(stereoMode: .stereo, equalizer: EqualizerPreset.bassBoost.curve, normalize: true, passThrough: false)
        let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: box.stage)
        var loud = AudioStageReport.signal(channels: 2, frames: 4800, rate: Self.rate)
        loud.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }
        stage.resetFilters()
        var again = AudioStageReport.signal(channels: 2, frames: 4800, rate: Self.rate)
        again.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }
        let fresh = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: box.stage)
        var reference = AudioStageReport.signal(channels: 2, frames: 4800, rate: Self.rate)
        reference.withUnsafeMutableBufferPointer { fresh.process(interleaved: $0.baseAddress!, frames: 4800) }
        // The equalizer's glide continues after a reset (it is a setting, not signal history), so compare the filter output after both have settled.
        XCTAssertEqual(Array(again[(4800 * 2 - 400)...]), Array(reference[(4800 * 2 - 400)...]), accuracy: 0.05)
    }

    func testAChannelCountOrRateChangeBuildsAFreshStageWithTheSameSettings() {
        let box = AudioEnhancementBox()
        box.stage.apply(stereoMode: .swap, equalizer: EqualizerPreset.rock.curve, normalize: false, passThrough: false)
        for (rate, roles, channels) in [(48_000.0, AudioChannelRoles.stereo(), 2), (44_100.0, AudioChannelRoles.stereo(), 2), (48_000.0, AudioChannelRoles.full(mask: 0x3F, channels: 6), 6), (96_000.0, AudioChannelRoles.full(mask: 0x63F, channels: 8), 8)] {
            let stage = AudioStage(sampleRate: rate, roles: roles, controls: box.stage)
            var samples = AudioStageReport.signal(channels: channels, frames: 2048, rate: rate)
            samples.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 2048) }
            XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 1 }, "\(rate) Hz \(channels) ch")
        }
    }

    // MARK: Output device

    func device(_ uid: String, _ name: String, formats: [EncodedAudioFormat] = [], isDefault: Bool = false) -> AudioOutputDevice {
        AudioOutputDevice(uid: uid, name: name, transport: "HDMI", channels: 8, sampleRate: 48_000, encodedFormats: formats, isDefault: isDefault)
    }

    func testTheChosenDeviceIsUsedWhilePresentAndTheDefaultWhenGone() {
        let speakers = device("A", "Speakers", isDefault: true), tv = device("B", "TV")
        XCTAssertEqual(AudioOutputChoice.resolve(remembered: nil, available: [speakers, tv]), .init(effectiveUID: nil, missing: false))
        XCTAssertEqual(AudioOutputChoice.resolve(remembered: "B", available: [speakers, tv]), .init(effectiveUID: "B", missing: false))
        let gone = AudioOutputChoice.resolve(remembered: "B", available: [speakers])
        XCTAssertEqual(gone, .init(effectiveUID: nil, missing: true))
        XCTAssertEqual(AudioOutputChoice.message(from: .init(effectiveUID: "B", missing: false), to: gone, remembered: "B", available: [speakers]), "Output device gone: playing on the System Default")
        let back = AudioOutputChoice.resolve(remembered: "B", available: [speakers, tv])
        XCTAssertEqual(AudioOutputChoice.message(from: gone, to: back, remembered: "B", available: [speakers, tv]), "Output: TV")
        XCTAssertNil(AudioOutputChoice.message(from: back, to: back, remembered: "B", available: [speakers, tv]))
        XCTAssertEqual(AudioOutputChoice.title(remembered: "B", available: [speakers]), "Unavailable device")
        XCTAssertEqual(AudioOutputChoice.title(remembered: nil, available: [speakers]), "System Default")
    }

    @MainActor
    func testTheDeviceListFollowsAnInjectedSource() {
        final class Fake: AudioDeviceSource {
            var list: [AudioOutputDevice] = []
            var onChange: (@MainActor () -> Void)?
            func devices() -> [AudioOutputDevice] { list }
        }
        let fake = Fake()
        fake.list = [device("A", "Speakers", isDefault: true)]
        let devices = AudioOutputDevices(source: fake)
        XCTAssertEqual(devices.devices.map(\.uid), ["A"])
        var told = 0
        let token = devices.observe { told += 1 }
        fake.list.append(device("B", "TV"))
        fake.onChange?()
        XCTAssertEqual(devices.devices.map(\.uid), ["A", "B"])
        XCTAssertEqual(told, 1)
        fake.onChange?()
        XCTAssertEqual(told, 1, "an unchanged list does not notify")
        devices.remove(token)
        fake.list.removeAll()
        fake.onChange?()
        XCTAssertEqual(told, 1)
    }

    func testTheRealDeviceListHasTheDefaultOutputAndNeverChangesIt() throws {
        let before = AudioDeviceReader.defaultOutputID()
        let devices = AudioDeviceReader.outputDevices()
        try reelSkipUnless(!devices.isEmpty, "no audio output on this machine")
        XCTAssertEqual(devices.filter(\.isDefault).count, 1)
        XCTAssertTrue(devices.allSatisfy { !$0.uid.isEmpty && !$0.name.isEmpty && $0.channels > 0 })
        XCTAssertEqual(AudioDeviceReader.defaultOutputID(), before, "reading the list does not change the system default")
    }

    /// Found by the stress soak (seed 3400): choosing a device and then System Default again raised an exception inside AVSampleBufferAudioRenderer,
    /// which does not take a nil device. The extended engine goes back to the default on a fresh renderer and keeps playing.
    @MainActor
    func testBackToSystemDefaultOnTheExtendedEngineDoesNotCrashAndKeepsPlaying() throws {
        let device = try XCTUnwrap(AudioDeviceReader.outputDevices().first, "no output device")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mkv")
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.load()
        func spin(_ seconds: Double, until: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        spin(5) { engine.diagnostics.audioBuffers > 0 }
        engine.play()
        spin(4) { engine.currentTime > 0.4 }
        engine.setAudioOutputDevice(uid: device.uid)
        XCTAssertEqual(engine.audioRenderer.audioOutputDeviceUniqueID, device.uid)
        engine.setAudioOutputDevice(uid: nil)
        XCTAssertNil(engine.audioRenderer.audioOutputDeviceUniqueID, "a fresh renderer follows the system default")
        let resumed = engine.currentTime
        spin(4) { engine.currentTime > resumed + 0.5 }
        XCTAssertGreaterThan(engine.currentTime, resumed + 0.3, "playback continues after the switch")
        engine.shutdown()
    }

    func testTheDeviceReachesBothPlayers() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let devices = AudioDeviceReader.outputDevices()
        let target = try XCTUnwrap(devices.first, "no output device")
        let renderer = AVSampleBufferAudioRenderer()
        renderer.audioOutputDeviceUniqueID = target.uid
        XCTAssertEqual(renderer.audioOutputDeviceUniqueID, target.uid)
        let player = AVPlayer()
        player.audioOutputDeviceUniqueID = target.uid
        XCTAssertEqual(player.audioOutputDeviceUniqueID, target.uid)
        player.audioOutputDeviceUniqueID = nil
        XCTAssertNil(player.audioOutputDeviceUniqueID)
    }

    // MARK: Pass-through

    func testPassThroughOnlyEngagesForADeviceThatAdvertisesTheTracksFormat() {
        let plain = device("A", "Speakers", isDefault: true)
        let receiver = device("R", "Receiver", formats: [.ac3, .eac3, .dts, .trueHD])
        let ac3Only = device("C", "Soundbar", formats: [.ac3])
        XCTAssertEqual(AudioPassThrough.status(switchOn: false, device: receiver, codec: "eac3", downmixToStereo: false), .off)
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: plain, codec: "eac3", downmixToStereo: false), .unavailable("Speakers does not advertise Dolby Digital"))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: nil, codec: "eac3", downmixToStereo: false), .unavailable("No audio output is connected"))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "eac3", downmixToStereo: false), .engaged(.eac3))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "ac3", downmixToStereo: false), .engaged(.ac3))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: ac3Only, codec: "eac3", downmixToStereo: false), .notThisTrack("Soundbar does not advertise Dolby Digital Plus, so it plays decoded"))
        // DTS and TrueHD are never sent, even to a device that lists them: nothing in Reel can send them, so it says so.
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "dts", downmixToStereo: false), .notThisTrack("DTS cannot be sent untouched from a Mac, so it plays decoded"))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "truehd", downmixToStereo: false), .notThisTrack("Dolby TrueHD cannot be sent untouched from a Mac, so it plays decoded"))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "aac", downmixToStereo: false), .notThisTrack("This track is not Dolby Digital, so it plays decoded"))
        XCTAssertEqual(AudioPassThrough.status(switchOn: true, device: receiver, codec: "eac3", downmixToStereo: true), .notThisTrack("Downmix to stereo is on in Settings, so it plays decoded"))
        XCTAssertNil(AudioPassThrough.offer(devices: [receiver, plain]))
        XCTAssertEqual(AudioPassThrough.offer(devices: [plain]), "No output advertises Dolby Digital")
        XCTAssertEqual(AudioPassThrough.offer(devices: []), "No audio output is connected")
    }

    func testEncodedFormatCodesAreRecognized() {
        XCTAssertEqual(EncodedAudioFormat.from(formatID: kAudioFormat60958AC3), .ac3)
        XCTAssertEqual(EncodedAudioFormat.from(formatID: kAudioFormatAC3), .ac3)
        XCTAssertEqual(EncodedAudioFormat.from(formatID: kAudioFormatEnhancedAC3), .eac3)
        XCTAssertEqual(EncodedAudioFormat.from(formatID: EncodedAudioFormat.fourCC("dtsc")), .dts)
        XCTAssertEqual(EncodedAudioFormat.from(formatID: EncodedAudioFormat.fourCC("mlpa")), .trueHD)
        XCTAssertNil(EncodedAudioFormat.from(formatID: kAudioFormatLinearPCM))
        XCTAssertEqual(EncodedAudioFormat.name(of: kAudioFormatAC3), "'ac-3'")
    }

    func testThePassThroughReportListsEveryDeviceAndSaysWhatIsNotSent() {
        let text = AudioStageReport.passThroughText()
        XCTAssertTrue(text.contains("System decoders"))
        XCTAssertTrue(text.contains("Output devices:"))
        XCTAssertTrue(text.contains("DTS, DTS-HD and Dolby TrueHD: not sent as they are"))
        XCTAssertTrue(text.contains("has not been heard"))
        for device in AudioDeviceReader.outputDevices() { XCTAssertTrue(text.contains(device.uid), device.name) }
    }

    func testTheStageReportCoversEveryFeatureAtBothLayouts() {
        let text = AudioStageReport.stageText(media: nil)
        for feature in ["everything off", "stereo mode (mono)", "equalizer (Rock", "normalize volume", "night mode", "all of them"] { XCTAssertTrue(text.contains(feature), feature) }
        XCTAssertTrue(text.contains("stereo") && text.contains("7.1"))
        XCTAssertTrue(text.contains("stereo mode → equalizer + preamp → Karaoke → Stereo Widener → Crossfeed → normalization gain → Compressor → dialogue boost → night mode compressor → volume boost → limiter"))
    }

    // MARK: Speed and pitch

    func testPitchIsAlwaysKeptAndTheAlgorithmFollowsTheSpeed() {
        for rate: Float in [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2, 3, 4, 8] {
            for audioOnly in [false, true] {
                let algorithm = AudioPitchPolicy.algorithm(rate: rate, audioOnly: audioOnly)
                XCTAssertNotEqual(algorithm, .varispeed, "\(rate)×")
                XCTAssertTrue(algorithm == .timeDomain || algorithm == .spectral)
            }
        }
        XCTAssertEqual(AudioPitchPolicy.algorithm(rate: 1.25, audioOnly: true), .spectral)
        XCTAssertEqual(AudioPitchPolicy.algorithm(rate: 1.25, audioOnly: false), .timeDomain)
        XCTAssertEqual(AudioPitchPolicy.algorithm(rate: 2, audioOnly: true), .timeDomain)
        XCTAssertNil(AudioPitchPolicy.describe(rate: 1, audioOnly: false))
        XCTAssertNotNil(AudioPitchPolicy.describe(rate: 2, audioOnly: false))
    }

    /// What AVPlayer really does to a 1 kHz tone at other speeds, read after the time-pitch stage (a post-effects tap): the tone stays at 1 kHz.
    @MainActor
    func testAVPlayerKeepsThePitchAtOtherSpeeds() async throws {
        let url = try stereoFile("stage-pitch", left: "0.2*sin(2*PI*1000*t)", right: "0.2*sin(2*PI*1000*t)", ext: "m4a", codec: ["-c:a", "aac", "-b:a", "192k"], seconds: 12)
        for (rate, algorithm) in [(Float(0.5), AVAudioTimePitchAlgorithm.timeDomain), (2, .timeDomain), (4, .timeDomain), (1.25, .spectral)] {
            guard let measured = try await pitchAfterTimeStretch(url, rate: rate, algorithm: algorithm) else { throw reelSkip("AVPlayer did not deliver audio to a tap here (no output device?)") }
            print("PITCH \(rate)x \(algorithm.rawValue): \(String(format: "%.1f", measured)) Hz")
            XCTAssertEqual(measured, 1000, accuracy: 25, "\(rate)× with \(algorithm.rawValue): the tone came out at \(measured) Hz")
        }
    }

    /// Plays `url` at `rate` and measures the dominant frequency of the sound a post-effects tap sees; nil when no sound came through.
    @MainActor
    private func pitchAfterTimeStretch(_ url: URL, rate: Float, algorithm: AVAudioTimePitchAlgorithm) async throws -> Double? {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let recorder = PitchRecorder()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: Unmanaged.passRetained(recorder).toOpaque(),
            init: { _, info, out in out.pointee = info },
            finalize: { tap in Unmanaged<PitchRecorder>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() }, prepare: { tap, _, format in
                Unmanaged<PitchRecorder>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().rate = format.pointee.mSampleRate
            }, unprepare: nil,
            process: { tap, frames, _, list, framesOut, flags in
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, list, flags, &range, framesOut) == noErr else { return }
                let r = Unmanaged<PitchRecorder>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                guard let first = buffers.first, let data = first.mData else { return }
                let channels = max(Int(first.mNumberChannels), 1)
                let count = Int(framesOut.pointee)
                let floats = data.assumingMemoryBound(to: Float.self)
                for i in 0..<count { r.append(floats[i * channels]) }
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr, let tap else { return nil }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = algorithm
        item.audioMix = mix
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.rate = rate
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, recorder.count < 48_000 { try await Task.sleep(nanoseconds: 100_000_000) }
        player.pause()
        // The tap keeps its recorder alive until the system finalizes it (a recorder that was freed while the player was still being torn down
        // crashed the test process about one run in three); the item is let go before the numbers are read.
        player.replaceCurrentItem(with: nil)
        guard recorder.count >= 24_000 else { return nil }
        return recorder.dominantFrequency()
    }
}

/// Collects mono samples from a tap and finds the strongest frequency (zero crossings over the middle of the recording).
private final class PitchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    var rate = 48_000.0

    func append(_ x: Float) { lock.lock(); samples.append(x); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return samples.count }

    func dominantFrequency() -> Double {
        lock.lock(); defer { lock.unlock() }
        let middle = Array(samples[(samples.count / 4)..<(samples.count * 3 / 4)])
        var crossings = 0
        for i in 1..<middle.count where (middle[i - 1] < 0) != (middle[i] < 0) { crossings += 1 }
        return Double(crossings) / 2 / (Double(middle.count) / rate)
    }
}

private func XCTAssertEqual(_ a: [Float], _ b: [Float], accuracy: Float, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, file: file, line: line)
    for (x, y) in zip(a, b) where abs(x - y) > accuracy {
        XCTFail("\(x) is not within \(accuracy) of \(y)", file: file, line: line)
        return
    }
}
