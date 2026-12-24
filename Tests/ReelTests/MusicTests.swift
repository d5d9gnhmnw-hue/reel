import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Round 45 (music): formats, bit-perfect output, multichannel, gapless joins, tags, CUE sheets, lyrics, cover art.
/// Fixtures are generated with the Homebrew ffmpeg; nothing is played through speakers.
final class MusicTests: XCTestCase {
    // MARK: Helpers

    private static let lock = NSLock()

    private func scratch(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return Fixtures.dir.appendingPathComponent(name)
    }

    @discardableResult
    private func ffmpeg(_ args: [String]) throws -> Int32 {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func make(_ name: String, _ args: [String]) throws -> URL {
        let url = try scratch(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            Self.lock.lock(); defer { Self.lock.unlock() }
            let status = try ffmpeg(args + [url.path])
            if status != 0 { throw reelSkip("ffmpeg could not build \(name)") }
        }
        return url
    }

    // MARK: Bit-perfect output

    /// Little-endian PCM WAV with known samples (the decoder's output is compared with the same numbers, no ffmpeg in the loop).
    private func writeWAV(_ name: String, bits: Int, channels: Int, rate: Int, samples: [Int32]) throws -> URL {
        let url = try scratch(name)
        let bytes = bits / 8
        var data = Data()
        for s in samples {
            var v = s
            withUnsafeBytes(of: &v) { raw in data.append(contentsOf: raw.prefix(bytes).suffix(bytes)) }
        }
        // 32-bit values must be stored in the low `bytes` bytes of a little-endian Int32: the first `bytes` bytes are the low ones.
        func le32(_ x: UInt32) -> Data { withUnsafeBytes(of: x.littleEndian) { Data($0) } }
        func le16(_ x: UInt16) -> Data { withUnsafeBytes(of: x.littleEndian) { Data($0) } }
        var header = Data("RIFF".utf8)
        header += le32(UInt32(36 + data.count)) + Data("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(UInt16(channels))
        header += le32(UInt32(rate)) + le32(UInt32(rate * channels * bytes)) + le16(UInt16(channels * bytes)) + le16(UInt16(bits))
        header += Data("data".utf8) + le32(UInt32(data.count))
        try (header + data).write(to: url)
        return url
    }

    /// With every audio feature off, what reaches the renderer is the decoder's own output: 16- and 24-bit integer PCM
    /// arrive as exactly the same numbers divided by full scale, 32-bit as the nearest float.
    func testPCMReachesTheRendererSampleForSample() throws {
        for bits in [16, 24, 32] {
            var samples: [Int32] = []
            var x: UInt64 = 0x9E37_79B9_7F4A_7C15
            let limit = Int64(1) << (bits - 1)
            for i in 0..<4_000 {
                x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                var v = Int64(truncatingIfNeeded: x >> 20) % limit
                if i % 7 == 0 { v = -v }
                if i == 0 { v = limit - 1 }
                if i == 1 { v = -limit }
                samples.append(Int32(truncatingIfNeeded: v))
            }
            let url = try writeWAV("bitperfect-\(bits).wav", bits: bits, channels: 2, rate: 44_100, samples: samples)
            let probe = try AudioOutputTests.probe(url)
            XCTAssertEqual(probe.channels, 2)
            XCTAssertEqual(probe.rate, 44_100)
            XCTAssertEqual(probe.samples.count, samples.count, "\(bits)-bit: sample count")
            var firstDifference: Int?
            for (i, s) in samples.enumerated() where i < probe.samples.count {
                let expected = Float(Double(s) / Double(limit))
                if probe.samples[i] != expected { firstDifference = i; break }
            }
            XCTAssertNil(firstDifference, "\(bits)-bit: first sample that differs from the source")
            XCTAssertEqual(probe.report?.downmixed ?? false, false)
        }
    }

    /// Multichannel music is never folded down silently.
    func testMultichannelMusicKeepsEveryChannel() throws {
        let layouts: [(String, String, Int)] = [("5.1", "flac", 6), ("7.1", "flac", 8), ("5.1", "wav", 6)]
        for (layout, ext, count) in layouts {
            let name = "multi-\(layout)-\(ext).\(ext)"
            let codec = ext == "flac" ? ["-c:a", "flac"] : ["-c:a", "pcm_s24le"]
            let url = try make(name, ["-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000:duration=1", "-af", "pan=\(layout)|" + (0..<count).map { "c\($0)=0.2*c0" }.joined(separator: "|")] + codec)
            let probe = try AudioOutputTests.probe(url)
            XCTAssertEqual(probe.channels, count, "\(layout) \(ext)")
            XCTAssertEqual(probe.samples.count, 48_000 * count, "\(layout) \(ext): every channel arrives")
            XCTAssertEqual(probe.report?.downmixed ?? false, false)
            let info = try MediaProbe.probe(url)
            XCTAssertEqual(info.audioStreams.first?.channels, count)
            XCTAssertTrue(MusicFormat.line(for: info)?.contains(layout) == true, "format line names the layout: \(MusicFormat.line(for: info) ?? "nil")")
        }
    }

    // MARK: Formats

    /// Rate, bit depth and duration come out right for lossless sources up to 24-bit / 192 kHz, and a seek lands where it says.
    func testLosslessFormatsReportAndSeekExactly() throws {
        let cases: [(String, [String])] = [
            ("fmt-flac-24-192.flac", ["-c:a", "flac", "-sample_fmt", "s32", "-ar", "192000"]),
            ("fmt-alac.m4a", ["-c:a", "alac", "-sample_fmt", "s16p"]),
            ("fmt-aiff.aiff", ["-c:a", "pcm_s24be"]),
            ("fmt-wv.wv", ["-c:a", "wavpack"]),
            ("fmt-tta.tta", ["-c:a", "tta"]),
            ("fmt-f32.wav", ["-c:a", "pcm_f32le"]),
        ]
        for (name, codec) in cases {
            let url = try make(name, ["-f", "lavfi", "-i", "aevalsrc=0.4*sin(2*PI*440*t)+0.1*sin(2*PI*1500*t):s=48000:d=3"] + codec)
            let report = MusicFormatCheck.check(url, expectedDuration: 3, tolerance: 0.000_01, lagAllowance: 1)
            XCTAssertEqual(report.issues, [], "\(name): \(report.line)")
            XCTAssertFalse(report.downmixed)
        }
        let big = try scratch("fmt-flac-24-192.flac")
        let info = try MediaProbe.probe(big)
        XCTAssertEqual(info.audioStreams.first?.sampleRate, 192_000)
        XCTAssertEqual(info.audioStreams.first?.bitsPerSample, 24)
        XCTAssertEqual(MusicFormat.line(for: info), "FLAC · 24-bit · 192 kHz · 1 ch")
    }

    /// Lossy formats: duration within a frame of the truth and a seek in the middle plays the same sound as playing straight through.
    func testLossyFormatsSeekToTheRightSound() throws {
        let cases: [(String, [String])] = [
            ("lossy-mp3.mp3", ["-c:a", "libmp3lame", "-b:a", "192k"]),
            ("lossy-aac.m4a", ["-c:a", "aac", "-b:a", "128k"]),
            ("lossy-opus.opus", ["-c:a", "libopus", "-b:a", "96k"]),
            ("lossy-ac3.ac3", ["-c:a", "ac3", "-b:a", "192k"]),
        ]
        for (name, codec) in cases {
            let url = try make(name, ["-f", "lavfi", "-i", "aevalsrc=0.4*sin(2*PI*440*t)+0.1*sin(2*PI*1500*t):s=48000:d=3"] + codec)
            let e = MusicFormatCheck.expectation(for: name)
            let report = MusicFormatCheck.check(url, expectedDuration: e.duration, tolerance: e.tolerance, lagAllowance: e.lag)
            XCTAssertEqual(report.issues, [], "\(name): \(report.line)")
        }
    }

    /// A raw TrueHD stream has no duration in its header: the probe scans for it, so the time bar and seeking work.
    func testRawTrueHDGetsADuration() throws {
        let url = try make("raw.thd", ["-f", "lavfi", "-i", "aevalsrc=0.3*sin(2*PI*440*t)|0.3*sin(2*PI*660*t):s=48000:d=3", "-c:a", "truehd", "-strict", "-2"])
        let demuxer = try Demuxer(url: url)
        let refined = MediaProbe.refined(demuxer.info, using: demuxer)
        XCTAssertEqual(refined.duration, 3, accuracy: 0.1)
        XCTAssertEqual(MusicDuration.scan(url) ?? 0, 3, accuracy: 0.1)
    }

    /// A seek in a lossy file starts a little before the target (the codec needs its previous frames); a seek to the start still includes the priming frames.
    func testSeekWithPrerollLandsBeforeTheTarget() throws {
        let url = try make("preroll.mp3", ["-f", "lavfi", "-i", "aevalsrc=0.4*sin(2*PI*440*t):s=44100:d=3", "-c:a", "libmp3lame", "-b:a", "192k"])
        let demuxer = try Demuxer(url: url)
        try demuxer.seek(to: 1.5, preroll: 0.25)
        demuxer.setActiveStreams([try XCTUnwrap(demuxer.info.audioStreams.first?.index)])
        func firstPTS() throws -> Double {
            guard case .packet(let packet) = demuxer.readPacket() else { throw reelSkip("no packet") }
            let stream = Int(packet.pointer.pointee.stream_index)
            let tb = demuxer.timeBase(stream)
            return Double(packet.pointer.pointee.pts) * Double(tb.num) / Double(tb.den)
        }
        XCTAssertLessThanOrEqual(try firstPTS(), 1.5 - 0.2, "first packet is the pre-roll, before the target")
        try demuxer.seek(to: 0.05, preroll: 0.25)
        XCTAssertLessThanOrEqual(try firstPTS(), 0.05)
    }

    // MARK: Gapless

    /// A continuous tone cut into three tracks and encoded one by one: decoded back to back it is still one tone, with the encoder's
    /// delay and padding trimmed (no silence or click at a join), for every codec that has a delay.
    func testSplitAlbumJoinsWithoutAGap() throws {
        let rate = 48_000
        let seconds = 2
        let source = try make("album-src.wav", ["-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=\(rate):duration=\(seconds * 3)", "-c:a", "pcm_s24le"])
        let codecs: [(String, [String], Int)] = [
            ("mp3", ["-c:a", "libmp3lame", "-b:a", "256k"], 2),
            ("m4a", ["-c:a", "aac", "-b:a", "192k"], 2),
            ("opus", ["-c:a", "libopus", "-b:a", "128k"], 2),
            ("flac", ["-c:a", "flac"], 0),
        ]
        for (ext, args, allowedSamples) in codecs {
            var all: [[Float]] = []
            for track in 0..<3 {
                let url = try make("album-\(ext)-\(track).\(ext)", ["-ss", "\(track * seconds)", "-t", "\(seconds)", "-i", source.path] + args)
                let probe = try AudioOutputTests.probe(url)
                XCTAssertEqual(probe.rate, Int32(rate))
                XCTAssertEqual(Double(probe.samples.count), Double(rate * seconds), accuracy: Double(allowedSamples), "\(ext) track \(track): length is the music's, not the encoder's")
                all.append(probe.samples)
            }
            // 1000 Hz at 48 kHz is exactly 48 samples per cycle and a track is a whole number of cycles: every track is the same wave.
            let reference = (0..<(rate * seconds)).map { Float(0.125 * sin(2 * Double.pi * 1000 * Double($0) / Double(rate))) }
            for (t, samples) in all.enumerated() {
                let n = min(samples.count, reference.count)
                func rms(_ range: Range<Int>) -> Double {
                    var sum = 0.0
                    for i in range { let d = Double(samples[i] - reference[i]); sum += d * d }
                    return (sum / Double(max(1, range.count))).squareRoot()
                }
                let edgeStart = rms(0..<min(480, n)), edgeEnd = rms(max(0, n - 480)..<n), middle = rms(n / 4..<(3 * n / 4))
                XCTAssertLessThan(edgeStart, 0.012, "\(ext) track \(t): start of the track matches the tone")
                XCTAssertLessThan(edgeEnd, 0.012, "\(ext) track \(t): end of the track matches the tone")
                XCTAssertLessThan(middle, 0.012, "\(ext) track \(t): middle")
            }
        }
    }

    // MARK: Tags, ReplayGain

    func testTagsAreReadFromEveryKeySpelling() {
        let tags = MusicTags([
            "title": "Blue Hour", "artist": "Marlowe Quartet", "album": "Northern Lights", "date": "2024-03-01",
            "track": "3/9", "disc": "1/2", "genre": "Jazz", "album_artist": "Marlowe Quartet",
            "replaygain_track_gain": "-6.48 dB", "replaygain_track_peak": "0.98", "replaygain_album_gain": "-7,10 dB", "replaygain_album_peak": "1.02",
        ])
        XCTAssertEqual(tags.title, "Blue Hour")
        XCTAssertEqual(tags.year, "2024")
        XCTAssertEqual(tags.track, 3)
        XCTAssertEqual(tags.trackTotal, 9)
        XCTAssertEqual(tags.disc, 1)
        XCTAssertEqual(tags.discTotal, 2)
        XCTAssertEqual(tags.detailLine, "Track 3 of 9 · Disc 1 of 2 · 2024")
        XCTAssertEqual(tags.replayGain.trackGain, -6.48)
        XCTAssertEqual(tags.replayGain.albumGain, -7.10)
    }

    func testReplayGainFactorsAndClipping() throws {
        let gain = ReplayGainInfo(trackGain: -6, trackPeak: 0.5, albumGain: 3, albumPeak: 0.9)
        XCTAssertEqual(try XCTUnwrap(gain.linearGain(for: .track)), pow(10, -6.0 / 20), accuracy: 1e-9)
        // +3 dB on a 0.9 peak would clip: lowered so the peak stays at full scale.
        XCTAssertEqual(try XCTUnwrap(gain.linearGain(for: .album)), 1 / 0.9, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(gain.linearGain(for: .album, preventClipping: false)), pow(10, 3.0 / 20), accuracy: 1e-9)
        XCTAssertNil(ReplayGainInfo().gainDB(for: .track))
        XCTAssertEqual(ReplayGainInfo(trackGain: nil, trackPeak: nil, albumGain: -2, albumPeak: nil).gainDB(for: .track), -2, "the other kind stands in")
    }

    func testTagsComeThroughTheProbe() throws {
        let url = try make("tagged.flac", ["-f", "lavfi", "-i", "sine=duration=1", "-metadata", "title=Probe Title", "-metadata", "artist=Probe Artist",
                                            "-metadata", "REPLAYGAIN_TRACK_GAIN=-5.00 dB", "-c:a", "flac"])
        let info = try MediaProbe.probe(url)
        let tags = MusicTags(info.tags)
        XCTAssertEqual(tags.title, "Probe Title")
        XCTAssertEqual(tags.artist, "Probe Artist")
        XCTAssertEqual(tags.replayGain.trackGain, -5)
    }

    // MARK: CUE sheets

    func testCueSheetTimesAndChapters() throws {
        let text = """
        REM GENRE Jazz
        REM DATE 1999
        REM REPLAYGAIN_ALBUM_GAIN -7.20 dB
        PERFORMER "The Band"
        TITLE "The Album"
        FILE "album.flac" WAVE
          TRACK 01 AUDIO
            TITLE "First"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Second"
            PERFORMER "Guest"
            INDEX 00 03:29:50
            INDEX 01 03:32:37
          TRACK 03 AUDIO
            TITLE "Third"
            INDEX 01 07:10:15
        """
        let sheet = try XCTUnwrap(CueSheet.parse(text))
        XCTAssertEqual(sheet.title, "The Album")
        XCTAssertEqual(sheet.performer, "The Band")
        XCTAssertEqual(sheet.tracks.count, 3)
        XCTAssertEqual(sheet.tracks[1].start, 3 * 60 + 32 + 37.0 / 75, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(sheet.tracks[1].pregap), 3 * 60 + 29 + 50.0 / 75, accuracy: 1e-9)
        XCTAssertEqual(sheet.rem["replaygain_album_gain"], "-7.20 dB")
        let chapters = sheet.chapters(duration: 600)
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters[2].end, 600)
        XCTAssertEqual(chapters[1].title, "02  Guest – Second")
        XCTAssertEqual(chapters[0].title, "01  First")
        XCTAssertEqual(chapters[0].end, chapters[1].start, accuracy: 1e-9)
    }

    func testCueSheetLegacyEncodingsAndBounds() throws {
        // Windows-1252: "Café" with a single byte 0xE9, no BOM.
        var data = Data("PERFORMER \"Caf".utf8); data.append(0xE9)
        data.append(Data("\"\nTITLE \"T\"\nFILE \"a.wav\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 00:00:00\n".utf8))
        XCTAssertEqual(CueSheet.parse(data: data)?.performer, "Café")
        // UTF-16 with a BOM.
        let utf16 = "TITLE \"Ünï\"\nFILE \"a.wav\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 00:00:00\n".data(using: .utf16)!
        XCTAssertEqual(CueSheet.parse(data: utf16)?.title, "Ünï")
        // CR-only line endings and unquoted names.
        let cr = "TITLE Album\rFILE a.wav WAVE\r TRACK 01 AUDIO\r  INDEX 01 00:00:00\r"
        XCTAssertEqual(CueSheet.parse(cr)?.tracks.count, 1)
        // More than the cap of tracks and more than the byte cap are cut off, not trusted.
        var big = "FILE \"a.wav\" WAVE\n"
        for i in 1...1_200 { big += " TRACK \(String(format: "%02d", i % 100)) AUDIO\n  INDEX 01 \(String(format: "%02d", (i / 60) % 60)):\(String(format: "%02d", i % 60)):00\n" }
        XCTAssertLessThanOrEqual(CueSheet.parse(big)?.tracks.count ?? 0, CueSheet.maxTracks)
        XCTAssertNil(CueSheet.parse(data: Data(repeating: 0x41, count: CueSheet.maxBytes + 10)), "an oversized file is refused")
        XCTAssertNil(CueSheet.time("99:99"))
    }

    func testCueSheetWithSeveralFilesResolvesByName() throws {
        let dir = try scratch("cue-multi")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["01 One.flac", "02 Two.flac"] { try Data().write(to: dir.appendingPathComponent(name)) }
        let text = "FILE \"01 One.wav\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 00:00:00\nFILE \"02 Two.wav\" WAVE\n TRACK 02 AUDIO\n  INDEX 01 00:00:00\n"
        let sheet = try XCTUnwrap(CueSheet.parse(text))
        XCTAssertEqual(sheet.files, ["01 One.wav", "02 Two.wav"])
        let resolved = sheet.resolvedFiles(besides: dir.appendingPathComponent("album.cue"))
        XCTAssertEqual(resolved["01 One.wav"]?.lastPathComponent, "01 One.flac", "an extension changed by the ripper still finds its file")
        XCTAssertEqual(resolved["02 Two.wav"]?.lastPathComponent, "02 Two.flac")
    }

    // MARK: Lyrics

    func testLyricsParsing() {
        let synced = Lyrics.parse("[ar:A]\n[offset:+500]\n[00:01.00]one\n[00:02.50][00:09.00]two <00:02.80>words\n[00:04]\n")
        XCTAssertTrue(synced.isSynced)
        XCTAssertEqual(synced.lines.map(\.text), ["one", "two words", "", "two words"])
        XCTAssertEqual(synced.lines.map(\.time), [0.5, 2.0, 3.5, 8.5], "[offset:+500] moves every line 0.5 s earlier; several stamps make several lines")
        XCTAssertNil(synced.currentLine(at: 0.1))
        XCTAssertEqual(synced.currentLine(at: 2.2), 1)
        XCTAssertEqual(synced.currentLine(at: 100), 3)
        let plain = Lyrics.parse("first line\nsecond line\n")
        XCTAssertFalse(plain.isSynced)
        XCTAssertEqual(plain.plain, "first line\nsecond line")
        XCTAssertLessThanOrEqual(Lyrics.parse(String(repeating: "la ", count: 400_000)).plain.count, Lyrics.maxCharacters)
    }

    // MARK: Cover art

    func testCoverArtEmbeddedAndSidecarAreBounded() throws {
        let png = try make("cover-src.png", ["-f", "lavfi", "-i", "gradients=s=3000x3000:d=1:speed=0.01", "-frames:v", "1"])
        let tagged = try make("with-art.flac", ["-f", "lavfi", "-i", "sine=duration=1", "-i", png.path, "-map", "0:a", "-map", "1:v", "-c:a", "flac", "-c:v", "copy", "-disposition:v", "attached_pic"])
        let embedded = try XCTUnwrap(CoverArt.load(for: tagged))
        XCTAssertEqual(embedded.source, "embedded")
        XCTAssertLessThanOrEqual(max(embedded.image.width, embedded.image.height), CoverArt.maxPixels, "a 3000 px picture is decoded at 1200 px at most")
        XCTAssertGreaterThanOrEqual(embedded.originalSize.width, 3000)

        let folder = try scratch("art-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let song = folder.appendingPathComponent("song.mp3")
        try Data().write(to: song)
        XCTAssertNil(CoverArt.sidecar(for: song))
        try FileManager.default.copyItem(at: png, to: folder.appendingPathComponent("Folder.png"))
        XCTAssertEqual(CoverArt.sidecar(for: song)?.lastPathComponent, "Folder.png")
        XCTAssertNil(CoverArt.decode(Data(repeating: 0, count: 100), source: "x"), "garbage is not a picture")
        XCTAssertNil(CoverArt.decode(Data(count: CoverArt.maxBytes + 1), source: "x"), "past the byte cap is refused")
    }

    // MARK: Format line

    func testFormatLines() throws {
        let flac = try make("line-24-96.flac", ["-f", "lavfi", "-i", "sine=duration=1:sample_rate=96000", "-ac", "2", "-sample_fmt", "s32", "-c:a", "flac"])
        XCTAssertEqual(MusicFormat.line(for: try MediaProbe.probe(flac)), "FLAC · 24-bit · 96 kHz · 2 ch")
        let mp3 = try make("line.mp3", ["-f", "lavfi", "-i", "sine=duration=1:sample_rate=44100", "-ac", "2", "-c:a", "libmp3lame", "-b:a", "192k"])
        let line = try XCTUnwrap(MusicFormat.line(for: try MediaProbe.probe(mp3)))
        XCTAssertTrue(line.hasPrefix("MP3 · "), line)
        XCTAssertTrue(line.hasSuffix("44.1 kHz · 2 ch"), line)
    }

    // MARK: Preferences

    @MainActor
    func testMusicPreferencesClampAndPersist() {
        let defaults = MemoryDefaults()
        let prefs = MusicPreferences(defaults: defaults)
        XCTAssertTrue(prefs.gapless)
        XCTAssertEqual(prefs.crossfade, 0, "crossfade is off by default")
        prefs.crossfade = 6
        XCTAssertEqual(MusicPreferences(defaults: defaults).crossfade, 6)
        defaults.set(99.0, forKey: "music.crossfade")
        XCTAssertLessThanOrEqual(MusicPreferences(defaults: defaults).crossfade, MusicPreferences.maxCrossfade)
    }

    // MARK: Pre-roll (the seek bug)

    /// Before the fix a seek into the middle of an MP3 played the wrong first samples (the decoder had no previous frames to build on).
    /// With no pre-roll the check still finds it; with the pre-roll the extended engine uses, it does not.
    func testSeekWithoutPrerollIsWrongAndWithPrerollIsRight() throws {
        let url = try make("preroll-check.mp3", ["-f", "lavfi", "-i", "aevalsrc=0.4*sin(2*PI*440*t)+0.1*sin(2*PI*1500*t):s=44100:d=3", "-c:a", "libmp3lame", "-b:a", "128k"])
        let e = MusicFormatCheck.expectation(for: "x.mp3")
        let without = MusicFormatCheck.check(url, expectedDuration: 3, tolerance: e.tolerance, lagAllowance: e.lag, preroll: 0)
        XCTAssertFalse(without.issues.isEmpty, "with no pre-roll a seek lands on wrong samples: \(without.line)")
        let with = MusicFormatCheck.check(url, expectedDuration: 3, tolerance: e.tolerance, lagAllowance: e.lag)
        XCTAssertEqual(with.issues, [], with.line)
    }

    // MARK: Gapless in the player

    /// Three tracks in a playlist: the second and third start by themselves, exactly when the one before ends (the host-clock start
    /// the engine was given is within a tenth of a second of the end it saw), on both engines, and nothing stops playback in between.
    @MainActor
    func testPlaylistJoinsAreGapless() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        for (ext, codec) in [("flac", ["-c:a", "flac"]), ("opus", ["-c:a", "libopus", "-b:a", "96k"])] {
            var urls: [URL] = []
            for i in 0..<3 {
                urls.append(try make("join-\(ext)-\(i).\(ext)", ["-f", "lavfi", "-i", "sine=frequency=\(300 + 100 * i):sample_rate=48000:duration=4"] + codec))
            }
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.volume = 0
            let prefs = MusicPreferences.shared
            let savedGapless = prefs.gapless, savedFade = prefs.crossfade
            prefs.gapless = true; prefs.crossfade = 0
            defer { prefs.gapless = savedGapless; prefs.crossfade = savedFade; model.close() }
            model.open(urls[0], playlist: Playlist.explicit(urls))
            var states: [String] = []
            var started = false
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline, !(model.url == urls[2] && model.currentTime > 1.0) {
                try await Task.sleep(for: .milliseconds(20))
                if model.isPlaying { started = true }
                if started, model.status == .ready, !model.isPlaying { states.append("paused at \(model.url?.lastPathComponent ?? "-") \(model.currentTime)") }
            }
            XCTAssertEqual(model.url, urls[2], "\(ext): reached the third track by itself")
            XCTAssertEqual(model.music.gapless.joins, 2, "\(ext): both joins were hand-overs")
            XCTAssertEqual(states, [], "\(ext): playback never stopped between tracks")
            if let e = model.music.gapless.estimateError { print("gapless join \(ext): estimated end vs exact end of the last sample \(String(format: "%+.2f", e * 1000)) ms") }
            let skew = try XCTUnwrap(model.music.gapless.lastSkew, "\(ext): the last join was scheduled on the host clock")
            print("gapless join \(ext): end seen \(String(format: "%+.1f", skew * 1000)) ms from the scheduled start")
            XCTAssertLessThan(abs(skew), 0.12, "\(ext): start moment and end of the old track agree")
        }
    }

    /// (A book: a song keeps no place of its own.)
    /// The next track has a saved resume point and a saved audio delay: it is still opened ahead, buffered from the resume point, and
    /// takes over at the end of the old one with no stop in between. A loop between A and B on the playing track is the one case that opens normally.
    @MainActor
    func testTheNextTrackWithAResumePointAndADelayStillJoinsGaplessly() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        for (ext, codec) in [("flac", ["-c:a", "flac"]), ("opus", ["-c:a", "libopus", "-b:a", "96k"])] {
            let first = try make("resume-\(ext)-0.\(ext)", ["-f", "lavfi", "-i", "sine=frequency=300:sample_rate=48000:duration=4"] + codec)
            let second = try make("resume-book-\(ext)-1.\(ext)", ["-f", "lavfi", "-i", "sine=frequency=400:sample_rate=48000:duration=40", "-metadata", "genre=Audiobook"] + codec)
            let prefs = Preferences(defaults: MemoryDefaults())
            prefs.savePosition(20, for: second)
            prefs.updateRememberedTracks(for: second) { $0.audioDelay = 0.2 }
            let model = PlayerModel(preferences: prefs)
            model.volume = 0
            let music = MusicPreferences.shared
            let savedGapless = music.gapless, savedFade = music.crossfade
            music.gapless = true; music.crossfade = 0
            defer { music.gapless = savedGapless; music.crossfade = savedFade; model.close() }
            model.open(first, playlist: Playlist.explicit([first, second]))
            var states: [String] = []
            var started = false
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline, !(model.url == second && model.currentTime > 20.5) {
                try await Task.sleep(for: .milliseconds(20))
                if model.isPlaying { started = true }
                if started, model.status == .ready, !model.isPlaying { states.append("paused at \(model.url?.lastPathComponent ?? "-") \(model.currentTime)") }
            }
            XCTAssertEqual(model.url, second, "\(ext): reached the second track by itself")
            XCTAssertEqual(model.music.gapless.joins, 1, "\(ext): the join was a hand-over although the next track has a resume point and a delay")
            XCTAssertEqual(states, [], "\(ext): playback never stopped between tracks")
            XCTAssertGreaterThan(model.currentTime, 20, "\(ext): the second track started at its resume point")
            XCTAssertLessThan(model.currentTime, 23, "\(ext): ... and not later")
            if let hybrid = model.engine as? HybridEngine { XCTAssertEqual(hybrid.audioDelay, 0.2, accuracy: 1e-9, "\(ext): the saved delay is in effect") }
        }
    }
}
