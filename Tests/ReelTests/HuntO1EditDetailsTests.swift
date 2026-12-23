import XCTest
@testable import Reel

/// Edit Details must never lose anything from the owner's file. Each test edits the title of a file that carries something a re-mux
/// drops, then compares the two files with ffprobe: every stream, side data, packet and tag other than the title.
final class HuntO1EditDetailsTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        folder = Fixtures.dir.appendingPathComponent("o1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    @discardableResult
    private func run(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = folder
        let out = Pipe(), errors = Pipe()
        p.standardOutput = out; p.standardError = errors
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(tool) \(args.joined(separator: " ")): \(String(decoding: message, as: UTF8.self))")
        return data
    }

    private func ffmpeg(_ args: [String], to name: String) throws -> URL {
        try run(Fixtures.ffmpeg, ["-nostdin", "-v", "error", "-y"] + args + [name])
        return folder.appendingPathComponent(name)
    }

    private func fixture(_ name: String, as copy: String? = nil) throws -> URL {
        let url = folder.appendingPathComponent(copy ?? name)
        try FileManager.default.copyItem(at: root.appendingPathComponent("Fixtures/\(name)"), to: url)
        return url
    }

    private let picture = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=2"]
    private let tone = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2"]
    private var h264: [String] { picture + tone + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"] }

    /// Everything ffprobe says about a file, without positions and without the title.
    private func snapshot(_ url: URL) throws -> [String] {
        let probe = Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe")
        let json = try run(probe, ["-v", "error", "-of", "json", "-show_format", "-show_streams", "-show_chapters", "-show_data_hash", "md5", url.path])
        var out: [String] = []
        func flatten(_ value: Any, _ path: String) {
            if let dictionary = value as? [String: Any] { for (k, v) in dictionary { flatten(v, path + "." + k) } }
            else if let list = value as? [Any] { for (i, v) in list.enumerated() { flatten(v, path + "[\(i)]") } }
            else {
                let key = path.lowercased()
                if ["format.filename", "format.size", "format.bit_rate", "format.probe_score"].contains(where: { key.hasSuffix($0) }) || key.hasSuffix("tags.title") { return }
                out.append("\(path)=\(value)")
            }
        }
        flatten(try JSONSerialization.jsonObject(with: json), "")
        let packets = try run(probe, ["-v", "error", "-of", "compact", "-show_packets", "-show_data_hash", "md5", url.path])
        out += String(decoding: packets, as: UTF8.self).split(separator: "\n").map {
            // Ogg repeats the file's tags on the first packet: the title is left out there too.
            $0.replacingOccurrences(of: "\\|pos=[^|]*", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\|tag:title=[^|]*", with: "", options: [.regularExpression, .caseInsensitive])
        }
        return out.sorted()
    }

    private func edit(_ url: URL, title: String = "Edited Title", file: StaticString = #filePath, line: UInt = #line) {
        do {
            let prepared = try MetadataWriter.prepare(url: url, changes: [("title", title)], cover: .keep)
            XCTAssertEqual(prepared.droppedTags, [], "\(url.lastPathComponent) would lose tags", file: file, line: line)
            try MetadataWriter.commit(prepared)
        } catch {
            XCTFail("\(url.lastPathComponent): \(error.localizedDescription)", file: file, line: line)
        }
    }

    /// The edit is made and nothing but the title differs.
    private func assertOnlyTheTitleChanges(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try snapshot(url)
        edit(url, file: file, line: line)
        let after = try snapshot(url)
        let lost = Set(before).subtracting(after).sorted(), gained = Set(after).subtracting(before).sorted()
        XCTAssertEqual(lost, [], "\(url.lastPathComponent) lost (first of \(lost.count))", file: file, line: line)
        XCTAssertEqual(Array(gained.prefix(4)), [], "\(url.lastPathComponent) gained", file: file, line: line)
        XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "Edited Title", url.lastPathComponent, file: file, line: line)
    }

    private func contains(_ url: URL, _ text: String) throws -> Bool { try Data(contentsOf: url).range(of: Data(text.utf8)) != nil }

    // MARK: MP4 and MOV

    private func dolbyVision(_ source: String, tag: String, as name: String) throws -> URL {
        let input = root.appendingPathComponent("Fixtures/\(source)").path
        // FFmpeg writes no Dolby Vision box with its QuickTime muxer: a QuickTime brand on the MP4 layout makes the .mov.
        let brand = name.hasSuffix(".mov") ? ["-f", "mp4", "-brand", "qt  "] : []
        return try ffmpeg(["-i", input, "-c", "copy", "-strict", "unofficial", "-tag:v", tag] + brand, to: name)
    }

    func testDolbyVisionStaysInMP4AndMOV() throws {
        for (source, tag, name, profile) in [("dv-p81-rpu.mkv", "hvc1", "a.mp4", 8), ("dv-p81-rpu.mkv", "dvh1", "b.mp4", 8),
                                             ("dv-p5-tagged.mkv", "dvh1", "c.mp4", 5), ("dv-p81-rpu.mkv", "hvc1", "d.mov", 8)] {
            let url = try dolbyVision(source, tag: tag, as: name)
            XCTAssertEqual(try MediaProbe.probe(url).primaryVideo?.hdr.dolbyVisionProfile, profile, "\(name): the fixture carries it")
            try assertOnlyTheTitleChanges(url)
            XCTAssertEqual(try MediaProbe.probe(url).primaryVideo?.hdr.dolbyVisionProfile, profile, "\(name): Dolby Vision is gone")
        }
    }

    func testThreeDAndSphericalMarksStay() throws {
        for name in ["stereo-sbs-full-st3d.mp4", "stereo-tb-full-st3d.mp4", "proj-cubemap-sv3d.mp4", "proj-equirect180-sv3d.mp4", "proj-equirect360-v1.mp4",
                     "proj-equirect180-apple.mov", "spatial-mvhevc.mov"] {
            try assertOnlyTheTitleChanges(fixture(name))
        }
    }

    func testHDRAndColorStay() throws {
        try assertOnlyTheTitleChanges(fixture("hdr10-pq.mp4"))
        let plus = try ffmpeg(["-i", root.appendingPathComponent("Fixtures/hdr10plus.mkv").path, "-c", "copy"], to: "plus.mp4")
        try assertOnlyTheTitleChanges(plus)
        let color = try ffmpeg(picture + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-chroma_sample_location", "topleft",
                                          "-color_range", "pc", "-colorspace", "bt470bg", "-color_primaries", "bt470bg", "-color_trc", "gamma28"], to: "color.mp4")
        try assertOnlyTheTitleChanges(color)
    }

    func testIPhoneLocationCameraAndDateStay() throws {
        let url = try ffmpeg(h264 + ["-movflags", "use_metadata_tags", "-metadata", "com.apple.quicktime.location.ISO6709=+37.3349-122.0090+010.000/",
                                     "-metadata", "com.apple.quicktime.make=Apple", "-metadata", "com.apple.quicktime.model=iPhone 15 Pro",
                                     "-metadata", "com.apple.quicktime.creationdate=2024-05-06T07:08:09+0200"], to: "iphone.mov")
        try assertOnlyTheTitleChanges(url)
        XCTAssertEqual(MediaDetails.load(url)?.tag("com.apple.quicktime.model"), "iPhone 15 Pro")
    }

    func testAppleSoundPrimingAndITunesDataStay() throws {
        let wave = try ffmpeg(tone + ["-c:a", "pcm_s16le"], to: "tone.wav")
        for (format, name) in [("aac", "aac.m4a"), ("alac", "alac.m4a")] {
            try run("/usr/bin/afconvert", ["-f", "m4af", "-d", format, wave.path, name])
            try assertOnlyTheTitleChanges(folder.appendingPathComponent(name))
        }
        XCTAssertTrue(try contains(folder.appendingPathComponent("aac.m4a"), "iTunSMPB"))
    }

    func testFilesAppleWritesStay() throws {
        let source = try ffmpeg(h264, to: "source.mp4")
        for (preset, name) in [("PresetPassthrough", "pass.mov"), ("PresetAppleM4VCellular", "cell.m4v")] {
            try run("/usr/bin/avconvert", ["--source", source.path, "--preset", preset, "--output", name])
            let url = folder.appendingPathComponent(name)
            let aperture = try contains(url, "tapt"), dependencies = try contains(url, "sdtp"), color = try contains(url, "colr")
            try assertOnlyTheTitleChanges(url)
            XCTAssertEqual(try contains(url, "tapt"), aperture, name)
            XCTAssertEqual(try contains(url, "sdtp"), dependencies, name)
            XCTAssertEqual(try contains(url, "colr"), color, name)
        }
    }

    private func tracks(_ name: String, subtitles: [String], extra: [String] = []) throws -> URL {
        let srt = root.appendingPathComponent("Fixtures/pattern.srt").path
        return try ffmpeg(picture + tone + tone + ["-f", "srt", "-i", srt, "-map", "0", "-map", "1", "-map", "2", "-map", "3", "-c:v", "libx264", "-preset", "ultrafast",
                                                   "-pix_fmt", "yuv420p", "-c:a", "aac"] + subtitles + ["-metadata:s:a:0", "language=eng", "-metadata:s:a:0", "title=Main",
                                                   "-metadata:s:a:0", "handler_name=Main", "-metadata:s:a:1", "language=fra", "-disposition:a:0", "default",
                                                   "-disposition:a:1", "comment", "-metadata:s:s:0", "language=deu", "-disposition:s:0", "forced+hearing_impaired", "-t", "2"] + extra, to: name)
    }

    func testTrackNamesMarksSubtitleStylesTimecodeAndOffsetsStay() throws {
        try assertOnlyTheTitleChanges(tracks("tracks.mp4", subtitles: ["-c:s", "mov_text"]))
        try assertOnlyTheTitleChanges(ffmpeg(h264 + ["-timecode", "01:02:03:04", "-metadata", "creation_time=2024-05-06T07:08:09Z"], to: "timecode.mp4"))
        try assertOnlyTheTitleChanges(ffmpeg(picture + ["-itsoffset", "0.5"] + tone + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], to: "late.mp4"))
        let base = try ffmpeg(h264, to: "base.mp4")
        try assertOnlyTheTitleChanges(ffmpeg(["-display_rotation", "90", "-i", base.path, "-c", "copy"], to: "turned.mp4"))
    }

    /// The movie box before the picture data grows: every position in it moves, and the file plays the same.
    func testGrowingAMovieBoxThatComesFirstKeepsEveryPacket() throws {
        let url = try ffmpeg(h264 + ["-movflags", "+faststart"], to: "fast.mp4")
        let before = try snapshot(url)
        edit(url, title: String(repeating: "long title ", count: 800))
        let after = try snapshot(url)
        XCTAssertEqual(Set(before).subtracting(after).sorted(), [])
        edit(url, title: "Edited Title")   // and back to a short one
        XCTAssertEqual(Set(before).subtracting(try snapshot(url)).sorted(), [])
    }

    func testFragmentedMP4IsEditedWithoutLosingPackets() throws {
        for (name, flags) in [("frag.mp4", "frag_keyframe+empty_moov"), ("fragbase.mp4", "frag_keyframe+empty_moov+omit_tfhd_offset")] {
            let url = try ffmpeg(h264 + ["-g", "25", "-movflags", flags], to: name)
            try assertOnlyTheTitleChanges(url)
        }
    }

    func testChapterEditKeepsEverythingElse() throws {
        let url = try dolbyVision("dv-p81-rpu.mkv", tag: "hvc1", as: "dvch.mp4")
        let chapters = [ChapterEdit(start: 0.5, title: "Late start"), ChapterEdit(start: 1, title: "Two")]
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: chapters))
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.chapters.map(\.title), ["Late start", "Two"])
        XCTAssertEqual(info.chapters.first?.start ?? -1, 0.5, accuracy: 0.01)
        XCTAssertEqual(info.primaryVideo?.hdr.dolbyVisionProfile, 8)
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: []))
        XCTAssertEqual(try MediaProbe.probe(url).chapters.count, 0)
    }

    // MARK: MKV

    func testMatroskaKeepsTracksFontsMarksAndColor() throws {
        let font = folder.appendingPathComponent("font.ttf")
        try Data((0..<3000).map { UInt8($0 & 255) }).write(to: font)
        let url = try tracks("tracks.mkv", subtitles: ["-c:s", "ass"], extra: ["-attach", font.path, "-metadata:s:t:0", "mimetype=font/ttf", "-metadata", "DIRECTOR=Someone"])
        try assertOnlyTheTitleChanges(url)
        for name in ["dv-p81-rpu.mkv", "dv-p5-tagged.mkv", "dv-p84-rpu.mkv", "hdr10-pq.mkv", "hlg.mkv", "hdr10plus.mkv", "proj-equirect360.mkv",
                     "stereo-tb-righteyefirst.mkv", "chapters-titled.mkv"] {
            try assertOnlyTheTitleChanges(fixture(name, as: "x-\(name)"))
        }
    }

    func testAnMKVWithManyFontsIsEdited() throws {
        let base = try ffmpeg(h264, to: "base.mp4")
        var args = ["-i", base.path, "-c", "copy"]
        for i in 0..<90 {
            let font = folder.appendingPathComponent("f\(i).ttf")
            try Data("font \(i)".utf8).write(to: font)
            args += ["-attach", font.path, "-metadata:s:t:\(i)", "mimetype=font/ttf"]
        }
        try assertOnlyTheTitleChanges(ffmpeg(args, to: "many.mkv"))
    }

    /// Ordered chapters and linked-file marks are beyond the chapter list Reel edits: it asks before dropping them.
    func testMatroskaSeveralEditionsAreNamedBeforeAChapterEditDropsThem() throws {
        let url = try ffmpeg(h264, to: "editions.mkv")
        var data = try Data(contentsOf: url)
        // A second edition and an ordered flag, appended as a Chapters element would be by mkvmerge, inside the segment.
        func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] { id + [0x80 | UInt8(body.count)] + body }
        let atom = element([0xB6], element([0x73, 0xC4], [1]) + element([0x91], [0]))
        let chapters = element([0x10, 0x43, 0xA7, 0x70], element([0x45, 0xB9], element([0x45, 0xDD], [1]) + atom) + element([0x45, 0xB9], atom))
        let segment = try XCTUnwrap(data.range(of: Data([0x18, 0x53, 0x80, 0x67])))
        var size = 0
        for i in 1..<8 { size = size << 8 | Int(data[segment.upperBound + i]) }
        XCTAssertEqual(data[segment.upperBound], 1, "ffmpeg writes an eight-byte segment size")
        size += chapters.count
        for i in 1..<8 { data[segment.upperBound + i] = UInt8((size >> ((7 - i) * 8)) & 255) }
        data.append(contentsOf: chapters)
        try data.write(to: url)
        let prepared = try MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: [ChapterEdit(start: 0, title: "New")])
        XCTAssertFalse(prepared.droppedTags.isEmpty, "the other edition would go without a word")
        MetadataWriter.discard(prepared)
        // A title edit keeps both editions as they are.
        edit(url)
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data(chapters)))
    }

    // MARK: FLAC, odd pixel shapes and covers

    func testFLACAndAnamorphicFilesKeepEverything() throws {
        try assertOnlyTheTitleChanges(ffmpeg(tone + ["-c:a", "flac", "-metadata", "MYCUSTOM=x", "-metadata", "replaygain_track_gain=-3 dB"], to: "a.flac"))
        for name in ["wide.mkv", "wide.mp4", "wide.mov"] {
            try assertOnlyTheTitleChanges(ffmpeg(picture + ["-vf", "setsar=4/3", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"], to: name))
        }
    }

    /// Adding a cover and taking it away again leaves every packet of picture and sound, and every other tag, as it was.
    func testCoverChangesTouchNothingElse() throws {
        let png = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=red:size=64x64", "-frames:v", "1"], to: "c.png"))
        let files = [try ffmpeg(h264 + ["-metadata", "comment=keep me"], to: "c.mp4"), try ffmpeg(h264 + ["-metadata", "comment=keep me"], to: "c.mkv"),
                     try ffmpeg(tone + ["-c:a", "libmp3lame", "-metadata", "comment=keep me"], to: "c.mp3"),
                     try ffmpeg(tone + ["-c:a", "flac", "-metadata", "comment=keep me"], to: "c.flac"),
                     try ffmpeg(tone + ["-c:a", "aac", "-metadata", "comment=keep me"], to: "c.m4a")]
        for url in files {
            let name = url.lastPathComponent
            func content() throws -> [String] {
                // The first stream and, in the movies, the second: the cover comes after them.
                let streams = name == "c.mp4" || name == "c.mkv" ? 2 : 1
                return try snapshot(url).filter { line in (0..<streams).contains { line.contains("stream_index=\($0)|") } }
            }
            let before = try content()
            XCTAssertFalse(before.isEmpty, name)
            for cover in [MetadataEdits.Cover.replace(png), .remove] {
                let prepared = try MetadataWriter.prepare(url: url, changes: [], cover: cover)
                XCTAssertEqual(prepared.droppedTags, [], name)
                try MetadataWriter.commit(prepared)
                XCTAssertEqual(try content(), before, name)
                XCTAssertEqual(MediaDetails.load(url)?.coverArt != nil, cover != .remove, name)
                XCTAssertEqual(MediaDetails.load(url)?.tag("comment"), "keep me", name)
            }
        }
    }

    // MARK: Sound files

    func testMP3KeepsOtherFramesPicturesAndGapless() throws {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame", "-metadata", "MYCUSTOM=x", "-metadata", "lyrics-eng=words", "-id3v2_version", "3", "-write_id3v1", "1"], to: "a.mp3")
        // A popularimeter frame (rating), which no re-mux keeps.
        var data = [UInt8](try Data(contentsOf: url))
        let size = data[6..<10].reduce(0) { $0 << 7 | Int($1) }
        let popm: [UInt8] = Array("POPM".utf8) + [0, 0, 0, 9, 0, 0] + Array("a@b".utf8) + [0, 196, 0, 0, 0, 1]
        data.insert(contentsOf: popm, at: 10)
        let total = size + popm.count
        data.replaceSubrange(6..<10, with: [UInt8((total >> 21) & 127), UInt8((total >> 14) & 127), UInt8((total >> 7) & 127), UInt8(total & 127)])
        try Data(data).write(to: url)
        try assertOnlyTheTitleChanges(url)
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data(popm)), "the rating frame is gone")
    }

    func testOggVorbisOpusAndOggFLACKeepTheirSound() throws {
        try assertOnlyTheTitleChanges(ffmpeg(tone + ["-ac", "2", "-c:a", "vorbis", "-strict", "-2", "-metadata", "MYCUSTOM=x"], to: "v.ogg"))
        try assertOnlyTheTitleChanges(ffmpeg(tone + ["-c:a", "libopus", "-metadata", "MYCUSTOM=x"], to: "o.opus"))
        try assertOnlyTheTitleChanges(ffmpeg(tone + ["-c:a", "flac", "-f", "ogg"], to: "f.oga"))
        let url = try ffmpeg(tone + ["-c:a", "libopus"], to: "big.opus")
        let before = try snapshot(url)
        edit(url, title: String(repeating: "a very long title ", count: 8000))   // several pages: every later page is renumbered
        XCTAssertEqual(Set(before).subtracting(try snapshot(url)).filter { $0.hasPrefix("packet") }, [])
    }

    func testBroadcastWaveKeepsItsBroadcastAndCueData() throws {
        let url = try ffmpeg(tone + ["-c:a", "pcm_s24le", "-write_bext", "1", "-metadata", "originator=me", "-metadata", "time_reference=12345", "-metadata", "coding_history=hist"], to: "b.wav")
        var data = try Data(contentsOf: url)
        let cue: [UInt8] = Array("cue ".utf8) + [28, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0] + Array("data".utf8) + [0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]
        data.append(contentsOf: cue)
        let total = data.count - 8
        for i in 0..<4 { data[4 + i] = UInt8((total >> (8 * i)) & 255) }
        try data.write(to: url)
        try assertOnlyTheTitleChanges(url)
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data(cue)))
        XCTAssertEqual(MediaDetails.load(url)?.tag("time_reference"), "12345")
    }

    func testAVIKeepsEveryTrackAndItsTiming() throws {
        try assertOnlyTheTitleChanges(ffmpeg(picture + tone + tone + ["-map", "0", "-map", "1", "-map", "2", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "libmp3lame"], to: "two.avi"))
        try assertOnlyTheTitleChanges(ffmpeg(picture + tone + ["-c:v", "mpeg4", "-vtag", "XVID", "-c:a", "ac3"], to: "x.avi"))
    }

    // MARK: A file that changes while it is being edited

    func testAFileWrittenToAfterTheCopyWasMadeIsNotReplaced() throws {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame"], to: "growing.mp3")
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "x")], cover: .keep)
        let more = try Data(contentsOf: url) + Data(repeating: 0x55, count: 4096)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x55, count: 4096))
        try handle.close()
        XCTAssertThrowsError(try MetadataWriter.commit(prepared), "the newer content would be lost")
        XCTAssertEqual(try Data(contentsOf: url), more)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.temporary.path))
    }

    func testAFileReplacedByAnotherOfTheSameSizeAndDateIsNotReplaced() throws {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame"], to: "swapped.mp3")
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "x")], cover: .keep)
        let other = folder.appendingPathComponent("other.mp3")
        var data = try Data(contentsOf: url)
        data[data.count - 1] ^= 0xFF
        try data.write(to: other)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: other)
        XCTAssertThrowsError(try MetadataWriter.commit(prepared))
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testTheBatchLeavesAFileThatIsStillBeingWrittenAlone() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=900", "-c:a", "libmp3lame", "-b:a", "192k"], to: "download.mp3")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let stop = NSLock(), done = DispatchSemaphore(value: 0)
        final class Flag: @unchecked Sendable { var stopped = false; var written = 0 }
        let flag = Flag()
        let frame = try Data(contentsOf: url).suffix(576)
        DispatchQueue.global().async {
            while true {
                stop.lock(); let end = flag.stopped; stop.unlock()
                if end { break }
                if (try? handle.write(contentsOf: frame)) != nil { flag.written += frame.count }
                usleep(2000)
            }
            done.signal()
        }
        var request = BatchEditing.Request()
        request.changes = [("title", "x")]
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let results = BatchEditing.run(urls: [url], request: request)
        stop.lock(); flag.stopped = true; stop.unlock()
        done.wait()
        try handle.close()
        XCTAssertEqual(results.map(\.outcome.isFailure), [true], "a file that is being written was replaced")
        let after = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertGreaterThanOrEqual(after, size + flag.written - 576, "what the other program wrote is lost")
    }

    // MARK: What the file system keeps

    func testFinderTagsAttributesPermissionsAndCreationDateStay() throws {
        let url = try ffmpeg(h264, to: "tagged.mp4")
        let value = Array("tag data".utf8)
        for name in ["com.apple.metadata:_kMDItemUserTags", "user.reel.test"] { XCTAssertEqual(setxattr(url.path, name, value, value.count, 0, 0), 0) }
        let created = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.creationDate: created, .posixPermissions: 0o640], ofItemAtPath: url.path)
        edit(url)
        for name in ["com.apple.metadata:_kMDItemUserTags", "user.reel.test"] { XCTAssertEqual(getxattr(url.path, name, nil, 0, 0, 0), value.count, name) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.creationDate] as? Date, created)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o640)
    }
}
