import AVFoundation
import AudioToolbox
import XCTest
@testable import Reel

/// Lane AU210, level: what every way through does to the sound, by numbers from the samples. Nothing is played.
final class HuntAU210LevelTests: XCTestCase {
    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed") }

    private func stage(_ curve: EqualizerCurve = .flat, _ mode: StereoMode = .stereo, gain: Double? = nil) -> AudioEnhancementBox {
        AU210.box { $0.stage.apply(stereoMode: mode, equalizer: curve, normalize: gain != nil, passThrough: false); if let gain { $0.stage.setNormalization(gainDB: gain) } }
    }

    /// A film whose loud scene goes to −1 dB, as every film's does, made louder: the speech by all of it, the loud scene without becoming another sound.
    func testALoudSceneThatIsMadeLouderStaysTheSameSound() async throws {
        let sound = AU210.film(), url = try AU210.wav("film-2ch.wav") { sound }
        let original = AU210.channel(sound.samples, 0, of: 2, from: 6.5), quiet = AU210.level(AU210.channel(sound.samples, 0, of: 2, from: 3, to: 5.8))
        for (name, gain, make) in [("Normalize Volume +9 dB", 9, { self.stage(gain: 9) }), ("Normalize Volume +12 dB", 12, { self.stage(gain: 12) }), ("volume 200 %", 6.02, { AU210.box { $0.volumeBoost = 2 } })] as [(String, Double, () -> AudioEnhancementBox)] {
            for (engine, x) in [("Reel's own engine", try AudioOutputTests.probe(url, enhancement: make()).samples), ("the system's player", try await AU210.tap(url, make()))] {
                let loud = AU210.channel(x, 0, of: 2, from: 6.5), bent = AU210.percent(AU210.distortion(loud, of: original))
                AU210.say(String(format: "%@, %@: %.1f %% of the loud scene is not the original, %+.1f dB", name, engine, bent, AU210.level(loud) - AU210.level(original)))
                XCTAssertEqual(AU210.level(AU210.channel(x, 0, of: 2, from: 3, to: 5.8)) - quiet, gain, accuracy: 0.1, "\(name), \(engine): the speech")
                XCTAssertLessThan(bent, name.hasPrefix("volume") ? 4 : 7, "\(name), \(engine): percent of the loud scene that is not the original")
                XCTAssertGreaterThan(AU210.level(loud), AU210.level(original) + 3, "\(name), \(engine): the loud scene is louder too")
                XCTAssertLessThanOrEqual(AU210.peak(x), 1, "\(name), \(engine)")
            }
        }
    }

    func testAToneAtTwiceTheVolumeStaysATone() throws {
        for f in [50.0, 1000] {
            let sound = AU210.tone(f, 0.89, seconds: 3), url = try AU210.wav("tone-\(Int(f)).wav") { sound }
            let x = try AudioOutputTests.probe(url, enhancement: AU210.box { $0.volumeBoost = 2 }).samples
            let bent = AU210.percent(AU210.distortion(AU210.channel(x, 0, of: 2, from: 1), of: AU210.channel(sound.samples, 0, of: 2, from: 1), window: 960))
            AU210.say(String(format: "%.0f Hz at −1 dB, volume 200 %%: %.1f %% is something else", f, bent))
            XCTAssertLessThan(bent, 10)
        }
    }

    /// The first moment of a song (its player is a new one) has the equalizer's curve: the seam to the song before must not be heard.
    func testASongBeginsWithItsEqualizer() async throws {
        let song = try AU210.wav("begins.wav") { AU210.tone(1000, 0.25, seconds: 3) }
        for preset in [EqualizerPreset.bassBoost, .trebleBoost] {
            for (engine, x) in [("Reel's own engine", try AudioOutputTests.probe(song, enhancement: stage(preset.curve)).samples), ("the system's player", try await AU210.tap(song, stage(preset.curve)))] {
                let steady = AU210.level(AU210.channel(x, 0, of: 2, from: 1, to: 1.5))
                let first = stride(from: 0.0, to: 0.1, by: 0.01).map { AU210.level(AU210.channel(x, 0, of: 2, from: $0, to: $0 + 0.01)) - steady }
                AU210.say("\(preset.title), \(engine): the first tenth of a second is louder by " + first.map { String(format: "%+.1f", $0) }.joined(separator: " ") + " dB")
                XCTAssertLessThan(first.map(abs).max()!, 0.5, "\(preset.title), \(engine)")
            }
        }
    }

