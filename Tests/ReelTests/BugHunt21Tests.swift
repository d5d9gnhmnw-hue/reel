import AVFoundation
import AudioToolbox
import CoreMedia
import XCTest
@testable import Reel

/// Round 21 (0.1.25 work): Night Mode and Dialogue Boost under awkward conditions.
@MainActor
final class BugHunt21ToggleTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var ended = 0
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ended += 1 }
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }
    private let events = Events()

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func clip(audio: String = "aac", seconds: Double = 14) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("bh21-\(audio)-\(Int(seconds)).mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", audio], seconds: seconds)
    }

    private func engine(_ url: URL) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.load()
        spin(6) { e.diagnostics.audioBuffers > 0 }
        return e
    }

    /// With the sound delayed (audio later than the picture), the sound that belongs at the restart point comes from before it. The
    /// demuxer landed on the keyframe before the restart point only, so up to the delay of sound went missing after every restart.
    func testAPositiveAudioDelayDoesNotLeaveASilentGapAfterARestart() throws {
        let e = try engine(try clip())
        e.audioDelay = 0.3
        e.play()
        spin(3) { e.currentTime > 1.0 }
        var worst = 0.0
        // keyframes every 0.5 s: 0.05 s after one is the worst case for a 0.3 s delay.
        for target in [1.55, 2.55, 3.55, 4.55] {
            e.seek(to: target)
            spin(4) { e.firstAudioTimestamp.map { $0 > target - 0.1 } ?? false }
            let first = try XCTUnwrap(e.firstAudioTimestamp)
            worst = max(worst, first - target)
        }
        XCTAssertLessThan(worst, 0.06, "first sound lands within a buffer of the restart point (worst gap \(worst) s)")
        e.shutdown()
    }

    /// The Dolby compressed to PCM switch (a switch turning on or off) keeps the audio track, delay, volume, mute and the downmix setting.
    func testTheDolbySwitchKeepsTheViewersChoices() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-two-audio.mkv", ["-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                                                          "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a:0", "ac3", "-ac:a:0", "6", "-c:a:1", "ac3", "-ac:a:1", "6"], seconds: 10)
        for downmix in [false, true] {
            var options = EngineOptions()
            options.downmixToStereo = downmix
            let e = try HybridEngine(url: url, options: options)
            e.delegate = events
            e.load()
            spin(6) { e.diagnostics.audioBuffers > 0 }
            let second = try XCTUnwrap(e.audioTracks.last?.id)
            e.selectAudioTrack(second)
            spin(3) { e.diagnostics.audioBuffers > 0 }
            e.audioDelay = 0.2
            e.volume = 0.4
            e.isMuted = true
            e.play()
            spin(3) { e.currentTime > 1.0 }
            let layout = e.audioOutputSummary
            let spatial = e.audioSpatialSummary
            for (night, dialogue) in [(true, true), (false, false), (false, true), (false, false)] {
                e.setAudioEnhancement(night: night, dialogue: dialogue)
                spin(3) { e.diagnostics.audioBuffers > 0 && e.firstAudioTimestamp != nil }
                spin(0.3)
                XCTAssertEqual(e.selectedAudioTrackID, second, "downmix \(downmix) night \(night) dialogue \(dialogue): track")
                XCTAssertEqual(e.audioDelay, 0.2)
                XCTAssertEqual(e.volume, 0.4)
                XCTAssertTrue(e.isMuted)
                XCTAssertEqual(e.audioSpatialSummary, spatial)
                if downmix { XCTAssertEqual(e.audioOutputSummary, layout, "stays a stereo downmix") }
                else if !night && !dialogue { XCTAssertEqual(e.audioOutputSummary, layout, "back on the system decoder with the same 5.1 layout") }
                else { XCTAssertTrue(e.audioOutputSummary?.contains("PCM float 6 ch") ?? false, "5.1 survives the switch to PCM: \(e.audioOutputSummary ?? "nil")") }
                XCTAssertTrue(e.isPlaying)
            }
            e.shutdown()
        }
    }
    /// A switch at the very end of a file neither replays it nor reports the end twice.
    func testASwitchAtTheEndOfTheFileDoesNotReplayIt() throws {
        let e = try engine(try clip(seconds: 4))
        e.play()
        spin(3) { e.currentTime > 3.6 }
        e.setAudioEnhancement(night: true, dialogue: false)
        spin(5) { self.events.ended > 0 }
        XCTAssertEqual(events.ended, 1)
        XCTAssertFalse(e.isPlaying)
        let atEnd = e.currentTime
        e.setAudioEnhancement(night: false, dialogue: false)
        spin(1.5)
        e.setAudioEnhancement(night: false, dialogue: true)
        spin(1.5)
        XCTAssertEqual(events.ended, 1, "no second end")
        XCTAssertFalse(e.isPlaying, "paused at the end stays paused")
        XCTAssertEqual(e.currentTime, atEnd, accuracy: 0.05)
        e.shutdown()
    }
    /// A seek throws the compressor's state away (the level of what played before says nothing about what plays now), and the statistics row
    /// is filled while paused (the pipeline is filled ahead).
    func testASeekStartsTheCompressorOverAndPausedStatisticsAreFilled() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-loudquiet.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac",
                                                           "-af", "volume='if(lt(t,4),4,0.02)':eval=frame"], seconds: 8)
        let e = try engine(url)
        e.setAudioEnhancement(night: true, dialogue: false)
        e.play()
        spin(5) { e.currentTime > 3.0 }
        let loud = try XCTUnwrap(e.audioEnhancementReadout.gainDB)
        XCTAssertLessThan(loud, 0, "the loud passage is pulled down")
        e.pause()
        e.seek(to: 5.5)
        spin(3) { (e.audioEnhancementReadout.gainDB ?? -99) > 5 }
        XCTAssertGreaterThan(e.audioEnhancementReadout.gainDB ?? -99, 5.5, "right after the seek the quiet passage gets its full make-up gain")
        XCTAssertTrue(e.statistics().audioNightMode?.contains("gain +") ?? false, "paused: \(e.statistics().audioNightMode ?? "nil")")
        e.shutdown()
    }

    func testThePausedRowSaysWhenTheGainOnlyShowsWhilePlaying() {
        let empty = AudioEnhancementBox.Readout()
        XCTAssertEqual(AudioEnhancementText.night(on: true, readout: empty, paused: true), "On · the gain shows while playing")
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: empty, paused: true), "On · what it finds shows while playing")
        XCTAssertEqual(AudioEnhancementText.night(on: true, readout: empty), "On · waiting for audio")
        XCTAssertNil(AudioEnhancementText.night(on: false, readout: empty, paused: true))
    }
    /// Switching either enhancement on and off over and over, at several speeds and with the sound moved either way, never moves the playhead
    /// by more than a frame and always restarts the sound at the playhead (within one buffer, plus the audio delay).
    func testTogglesNeverMoveThePlayheadOrMisplaceTheSound() throws {
        for (rate, delay) in [(Float(0.5), 0.0), (2, 0.0), (1, 0.3), (1, -0.3)] {
            let e = try engine(try clip())
            e.rate = rate
            e.audioDelay = delay
            e.play()
            spin(3) { e.currentTime > 1.0 }
            var worstJump = 0.0
            var worstSound = 0.0
            for i in 0..<6 {
                spin(0.3)
                let before = e.currentTime
                if i % 2 == 0 { e.setAudioEnhancement(night: !e.enhancementBox.nightMode, dialogue: e.enhancementBox.dialogueBoost) }
                else { e.setAudioEnhancement(night: e.enhancementBox.nightMode, dialogue: !e.enhancementBox.dialogueBoost) }
                let after = e.currentTime
                worstJump = max(worstJump, abs(after - before))
                spin(3) { e.firstAudioTimestamp != nil && e.diagnostics.audioBuffers > 0 && e.currentTime > after + 0.05 }
                if let first = e.firstAudioTimestamp { worstSound = max(worstSound, abs(first - after)) }
            }
            XCTAssertLessThan(worstJump, 1.0 / 30, "rate \(rate) delay \(delay): playhead jump")
            XCTAssertLessThan(worstSound, 0.06, "rate \(rate) delay \(delay): first sound after a toggle vs the restart point")
            e.shutdown()
        }
    }
}

