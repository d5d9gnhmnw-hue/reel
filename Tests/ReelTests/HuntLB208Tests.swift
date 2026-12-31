import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane LB208, the heart: no way of ending may harm the file. Each step of the writing is one end.
final class HuntLB208StepTests: AdvO1Case {
    /// One small film of each family of writers.
    private func films() throws -> [URL] {
        let chapters = folder.appendingPathComponent("chapters.txt")
        try ";FFMETADATA1\ntitle=Old\nartist=Someone\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=3000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=3000\nEND=6000\ntitle=Two\n".write(to: chapters, atomically: true, encoding: .utf8)
        let more = ["-i", chapters.path, "-map", "0:v", "-map", "1:a", "-map_metadata", "2"], tags = ["-metadata", "title=Old", "-metadata", "artist=Someone"]
        let av = picture + tone + more + ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        return [try ffmpeg(av + ["-movflags", "+faststart"], to: "front.mp4"),
                try ffmpeg(av, to: "back.mov"),
                try ffmpeg(av, to: "film.mkv"),
                try ffmpeg(tone + ["-c:a", "libmp3lame"] + tags, to: "song.mp3"),
                try ffmpeg(tone + ["-c:a", "flac"] + tags, to: "song.flac"),
                try ffmpeg(tone + ["-c:a", "libopus"] + tags, to: "song.opus"),
                try ffmpeg(tone + ["-c:a", "pcm_s16le"] + tags, to: "song.wav")]
    }

    /// The film in `run`'s folder: "old" (byte for byte), "new" (the same packets, the new title, and byte for byte what every other finished run made), else what is wrong.
    private func state(_ run: LB208.Run, film: URL, old: Data, sound: [String], title: String, new: inout Data?) throws -> (String, [String]) {
        guard let place = run.folder else { return ("no folder: \(run.text.prefix(200))", []) }
        let names = try FileManager.default.contentsOfDirectory(atPath: place.path)
        let beside = names.filter { $0 != film.lastPathComponent }
        guard names.contains(film.lastPathComponent) else { return ("THE FILM IS GONE", beside) }
        let url = place.appendingPathComponent(film.lastPathComponent), now = try Data(contentsOf: url)
        if now == old { return ("old", beside) }
        if let new { return (now == new ? "new" : "ANOTHER FILE (\(now.count) bytes)", beside) }
        guard MediaDetails.load(url)?.tag("title") == title, try packets(url) == sound else { return ("DAMAGED (\(now.count) bytes)", beside) }
        new = now
        return ("new", beside)
    }

    func testTheFilmIsWholeWhereverTheProcessEnds() throws {
        let title = String(repeating: "A much longer title. ", count: 400) + "End", app = LB208.app
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: app.path), "no debug Reel beside the tests")
        var runs = 0, olds = 0, news = 0, copies = 0
        for film in try films() {
            let old = try Data(contentsOf: film), sound = try packets(film)
            var new: Data?
            let whole = try LB208.edit(film, ["title=\(title)"], in: folder)
            let end = try state(whole, film: film, old: old, sound: sound, title: title, new: &new)
            LB208.clear(whole)
            XCTAssertEqual(end.0, "new", "\(film.lastPathComponent): \(whole.text.prefix(200))")
            XCTAssertEqual(end.1, [], film.lastPathComponent)
            LB208.say("\(film.lastPathComponent): \(whole.calls.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }.joined(separator: ", "))")
            XCTAssertGreaterThan(whole.calls.count, 6, "the calls are not seen")
            for mode in ["exit", "half"] { for at in 1...max(whole.calls.count, 1) {
                let run = try LB208.edit(film, ["title=\(title)"], mode: mode, at: at, in: folder)
                XCTAssertEqual(run.status, 77, "\(film.lastPathComponent) \(mode) \(at)")
                let now = try state(run, film: film, old: old, sound: sound, title: title, new: &new)
                runs += 1
                if now.0 == "old" { olds += 1 } else if now.0 == "new" { news += 1 } else { XCTFail("\(film.lastPathComponent), \(mode) at \(whole.calls[at - 1]): \(now.0)") }
                XCTAssertLessThanOrEqual(now.1.count, 1, "\(film.lastPathComponent) \(mode) \(at): \(now.1)")
                for name in now.1 { copies += 1; XCTAssertTrue(PartialFiles.isPartialName(name), name) }   // the next start takes these away
                LB208.clear(run)
            } }
        }
        LB208.say("ended \(runs) times: \(olds) old, \(news) new, \(copies) with a hidden copy beside it")
    }

    func testTheFilmIsWholeWhenTheDiskTakesNoMore() throws {
        let title = String(repeating: "A much longer title. ", count: 400) + "End"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: LB208.app.path), "no debug Reel beside the tests")
        var runs = 0, refused = 0, saved = 0, words: [String: Int] = [:]
        for film in try films() {
            let old = try Data(contentsOf: film), sound = try packets(film)
            var new: Data?
            let whole = try LB208.edit(film, ["title=\(title)"], in: folder)
            _ = try state(whole, film: film, old: old, sound: sound, title: title, new: &new)
            LB208.clear(whole)
            for (mode, code) in [("fail", ENOSPC), ("fail", EIO), ("once", ENOSPC), ("once", EIO), ("fail", ENXIO)] { for at in 1...max(whole.calls.count, 1) {
                let run = try LB208.edit(film, ["title=\(title)"], mode: mode, at: at, code: code, in: folder)
                let now = try state(run, film: film, old: old, sound: sound, title: title, new: &new)
                runs += 1
                let said = run.text.split(separator: "\n").first { $0.hasPrefix("failed:") }.map(String.init)
                if let said { words[said.replacingOccurrences(of: #"\.[a-z]+\.reel-edit-[0-9A-F]+|reel-metadata-test-[-0-9A-F]+"#, with: "X", options: .regularExpression), default: 0] += 1; refused += 1 } else { saved += 1 }
                XCTAssertEqual(run.status, 0, "\(film.lastPathComponent) \(mode) \(at): \(run.text.prefix(200))")
                // What the app says and what is there agree; nothing stays beside it (a copy that would not go once is listed for the next start).
                XCTAssertEqual(now.0, said == nil ? "new" : "old", "\(film.lastPathComponent), \(mode) \(code) at \(whole.calls[at - 1]): said \(said ?? "saved")")
                if !(mode == "once" && !now.1.isEmpty && whole.calls[at - 1].contains("unlink")) { XCTAssertEqual(now.1, [], "\(film.lastPathComponent) \(mode) \(code) at \(whole.calls[at - 1])") }
                LB208.clear(run)
            } }
        }
        LB208.say("disk stopped \(runs) times: \(refused) refused, \(saved) saved")
        for (word, times) in words.sorted(by: { $0.value > $1.value }) { LB208.say("  \(times)x \(word)") }
    }

    func testAPlainKillAtAnyMoment() throws {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: LB208.app.path), "no debug Reel beside the tests")
        let film = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=4", "-c:v", "rawvideo", "-pix_fmt", "yuv420p", "-metadata", "title=Old"], to: "big.mkv")
        let old = try Data(contentsOf: film), sound = try packets(film)
        var new: Data?, olds = 0, news = 0, copies = 0
        let began = Date()
        let whole = try LB208.edit(film, ["title=New"], in: folder)
        let long = Date().timeIntervalSince(began)
        XCTAssertEqual(try state(whole, film: film, old: old, sound: sound, title: "New", new: &new).0, "new")
        LB208.clear(whole)
        var terms = 0, ends = 0
        for i in 0..<100 {
            // 60 at a moment by the clock from the first byte on, 40 by a plain kill -TERM.
            let clock = i < 60
            let run = clock ? try LB208.edit(film, ["title=New"], mode: "after", at: i * 500, in: folder)
                : try LB208.edit(film, ["title=New"], in: folder) { process in usleep(UInt32(long * 1e6 * (0.5 + 0.5 * Double(i - 60) / 40))); if process.isRunning { process.terminate() } }
            guard run.folder != nil else { continue }   // ended before it began
            if clock { ends += run.status == 77 ? 1 : 0 } else { terms += run.bySignal ? 1 : 0 }
            let now = try state(run, film: film, old: old, sound: sound, title: "New", new: &new)
            if now.0 == "old" { olds += 1 } else if now.0 == "new" { news += 1 } else { XCTFail("run \(i): \(now.0)") }
            copies += now.1.count
            LB208.clear(run)
        }
        LB208.say("ended \(ends) times by the clock and \(terms) times by a plain kill while it wrote (\(LB208.ms(long)) an edit of \(old.count / 1_000_000) MB): \(olds) old, \(news) new, \(copies) hidden copies")
        XCTAssertGreaterThan(olds, 5)
    }
}