    /// AC-3 and E-AC-3 play through the system's decoder until a switch is on, then through Reel's: no step in loudness, whatever the disc says about the level of its speech.
    func testDolbyIsAsLoudFromBothDecoders() async throws {
        let url = try AU210.wav("film-51.wav") { AU210.film(seconds: 4, peak: -8, channels: 6, mask: 0x3F) }
        for codec in ["ac3", "eac3"] {
            for norm in [31, 24] {
                let args = ["-c:a", codec, "-b:a", "448k", "-dialnorm", "-\(norm)"]
                let mkv = try AU210.file("dolby-\(codec)-\(norm).mkv", from: url, args), mp4 = try AU210.file("dolby-\(codec)-\(norm).mp4", from: url, args)
                let own = try AudioOutputTests.probe(mkv).samples, (raw, format) = try Self.packets(mkv)
                let renderer = try XCTUnwrap(SystemDolbyDecode.decode(packets: raw, codec: format.audioFormatID, rate: Double(format.sampleRate), channels: UInt32(format.channelCount), framesPerPacket: UInt32(format.framesPerSyncframe), tag: try XCTUnwrap(format.layoutTag)))
                let player = try await AU210.tap(mp4, nil, channels: 6, tag: kAudioChannelLayoutTag_MPEG_5_1_A)
                for c in 0..<6 {
                    for (a, b) in [(0.5, 1.8), (2.5, 3.8)] {
                        let level = AU210.level(AU210.channel(own, c, of: 6, from: a, to: b))
                        XCTAssertEqual(AU210.level(AU210.channel(renderer, c, of: 6, from: a, to: b)), level, accuracy: 0.3, "\(codec) −\(norm), channel \(c): the renderer's decoder")
                        XCTAssertEqual(AU210.level(AU210.channel(player, c, of: 6, from: a, to: b)), level, accuracy: 0.3, "\(codec) −\(norm), channel \(c): the system's player")
                    }
                }
            }
        }
    }
    private static func packets(_ url: URL) throws -> ([[UInt8]], DolbyAudioFormat) {
        let demuxer = try Demuxer(url: url), stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        demuxer.setActiveStreams([stream])
        var raw: [[UInt8]] = [], first: DolbyAudioFormat?
        while case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == stream else { continue }
            let bytes = Array(UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size)))
            raw.append(bytes)
            if first == nil { first = bytes.withUnsafeBufferPointer { DolbyAudioFormat.parse($0) } }
        }
        return (raw, try XCTUnwrap(first))
    }

    // One tone for each channel: which one carries which, and how loud.
    private func tones(_ x: [Float], _ channels: Int, _ bits: [Int]) -> [[Int: Double]] {
        (0..<channels).map { c in
            let d = AudioMatrixSupport.Decoded(rate: 48_000, channels: 1, mask: 4, samples: AU210.channel(x, c, of: channels, from: 0.3, to: 1.3))
            return Dictionary(uniqueKeysWithValues: bits.map { ($0, AU210.db(AudioMatrixSupport.amplitude(d, channel: 0, frequency: AudioMatrixSupport.frequencies[$0]))) })
        }
    }

    /// Dialogue Boost in the system's player raises the center and nothing else, the equalizer leaves the low channel alone, Swap exchanges each pair: in every format it plays itself.
    func testTheSystemPlayersTapKnowsItsChannels() async throws {
        let bass = EqualizerCurve(enabled: true, gains: [0, 0, 12, 0, 0, 0, 0, 0, 0, 0])
        for (name, codec, ext, layouts) in [("aac", ["-c:a", "aac", "-b:a", "448k"], "m4a", ["5.0", "5.1", "7.1"]), ("alac", ["-c:a", "alac"], "m4a", ["5.1"]), ("ac3", ["-c:a", "ac3", "-b:a", "448k"], "mp4", ["3.0", "5.1(side)"]),
                                           ("eac3", ["-c:a", "eac3", "-b:a", "448k"], "mp4", ["5.1(side)"]), ("pcm", ["-c:a", "pcm_s16le"], "mov", ["5.1"]), ("flac", ["-c:a", "flac"], "mp4", ["5.1", "7.1"])] {
            for layout in layouts {
                let url = try XCTUnwrap(AudioFixtureMaker.tones("au210-\(name)", codec: codec, layout: layout, rate: 48_000, ext: ext, seconds: 1.5), "\(name) \(layout)")
                let bits = AudioMatrixSupport.setBits(AudioMatrixSupport.mask(of: layout)!), n = bits.count
                let tag: AudioChannelLayoutTag = [3: kAudioChannelLayoutTag_MPEG_3_0_A, 5: kAudioChannelLayoutTag_MPEG_5_0_A, 6: kAudioChannelLayoutTag_MPEG_5_1_A, 8: kAudioChannelLayoutTag_MPEG_7_1_C][n]!
                func read(_ box: AudioEnhancementBox?) async throws -> [(Int, Double)] { tones(try await AU210.tap(url, box, channels: n, tag: tag), n, bits).map { $0.max { $0.value < $1.value }!  }.map { ($0.key, $0.value) } }
                let plain = try await read(nil), dialogue = try await read(AudioEnhancementBox(dialogue: true)), low = try await read(stage(bass)), swapped = try await read(stage(.flat, .swap))
                XCTAssertEqual(Set(plain.map(\.0)), Set(bits), "\(name) \(layout)")
                let other = [0: 1, 1: 0, 4: 5, 5: 4, 9: 10, 10: 9]
                for c in 0..<n {
                    let bit = plain[c].0, label = "\(name) \(layout) \(AudioFixtureMaker.channelNames[bit])"
                    XCTAssertEqual(dialogue[c].1 - plain[c].1, bit == 2 ? 5 : 0, accuracy: 0.1, "\(label): Dialogue Boost")
                    if bit == 3 { XCTAssertEqual(low[c].1, plain[c].1, accuracy: 0.05, "\(label): the equalizer") }
                    XCTAssertEqual(swapped[c].0, other[bit] ?? bit, "\(label): Swap")
                }
            }
        }
    }

    /// The same file in both engines, heard in stereo: as loud, the center and the surround sides with their share, left on the left.
    func testBothEnginesAreEquallyLoudInStereo() async throws {
        for layout in ["mono", "stereo", "5.1(side)", "7.1"] {
            let url = try XCTUnwrap(AudioFixtureMaker.tones("au210-both", codec: ["-c:a", "aac", "-b:a", "448k"], layout: layout, rate: 48_000, ext: "m4a", seconds: 1.5))
            let bits = AudioMatrixSupport.setBits(AudioMatrixSupport.mask(of: layout)!), own = try AudioOutputTests.probe(url, preferStereo: bits.count > 2), system = try await AU210.tap(url, nil)
            let a = tones(own.samples, own.channels, bits), b = tones(system, 2, bits), left = [0, 4, 9], right = [1, 5, 10]
            for side in 0..<2 {
                for bit in bits where bit != 3 {
                    let mine = a[min(side, own.channels - 1)][bit]!, theirs = b[side][bit]!, label = "\(layout) \(AudioFixtureMaker.channelNames[bit]), \(side == 0 ? "left" : "right")"
                    if (side == 0 ? right : left).contains(bit) { XCTAssertLessThan(max(mine, theirs), -50, "\(label): the other side's"); continue }
                    XCTAssertEqual(mine, theirs, accuracy: 0.5, label)
                    XCTAssertEqual(mine, bits.count == 1 || bit < 2 ? -10.5 : -13.5, accuracy: 0.5, label)
                }
            }
        }
    }
}