@MainActor
final class BugHunt21NativeTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A stream the system's player taps nothing of used to ignore both switches without a word; the engine now says why.
    func testAStreamThatCannotBeTappedSaysSoInsteadOfIgnoringTheSwitches() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let dir = Fixtures.dir.appendingPathComponent("hls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let make = Process()
        make.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        make.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                          "-af", "volume=0.01", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-t", "6",
                          "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", dir.appendingPathComponent("index.m3u8").path]
        try make.run()
        make.waitUntilExit()
        try reelSkipUnless(make.terminationStatus == 0, "ffmpeg could not build an HLS fixture")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "18765", "--bind", "127.0.0.1", "-d", dir.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        spin(1.0)
        let engine = NativeEngine(url: URL(string: "http://127.0.0.1:18765/index.m3u8")!, info: nil)
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.load()
        engine.volume = 0
        engine.play()
        spin(8) { engine.audioEnhancementUnavailableReason != nil }
        XCTAssertFalse(engine.hasEnhancementTap, "nothing to tap in a stream")
        XCTAssertEqual(engine.audioEnhancementUnavailableReason, "Night Mode cannot be applied to streaming video")
        engine.setAudioEnhancement(night: false, dialogue: false)
        XCTAssertNil(engine.audioEnhancementUnavailableReason, "cleared with both off")
        engine.shutdown()
    }

    func testANativeSeekStartsTheCompressorOver() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // 0-4 s loud (-6 dB), 4-8 s quiet (-50 dB)
        let url = try Fixtures.make("bh21-loudquiet2.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume='if(lt(t,4),4,0.02)':eval=frame"], seconds: 8)
        let engine = NativeEngine(url: url, info: nil)
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.load()
        engine.volume = 0
        engine.play()
        spin(6) { engine.currentTime > 3.0 }
        engine.seek(to: 5.5)
        var samples: [String] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 1.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            samples.append(String(format: "%.1f", engine.audioEnhancementReadout.gainDB ?? -99))
        }
        let atHalfSecond = samples.dropFirst(12).prefix(1).compactMap(Double.init).first ?? -99
        XCTAssertGreaterThan(atHalfSecond, 5.3, "the gain of the loud passage before the seek must not carry over (\(samples.joined(separator: " ")))")
        engine.shutdown()
    }

    /// Continuous playback (any speed) never counts as a seek, so the detector is not started over in the middle of a scene.
    func testContinuousNativePlaybackDoesNotRestartTheDetector() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-steady.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=2"], seconds: 12)
        for rate: Float in [1, 0.5, 2] {
            // The rule only compares the times the system gives. On a crowded Mac the system itself can leave out a piece (once in about fifty full runs, Dec 23 2026: one jump at
            // half speed); a rule that is wrong sees jumps in every run. So one run of three without any must be found, and it must be exact.
            var seen: [(restarts: Int, starts: Int)] = []
            repeat { seen.append(try play(url, rate: rate)) } while seen.last!.restarts != seen.last!.starts && seen.count < 3
            XCTAssertGreaterThanOrEqual(seen.last!.starts, 1, "rate \(rate)")
            XCTAssertEqual(seen.last!.restarts, seen.last!.starts, "rate \(rate): only the start of the stream restarts the detector (\(seen))")
        }
    }

    /// Two seconds of the film at `rate`: how often the detector started over, and how often because the system began the stream (again).
    private func play(_ url: URL, rate: Float) throws -> (restarts: Int, starts: Int) {
        let engine = NativeEngine(url: url, info: nil)
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.load()
        engine.volume = 0
        engine.rate = rate
        let before = AudioDynamicsTap.restarts.withLock { $0 }, startsBefore = AudioDynamicsTap.systemStarts.withLock { $0 }
        engine.play()
        spin(10) { engine.audioEnhancementReadout.gainDB != nil }
        let t0 = engine.currentTime
        spin(4) { engine.currentTime > t0 + 2.0 * Double(rate) }
        let restarts = AudioDynamicsTap.restarts.withLock { $0 } - before, starts = AudioDynamicsTap.systemStarts.withLock { $0 } - startsBefore
        engine.shutdown()
        return (restarts, starts)
    }

    /// 200 open / switch on / close cycles: no tap, thread or large amount of memory is left behind.
    func testTwoHundredCyclesLeaveNoTapsThreadsOrMemory() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-cycle.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "96k"], seconds: 2)
        func rss() -> Int {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
            return Int(info.resident_size)
        }
        func cycle(_ i: Int) {
            let engine = NativeEngine(url: url, info: nil)
            engine.setAudioEnhancement(night: i % 2 == 0, dialogue: i % 2 == 1)
            engine.load()
            spin(3) { engine.hasEnhancementTap }
            if i % 5 == 0 { engine.volume = 0; engine.play(); spin(0.05) }
            if i % 3 == 0 { engine.setAudioEnhancement(night: false, dialogue: false) }
            engine.shutdown()
        }
        for i in 0..<20 { autoreleasepool { cycle(i) } }   // warm up
        spin(1)
        let threadsBefore = ThreadProbe.census()
        let memoryBefore = rss()
        let contextsBefore = AudioDynamicsTap.liveContexts.withLock { $0 }
        for i in 0..<200 { autoreleasepool { cycle(i) } }
        spin(3) { AudioDynamicsTap.liveContexts.withLock { $0 } <= contextsBefore }
        ThreadProbe.settle { ThreadProbe.census().total - threadsBefore.total <= 6 }
        let threadsAfter = ThreadProbe.census()
        let growth = (rss() - memoryBefore) / 1_048_576
        let leftover = AudioDynamicsTap.liveContexts.withLock { $0 } - contextsBefore
        XCTAssertLessThanOrEqual(leftover, 0, "every tap is finalized once its file is closed")
        XCTAssertLessThanOrEqual(threadsAfter.total - threadsBefore.total, 6, ThreadProbe.growth(from: threadsBefore, to: threadsAfter))
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived every engine")
        XCTAssertLessThan(growth, 60, "memory after 200 cycles")
    }


    // MARK: Channel counts through the tap

    private func read(_ url: URL, box: AudioEnhancementBox?, channels: Int) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                       AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: channels]
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        if let box { output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box) }
        let samples = try await ReaderSupport.floatSamples(from: output, reader: reader)
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        return samples
    }

    func testTheTapWorksOnOneChannelAndLeavesTheOthersToTheirOwnRoles() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // mono: Night Mode raises it, Dialogue Boost (no center) leaves every sample alone.
        let mono = try Fixtures.make("bh21-mono.m4a", ["-map", "1:a", "-c:a", "aac", "-ac", "1", "-b:a", "96k", "-af", "volume=0.01"], seconds: 3)
        let plain = try await read(mono, box: nil, channels: 1)
        let night = try await read(mono, box: AudioEnhancementBox(night: true), channels: 1)
        let level = { (x: [Float]) in AudioDynamicsTests.level(x, channels: 1, channel: 0, from: x.count - 48_000, to: x.count) }
        XCTAssertEqual(level(night) - level(plain), 6, accuracy: 0.4, "mono through the tap")
        let boosted = try await read(mono, box: AudioEnhancementBox(dialogue: true), channels: 1)
        XCTAssertEqual(boosted.map(\.bitPattern), plain.map(\.bitPattern), "no center channel: nothing is raised")
    }

    func testDialogueBoostRaisesTheTrueCenterOfAnEightChannelTrack() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = Fixtures.dir.appendingPathComponent("bh21-71.m4a")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        // 7.1 in FFmpeg's order FL FR FC LFE BL BR SL SR: tone on FC (300 Hz) and on SL (700 Hz), -30 dB; the rest silent.
        let expression = ["0", "0", "0.0316*sin(2*PI*300*t)", "0", "0", "0", "0.0316*sin(2*PI*700*t)", "0"].joined(separator: "|")
        if !FileManager.default.fileExists(atPath: url.path) {
            let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                                              "aevalsrc='\(expression)':channel_layout=7.1:sample_rate=48000:duration=3", "-c:a", "aac", "-b:a", "512k", url.path])
            try reelSkipUnless(ok, "ffmpeg could not build a 7.1 AAC fixture")
        }
        let plain = try await read(url, box: nil, channels: 8)
        let box = AudioEnhancementBox(dialogue: true)
        let boosted = try await read(url, box: box, channels: 8)
        XCTAssertEqual(boosted.count, plain.count)
        let from = 24_000, to = plain.count / 8 - 12_000
        var rises: [Double] = []
        var tones: [Int] = []
        for c in 0..<8 {
            let before = AudioDynamicsTests.level(plain, channels: 8, channel: c, from: from, to: to)
            let after = AudioDynamicsTests.level(boosted, channels: 8, channel: c, from: from, to: to)
            if before > -60 { tones.append(c); rises.append(after - before) }
        }
        XCTAssertEqual(tones.count, 2, "two channels carry a tone: \(tones)")
        XCTAssertEqual(rises.filter { abs($0 - 5) < 0.3 }.count, 1, "exactly the center rises by 5 dB, the side channel does not: rises \(rises) on channels \(tones)")
        XCTAssertEqual(rises.filter { abs($0) < 0.1 }.count, 1)
        XCTAssertEqual(box.readout.hadCenter, true)
    }

    /// Switching the audio track of a file with two tracks keeps the tap on the track that plays.
    func testSwitchingTheAudioTrackKeepsTheTapWorking() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-two-tracks.mp4", ["-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                                                            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac",
                                                            "-filter:a:0", "volume=0.1", "-filter:a:1", "volume=4"], seconds: 12)
        let engine = NativeEngine(url: url, info: nil)
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.load()
        engine.volume = 0
        engine.play()
        spin(8) { engine.audioEnhancementReadout.gainDB != nil && engine.audioTracks.count == 2 }
        XCTAssertEqual(engine.audioTracks.count, 2)
        spin(1)
        let first = try XCTUnwrap(engine.audioEnhancementReadout.gainDB)
        engine.selectAudioTrack(engine.audioTracks[1].id)
        spin(6) { (engine.audioEnhancementReadout.gainDB ?? 99) < first - 4 }
        let second = try XCTUnwrap(engine.audioEnhancementReadout.gainDB)
        engine.shutdown()
        XCTAssertLessThan(second, first - 4, "the louder second track is compressed: the tap follows the track that plays")
    }

    func testTheNativeRowSaysWhyItIsEmptyWhilePaused() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh21-quiet-native.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.02"], seconds: 6)
        let engine = NativeEngine(url: url, info: try Demuxer(url: url).info)
        engine.load()
        engine.volume = 0
        engine.play()
        spin(3) { engine.currentTime > 1.0 }
        engine.pause()
        engine.setAudioEnhancement(night: true, dialogue: false)
        spin(1.5)
        let row = engine.statistics().audioNightMode ?? "nil"
        XCTAssertTrue(row == "On · the gain shows while playing" || row.contains("gain"), row)
        engine.shutdown()
    }
}