/// A real small disk that has less and less room, and the formats of USB sticks.
final class HuntLB208DiskTests: AdvO1Case {
    private func volume(_ kind: String, megabytes: Int, _ body: (URL) throws -> Void) throws {
        let image = folder.appendingPathComponent("disk-\(megabytes).dmg"), mount = folder.appendingPathComponent("mount-\(megabytes)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", kind, "-volname", "LB208", image.path])
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        try body(mount)
    }

    private func free(_ url: URL) -> Int { var s = statfs(); return statfs(url.path, &s) == 0 ? Int(s.f_bavail) * Int(s.f_bsize) : 0 }

    func testADiskFullAtEveryStage() throws {
        for (kind, size) in [("APFS", 60), ("HFS+", 30), ("MS-DOS FAT32", 70), ("ExFAT", 40)] {
            try volume(kind, megabytes: size) { mount in
                let source = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=0.6", "-c:v", "rawvideo", "-pix_fmt", "yuv420p", "-metadata", "title=Old"], to: "f.mkv")
                let url = mount.appendingPathComponent("f.mkv"), filler = mount.appendingPathComponent("filler.bin")
                try FileManager.default.copyItem(at: source, to: url)
                var saved = 0, refused = 0, words = Set<String>(), turn = 0
                let length = try Data(contentsOf: url).count
                // Room for nothing, for a little, for nearly all, for just all, for all.
                for room in [0, 4096, 65_536, 1_000_000, length / 2, length - 100_000, length - 4096, length, length + 8192, length + 70_000, length + 400_000, length + 3_000_000] {
                    turn += 1
                    try? FileManager.default.removeItem(at: filler)
                    let fill = free(mount) - room
                    FileManager.default.createFile(atPath: filler.path, contents: nil)
                    let h = try FileHandle(forWritingTo: filler)
                    var left = fill
                    let block = Data(repeating: 7, count: 65_536)
                    while left > 0 { do { try h.write(contentsOf: block.prefix(left)) } catch { break }; left -= block.count }
                    try? h.synchronize(); try? h.close()
                    let before = try Data(contentsOf: url)
                    let outcome = edit(url, [("title", "Title \(turn) " + String(repeating: "x", count: 3000 * turn))])
                    let after = try Data(contentsOf: url)
                    switch outcome {
                    case .saved: saved += 1; XCTAssertEqual(MediaDetails.load(url)?.tag("title")?.hasPrefix("Title \(turn) "), true); XCTAssertEqual(try packets(url), try packets(source))
                    case .asks(let what): XCTFail("asks \(what)")
                    case .refused(let why): refused += 1; words.insert(why); XCTAssertEqual(before, after, "\(kind) room \(room)")
                    }
                    let beside = try FileManager.default.contentsOfDirectory(atPath: mount.path).filter { $0.contains("reel-edit") }
                    XCTAssertEqual(beside, [], "\(kind) room \(room): \(outcome)")
                }
                LB208.say("\(kind): \(saved) saved, \(refused) refused; \(words.sorted().joined(separator: " / "))")
                XCTAssertGreaterThan(saved, 0, kind); XCTAssertGreaterThan(refused, 0, kind)
            }
        }
    }
}

/// Everything that was not edited is still there, in files of every kind ffmpeg makes, and Apple's reader still plays them.
final class HuntLB208FormatTests: AdvO1Case {
    /// Everything ffprobe says apart from places and sizes, as sorted lines.
    private func facts(_ url: URL) throws -> [String] {
        let probe = Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe")
        let text = String(decoding: try run(probe, ["-v", "error", "-of", "flat", "-show_format", "-show_streams", "-show_chapters", url.path]), as: UTF8.self)
        return text.split(separator: "\n").map(String.init).filter { l in !["format.filename", "format.size", "format.bit_rate", "format.probe_score"].contains { l.hasPrefix($0) } && !["format.tags.title", "streams.stream.0.tags.title"].contains(where: l.lowercased().hasPrefix) }.sorted()
    }

