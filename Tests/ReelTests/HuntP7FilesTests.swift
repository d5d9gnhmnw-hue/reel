import AVFoundation
import XCTest
@testable import Reel

// Lane P7: files that played black, silent or not at all. All samples are made here with software encoders, or by changing a few bytes in a copy.

@MainActor
class HuntP7Base: BugHunt17AudioBase {
    static let hevc = ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=none:keyint=25:min-keyint=25", "-pix_fmt", "yuv420p"]
    static let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p"]
    static let picture = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25"]
    static let tone = ["-f", "lavfi", "-i", "sine=f=440:r=48000"]
    static func stereo(_ hz: Int) -> [String] { ["-f", "lavfi", "-i", "sine=f=\(hz):r=48000,aformat=channel_layouts=stereo"] }
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }

    /// A file of the given inputs and codecs (built once per name), with an old date: a fresh one is first looked at as a recording in progress.
    func sample(_ name: String, _ args: [String], seconds: Double = 4) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try ffmpeg(args + ["-t", "\(seconds)", url.path])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    /// A copy with the four letters of a track's format changed: the `nth` of these in the sample descriptions.
    func retagged(_ source: URL, from old: String, to new: String, nth: Int = 0, as name: String) throws -> URL {
        var data = try Data(contentsOf: source)
        var places: [Range<Data.Index>] = []
        var from = data.startIndex
        while let box = data.range(of: Data("stsd".utf8), in: from..<data.endIndex) {
            from = box.upperBound
            // version and flags, the count, the entry's size, then its four letters
            let letters = box.upperBound + 12..<box.upperBound + 16
            if letters.upperBound <= data.endIndex, data[letters] == Data(old.utf8) { places.append(letters) }
        }
        let letters = try XCTUnwrap(places.indices.contains(nth) ? places[nth] : nil, "\(old) in \(source.lastPathComponent)")
        data.replaceSubrange(letters, with: Data(new.utf8))
        // The MPEG-4 description beside it would still say AAC.
        if new == "apac", let old = data.range(of: Data("esds".utf8), in: letters.upperBound..<data.endIndex) { data.replaceSubrange(old, with: Data("free".utf8)) }
        return try save(data, as: name)
    }

    /// A copy whose sound tracks are switched on or off and put into alternate groups (one entry a sound track), in the track headers.
    func soundTracks(of source: URL, on: [Bool], groups: [Int], as name: String) throws -> URL {
        var data = try Data(contentsOf: source)
        var from = data.startIndex, n = 0
        while let box = data.range(of: Data("tkhd".utf8), in: from..<data.endIndex) {
            from = box.upperBound
            guard let handler = data.range(of: Data("hdlr".utf8), in: from..<data.endIndex), data[handler.upperBound + 8..<handler.upperBound + 12] == Data("soun".utf8) else { continue }
            let long = data[box.upperBound] == 1
            data[box.upperBound + 3] = on[n] ? data[box.upperBound + 3] | 1 : data[box.upperBound + 3] & ~1
            let group = box.upperBound + 4 + (long ? 32 : 20) + 8 + 2
            data[group] = 0; data[group + 1] = UInt8(groups[n])
            n += 1
        }
        XCTAssertEqual(n, on.count, "sound tracks in \(source.lastPathComponent)")
        return try save(data, as: name)
    }

    private func save(_ data: Data, as name: String) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    /// Opens the file in a player without a window, silent, and plays until its clock has moved this far (or 12 s are over).
    func play(_ url: URL, _ mode: EngineSelector.Mode = .automatic, until seconds: Double = 0.3, preferences: Preferences? = nil) -> PlayerModel {
        let model = PlayerModel(preferences: preferences ?? prefs(mode))
        model.isMuted = true
        model.open(url, autoplay: true)
        spin(12) { model.status == .ready && model.currentTime > seconds }
        addTeardownBlock { @MainActor in model.shutdown() }
        return model
    }

    /// What an asynchronous call gives. (A test that is itself asynchronous cannot play anything: the main queue stands still while it spins the run loop.)
    func result<T: Sendable>(_ work: @escaping @Sendable @MainActor () async throws -> T) throws -> T {
        var outcome: Result<T, Error>?
        Task { @MainActor in
            do { outcome = .success(try await work()) } catch { outcome = .failure(error) }
        }
        spin(20) { outcome != nil }
        return try XCTUnwrap(outcome, "no answer within 20 s").get()
    }

    /// Pictures and sound buffers that reached the screen's and the speaker's queue in the extended engine.
    func delivered(_ model: PlayerModel) -> (pictures: Int, sound: Int) {
        guard let engine = model.engine as? HybridEngine else { return (0, 0) }
        return (engine.diagnostics.videoFrames, engine.diagnostics.audioBuffers)
    }
}

