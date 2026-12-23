import XCTest
@testable import Reel

/// Edit Details: every field on its own in files as FFmpeg and yt-dlp write them, a cover set twice, and a drive that goes away.
final class HuntO1FieldTests: AdvO1Case {
    /// Replaced, removed and set again, on files with all tags, with none and with yt-dlp's.
    func testEveryFieldOnItsOwn() throws {
        let video = ["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-c:v", "libx264", "-pix_fmt", "yuv420p"], sound = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2"]
        let full = ["title=Old title", "artist=Old artist", "album=Old album", "date=1987", "track=3/9", "comment=Old remark", "genre=Rock"]
        let tube = ["title=Old title", "artist=Channel", "date=20240131", "comment=https://example.invalid/w\u{E4}tch?v=abc", "purl=https://example.invalid/watch?v=abc", "description=Many words\nin lines", "synopsis=Many words\nin lines"]
        let kinds: [(String, [String])] = [
            ("a.mp4", video), ("k.mp4", video + ["-movflags", "use_metadata_tags"]), ("a.m4a", sound + ["-c:a", "aac"]), ("a.mov", video), ("k.mov", video + ["-movflags", "use_metadata_tags"]), ("a.mkv", video),
            ("4.mp3", sound + ["-c:a", "libmp3lame"]), ("3.mp3", sound + ["-c:a", "libmp3lame", "-id3v2_version", "3", "-write_id3v1", "1"]), ("a.flac", sound + ["-c:a", "flac"]),
            ("a.opus", sound + ["-c:a", "libopus"]), ("a.wav", sound + ["-c:a", "pcm_s16le"]), ("a.avi", ["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-c:v", "mpeg4"])]
        for (name, args) in kinds {
            for (set, tags) in [("full", full), ("none", []), ("yt-dlp", tube)] {
                let master = try ffmpeg(args + (tags.isEmpty ? ["-map_metadata", "-1"] : tags.flatMap { ["-metadata", $0] }), to: "master-" + name), before = try packets(master)
                for (key, values) in [("title", ["New", "", "Again \u{1F600}"]), ("artist", ["New", "", "Again \u{E9}"]), ("album", ["New", "", "Again"]), ("date", ["2001", "", "2002-03-04"]), ("track", ["7", "", "7/12", "A1"]), ("comment", ["New", "", "Again\nand a line", ""])] {
                    let url = folder.appendingPathComponent(name), names = [key, "product", "year"]
                    try? FileManager.default.removeItem(at: url); try FileManager.default.copyItem(at: master, to: url)
                    func others() -> [String] { (MediaDetails.load(url)?.containerTags ?? []).filter { !names.contains($0.label.lowercased()) }.map { "\($0.label)=\($0.value)" } }
                    let kept = others()
                    for value in values {
                        let outcome = edit(url, [(key, value)])
                        XCTAssertTrue(outcome.isSaved, "\(name) \(set) \(key) \"\(value)\": \(outcome)")
                        XCTAssertEqual(MediaDetails.load(url)?.tag(key), value.isEmpty ? nil : value, "\(name) \(set) \(key)")
                        XCTAssertEqual(others(), kept, "\(name) \(set) \(key)")
                    }
                    XCTAssertEqual(try packets(url), before, "\(name) \(set) \(key)")
                }
            }
        }
    }

    /// QuickTime's keys in the user data: the first cover goes into a list of its own beside them, the next one replaces it.
    func testASecondCoverBesideQuickTimeKeys() throws {
        let red = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=red:size=64x64", "-frames:v", "1"], to: "red.png")), blue = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=blue:size=64x64", "-frames:v", "1"], to: "blue.png"))
        for name in ["c.mp4", "c.mov"] {
            let url = try ffmpeg(h264 + ["-movflags", "use_metadata_tags", "-metadata", "title=Old"], to: name)
            for cover in [red, blue, red] { let o = edit(url, cover: .replace(cover)); XCTAssertTrue(o.isSaved, "\(name): \(o)"); XCTAssertEqual(MetadataWriter.pictures(url), [cover], name) }
            let o = edit(url, cover: .remove); XCTAssertTrue(o.isSaved, "\(name): \(o)"); XCTAssertEqual(MetadataWriter.pictures(url), [], name)
        }
    }

    /// The drive is pulled out while a save runs: a refusal (never a crash), and the original is whole when the drive is back.
    func testADriveThatGoesAway() throws {
        let image = folder.appendingPathComponent("gone.dmg"), mount = folder.appendingPathComponent("gone-mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "60m", "-fs", "APFS", "-volname", "HUNTO1GONE", image.path])
        final class Once: @unchecked Sendable { var done = false }
        // A drive that was just attached can be busy for a moment: asked again until it goes.
        @Sendable func hdiutil(_ args: [String]) {
            for _ in 0..<20 {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args; p.standardError = FileHandle.nullDevice
                try? p.run(); p.waitUntilExit()
                if p.terminationStatus == 0 { return }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        let attach = ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path], detach = ["detach", "-quiet", "-force", mount.path]
        hdiutil(attach); defer { hdiutil(detach) }
        let url = mount.appendingPathComponent("film.mp4")
        try FileManager.default.copyItem(at: ffmpeg(h264 + ["-movflags", "+faststart", "-metadata", "title=Old"], to: "film.mp4"), to: url)
        let before = try Data(contentsOf: url)
        // While the copy is written, after it was compared, and when it is finished and waits to take the original's place.
        for moment in [0.01, 0.6, 1] {
            let once = Once()
            XCTAssertThrowsError(try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep, progress: { if $0 >= moment, !once.done { once.done = true; hdiutil(detach) } }))) {
                XCTAssertEqual($0.localizedDescription, MetadataWriter.goneMessage)
            }
            XCTAssertTrue(once.done); hdiutil(attach)
            XCTAssertEqual(try Data(contentsOf: url), before, "at \(moment)")
        }
        // The comparison of positions reads through a handle that is already open.
        let source = try EditSource(url); _ = try source.data(0, 100); hdiutil(detach)
        XCTAssertThrowsError(try source.data(0, source.size)); hdiutil(attach)
    }
}