// MARK: - The signal processing alone

final class BugHunt21DSPTests: XCTestCase {
    /// Measured, not a defect: a full-scale burst after a long silence meets the make-up gain before the compressor has reacted. The limiter bends
    /// it for a few milliseconds and nothing leaves above full scale. This pins the measured numbers so a change shows.
    func testAFullScaleBurstAfterLongSilenceStaysBelowFullScaleAndTheBendIsShort() {
        let rate = 48_000.0
        for db in [0.0, -6.0] {
            let d = AudioDynamics(sampleRate: rate, roles: .stereo())
            d.nightMode = true
            var silence = [Float](repeating: 0, count: Int(10 * rate) * 2)
            AudioDynamicsTests.run(d, &silence)
            var burst = AudioDynamicsTests.sine(db: db, hz: 1000, seconds: 0.2)
            let input = burst
            var gains: [Double] = []
            for f in 0..<(burst.count / 2) {
                burst.withUnsafeMutableBufferPointer { d.process(interleaved: $0.baseAddress! + f * 2, frames: 1) }
                gains.append(d.lastNetGainDB)
            }
            var peakBefore = 0.0
            var lastBent = 0
            for f in 0..<(burst.count / 2) {
                let pre = abs(Double(input[f * 2])) * pow(10, gains[f] / 20)
                peakBefore = max(peakBefore, pre)
                if pre > Double(SoftLimiter.knee) { lastBent = f }
            }
            XCTAssertLessThanOrEqual(burst.map { abs($0) }.max() ?? 0, 1.0)
            XCTAssertLessThan(Double(lastBent) / rate * 1000, 12, "\(db) dB burst: the limiter is active for less than 12 ms")
            XCTAssertLessThan(20 * log10(peakBefore), 6.2, "\(db) dB burst: the overshoot before the limiter is at most the make-up gain")
        }
    }
    /// One absurdly large sample (a corrupt stream) in the middle of quiet material used to push the detector, and with it the gain,
    /// down for seconds (1e6: 2.6 s, 1e30: never in 6 s). It is a click, not a mute.
    func testOneCorruptSampleDoesNotMuteTheNextSeconds() {
        let rate = 48_000.0
        for hostile in [8.0, 100.0, 1e6, 1e30, Double(Float.greatestFiniteMagnitude)] {
            let d = AudioDynamics(sampleRate: rate, roles: .stereo())
            d.nightMode = true
            var quiet = AudioDynamicsTests.sine(db: -40, hz: 440, seconds: 3)
            AudioDynamicsTests.run(d, &quiet)
            var spike = AudioDynamicsTests.sine(db: -40, hz: 440, seconds: 6)
            spike[1000] = Float(hostile)
            let gains = AudioDynamicsTests.run(d, &spike, block: 4800)
            let recovered = gains.firstIndex(where: { $0 > 5 })
            XCTAssertNotNil(recovered, "hostile \(hostile) never recovers")
            XCTAssertLessThanOrEqual(recovered ?? 99, 10, "sample \(hostile): back above +5 dB within a second (\(gains.prefix(12).map { String(format: "%.1f", $0) }))")
            XCTAssertFalse(spike.contains(where: { !$0.isFinite || abs($0) > 1 }), "nothing leaves above full scale")
        }
    }