// MARK: - Black pictures

@MainActor
final class HuntP7PictureTests: HuntP7Base {
    /// HEVC tagged "hev1" (what ffmpeg writes for x265 in MP4), H.264 tagged "avc3" and old QuickTime codecs: the system player is "ready", plays the
    /// sound and never shows a picture.
    func testFilesTheSystemPlayerShowsBlackPlayInTheExtendedEngine() throws {
        let hev1 = try sample("p7-hev1.mp4", Self.picture + Self.tone + Self.hevc + ["-c:a", "aac"])
        let hvc1 = try sample("p7-hvc1.mp4", Self.picture + Self.tone + Self.hevc + ["-tag:v", "hvc1", "-c:a", "aac"])
        let plain = try sample("p7-avc1.mp4", Self.picture + Self.tone + Self.h264 + ["-c:a", "aac"])
        let files = [
            hev1,
            try sample("p7-hev1.mov", Self.picture + Self.tone + Self.hevc + ["-tag:v", "hev1", "-c:a", "aac"]),
            try retagged(hvc1, from: "hvc1", to: "dvhe", as: "p7-dvhe.mp4"),
            try retagged(plain, from: "avc1", to: "avc3", as: "p7-avc3.mp4"),
            try sample("p7-cinepak.mov", Self.picture + Self.tone + ["-s", "160x96", "-c:v", "cinepak", "-c:a", "pcm_s16le"], seconds: 2),
            try sample("p7-rle.mov", Self.picture + Self.tone + ["-c:v", "qtrle", "-c:a", "pcm_s16le"]),
            try sample("p7-png.mov", Self.picture + Self.tone + ["-c:v", "png", "-c:a", "pcm_s16le"]),
            try sample("p7-j2k.mov", Self.picture + Self.tone + ["-c:v", "jpeg2000", "-c:a", "pcm_s16le"], seconds: 2),
        ]
        for url in files {
            let name = url.lastPathComponent
            XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(url)), .extended, name)
            let model = play(url, until: 0.6)
            XCTAssertEqual(model.status, .ready, name)
            XCTAssertEqual(model.engineKind, .extended, name)
            XCTAssertGreaterThan(delivered(model).pictures, 5, "\(name): pictures come")
            XCTAssertGreaterThan(delivered(model).sound, 0, "\(name): and the sound")
            model.shutdown()
        }
    }

    /// The picture over the timeline, in the Library and on the Continue Watching cards.
    func testThePictureOfAnHev1FileCanBeMade() async throws {
        let url = try sample("p7-hev1.mp4", Self.picture + Self.tone + Self.hevc + ["-c:a", "aac"])
        let info = try MediaProbe.probe(url)
        let frame = try await FrameExporter.thumbnail(url: url, info: info, engine: EngineSelector.choose(for: info), seconds: 1)
        XCTAssertGreaterThan(frame.image.width, 0)
    }

    /// A tag nobody thought of, and "Always native": the system player itself says that it cannot decode the picture. The file goes on in the extended
    /// engine before anything of it was played, from the saved place.
    func testAPictureTheSystemCannotDecodeIsNoticedBeforeItPlays() throws {
        let plain = try sample("p7-avc1.mp4", Self.picture + Self.tone + Self.h264 + ["-c:a", "aac"])
        let long = try sample("p7-avc1-long.mp4", Self.picture + Self.tone + Self.h264 + ["-c:a", "aac"], seconds: 30)
        let odd = try retagged(plain, from: "avc1", to: "avc4", as: "p7-odd.mp4")
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(odd)), .native, "nothing in the list says anything about it")
        let hev1 = try sample("p7-hev1.mp4", Self.picture + Self.tone + Self.hevc + ["-c:a", "aac"])
        for (url, mode) in [(odd, EngineSelector.Mode.automatic), (hev1, .native)] {
            let model = play(url, mode, until: 0.6)
            XCTAssertEqual(model.status, .ready, url.lastPathComponent)
            XCTAssertEqual(model.engineKind, .extended, url.lastPathComponent)
            XCTAssertGreaterThan(delivered(model).pictures, 5, url.lastPathComponent)
            model.shutdown()
        }
        let oddLong = try retagged(long, from: "avc1", to: "avc4", as: "p7-odd-long.mp4")
        let preferences = prefs(.automatic)
        preferences.resumePlayback = true
        preferences.savePosition(14, for: oddLong, duration: 30)
        let model = play(oddLong, until: 14.3, preferences: preferences)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertGreaterThan(model.currentTime, 14, "the saved place is kept")
        XCTAssertLessThan(model.currentTime, 20)
        XCTAssertGreaterThan(delivered(model).pictures, 0)
        // Pictures for the Library of a file whose tag is not in the list either.
        let info = try MediaProbe.probe(odd)
        let frame = try result { try await FrameExporter.thumbnail(url: odd, info: info, engine: .native, seconds: 1) }
        XCTAssertGreaterThan(frame.image.width, 0)
    }

    /// Motion JPEG with a sampling the system says it can decode and then does not: the net under everything else. No picture after a moment, none when
    /// asked for one, and the extended engine has one: the film goes on there, at the same place, playing or paused as it was.
    func testAFileThatStaysBlackGoesOnInTheExtendedEngineAtTheSamePlace() throws {
        let url = try sample("p7-jpeg444.mov", Self.picture + Self.tone + ["-c:v", "mjpeg", "-pix_fmt", "yuvj444p", "-c:a", "aac"], seconds: 12)
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(url)), .native)
        let model = PlayerModel(preferences: prefs(.automatic))
        model.isMuted = true
        addTeardownBlock { @MainActor in model.shutdown() }
        model.open(url, autoplay: true)
        spin(10) { model.status == .ready }
        model.seek(to: 5)
        var last = 0.0
        spin(10) { if model.engineKind == .native { last = max(last, model.currentTime) }; return model.engineKind == .extended && model.status == .ready && model.currentTime > last + 0.2 }
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertGreaterThan(last, 4.9)
        XCTAssertGreaterThan(model.currentTime, 4.9, "the same place")
        XCTAssertLessThan(model.currentTime, last + 4)
        XCTAssertTrue(model.isPlaying, "it goes on playing")
        XCTAssertGreaterThan(delivered(model).pictures, 3)
    }
}