    private func readable(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true, let tracks = try? await asset.load(.tracks), let track = tracks.first(where: { $0.mediaType == .audio }), let reader = try? AVAssetReader(asset: asset) else { return "no" }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(out)
        guard reader.startReading() else { return "no start" }
        var samples = 0
        while let b = out.copyNextSampleBuffer() { samples += CMSampleBufferGetNumSamples(b) }
        return reader.status == .completed ? "\(samples)" : "broke off after \(samples)"
    }

    func testNothingElseChangesInAnyKindOfFile() async throws {
        let cover = try ffmpeg(["-f", "lavfi", "-i", "color=red:s=300x300", "-frames:v", "1"], to: "cover.jpg")
        let second = try ffmpeg(["-f", "lavfi", "-i", "color=blue:s=200x200", "-frames:v", "1"], to: "back.png")
        let meta = folder.appendingPathComponent("m.txt"), font = folder.appendingPathComponent("font.ttf"), srt = folder.appendingPathComponent("s.srt")
        try ";FFMETADATA1\ntitle=Old\nartist=Bj\u{F6}rk \u{65E5}\u{672C}\nalbum=An Album\ngenre=Drama\ncomment=A comment\ndate=1999\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=3000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=3000\nEND=6000\ntitle=Zw\u{F6}i\n".write(to: meta, atomically: true, encoding: .utf8)
        try Data((0..<9000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: font)
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n2\n00:00:03,000 --> 00:00:04,000\nThere\n".write(to: srt, atomically: true, encoding: .utf8)
        let two = picture + tone + ["-f", "lavfi", "-i", "sine=frequency=700:sample_rate=48000:duration=6", "-i", meta.path, "-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "4:s", "-map_metadata", "3",
                                    "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn", "-metadata:s:a:1", "title=Second", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25"]
        let song = tone + ["-i", meta.path, "-map", "0:a", "-map_metadata", "1"]
        let art = tone + ["-i", cover.path, "-i", second.path, "-i", meta.path, "-map", "0:a", "-map", "1:v", "-map", "2:v", "-map_metadata", "3", "-c:v", "copy", "-disposition:v", "attached_pic"]
        let files: [URL] = [
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "mov_text"], to: "end.mp4"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "mov_text", "-movflags", "+faststart"], to: "start.mp4"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "mov_text", "-movflags", "+frag_keyframe+empty_moov"], to: "frag.mp4"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "mov_text", "-movflags", "+frag_keyframe+empty_moov+default_base_moof+global_sidx"], to: "sidx.mp4"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "mov_text", "-movflags", "+use_metadata_tags"], to: "keys.mov"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "srt", "-attach", font.path, "-metadata:s:t", "mimetype=font/ttf"], to: "fonts.mkv"),
            try ffmpeg(two + ["-c:a", "flac", "-c:s", "srt", "-cues_to_front", "1", "-reserve_index_space", "2000"], to: "front.mkv"),
            try ffmpeg(two + ["-c:a", "aac", "-c:s", "srt", "-live", "1"], to: "live.mkv"),
            try ffmpeg(picture + tone + ["-i", meta.path, "-map_metadata", "2", "-c:v", "libvpx", "-deadline", "realtime", "-c:a", "libopus"], to: "w.webm"),
            try ffmpeg(song + ["-c:a", "aac"], to: "s.m4a"),
            try ffmpeg(art + ["-c:a", "alac"], to: "covers.m4a"),
            try ffmpeg(song + ["-c:a", "aac", "-f", "mp4"], to: "book.m4b"),
            try ffmpeg(art + ["-c:a", "libmp3lame", "-id3v2_version", "3"], to: "v3.mp3"),
            try ffmpeg(art + ["-c:a", "libmp3lame", "-id3v2_version", "4"], to: "v4.mp3"),
            try ffmpeg(song + ["-c:a", "libmp3lame", "-write_id3v1", "1"], to: "v1.mp3"),
            try ffmpeg(art + ["-c:a", "flac"], to: "covers.flac"),
            try ffmpeg(song + ["-ac", "2", "-c:a", "vorbis", "-strict", "-2"], to: "s.ogg"),
            try ffmpeg(song + ["-c:a", "libopus"], to: "s.opus"),
            try ffmpeg(song + ["-c:a", "pcm_s24le"], to: "s.wav"),
            try ffmpeg(song + ["-c:a", "pcm_s24le", "-rf64", "always"], to: "rf64.wav"),
            try ffmpeg(song + ["-c:a", "pcm_s16be", "-write_id3v2", "1"], to: "s.aiff"),
        ]
        var said: [String] = []
        for url in files {
            let tag = Array("bplist00\u{A1}\u{01}".utf8), when = Date(timeIntervalSince1970: 1_500_000_000)
            _ = setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, 0)
            try FileManager.default.setAttributes([.posixPermissions: 0o640, .creationDate: when], ofItemAtPath: url.path)
            let sound = try packets(url), before = try facts(url), plays = await readable(url)
            for title in ["Neuer T\u{EF}tel \u{1F3AC}", String(repeating: "Long ", count: 2000), ""] {
                let outcome = edit(url, [("title", title)])
                guard outcome.isSaved else { said.append("\(url.lastPathComponent): \(outcome)"); break }
                XCTAssertEqual(try packets(url), sound, "\(url.lastPathComponent) packets")
                let after = try facts(url)
                XCTAssertEqual(after, before, "\(url.lastPathComponent) \(title.prefix(10)): \(Set(after).symmetricDifference(before).sorted().prefix(6))")
                let now = await readable(url)
                XCTAssertEqual(now, plays, "\(url.lastPathComponent) AVFoundation")
                XCTAssertEqual(MediaDetails.load(url)?.tag("title") ?? "", title)
                let kept = try FileManager.default.attributesOfItem(atPath: url.path)
                XCTAssertEqual(kept[.posixPermissions] as? Int, 0o640, url.lastPathComponent); XCTAssertEqual(kept[.creationDate] as? Date, when, url.lastPathComponent)
                XCTAssertEqual(getxattr(url.path, "com.apple.metadata:_kMDItemUserTags", nil, 0, 0, 0), tag.count, url.lastPathComponent)
            }
            XCTAssertEqual(leftovers(), [], url.lastPathComponent)
        }
        LB208.say("\(files.count) kinds of file, not saved: \(said.isEmpty ? "none" : said.joined(separator: " | "))")
    }

    /// 200 songs, of which one is cut, one is locked and one is read-only.
    func testABatchOfTwoHundredWithThreeThatFail() throws {
        let one = try ffmpeg(tone + ["-c:a", "flac", "-metadata", "title=Old", "-metadata", "artist=Someone"], to: "one.flac"), sound = try packets(one)
        var urls: [URL] = []
        for i in 0..<200 { let u = folder.appendingPathComponent(String(format: "song %03d.flac", i)); try FileManager.default.copyItem(at: one, to: u); urls.append(u) }
        let cut = urls[70], locked = urls[100], frozen = urls[130]
        try Data(contentsOf: cut).prefix(30).write(to: cut)
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0); defer { chflags(locked.path, 0) }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: frozen.path)
        var before: [URL: Data] = [:]
        for u in [cut, locked, frozen] { before[u] = try Data(contentsOf: u) }
        var request = BatchEditing.Request()
        request.changes = [("album", "New Album")]
        var results: [BatchEditing.Result] = []
        let took = LB208.seconds { results = BatchEditing.run(urls: urls, request: request) }
        LB208.say("a batch of 200: \(BatchEditing.summary(results)) in \(String(format: "%.1f", took)) s; \(BatchEditing.failureText(results).replacingOccurrences(of: "\n", with: " | "))")
        XCTAssertEqual(results.filter { $0.outcome == .changed }.count, 197)
        for u in [cut, locked, frozen] { XCTAssertEqual(try Data(contentsOf: u), before[u], u.lastPathComponent) }
        for u in urls where before[u] == nil { XCTAssertEqual(MediaDetails.load(u)?.tag("album"), "New Album"); XCTAssertEqual(MediaDetails.load(u)?.tag("artist"), "Someone") }
        XCTAssertEqual(try packets(urls[199]), sound)
        XCTAssertEqual(leftovers(), [])
    }

    /// An MP3 of a program that writes APE tags too: which title do the others read afterward?
    func testAnAPETagBehindAnMP3() throws {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame", "-id3v2_version", "3", "-metadata", "title=Old"], to: "ape.mp3")
        func item(_ k: String, _ v: String) -> [UInt8] { [UInt8].le(UInt64(v.utf8.count), 4) + .le(0, 4) + Array(k.utf8) + [0] + Array(v.utf8) }
        let body = item("Title", "Old in APE") + item("Artist", "Someone")
        func ends(_ flags: UInt64) -> [UInt8] { Array("APETAGEX".utf8) + .le(2000, 4) + .le(UInt64(body.count + 32), 4) + .le(2, 4) + .le(flags, 4) + [UInt8](repeating: 0, count: 8) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(ends(0xA000_0000) + body + ends(0x8000_0000))); try handle.close()
        let outcome = edit(url, [("title", "New")])
        let probe = Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe")
        let title = String(decoding: try run(probe, ["-v", "error", "-of", "csv=p=0", "-show_entries", "format_tags=title", url.path]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        LB208.say("APE behind an MP3: \(outcome), Reel reads \(MediaDetails.load(url)?.tag("title") ?? "-"), ffprobe \(title), \"Old in APE\" still in the file: \(try Data(contentsOf: url).range(of: Data("Old in APE".utf8)) != nil)")
    }
}

/// The Library with 20,000 files, and what is kept about them.
@MainActor
final class HuntLB208LibraryTests: XCTestCase {
    nonisolated(unsafe) private var room: URL!

    override func setUpWithError() throws {
        room = Fixtures.dir.appendingPathComponent("lb208-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        room = room.resolvingSymlinksInPath()
    }
    override func tearDown() { if let room { try? FileManager.default.removeItem(at: room) } }

    /// `count` small files in folders of 40, each with the first bytes of a Matroska file.
    private func fill(_ root: URL, _ count: Int) throws {
        let head = Data([0x1A, 0x45, 0xDF, 0xA3, 0x84, 0x42, 0x86, 0x81, 0x01] + [UInt8](repeating: 0, count: 200))
        for at in stride(from: 0, to: count, by: 40) {
            let dir = root.appendingPathComponent("Show \(at / 400 + 1)/Season \(at / 40 % 10 + 1)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in at..<min(at + 40, count) { FileManager.default.createFile(atPath: dir.path + "/Episode \(i + 1).mkv", contents: head + Data("\(i)".utf8)) }
        }
    }

    private func wait(_ limit: Double, _ until: () -> Bool) async -> Double {
        let s = Date()
        while !until(), Date().timeIntervalSince(s) < limit { try? await Task.sleep(for: .milliseconds(10)) }
        return Date().timeIntervalSince(s)
    }

    /// Files that go, or are moved to another folder, while the Library shows them.
    func testManyFilesGoWhileTheLibraryIsOpen() async throws {
        let count = Int(ProcessInfo.processInfo.environment["LB208_COUNT"] ?? "") ?? 5_000
        let root = room.appendingPathComponent("media", isDirectory: true)
        try fill(root, count)
        let model = LB208.library(in: room), beat = LB208.Heartbeat()
        beat.start(); defer { beat.stop() }
        try? await Task.sleep(for: .milliseconds(300)); _ = beat.take()
        model.open()
        model.addFolder(root)
        // The test's folder is below /private/var, which the Library knows as /var: a watcher of its own passes the system's batches on, named as the Library names them.
        let watcher = LibraryWatcher { paths in Task { @MainActor in model.noteChanges(paths.map { $0.hasPrefix("/private/var/") ? String($0.dropFirst(8)) : $0 }) } }
        watcher.start(paths: [root.path]); defer { watcher.stop() }
        let took = await wait(60) { model.totalFiles == count && !model.isScanning && model.shownFiles == count }
        try? await Task.sleep(for: .seconds(1))
        var stood = beat.take()
        LB208.say("\(count) files: shown after \(String(format: "%.2f", took)) s, main thread stood \(LB208.ms(stood.longest)) at most")
        XCTAssertEqual(model.totalFiles, count)
        for sort in LibrarySort.allCases {
            model.sort = sort
            let s = Date(); await model.deriveNow()
            stood = beat.take()
            LB208.say("  sort \(sort.label): \(LB208.ms(Date().timeIntervalSince(s))), main \(LB208.ms(stood.longest))")
        }
        model.sort = .name; model.query = "episode 12"
        let s = Date(); await model.deriveNow()
        stood = beat.take()
        LB208.say("  search: \(LB208.ms(Date().timeIntervalSince(s))), \(model.shownFiles) shown, main \(LB208.ms(stood.longest))")
        model.query = ""; await model.deriveNow()

        var left = count, at = 0
        for gone in count <= 20_000 ? [200, 1000] : [200, 1000, 3000, 6000] where left - gone > 0 {
            try? await Task.sleep(for: .seconds(1)); _ = beat.take()
            // As a program that sorts files away does it: one after the other, each out of its folder (which stays).
            let out = room.appendingPathComponent("elsewhere", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let from = at
            let moved = await Task.detached { () -> Double in
                let s = Date()
                for i in from..<from + gone { rename(root.path + "/Show \(i / 400 + 1)/Season \(i / 40 % 10 + 1)/Episode \(i + 1).mkv", out.path + "/\(i).mkv") }
                return Date().timeIntervalSince(s)
            }.value
            at += gone; left -= gone
            let seen = await wait(120) { model.totalFiles == left }
            try? await Task.sleep(for: .milliseconds(1500))
            stood = beat.take()
            LB208.say("  \(gone) of \(left + gone) files moved away in \(LB208.ms(moved)): the Library knew \(String(format: "%.1f", seen)) s later, main thread stood \(LB208.ms(stood.longest)) at a time, \(LB208.ms(stood.over50)) in all")
            XCTAssertEqual(model.totalFiles, left)
            XCTAssertLessThan(stood.longest, 1, "the main thread stood while \(gone) files went")
        }
        model.close()
    }

    /// The same without the disk: only the step the main thread does.
    func testTheStepOnTheMainThread() {
        let id = UUID()
        let files = (0..<20_000).map { i in LibraryFile(path: "/Volumes/Media/Shows/Show \(i / 400 + 1)/Season \(i / 40 % 10 + 1)/Episode \(i + 1).mkv", folderID: id, relativeDirectory: "Show \(i / 400 + 1)/Season \(i / 40 % 10 + 1)", name: "Episode \(i + 1).mkv", size: 1000, modified: Date(timeIntervalSince1970: 1), added: Date(timeIntervalSince1970: 1)) }
        for gone in [100, 500, 1000, 3000, 6000] {
            var changes = LibraryScanner.Changes()
            changes.removedPrefixes = files.prefix(gone).map(\.path)
            var left = 0
            let took = LB208.seconds { left = LibraryScanner.apply(changes, to: files).count }
            XCTAssertEqual(left, 20_000 - gone)
            LB208.say("apply, \(gone) gone of 20,000: \(LB208.ms(took))")
        }
    }

    /// Accents: the system may name what went with letter and accent as two characters where the Library has one, or the other way around.
    func testWhatWentIsKnownInEitherSpelling() {
        let id = UUID(), one = "/M/Am\u{00E9}lie \u{00E9}\u{00E9}\u{00E9}/a.mkv", two = "/M/Ame\u{0301}lie e\u{0301}e\u{0301}e\u{0301}/a.mkv"
        for (kept, went) in [(one, two), (two, one)] {
            let files = [kept, "/M/Other/a.mkv", "/M/Other.mkv"].map { LibraryFile(path: $0, folderID: id, relativeDirectory: "", name: ($0 as NSString).lastPathComponent, size: 1, modified: Date(timeIntervalSince1970: 0), added: Date(timeIntervalSince1970: 0)) }
            for prefix in [went, (went as NSString).deletingLastPathComponent] {
                var changes = LibraryScanner.Changes()
                changes.removedPrefixes = [prefix]
                XCTAssertEqual(LibraryScanner.apply(changes, to: files).map(\.path), ["/M/Other/a.mkv", "/M/Other.mkv"], prefix)
            }
            var changes = LibraryScanner.Changes()
            changes.removedPrefixes = ["/M/Oth", "/M/Other/a", "/M/Other/a.mkv/b"]
            XCTAssertEqual(LibraryScanner.apply(changes, to: files).count, 3, "a part of a name is no folder")
        }
    }

    /// More marks than the history keeps.
    func testMoreThanFiveThousandMarks() {
        let history = LibraryHistory(directory: room)
        let films = (0..<300).map { "/Volumes/Media/Films/Film \($0).mkv" }, shows = (0..<6000).map { "/Volumes/Media/Shows/Episode \($0).mkv" }
        history.setFinished(films, true, at: Date(timeIntervalSinceNow: -86_400))
        XCTAssertEqual(films.filter(history.isFinished).count, 300)
        history.setFinished(shows, true)
        let kept = films.filter(history.isFinished).count, episodes = shows.filter(history.isFinished).count
        LB208.say("300 films watched yesterday, then 6,000 episodes marked as watched: \(kept) films and \(episodes) episodes still have the mark")
        XCTAssertEqual(kept, 300, "marks went without a word")
        XCTAssertEqual(episodes, 6000)
    }

    /// Songs count too: a week of music and the films are forgotten.
    func testSongsPushTheFilmsOut() {
        let history = LibraryHistory(directory: room), now = Date()
        let films = (0..<100).map { URL(fileURLWithPath: "/Volumes/Media/Films/Film \($0).mkv") }
        for (i, film) in films.enumerated() { history.noteOpened(film, at: now.addingTimeInterval(-90_000 + Double(i))); history.noteFinished(film, at: now.addingTimeInterval(-90_000 + Double(i))) }
        var worst = 0.0
        for i in 0..<5200 {
            let song = URL(fileURLWithPath: "/Volumes/Media/Music/Song \(i).flac"), at = now.addingTimeInterval(Double(i))
            let took = LB208.seconds { history.noteOpened(song, file: FileIdentity(name: "Song \(i).flac", size: Int64(1000 + i), disk: "V/\(i)"), at: at); history.noteFinished(song, at: at) }
            worst = max(worst, took)
        }
        LB208.say("100 films watched, then 5,200 different songs played: \(films.filter { history.isFinished($0.path) }.count) films still have the mark; one song's note took \(LB208.ms(worst)) at most on the main thread")
        XCTAssertEqual(films.filter { history.isFinished($0.path) }.count, 100)
    }

    /// Edited in the Library (a batch), then renamed in Finder.
    func testEditedThenRenamedKeepsPlaceAndMark() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        for edited in [false, true] {
            let made = try Fixtures.make("lb208-marks.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-metadata", "title=Old"], seconds: 6)
            let dir = room.appendingPathComponent("films-\(edited)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let film = dir.appendingPathComponent("rip-01.mkv"), seen = dir.appendingPathComponent("rip-02.mkv")
            let twin = try Fixtures.make("lb208-marks2.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-metadata", "title=Old", "-metadata", "comment=Another size"], seconds: 5)
            try FileManager.default.copyItem(at: made, to: film); try FileManager.default.copyItem(at: twin, to: seen)
            let preferences = Preferences.shared, history = LibraryHistory.shared   // (the tests' own, in memory: what the app itself writes to)
            // Watched for a while, and one watched to its end, as the player notes them.
            for url in [film, seen] { let id = try XCTUnwrap(FileIdentity.of(url)); preferences.noteFile(id, for: url); history.noteOpened(url, file: id) }
            preferences.savePosition(2400, for: film, duration: 5400)
            history.noteFinished(seen)
            if edited {
                var request = BatchEditing.Request()
                request.changes = [("album", "Season One")]
                let results = await Task.detached { [request] in BatchEditing.run(urls: [film, seen], request: request) }.value
                XCTAssertEqual(results.map(\.outcome), [.changed, .changed])
                try await Task.sleep(for: .milliseconds(300))
            }
            let newFilm = dir.appendingPathComponent("Show S01E01.mkv"), newSeen = dir.appendingPathComponent("Show S01E02.mkv")
            try FileManager.default.moveItem(at: film, to: newFilm); try FileManager.default.moveItem(at: seen, to: newSeen)
            // What the Library shows, and what an open finds.
            let model = LB208.library(in: dir.appendingPathComponent("lib"), history: history, preferences: preferences)
            model.open(); model.addFolder(dir)
            _ = await wait(10) { model.totalFiles == 2 && !model.isScanning }
            await model.deriveNow()
            let items = model.groups.flatMap(\.items)
            let mark = items.first { $0.file.path == newSeen.path }.map { "\($0.progress)" } ?? "?"
            let place = items.first { $0.file.path == newFilm.path }.map { "\($0.progress)" } ?? "?"
            preferences.noteFile(try XCTUnwrap(FileIdentity.of(newFilm)), for: newFilm)
            LB208.say("\(edited ? "edited and then renamed" : "only renamed"): the Library says of the watched one \(mark), of the half-watched one \(place); its place when opened: \(preferences.savedPosition(for: newFilm).map { "\($0)" } ?? "none")")
            XCTAssertEqual(preferences.savedPosition(for: newFilm), 2400, "edited: \(edited)")
            model.close()
        }
    }

    /// Everything selected (Command-A), then scrolled and gone through with the arrow keys. (Not async: the window needs its run loop.)
    nonisolated func testScrollingWithEverythingSelected() throws {
        try MainActor.assumeIsolated {
            let count = 20_000, root = room.appendingPathComponent("media", isDirectory: true)
            try fill(root, count)
            let model = LB208.library(in: room)
            let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 1100, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LibraryView(model: model))
            window.orderBack(nil)
            model.open(); model.addFolder(root)
            K6.spin(60) { model.totalFiles == count && !model.isScanning && model.shownFiles == count }
            K6.spin(1.5) { false }
            func scroller(_ v: NSView?) -> NSScrollView? {
                guard let v else { return nil }
                if let s = v as? NSScrollView, (s.documentView?.frame.height ?? 0) > 5000 { return s }
                for sub in v.subviews { if let s = scroller(sub) { return s } }
                return nil
            }
            let scroll = try XCTUnwrap(scroller(window.contentView), "no list to scroll")
            var middle: [Double] = []
            for all in [false, true, false] {
                model.selection = all ? Set(model.flatIDs) : []
                K6.spin(1) { false }
                var steps: [Double] = []
                for i in 0..<120 {
                    steps.append(LB208.seconds {
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: Double(i) * 160)); scroll.reflectScrolledClipView(scroll.contentView)
                        RunLoop.current.run(until: Date().addingTimeInterval(0.001)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    })
                }
                let sorted = steps.sorted()
                middle.append(sorted[60])
                LB208.say("\(all ? "all 20,000 selected" : "nothing selected"): a scroll step takes \(LB208.ms(sorted[60])) in the middle, \(LB208.ms(sorted[114])) for the slowest twentieth, \(LB208.ms(sorted[119])) at most")
            }
            XCTAssertLessThan(middle[1], middle[0] * 2 + 0.005, "scrolling with everything selected")
            model.close(); window.orderOut(nil); window.close()
        }
    }

    /// A folder and the folder it lies in, added in both orders.
    func testFoldersInEachOther() async throws {
        let root = room.appendingPathComponent("media", isDirectory: true)
        try fill(root, 80)
        let inner = root.appendingPathComponent("Show 1", isDirectory: true)
        for order in [[inner, root], [root, inner]] {
            let model = LB208.library(in: room.appendingPathComponent(UUID().uuidString))
            model.open()
            let said = order.map { "\(model.addFolder($0))" }
            _ = await wait(5) { model.totalFiles == 80 && !model.isScanning }
            try? await Task.sleep(for: .milliseconds(300)); await model.deriveNow()
            LB208.say("\(order.map(\.lastPathComponent)): \(said), \(model.folders.count) folders, \(model.totalFiles) files")
            XCTAssertEqual(model.totalFiles, 80)
            model.close()
        }
    }

    /// Ten thousand of everything: start, one save, size.
    func testManyKeptThings() throws {
        let history = LibraryHistory(directory: room)
        var files: [String: FileIdentity] = [:]
        let paths = (0..<10_000).map { "/Volumes/Media/Shows/Some Show With a Name \($0 / 100)/Season 1/Episode \($0).mkv" }
        for (i, p) in paths.enumerated() { files[p] = FileIdentity(name: (p as NSString).lastPathComponent, size: Int64(i + 1), disk: "7A1B2C3D-0000-1111-2222-333344445555/\(i)") }
        let mark = LB208.seconds { history.setFinished(paths, true, files: files) }
        let save = LB208.seconds { history.saveNow() }
        var again: LibraryHistory!
        let load = LB208.seconds { again = LibraryHistory(directory: room) }
        let bytes = (try? Data(contentsOf: room.appendingPathComponent("history.json")).count) ?? 0
        LB208.say("10,000 marks set in \(LB208.ms(mark)), saved in \(LB208.ms(save)), read in \(LB208.ms(load)), \(bytes / 1024) KB, \(paths.filter(again.isFinished).count) kept")

        let defaults = MemoryDefaults(), preferences = Preferences(defaults: defaults)
        for i in 0..<2000 {
            let url = URL(fileURLWithPath: "/Volumes/Media/Films/Film \(i).mkv")
            preferences.noteFile(FileIdentity(name: "Film \(i).mkv", size: Int64(i + 9), disk: "V/\(i)"), for: url)
            preferences.savePosition(100 + Double(i), for: url, duration: 6000)
        }
        let one = LB208.seconds { preferences.savePosition(77, for: URL(fileURLWithPath: "/Volumes/Media/Films/Film 1999.mkv"), duration: 6000) }
        LB208.say("2,000 films with a place: \(preferences.resumePoints().count) places kept, one save \(String(format: "%.1f", one * 1000)) ms")
        var lists = 0
        for i in 0..<300 { preferences.bookmarkStore.save([Bookmark(time: Double(i), name: "Here")], key: "film-\(i)") }
        for i in 0..<300 where !preferences.bookmarkStore.load(key: "film-\(i)").isEmpty { lists += 1 }
        LB208.say("300 films with a bookmark: \(lists) still have it")
    }

    /// Damaged files, and files of a version to come.
    func testDamagedAndNewerFiles() throws {
        let broken: [(String, Data)] = [("cut", Data("{\"played\":{\"/a\":1".utf8)), ("empty", Data()), ("zeros", Data(repeating: 0, count: 5000)), ("array", Data("[]".utf8)),
                                        ("newer", Data(#"{"played":{"/a.mkv":100},"finished":{"/b.mkv":200},"colors":{"x":1},"version":9}"#.utf8)), ("newer date", Data(#"{"played":{"/a.mkv":"2027-01-01"},"finished":{}}"#.utf8))]
        for (name, data) in broken {
            let dir = room.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in ["history.json", "durations.json", "facts.json", "smartfolders.json", "folders.json", "removed.json"] { try data.write(to: dir.appendingPathComponent(file)) }
            let history = LibraryHistory(directory: dir), store = LibraryStore(directory: dir), smart = SmartFolderStore(directory: dir)
            _ = LibraryDurations(directory: dir); _ = LibraryFactsStore(directory: dir)
            history.setFinished(["/new.mkv"], true); history.saveNow()
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
            LB208.say("\(name): /b.mkv \(history.isFinished("/b.mkv") ? "watched" : "no mark"), \(type(of: store)) and \(type(of: smart)) made, there now: \(names.joined(separator: " "))")
            XCTAssertTrue(LibraryHistory(directory: dir).isFinished("/new.mkv"), name)
        }
    }
}

/// Edit Details as a window: long sentences, many chapters.
@MainActor
final class HuntLB208SheetTests: XCTestCase {
    private func sheet(chapters: Int = 0, ext: String = "mkv") -> EditDetailsModel {
        let file = Fixtures.dir.appendingPathComponent("lb208-sheet.\(ext)")
        try? FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data(repeating: 1, count: 100))
        let model = EditDetailsModel(url: file, container: ext == "mkv" ? "matroska,webm" : "mp3")
        model.read = { _ in (nil, (0..<chapters).map { ChapterInfo(start: Double($0) * 20, end: Double($0) * 20 + 20, title: "Chapter number \($0 + 1)") }, 7200) }
        Task { await model.load() }
        K6.spin(5) { model.isLoaded }
        return model
    }

    /// The last rows of the sheet are empty: the buttons end above them.
    private func edgeIsClear(_ rep: NSBitmapImageRep) -> Bool {
        let scale = Double(rep.pixelsWide) / 480
        for y in (rep.pixelsHigh - Int(6 * scale))..<rep.pixelsHigh { for x in stride(from: Int(300 * scale), to: Int(462 * scale), by: 3) {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), max(c.redComponent, c.greenComponent, c.blueComponent) > 0.04 { return false }
        } }
        return true
    }

    func testLongSentencesLeaveTheButtonsInTheSheet() throws {
        let long = "Its Finder tags and permissions could not be kept (Operation not permitted)."
        let sentences: [(String, String)] = [
            ("short", "This picture cannot be used as a cover."),
            ("changed", MetadataWriter.changedMessage), ("gone", MetadataWriter.goneMessage), ("copy", SafeReplace.copyChangedMessage), ("tags", long),
            ("series", "Another part of this file (a series or season tag, or a second set of tags) also holds a description, which Reel does not remove. The file was not changed."),
            ("damaged", "This file is damaged or cut short, or does not say how long it is, so its details cannot be edited safely. The file was not changed."),
            ("system", "The file \u{201C}.The.Name.Of.A.Film.That.Is.Long.2026.2160p.UHD.BluRay.REMUX.DV.HDR10.HEVC.TrueHD.7.1.Atmos-GROUP.reel-edit-0A1B2C3D.mkv\u{201D} couldn\u{2019}t be saved because the volume \u{201C}Media\u{201D} is out of space."),
        ]
        for (name, words) in sentences {
            let model = sheet()
            model.edits.title = "New"
            model.prepare = { _, _, _, _, _, _ in throw MetadataEditError(words) }
            let height = EditDetailsSheet.chapterHeight
            let (rep, window) = LB208.picture(EditDetailsSheet(model: model, onClose: {}), size: CGSize(width: 480, height: height), settle: 0.4) { _ in
                model.edits.title = "New"
                XCTAssertTrue(model.canSave, model.blockedReason ?? "\(model.phase)")
                model.save()
                K6.spin(3) { if case .failed = model.phase { true } else { false } }
                K6.spin(0.4) { false }
            }
            let clear = rep.map(edgeIsClear) ?? false
            LB208.write(rep, "footer-\(name)")
            LB208.say("\(words.count) characters (\(name)): the buttons are \(clear ? "whole" : "CUT OFF")")
            XCTAssertTrue(clear, "the buttons run out of the sheet under: \(words)")
            window.close()
        }
        // The question about tags with long names.
        let model = sheet()
        let (rep, window) = LB208.picture(EditDetailsSheet(model: model, onClose: {}), size: CGSize(width: 480, height: EditDetailsSheet.chapterHeight), settle: 0.4) { _ in }
        LB208.write(rep, "footer-none")
        window.close()
    }

    func testThreeHundredChapters() throws {
        for count in [0, 30, 300, 500] {
            let model = sheet(chapters: count)
            let beat = LB208.Heartbeat(); beat.start(); defer { beat.stop() }
            K6.spin(0.2) { false }; _ = beat.take()
            let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 480, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let opened = LB208.seconds {
                let host = NSHostingView(rootView: EditDetailsSheet(model: model, onClose: {}))
                window.contentView = host
                window.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                host.display()
            }
            K6.spin(1.5) { false }
            let open = beat.take()
            var keys: [Double] = []
            for i in 0..<20 {
                keys.append(LB208.seconds { model.edits.title = "A title being typed \(i)"; window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.display() })
                K6.spin(0.05) { false }
            }
            let typing = beat.take()
            LB208.say("\(count) chapters: the sheet opens in \(LB208.ms(opened)) (main thread \(LB208.ms(open.longest))), one letter in Title \(LB208.ms(keys.sorted()[10])) (main thread \(LB208.ms(typing.longest)) at most)")
            if count == 300 { XCTAssertLessThan(open.longest, 0.4, "300 chapters") }
            window.orderOut(nil); window.close()
            K6.spin(0.2) { false }
        }
    }
}

/// Media Info of files that are full to the brim, and of one that says nothing.
@MainActor
final class HuntLB208InfoTests: XCTestCase {
    func testFullAndEmptyFiles() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let meta = Fixtures.dir.appendingPathComponent("lb208-many.txt")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let long = String(repeating: "A long comment without an end, ", count: 60), one = String(repeating: "Unbroken", count: 60)
        try (";FFMETADATA1\ntitle=\(one)\ncomment=\(long)\nartist=Someone\n" + (0..<300).map { "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\($0 * 20)\nEND=\($0 * 20 + 20)\ntitle=Chapter \($0 + 1) \($0 % 50 == 0 ? one : "")\n" }.joined()).write(to: meta, atomically: true, encoding: .utf8)
        let full = try Fixtures.make("lb208-full.mkv", ["-i", meta.path, "-map", "0:v"] + (0..<40).flatMap { _ in ["-map", "1:a"] } + ["-map_metadata", "2", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata:s:a", "title=\(one)", "-metadata:s:a", "language=eng"], seconds: 6)
        let empty = try Fixtures.make("lb208-bare.wav", ["-map", "1:a", "-map_metadata", "-1", "-fflags", "+bitexact", "-c:a", "pcm_s16le"], seconds: 6)
        for url in [full, empty] {
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); defer { model.shutdown() }
            model.isMuted = true
            model.open(url, autoplay: false)
            K6.spin(15) { model.status == .ready && model.info != nil }
            XCTAssertNotNil(model.info)
            let beat = LB208.Heartbeat(); beat.start(); defer { beat.stop() }
            K6.spin(0.3) { false }; _ = beat.take()
            for size in [CGSize(width: 560, height: 520)] {
                let (rep, window) = LB208.picture(MediaInfoView(model: model), size: size, settle: 1.5)
                LB208.write(rep, "info-\(url.deletingPathExtension().lastPathComponent)-\(Int(size.width))")
                LB208.say("Media Info of \(url.lastPathComponent) (\(model.info?.audioStreams.count ?? 0) sound tracks, \(model.info?.chapters.count ?? 0) chapters) in \(Int(size.width))x\(Int(size.height)): wants \(window.contentView?.fittingSize ?? .zero), main thread stood \(LB208.ms(beat.take().longest)) to open it")
                window.close()
            }
        }
    }
}

/// A film that is edited while it plays.
@MainActor
final class HuntLB208PlayingTests: XCTestCase {
    func testWhatAPlayingFilmKeepsWhenItIsEdited() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let made = try Fixtures.make("lb208-play.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata", "title=Old"], seconds: 60)
        let folder = Fixtures.dir.appendingPathComponent("lb208-play-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appendingPathComponent("film.mkv"), words = folder.appendingPathComponent("elsewhere.srt")
        try FileManager.default.copyItem(at: made, to: film)
        try "1\n00:00:01,000 --> 00:00:50,000\nHello\n".write(to: words, atomically: true, encoding: .utf8)
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: preferences); defer { model.shutdown() }
        model.isMuted = true
        model.open(film, autoplay: true)
        K6.spin(10) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        model.seek(to: 20); K6.spin(2) { model.currentTime > 20.3 }
        model.loadSubtitleFile(words); K6.spin(3) { model.activeExternalSubtitleID != nil }
        model.rate = 1.25
        model.setSubtitleDelay(0.4)
        model.abLoop.a = 18; model.abLoop.b = 30
        model.volume = 0.6
        K6.spin(0.5) { false }
        func look() -> String { "rate \(model.rate), loop \(model.abLoop.a ?? -1)-\(model.abLoop.b ?? -1), subtitle by hand \(model.activeExternalSubtitleID != nil), delay \(model.subtitleDelay), playing \(model.isPlaying), at \(String(format: "%.1f", model.currentTime))" }
        let before = look()
        let editor = EditDetailsModel(url: film, container: model.info?.container)
        Task { await editor.load() }
        K6.spin(5) { editor.isLoaded }
        var saved = false
        editor.onSaved = { saved = true; model.reopenAfterEditing(of: film) }
        editor.edits.title = "New"
        editor.save()
        K6.spin(10) { saved }
        XCTAssertTrue(saved, "\(editor.phase)")
        let s = Date()
        K6.spin(10) { model.status == .ready && model.isPlaying }
        let back = Date().timeIntervalSince(s)
        K6.spin(1.5) { false }
        LB208.say("before: \(before)")
        LB208.say("after:  \(look()), back after \(LB208.ms(back))")
        XCTAssertGreaterThan(model.currentTime, 19)
    }
}