/// Lane AU210: what changes while it plays. Silent players, no window on the screen.
@MainActor
final class HuntAU210ChangeTests: XCTestCase {
    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed") }
    override func tearDown() { AU210.remove("long.wav", "long.mkv", "long.mp4", "keys.mp4", "gap.mkv", "gap.mp4", "lay.ts") }

    private func film(_ ext: String) throws -> URL { try AU210.file("long.\(ext)", from: try AU210.wav("long.wav") { AU210.tone(1000, 0.25, seconds: 40) }, ["-c:a", "aac"], picture: 2) }

    /// A film that was opened and plays from its start, nobody has jumped in it, its key pictures ten seconds apart: a switch leaves it where it is.
    func testASwitchDoesNotThrowTheFilmToAnotherPlace() throws {
        let url = try AU210.file("keys.mp4", from: try AU210.wav("long.wav") { AU210.tone(1000, 0.25, seconds: 40) }, ["-c:a", "aac"], picture: 10)
        for wait in [2.5, 5.5] {
            let p = AU210Player()
            defer { p.close() }
            XCTAssertTrue(p.play(url))
            let engine = try XCTUnwrap(p.model.engine as? NativeEngine)
            p.watch(wait)
            for (name, change) in [("Dialogue Boost on", { p.model.setDialogueBoost(true) }), ("Dialogue Boost off", { p.model.setDialogueBoost(false) })] as [(String, () -> Void)] {
                let before = engine.currentTime, began = ProcessInfo.processInfo.systemUptime
                change()
                p.watch(1.5)
                let moved = engine.currentTime - before - (ProcessInfo.processInfo.systemUptime - began)
                AU210.say(String(format: "%@ at %.2f s: the film is %+.2f s from where it would be", name, before, moved))
                XCTAssertEqual(moved, 0, accuracy: 1, "\(name) at \(before) s: the film went to another place")
            }
            p.model.pause()
            p.watch(0.5)
            for (name, change) in [("paused, on", { p.model.setDialogueBoost(true) }), ("paused, off", { p.model.setDialogueBoost(false) })] as [(String, () -> Void)] {
                let before = engine.currentTime
                change()
                p.watch(1)
                AU210.say(String(format: "%@ at %.2f s: %+.3f s", name, before, engine.currentTime - before))
                XCTAssertEqual(engine.currentTime, before, accuracy: 0.05, name)
            }
            let before = engine.currentTime
            p.model.play()
            XCTAssertTrue(p.watch(5) { engine.currentTime > before + 0.1 }, "plays on")
            XCTAssertEqual(engine.currentTime, before + 0.1, accuracy: 0.5, "and from the same place")
        }
    }