// MARK: - Files that are right stay in the system player

@MainActor
final class HuntP7StayTests: HuntP7Base {
    /// HDR10, HLG, Dolby Vision, spatial, ProRes, plain, captions, text subtitles, a picture that begins late, sound only, covers, other samplings: nothing that the
    /// system player shows and plays may leave it.
    func testFilesThatPlayRightStayInTheSystemPlayer() throws {
        let base = try sample("p7-avc1.mp4", Self.picture + Self.tone + Self.h264 + ["-c:a", "aac"])
        let cover = try sample("p7-cover.jpg", ["-f", "lavfi", "-i", "testsrc2=size=300x300:rate=1", "-frames:v", "1"], seconds: 1)
        var files = ["hdr10-pq.mp4", "bands-hdr10.mp4", "bands-hlg.mp4", "spatial-mvhevc.mov", "spatial-mvhevc-pq.mov", "spatial-mvhevc-hlg.mov", "pattern-prores.mov",
                     "pattern-h264-aac.mp4", "pattern-hevc-aac.mp4", "cc-c608.mov", "subs-movtext.mp4", "proj-equirect360-pq.mp4", "chapters-titled.mp4"].map(Self.fixture)
        files += [
            try sample("p7-late.mp4", ["-itsoffset", "2", "-i", base.path, "-i", base.path, "-map", "0:v", "-map", "1:a", "-c", "copy"], seconds: 6),
            try sample("p7-jpeg420.mov", Self.picture + Self.tone + ["-c:v", "mjpeg", "-pix_fmt", "yuvj420p", "-c:a", "aac"]),
            try sample("p7-2vuy.mov", Self.picture + Self.tone + ["-c:v", "rawvideo", "-pix_fmt", "uyvy422", "-c:a", "pcm_s16le"]),
            // Dolby Vision 5, 8.1 and 8.4.
            try sample("p7-dv5.mp4", ["-i", Self.fixture("dv-p5-tagged.mkv").path, "-map", "0", "-c", "copy", "-strict", "unofficial", "-tag:v", "dvh1"]),
            try sample("p7-dv81.mp4", ["-i", Self.fixture("dv-p81-rpu.mkv").path, "-map", "0", "-c", "copy", "-strict", "unofficial", "-tag:v", "hvc1"]),
            try sample("p7-dv84.mov", ["-i", Self.fixture("dv-p84-rpu.mkv").path, "-map", "0", "-c", "copy", "-strict", "unofficial", "-tag:v", "hvc1"]),
            // Black in every player that uses FFmpeg or AVFoundation; the sound plays, as before.
            try sample("p7-raw420.mov", Self.picture + Self.tone + ["-c:v", "rawvideo", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le"]),
            try sample("p7-mp3.mov", Self.picture + Self.tone + Self.h264 + ["-c:a", "libmp3lame"]),
            try sample("p7-silent.mp4", ["-i", base.path, "-map", "0:v", "-c", "copy"]),
            try sample("p7-song.m4a", Self.tone + ["-i", cover.path, "-map", "0", "-map", "1", "-c:a", "aac", "-c:v", "copy", "-disposition:v:0", "attached_pic"]),
            try sample("p7-song.mp3", Self.tone + ["-i", cover.path, "-map", "0", "-map", "1", "-c:a", "libmp3lame", "-c:v", "copy", "-disposition:v:0", "attached_pic"]),
        ]
        for url in files {
            let name = url.lastPathComponent
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), name)
            let length = try MediaProbe.probe(url).duration
            // Longer than the moment after which a missing picture is asked about.
            let model = play(url, until: min(length * 0.7, 2.6))
            spin(0.4)
            XCTAssertEqual(model.status, .ready, name)
            XCTAssertEqual(model.engineKind, .native, name)
            model.shutdown()
        }
    }
}