    /// The same make-up gain at 8 kHz, 22.05 kHz and 192 kHz (time constants follow the rate), and no NaN or infinity ever leaves.
    func testOtherSampleRatesBehaveTheSame() {
        for rate in [8_000.0, 22_050.0, 192_000.0] {
            let d = AudioDynamics(sampleRate: rate, roles: .stereo())
            d.nightMode = true
            let frames = Int(3 * rate)
            var samples = [Float](repeating: 0, count: frames * 2)
            for f in 0..<frames { let v = Float(0.01 * sin(2 * Double.pi * 400 * Double(f) / rate)); samples[f * 2] = v; samples[f * 2 + 1] = v }
            AudioDynamicsTests.run(d, &samples)
            XCTAssertEqual(d.appliedGainDB, 6, accuracy: 0.05, "rate \(rate)")
        }
    }

    /// NaN, infinity and denormals in the stream never come out, and do not disturb the audio that follows.
    func testNonFiniteAndDenormalInputNeverLeavesAndDoesNotUpsetTheGain() {
        let rate = 48_000.0
        for roles in [AudioChannelRoles.stereo(), AudioChannelRoles(count: 6, center: 2, lfe: 3)] {
            let channels = roles.count
            let d = AudioDynamics(sampleRate: rate, roles: roles)
            d.nightMode = true
            d.dialogueBoost = true
            var samples = AudioDynamicsTests.sine(db: -40, hz: 440, seconds: 2, channelCount: channels)
            for (i, bad) in [Float.nan, .infinity, -.infinity, Float(sign: .plus, exponent: -140, significand: 1), -Float(sign: .plus, exponent: -146, significand: 1), .greatestFiniteMagnitude].enumerated() {
                samples[(2000 + i * 37) * channels + (i % channels)] = bad
            }
            AudioDynamicsTests.run(d, &samples, block: 777)
            XCTAssertFalse(samples.contains(where: { !$0.isFinite }), "nothing non-finite leaves (\(channels) channels)")
            XCTAssertLessThanOrEqual(samples.map { abs($0) }.max() ?? 0, 1.0)
            XCTAssertEqual(d.appliedGainDB, 6, accuracy: 0.1, "the gain recovers after the bad samples (\(channels) channels)")
        }
    }
}