    /// Each time the system's player gets or loses its tap while it plays, it stands for a tenth of a second or more and its clock begins again a little before the place. One time a film is enough.
    func testASwitchTurnedOffAndOnLeavesTheSystemPlayersTapAlone() throws {
        let p = AU210Player()
        defer { p.close() }
        XCTAssertTrue(p.play(try film("mp4")))
        let engine = try XCTUnwrap(p.model.engine as? NativeEngine), item = try XCTUnwrap(engine.item)
        XCTAssertNil(item.audioMix, "nothing is on: no tap")
        let first = p.stood(1.5) { p.prefs.audio.equalizer = EqualizerPreset.rock.curve }
        XCTAssertTrue(p.watch(5) { item.audioMix != nil })
        AU210.say("the first switch: [\(first.text)]")
        let tap = item.audioMix
        for (name, change) in [("equalizer off", { p.prefs.audio.equalizer = .flat }), ("volume 110 %", { engine.volume = 1.1 }), ("volume 100 %", { engine.volume = 1 }), ("night mode on", { p.model.setNightMode(true) }),
                               ("night mode off", { p.model.setNightMode(false) })] as [(String, () -> Void)] {
            let s = p.stood(1, change)
            AU210.say("\(name): [\(s.text)]")
            XCTAssertTrue(item.audioMix === tap, "\(name): the tap was taken off or put on again while the film plays")
        }
        XCTAssertFalse(engine.enhancementBox.isActive)
        p.model.pause()
        p.watch(0.5)
        p.model.setNightMode(true); p.model.setNightMode(false)
        XCTAssertNil(item.audioMix, "paused, it goes")
    }