// MARK: - Sound that is missing

@MainActor
final class HuntP7SoundTests: HuntP7Base {
    /// MP3 and MP2 inside an MP4: the system leaves the track out of the file, the film plays without any sound and the Audio menu is empty.
    func testMPEGSoundInsideAnMP4IsHeard() throws {
        for (codec, name) in [("libmp3lame", "p7-mp3.mp4"), ("mp2", "p7-mp2.mp4")] {
            let url = try sample(name, Self.picture + Self.tone + Self.h264 + ["-c:a", codec])
            XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(url)), .extended, name)
            for mode in [EngineSelector.Mode.automatic, .native] {
                let model = play(url, mode)
                XCTAssertEqual(model.status, .ready, name)
                XCTAssertEqual(model.engineKind, .extended, "\(name), \(mode)")
                XCTAssertEqual(model.audioTracks.count, 1, "\(name), \(mode)")
                XCTAssertGreaterThan(delivered(model).sound, 0, "\(name), \(mode)")
                XCTAssertGreaterThan(delivered(model).pictures, 0, "\(name), \(mode)")
                model.shutdown()
            }
        }
        // The same sound in a QuickTime file and on its own is the system's.
        let mov = try sample("p7-mp3.mov", Self.picture + Self.tone + Self.h264 + ["-c:a", "libmp3lame"])
        let mp3 = try sample("p7-only.mp3", Self.tone + ["-c:a", "libmp3lame"])
        for url in [mov, mp3] { XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(url)), .native, url.lastPathComponent) }
    }

    /// QDesign Music and GSM are not among the system's sound decoders.
    func testOldQuickTimeSoundGoesToTheExtendedEngine() {
        for codec in ["qdm2", "qdmc", "gsm"] {
            let streams = [StreamInfo(index: 0, kind: .video, codecName: "h264", width: 640, height: 360), StreamInfo(index: 1, kind: .audio, codecName: codec)]
            let info = MediaInfo(url: URL(fileURLWithPath: "/x.mov"), container: "mov,mp4,m4a,3gp,3g2,mj2", containerLongName: "", duration: 1, bitRate: 0, title: nil, streams: streams, chapters: [])
            XCTAssertEqual(EngineSelector.choose(for: info), .extended, codec)
        }
    }

    /// A film whose sound tracks are all switched off in the file and not offered as a choice: no sound, and nothing in the menu to switch on.
    func testAFilmWithNoSoundTrackThatPlaysGoesToTheExtendedEngine() throws {
        let two = try twoLanguages("p7-two.mp4")
        let url = try soundTracks(of: two, on: [false, false], groups: [0, 0], as: "p7-all-off.mp4")
        let model = play(url)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertEqual(model.audioTracks.count, 2)
        XCTAssertGreaterThan(delivered(model).sound, 0)
    }

    private func twoLanguages(_ name: String) throws -> URL {
        try sample(name, Self.picture + Self.stereo(440) + Self.stereo(880) + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger", "-disposition:a:0", "default", "-disposition:a:1", "default"])
    }

    /// "ffmpeg -map 0 -c copy" from an MKV whose two languages are both marked default: the system plays both at once, and the menu lists one or none.
    func testTwoLanguagesThatAreBothOnDoNotPlayAtOnce() throws {
        let two = try twoLanguages("p7-two.mp4")
        for (name, on, groups) in [("p7-both-12.mp4", [true, true], [1, 2]), ("p7-both-0.mp4", [true, true], [0, 0]), ("p7-second-off-0.mp4", [true, false], [0, 0])] {
            let url = try soundTracks(of: two, on: on, groups: groups, as: name)
            let model = play(url)
            XCTAssertEqual(model.engineKind, .extended, name)
            XCTAssertEqual(model.audioTracks.count, 2, "\(name): both languages can be chosen")
            XCTAssertGreaterThan(delivered(model).sound, 0, name)
            model.shutdown()
        }
    }

    /// Tracks the system player handles as they are meant: two languages in one group of choices (it plays one and lists both), and sound without a
    /// language in several tracks, which belongs together (a camera's microphones, system sound and a microphone, music and effects) and is mixed.
    func testSoundTracksThatBelongTogetherStayInTheSystemPlayer() throws {
        let two = try twoLanguages("p7-two.mp4")
        let choices = try soundTracks(of: two, on: [true, true], groups: [1, 1], as: "p7-both-1.mp4")
        let monos = try sample("p7-monos.mov", Self.picture + Self.tone + Self.tone + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-disposition:a:0", "default", "-disposition:a:1", "default"])
        let stems = try sample("p7-stems.mov", Self.picture + Self.stereo(440) + Self.stereo(880) + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-disposition:a:0", "default", "-disposition:a:1", "default"])
        for (url, listed) in [(choices, 2), (monos, 1), (stems, 1)] {
            let model = play(url, until: 0.6)
            XCTAssertEqual(model.engineKind, .native, url.lastPathComponent)
            XCTAssertEqual(model.audioTracks.count, listed, url.lastPathComponent)
            model.shutdown()
        }
    }

    /// iPhone 16 and 17 videos carry a second sound track in Apple Positional Audio: it must not take the video away from the system player, and the
    /// extended engine, which has no decoder for it, must neither offer it nor choose it (that was silence without a word, remembered for the file).
    func testAppleSpatialSoundStaysNativeAndIsNotOfferedByTheExtendedEngine() throws {
        let two = try sample("p7-two-plain.mov", Self.picture + Self.tone + Self.tone + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-disposition:a:0", "default", "-disposition:a:1", "0"])
        let second = try retagged(two, from: "mp4a", to: "apac", nth: 1, as: "p7-apac-second.mov")
        let first = try retagged(two, from: "mp4a", to: "apac", nth: 0, as: "p7-apac-first.mov")
        XCTAssertEqual(try MediaProbe.probe(second).audioStreams.map(\.codecName), ["aac", "apple_apac"])
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(second)), .native)
        let native = play(second)
        XCTAssertEqual(native.engineKind, .native)
        native.shutdown()
        for url in [second, first] {
            let model = play(url, .extended)
            XCTAssertEqual(model.engineKind, .extended, url.lastPathComponent)
            XCTAssertEqual(model.audioTracks.count, 1, url.lastPathComponent)
            XCTAssertTrue(model.audioTracks.allSatisfy { $0.title.contains("AAC") }, "\(model.audioTracks.map(\.title))")
            XCTAssertGreaterThan(delivered(model).sound, 0, "\(url.lastPathComponent): the track it can play is heard")
            model.shutdown()
        }
    }
}

// MARK: - Files Reel writes itself

@MainActor
final class HuntP7ConvertTests: HuntP7Base {
    /// A copy into MP4 or MOV without any encoding, and what Reel's own check of the new file says.
    private func copied(_ source: URL, into container: OutputContainer) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent("p7-copied-\(UUID().uuidString.prefix(6)).\(container.fileExtension)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        var request = ConvertRequest(source: source, destination: url, preset: .keepQuality)
        request.container = container
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
        let made = try MediaConverter(request: request, info: info, plan: plan).run()
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: url, measuredSeconds: made.mediaSeconds)
        XCTAssertEqual(checks.filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [], source.lastPathComponent)
        return url
    }

    /// In an MKV every track without a mark counts as default. An MP4 with all of them marked plays both languages at once, and lists one.
    func testAnMKVWithTwoLanguagesBecomesAnMP4ThatPlaysOneAndListsBoth() throws {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let text = Fixtures.dir.appendingPathComponent("p7-lines.srt")
        try "1\n00:00:00,200 --> 00:00:03,500\nHello\n".write(to: text, atomically: true, encoding: .utf8)
        let film = try sample("p7-both-default.mkv", Self.picture + Self.stereo(440) + Self.stereo(880) + ["-i", text.path, "-i", text.path]
            + ["-map", "0", "-map", "1", "-map", "2", "-map", "3", "-map", "4"] + Self.h264
            + ["-c:a", "aac", "-c:s", "srt", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger", "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=ger",
               "-disposition:a:0", "default", "-disposition:a:1", "default", "-disposition:s:0", "default", "-disposition:s:1", "default"])
        XCTAssertEqual(try MediaProbe.probe(film).audioStreams.map(\.isDefault), [true, true])
        for container in [OutputContainer.mp4, .mov] {
            let url = try copied(film, into: container)
            let info = try MediaProbe.probe(url)
            XCTAssertEqual(info.audioStreams.map(\.isDefault), [true, false], container.fileExtension)
            XCTAssertEqual(info.subtitleStreams.map(\.isDefault), [true, false], container.fileExtension)
            let model = play(url)
            XCTAssertEqual(model.engineKind, .native, container.fileExtension)
            XCTAssertEqual(model.audioTracks.count, 2, container.fileExtension)
            for language in ["English", "German"] { XCTAssertTrue(model.subtitleTracks.contains { $0.title.hasPrefix(language) }, "\(model.subtitleTracks.map(\.title))") }
            model.shutdown()
        }
        // An MKV keeps every mark.
        XCTAssertEqual(try MediaProbe.probe(try copied(film, into: .matroska)).audioStreams.map(\.isDefault), [true, true])
    }

    /// The microphones of a camera are meant to be heard together; both stay switched on.
    func testTheMicrophonesOfACameraStaySwitchedOn() throws {
        let camera = try sample("p7-monos.mov", Self.picture + Self.tone + Self.tone + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-disposition:a:0", "default", "-disposition:a:1", "default"])
        XCTAssertEqual(try MediaProbe.probe(try copied(camera, into: .mp4)).audioStreams.map(\.isDefault), [true, true])
    }
}

// MARK: - The rule itself

final class HuntP7RuleTests: XCTestCase {
    private func film(_ sounds: [(codec: String, language: String?)], picture: String? = "h264") -> MediaInfo {
        var streams: [StreamInfo] = []
        if let picture { streams.append(StreamInfo(index: 0, kind: .video, codecName: picture, width: 640, height: 360)) }
        for (n, sound) in sounds.enumerated() { streams.append(StreamInfo(index: n + 1, kind: .audio, codecName: sound.codec, language: sound.language)) }
        return MediaInfo(url: URL(fileURLWithPath: "/x.mp4"), container: "mov,mp4,m4a,3gp,3g2,mj2", containerLongName: "", duration: 1, bitRate: 0, title: nil, streams: streams, chapters: [])
    }

    func testWhatIsMissingAndWhatIsNot() {
        typealias Sound = SystemPlayerCheck.Sound
        func on(_ language: String? = nil) -> Sound { Sound(isDecodable: true, isEnabled: true, language: language) }
        func off(_ language: String? = nil) -> Sound { Sound(isDecodable: true, isEnabled: false, language: language) }
        let broken = Sound(isDecodable: false, isEnabled: true)
        func missing(_ pictures: [Bool], _ sounds: [Sound], _ choices: Set<String>, of info: MediaInfo, protected: Bool = false) -> Bool {
            SystemPlayerCheck(pictures: pictures, sounds: sounds, choices: choices, isProtected: protected).missing(from: info) != nil
        }
        let plain = film([("aac", nil)])
        XCTAssertFalse(missing([true], [on()], ["Unknown language"], of: plain))
        XCTAssertTrue(missing([false], [on()], ["Unknown language"], of: plain), "a picture it cannot decode")
        XCTAssertTrue(missing([], [on()], ["Unknown language"], of: plain), "a picture it left out")
        XCTAssertTrue(missing([true], [], [], of: plain), "sound it left out")
        XCTAssertTrue(missing([true], [broken], ["Unknown language"], of: plain), "sound it cannot decode")
        XCTAssertTrue(missing([true], [off(), off()], [], of: film([("aac", nil), ("aac", nil)])), "sound that is off and not offered")
        // No reason to leave: nothing would be better in the other engine, or nothing is known.
        XCTAssertFalse(missing([], [], [], of: plain), "a stream lists no tracks")
        XCTAssertFalse(missing([false], [broken], [], of: plain, protected: true), "only the system opens a protected film")
        XCTAssertFalse(missing([false], [on()], ["Unknown language"], of: film([("aac", nil)], picture: "none")), "the other engine has no decoder either")
        XCTAssertFalse(missing([false], [on()], ["Unknown language"], of: film([("aac", nil)], picture: "rawvideo")), "raw pictures without a stated arrangement: neither can the other engine")
        XCTAssertFalse(missing([true], [broken], [], of: film([("apple_apac", nil)])), "the same for sound")
        XCTAssertFalse(missing([], [on()], ["Unknown language"], of: film([("aac", nil)], picture: nil)), "a song")
        // Languages.
        let two = film([("aac", "eng"), ("aac", "ger")])
        XCTAssertTrue(missing([true], [on("en"), on("de")], ["en"], of: two), "both at once")
        XCTAssertTrue(missing([true], [on("en"), off("de")], ["en"], of: two), "one cannot be reached")
        XCTAssertTrue(missing([true], [on("en"), off("de")], [], of: two), "one cannot be reached and there is no menu")
        XCTAssertFalse(missing([true], [on("en"), off("de")], ["en", "de"], of: two), "a choice of two")
        XCTAssertFalse(missing([true], [on("en"), off("en"), off("de"), off("de")], ["en", "de"], of: film([("aac", "eng"), ("ac3", "eng"), ("aac", "ger"), ("ac3", "ger")])),
                       "the same language in two formats is one choice")
        XCTAssertFalse(missing([true], [on("en"), on("en")], ["en"], of: film([("aac", "eng"), ("aac", "eng")])), "two tracks of one language are mixed, as in QuickTime Player")
        XCTAssertFalse(missing([true], [on(), on()], ["Unknown language"], of: film([("aac", nil), ("pcm_s16le", nil)])), "a camera's microphones")
        XCTAssertFalse(missing([true], [on("en"), off()], ["en"], of: film([("aac", "eng"), ("apple_apac", "eng")])), "an iPhone's second track")
    }
}

// MARK: - Subtitles, raw pictures, lengths, names

@MainActor
final class HuntP7ReaderTests: HuntP7Base {
    /// The system player lists neither VobSub in an MP4 nor the text track beside it.
    func testAnMP4WithVobSubListsItsSubtitles() throws {
        let url = try sample("p7-vobsub.mp4", ["-i", Self.fixture("bitmap-dvdsub.mkv").path, "-map", "0", "-c", "copy"], seconds: 6)
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(url)), .extended)
        let model = play(url)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertTrue(model.subtitleTracks.contains { $0.title.contains("VobSub") }, "\(model.subtitleTracks.map(\.title))")
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(Self.fixture("subs-movtext.mp4"))), .native, "text is the system's")
    }

    /// Raw .h264 and .hevc files (security cameras, a Raspberry Pi): a jump by time fails in them and left the reader at the end, so nothing ever played.
    func testRawPicturesPlayFromTheStartAndAfterAJump() throws {
        let film = try sample("p7-raw-film.mp4", Self.picture + Self.h264, seconds: 8)
        let kinds: [(String, [String])] = [
            ("p7-raw.h264", ["-c:v", "libx264", "-preset", "veryfast", "-bf", "3", "-g", "25", "-pix_fmt", "yuv420p"]),
            ("p7-raw-nob.264", ["-c:v", "libx264", "-preset", "veryfast", "-bf", "0", "-g", "25", "-pix_fmt", "yuv420p"]),
            ("p7-raw.hevc", ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=none:bframes=3:keyint=25", "-pix_fmt", "yuv420p", "-f", "hevc"]),
            ("p7-raw-nob.265", ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=none:bframes=0:keyint=25", "-pix_fmt", "yuv420p", "-f", "hevc"]),
        ]
        for (name, codec) in kinds {
            let url = try sample(name, Self.picture + codec, seconds: 8)
            let model = play(url)
            XCTAssertEqual(model.status, .ready, name)
            XCTAssertGreaterThan(model.currentTime, 0.3, name)
            XCTAssertGreaterThan(delivered(model).pictures, 5, name)
            // Its length is counted, so the timeline works.
            spin(5) { model.duration > 0 }
            XCTAssertEqual(model.duration, 8, accuracy: 0.1, name)
            let engine = try XCTUnwrap(model.engine as? HybridEngine)
            model.seek(to: 5)
            spin(6) { engine.lastSeekFirstFrameMs != nil && model.currentTime > 5.2 }
            XCTAssertGreaterThan(model.currentTime, 5.2, "\(name): goes on after the jump")
            XCTAssertLessThan(model.currentTime, 7.9, name)
            XCTAssertEqual(try XCTUnwrap(engine.firstFrameSpan, name).start, 5, accuracy: 0.05, "\(name): the first picture shown is the one of that place")
            // To the end: not a picture of the last run is missing, and it ends as a file does.
            spin(6) { !model.isPlaying }
            XCTAssertFalse(model.isPlaying, "\(name): it ends")
            XCTAssertEqual(model.status, .ready, name)
            model.shutdown()
            // The picture of 5 s is really the one the film has there.
            let here = try still(url, at: 5), same = try still(film, at: 5), other = try still(film, at: 5.4)
            XCTAssertLessThan(difference(here, same) * 3, difference(here, other), name)
        }
    }

    private func still(_ url: URL, at seconds: Double) throws -> CGImage {
        let info = try MediaProbe.probe(url)
        return try result { try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: seconds) }.image
    }

    private func difference(_ a: CGImage, _ b: CGImage) -> Double {
        func bytes(_ image: CGImage) -> [UInt8] {
            var data = [UInt8](repeating: 0, count: 160 * 90 * 4)
            data.withUnsafeMutableBytes { raw in
                let context = CGContext(data: raw.baseAddress, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 640, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: 160, height: 90))
            }
            return data
        }
        return Double(zip(bytes(a), bytes(b)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(160 * 90 * 4)
    }

    /// A recording made in a browser, or one a crash cut off, says no length: the timeline was dead (no click, no drag, no pictures over it).
    func testAFileWithoutAWrittenLengthGetsOne() throws {
        for (name, args) in [("p7-live.webm", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "300k", "-g", "50", "-c:a", "libopus", "-f", "webm", "-live", "1"]),
                             ("p7-live.mkv", Self.h264 + ["-c:a", "aac", "-f", "matroska", "-live", "1"])] {
            let url = try sample(name, Self.picture + Self.tone + args, seconds: 8)
            XCTAssertEqual(try MediaProbe.probe(url).duration, 0, "\(name) says no length")
            let model = PlayerModel(preferences: prefs(.automatic))
            model.isMuted = true
            // Paused: the length comes without a clock that runs.
            model.open(url, autoplay: false)
            spin(8) { model.duration > 0 }
            XCTAssertEqual(model.duration, 8, accuracy: 0.15, name)
            XCTAssertEqual(try XCTUnwrap(model.info).duration, 8, accuracy: 0.15, name)
            model.hoverTimeline(at: 6)
            XCTAssertNotNil(model.thumbnailProvider, "\(name): pictures over the timeline")
            model.seek(to: 5)
            model.play()
            spin(5) { model.currentTime > 5.3 }
            XCTAssertGreaterThan(model.currentTime, 5.3, name)
            model.shutdown()
        }
    }

    /// HDV camcorders write .m2t: in the Library, in a folder and for "next in the folder" it counts as a video.
    func testTheTapesOfHDVCamcordersCountAsVideo() throws {
        XCTAssertTrue(MediaTypes.isMedia(URL(fileURLWithPath: "/Volumes/Tapes/clip.M2T")))
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.root.appendingPathComponent("Resources/Info.plist")))
        let types = try XCTUnwrap((plist["UTImportedTypeDeclarations"] ?? plist["UTExportedTypeDeclarations"]) as? [[String: Any]])
        let ours = types.first { $0["UTTypeIdentifier"] as? String == "local.reel.m2ts" }
        let endings = (ours?["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String]
        XCTAssertEqual(endings?.contains("m2t"), true, "the system has no type of its own for it")
    }
}