// MARK: - Preferences and the player model

@MainActor
final class BugHunt21ModelTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testHostileStoredValuesNeverBreakTheSwitches() {
        let hostile: [Any] = ["banana", "YES", "0", Data([1, 2, 3]), [1, 2], ["a": 1], Double.nan, Double.infinity, -3, 1e300, NSNull()]
        for value in hostile {
            let defaults = MemoryDefaults()
            defaults.set(value, forKey: "nightMode")
            defaults.set(value, forKey: "dialogueBoost")
            let prefs = Preferences(defaults: defaults)
            // Whatever it reads, it is a plain Bool, and flipping it stores a real Bool.
            prefs.nightMode.toggle()
            prefs.dialogueBoost.toggle()
            XCTAssertTrue(defaults.object(forKey: "nightMode") is Bool, "\(value)")
            let reread = Preferences(defaults: defaults)
            XCTAssertEqual(reread.nightMode, prefs.nightMode)
            XCTAssertEqual(reread.dialogueBoost, prefs.dialogueBoost)
        }
    }

    /// The next file of a playlist starts with the switches the viewer has now, and a switch flipped while the model has nothing open is kept.
    func testAPlaylistAdvanceKeepsTheSwitches() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let a = try Fixtures.make("bh21-pl-a.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3)
        let b = try Fixtures.make("bh21-pl-b.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        model.setNightMode(true)     // nothing open yet: harmless, remembered
        model.open(a, playlist: .explicit([a, b]), autoplay: false)
        spin(8) { model.status == .ready }
        let first = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertTrue(first.enhancementBox.nightMode)
        model.setDialogueBoost(true)
        XCTAssertTrue(first.enhancementBox.dialogueBoost)
        model.playPlaylistItem(b)
        spin(8) { model.status == .ready && model.url == b }
        let second = try XCTUnwrap(model.engine as? NativeEngine)
        XCTAssertTrue(second.enhancementBox.nightMode && second.enhancementBox.dialogueBoost, "the next file starts with both switches")
        spin(5) { second.hasEnhancementTap }
        XCTAssertTrue(second.hasEnhancementTap)
        model.shutdown()
    }

    func testAFileWithoutSoundSaysSoInTheMenuReason() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let silent = try Fixtures.make("bh21-silent.mkv", ["-map", "0:v", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"], seconds: 2)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        XCTAssertEqual(model.audioEnhancementUnavailableReason, "Open a video first")
        model.open(silent, autoplay: false)
        spin(8) { model.status == .ready }
        XCTAssertEqual(model.audioEnhancementUnavailableReason, "This file has no sound")
        model.shutdown()
    }
}