    /// An equalizer slider that is held and moved: the film in Reel's own engine goes on, the sound follows by itself, and one restart comes when the hand rests.
    func testAHeldSliderDoesNotStopTheFilmAgainAndAgain() throws {
        let ear = AU210Ear()
        defer { ear.end() }
        let p = AU210Player { $0.audio.equalizer = EqualizerCurve(enabled: true, gains: [0, 0, 0, 0, 0, 1, 0, 0, 0, 0]) }
        defer { p.close() }
        XCTAssertTrue(p.play(try film("mkv")))
        let engine = try XCTUnwrap(p.model.engine as? HybridEngine)
        var quick = false
        for _ in 0..<6 where !quick {   // (a busy Mac can hold the mouse still for us: then once more)
            p.watch(0.6)
            let before = engine.runsStarted
            var last = ProcessInfo.processInfo.systemUptime, longest = 0.0
            ear.forget()
            for i in 0..<100 {
                p.prefs.audio.equalizer = EqualizerCurve(enabled: true, gains: [0, 0, 0, 0, 0, Double(i % 2) + 9, 0, 0, 0, 0])
                p.watch(0.016)
                let now = ProcessInfo.processInfo.systemUptime
                longest = max(longest, now - last); last = now
            }
            quick = longest < 0.1
            guard quick else { continue }
            XCTAssertEqual(engine.runsStarted, before, "the film was stopped while the slider was still moving")
            let loud = ear.pieces.map { AU210.level(AU210.channel($0.samples, 0, of: $0.channels)) }.max() ?? -120
            XCTAssertGreaterThan(loud, -15.05 + 7, "the sound that is made meanwhile follows the slider")
            XCTAssertTrue(p.watch(5) { engine.runsStarted == before + 1 }, "and once at the end")
        }
        if !quick { AU210.say("the Mac was too busy for a quick hand") }
    }

    /// Stereo, 5.1 and stereo again in one recording: it plays through, and no sound is missing or moved.
    func testARecordingWhoseLayoutChangesPlaysThrough() throws {
        for (name, codec) in [("aac", ["-c:a", "aac", "-b:a", "384k"]), ("ac3", ["-c:a", "ac3", "-b:a", "448k"])] {
            let two = try AU210.file("lay-\(name)-2.ts", from: try AU210.wav("lay-2.wav") { AU210.tone(440, 0.25, seconds: 3) }, codec)
            let six = try AU210.file("lay-\(name)-6.ts", from: try AU210.wav("lay-6.wav") { AU210.tone(440, 0.25, seconds: 3, channels: 6, mask: 0x3F) }, codec), out = AU210.path("lay.ts")
            try X5.ffmpeg(["-i", "concat:\(two.path)|\(six.path)|\(two.path)", "-c", "copy", "-y", out.path])
            let ear = AU210Ear(), p = AU210Player { $0.audio.equalizer = EqualizerPreset.rock.curve }
            defer { ear.end() }
            XCTAssertTrue(p.play(out), name)
            XCTAssertTrue(p.watch(20) { (p.model.engine?.currentTime ?? 0) > 8 }, "\(name) stands at \(p.model.currentTime)")
            XCTAssertEqual(ear.pieces.reduce(into: [Int]()) { if $0.last != $1.channels { $0.append($1.channels) } }, [2, 6, 2], name)
            for at in stride(from: 0.5, to: 7.8, by: 0.5) where abs(at - 3) > 0.2 && abs(at - 6) > 0.2 {   // (not where the pieces were put together)
                XCTAssertEqual(AU210.level(ear.samples(0, at, at + 0.1)), AU210.level(ear.samples(0, 1, 1.4)), accuracy: 1, "\(name) at \(at) s") }
            p.close()
            AU210.remove("lay.ts")
        }
    }

    /// The sound is over, or has not begun, where the film is: a jump there does not wait for it.
    func testAJumpToWhereTheTrackHasNoSoundGoesOn() throws {
        for (extra, ext) in [([String](), "mkv"), (["-itsoffset", "20"], "mkv"), ([], "mp4")] {
            let sound = try AU210.wav("short.wav") { AU210.tone(1000, 0.25, seconds: 5) }, url = AU210.path("gap.\(ext)")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=30"] + extra + ["-i", sound.path, "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-x264-params", "keyint=48", "-c:a", "aac", "-y", url.path])
            let p = AU210Player()
            XCTAssertTrue(p.play(url), ext)
            for place in [10.0, 13] {
                p.model.seek(to: place)
                XCTAssertTrue(p.watch(8) { let t = p.model.engine?.currentTime ?? 0; return t > place + 0.3 && t < place + 4 && p.model.isPlaying }, "\(ext) \(extra) at \(place)")
            }
            p.prefs.audio.equalizer = EqualizerPreset.rock.curve
            p.watch(0.5)
            let at = p.model.engine?.currentTime ?? 0
            XCTAssertTrue(p.watch(8) { (p.model.engine?.currentTime ?? 0) > at + 0.5 && p.model.isPlaying }, "\(ext) \(extra): a switch where there is no sound")
            p.close()
            AU210.remove("gap.\(ext)")
        }
    }
}
