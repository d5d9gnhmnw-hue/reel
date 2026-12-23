import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Round 8: MPEG-TS in the extended engine, the deinterlacer, the playlist.
@MainActor
final class BugHunt8Tests: XCTestCase {
    // MARK: - 1. MPEG-TS

    /// A TS like a broadcast recording: nonzero start time, one GOP longer than the file.
    private func transportStream(_ name: String, gop: Int, seconds: Double = 3, offset: Double = 1.4, codec: String = "libx264") throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = codec == "libx264" ? ["-c:v", "libx264", "-preset", "ultrafast"] : ["-c:v", "libx265", "-x265-params", "log-level=error", "-tag:v", "hvc1"]
        return try Fixtures.make(name, video + ["-pix_fmt", "yuv420p", "-g", "\(gop)", "-bf", "2", "-c:a", "aac",
                                                "-output_ts_offset", "\(offset)", "-f", "mpegts"], seconds: seconds)
    }

    private func firstVideoPacket(_ demuxer: Demuxer, streamIndex: Int) -> (pts: Int64, key: Bool)? {
        for _ in 0..<400 {
            guard case .packet(let p) = demuxer.readPacket() else { return nil }
            if p.streamIndex == streamIndex { return (p.pts != Int64.min ? p.pts : p.dts, p.isKeyframe) }
        }
        return nil
    }

    func testOpeningALongGOPTransportStreamDoesNotSkipItsOnlyKeyframe() throws {
        let url = try transportStream("bh8-longgop.ts", gop: 250)
        let fresh = try Demuxer(url: url)
        let v = try XCTUnwrap(fresh.info.primaryVideo).index
        let expected = try XCTUnwrap(firstVideoPacket(fresh, streamIndex: v))
        XCTAssertTrue(expected.key)
        let (opened, _) = try MediaProbe.open(url)
        let got = try XCTUnwrap(firstVideoPacket(opened, streamIndex: v), "no video packet left after MediaProbe.open")
        XCTAssertEqual(got.pts, expected.pts, "MediaProbe.open left the demuxer past the first keyframe")
        XCTAssertTrue(got.key)
    }

    /// Containers with an index or a header at the start must come out of the probe's rewind ready to read packets.
    func testProbeRewindLeavesIndexedContainersReadable() throws {
        for name in ["pattern-h264-aac.mkv", "pattern-h264-aac.mp4", "pattern-xvid-mp3.avi", "pattern-vp9-opus.webm", "pattern-mpeg2-mp2.ts", "interlaced-mpeg2-bff.mkv"] {
            let url = fixture(name)
            let fresh = try Demuxer(url: url)
            let v = try XCTUnwrap(fresh.info.primaryVideo).index
            let expected = try XCTUnwrap(firstVideoPacket(fresh, streamIndex: v), name)
            let (opened, _) = try MediaProbe.open(url)
            let got = try XCTUnwrap(firstVideoPacket(opened, streamIndex: v), "\(name): nothing readable after MediaProbe.open")
            XCTAssertEqual(got.pts, expected.pts, name)
            // And the whole stream still reads to its end.
            var packets = 0
            while case .packet = opened.readPacket() { packets += 1 }
            XCTAssertGreaterThan(packets, 20, name)
        }
    }

    func testSeekingToZeroInATransportStreamReturnsToTheFirstKeyframe() throws {
        let url = try transportStream("bh8-longgop.ts", gop: 250)
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo).index
        let expected = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v))
        try demuxer.seek(to: 2)
        try demuxer.seek(to: 0)
        let got = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v), "no video packet after seek(to: 0)")
        XCTAssertEqual(got.pts, expected.pts)
    }

    func testSeekingBeforeTheFirstVideoKeyframeOfATransportStreamLandsOnIt() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // Audio starts a second before the video, as in recordings that join mid-programme.
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("bh8-audio-first.ts")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440",
                             "-itsoffset", "1", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
                             "-map", "1:v", "-map", "0:a", "-c:v", "libx264", "-preset", "ultrafast", "-g", "250", "-c:a", "aac",
                             "-t", "3", "-f", "mpegts", url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo).index
        let expected = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v))
        try demuxer.seek(to: 1.5)
        try demuxer.seek(to: 0.5)   // before the first picture
        let got = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v))
        XCTAssertEqual(got.pts, expected.pts)
        XCTAssertTrue(got.key)
    }

    func testSeekingInsideTheOnlyGOPOfATransportStreamRestartsAtItsKeyframe() throws {
        let url = try transportStream("bh8-longgop.ts", gop: 250)
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo).index
        let expected = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v))
        for target in [1.0, 2.0] {
            try demuxer.seek(to: target)
            let got = try XCTUnwrap(firstVideoPacket(demuxer, streamIndex: v), "no video after seeking to \(target)")
            XCTAssertTrue(got.key, "seek to \(target) s resumed on a non-key picture, which decodes to nothing")
            XCTAssertEqual(got.pts, expected.pts)
        }
    }

    // MARK: - 2. Deinterlacer

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, args.joined(separator: " "))
    }

    /// Every picture a file produces through the real demuxer + decoder: (time, duration).
    private func decodeAll(_ url: URL, seekTo: Double? = nil, mode: DeinterlaceMode = .automatic) throws -> (frames: [(pts: Double, duration: Double)], decoder: VideoDecoder) {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: demuxer.averageFrameRate(video.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: true, containerColor: video.hdr, deinterlace: mode)
        if let seekTo { try demuxer.seek(to: seekTo); decoder.flush() }
        var frames: [(Double, Double)] = []
        func drain() { while case .frame(let o) = decoder.receive() { frames.append((o.presentationTime.seconds, o.duration.seconds)) } }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == video.index else { continue }
                var sent = decoder.send(p), tries = 0
                while sent == REEL_AVERROR_EAGAIN, tries < 64 { drain(); sent = decoder.send(p); tries += 1 }
                drain()
            case .endOfStream: _ = decoder.send(nil); drain(); break loop
            case .failure: break loop
            }
        }
        return (frames.map { (pts: $0.0, duration: $0.1) }, decoder)
    }

    /// Interlaced stretches alternate with progressive ones (broadcast with film inserts): the timeline must stay
    /// continuous: no overlaps, no holes.
    func testMixedInterlacedAndProgressiveContentKeepsATimeline() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let mixed = Fixtures.dir.appendingPathComponent("bh8-mixed.ts")
        if !FileManager.default.fileExists(atPath: mixed.path) {
            let progressive = Fixtures.dir.appendingPathComponent("bh8-progressive-part.ts")
            try run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=720x576:rate=25:duration=2,format=yuv420p",
                                       "-c:v", "mpeg2video", "-b:v", "700k", "-maxrate", "900k", "-bufsize", "1800k", "-f", "mpegts", progressive.path])
            let list = Fixtures.dir.appendingPathComponent("bh8-list.txt")
            let interlaced = fixture("interlaced-mpeg2-tff.ts").path
            try "file '\(interlaced)'\nfile '\(progressive.path)'\nfile '\(interlaced)'\n".write(to: list, atomically: true, encoding: .utf8)
            try run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i", list.path, "-c", "copy", "-f", "mpegts", mixed.path])
        }
        let result = try decodeAll(mixed)
        let frames = result.frames
        XCTAssertGreaterThan(frames.count, 200)
        var problems: [String] = []
        for (a, b) in zip(frames, frames.dropFirst()) {
            let gap = b.pts - (a.pts + a.duration)
            if abs(gap) > 0.004 { problems.append(String(format: "%.3f: frame lasts %.3f, next at %.3f (gap %.3f)", a.pts, a.duration, b.pts, gap)) }
        }
        XCTAssertTrue(problems.isEmpty, "timeline broken at \(problems.count) places, first: \(problems.prefix(4))")
    }

    /// The picture size changes in the middle of an interlaced stream (a channel switch inside a recording): the old
    /// graph is drained, a new one built, and the timeline carries on without a hole or overlap.
    func testInterlacedStreamThatChangesSizeKeepsATimeline() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let joined = Fixtures.dir.appendingPathComponent("bh8-resize.ts")
        if !FileManager.default.fileExists(atPath: joined.path) {
            let small = Fixtures.dir.appendingPathComponent("bh8-small-il.ts")
            try run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=352x288:rate=50:duration=2,format=yuv420p",
                                       "-vf", "tinterlace=interleave_top", "-c:v", "mpeg2video", "-b:v", "600k", "-flags", "+ildct+ilme", "-f", "mpegts", small.path])
            let list = Fixtures.dir.appendingPathComponent("bh8-resize-list.txt")
            try "file '\(fixture("interlaced-mpeg2-tff.ts").path)'\nfile '\(small.path)'\n".write(to: list, atomically: true, encoding: .utf8)
            try run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i", list.path, "-c", "copy", "-f", "mpegts", joined.path])
        }
        let plain = try decodeAll(joined, mode: .off)
        let result = try decodeAll(joined)
        XCTAssertGreaterThan(plain.frames.count, 90)
        XCTAssertEqual(result.frames.count, plain.frames.count * 2, "every frame before and after the size change comes out as two fields")
        for (a, b) in zip(result.frames, result.frames.dropFirst()) { XCTAssertGreaterThan(b.pts, a.pts) }
    }

    // MARK: - 3. Playlist

    private func scratchFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bh8-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @discardableResult
    private func touch(_ folder: URL, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: url)
        return url
    }

    private func saved(_ paths: [String], index: Int = 0) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["paths": paths, "index": index])
    }

    /// A tampered or stale playlist file must only ever bring back playable files that exist, never a folder or a document.
    func testSavedPlaylistYieldsOnlyExistingMediaFiles() throws {
        let folder = try scratchFolder("saved")
        let video = try touch(folder, "a.mp4")
        let second = try touch(folder, "b.mkv")
        let document = try touch(folder, "notes.txt")
        let directory = folder.appendingPathComponent("Season 1.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try saved([video.path, document.path, folder.path, directory.path, second.path, "/etc/passwd", "relative.mp4",
                              folder.path + "/../" + folder.lastPathComponent + "/a.mp4", "file:///etc/hosts"])
        let list = try XCTUnwrap(PlaylistStore.decode(data))
        let names = list.items.map(\.lastPathComponent)
        XCTAssertEqual(names.filter { $0 == "a.mp4" }.count, 1, "a path spelled with ../ must not list the same file twice: \(names)")
        XCTAssertFalse(names.contains("notes.txt"), "a document is not media: \(names)")
        XCTAssertFalse(list.items.contains(folder), "a folder is not a file: \(names)")
        XCTAssertFalse(names.contains("Season 1.mp4"), "a folder named like a video is not a file: \(names)")
        XCTAssertFalse(names.contains("passwd"))
        XCTAssertEqual(Set(names), ["a.mp4", "b.mkv"])
    }

    func testHugeSavedPlaylistFileDecodesQuickly() throws {
        let folder = try scratchFolder("huge")
        let real = try touch(folder, "real.mp4")
        let paths = (0..<250_000).map { "/nonexistent/path/number-\($0).mp4" } + [real.path]
        let data = try saved(paths, index: paths.count - 1)
        XCTAssertGreaterThan(data.count, 8_000_000)
        let start = Date()
        let list = PlaylistStore.decode(data)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        // The real file sits beyond the 500-entry cap; whatever happens, the result is a valid list or nil, never a crash.
        if let list { XCTAssertLessThanOrEqual(list.count, PlaylistImport.maxSavedItems) }
    }

    /// A folder with more files than one drop may add: the ones that are kept are the first by name, not an arbitrary subset.
    func testBigFolderKeepsTheFirstFilesInNaturalOrder() throws {
        let folder = try scratchFolder("big")
        let total = PlaylistImport.maxFolderItems + 300
        for i in 1...total { try touch(folder, String(format: "Episode %04d.mp4", i)) }
        let files = PlaylistImport.mediaFiles(in: folder)
        XCTAssertEqual(files.count, PlaylistImport.maxFolderItems)
        XCTAssertEqual(files.first?.lastPathComponent, "Episode 0001.mp4")
        XCTAssertEqual(files.last?.lastPathComponent, String(format: "Episode %04d.mp4", PlaylistImport.maxFolderItems),
                       "the cut-off must fall at the end of the natural order, not wherever the disk listed the 1000th file")
    }

    func testFolderQueuingFollowsSymlinkedFilesAndSkipsPackages() throws {
        let folder = try scratchFolder("links")
        let outside = try scratchFolder("outside")
        let target = try touch(outside, "real.mkv")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.mkv"), withDestinationURL: target)
        try touch(folder, "plain.mp4")
        try touch(folder, "Thing.app/Contents/Resources/inside.mp4")
        try touch(folder, "Library.photoslibrary/originals/IMG.mov")
        try touch(folder, ".hidden.mp4")
        let names = PlaylistImport.mediaFiles(in: folder).map(\.lastPathComponent)
        XCTAssertEqual(names, ["linked.mkv", "plain.mp4"], "symlinked media files are playable; packages and hidden files are not")
    }

    func testNaturalOrderOfEpisodes() throws {
        let folder = try scratchFolder("natural")
        let wanted = ["Show S01E01.mkv", "Show S01E02.mkv", "Show S01E10.mkv", "Show S02E01.mkv", "Show S10E01.mkv",
                      "Episode 9.mp4", "Episode 10.mp4", "Episode 009b.mp4", "episode 11.mp4"]
        for n in wanted { try touch(folder, n) }
        let order = MediaTypes.siblings(of: folder.appendingPathComponent("Episode 9.mp4")).map(\.lastPathComponent)
        XCTAssertEqual(order, ["Episode 9.mp4", "Episode 009b.mp4", "Episode 10.mp4", "episode 11.mp4",
                               "Show S01E01.mkv", "Show S01E02.mkv", "Show S01E10.mkv", "Show S02E01.mkv", "Show S10E01.mkv"])
        // Subfolders: season folders sort naturally too, and a file in the folder itself stays ahead of nothing it should not.
        let show = try scratchFolder("seasons")
        for n in ["Season 2/e1.mkv", "Season 10/e1.mkv", "Season 1/e2.mkv", "Season 1/e10.mkv", "Season 1/e1.mkv"] { try touch(show, n) }
        let nested = PlaylistImport.mediaFiles(in: show).map { $0.deletingLastPathComponent().lastPathComponent + "/" + $0.lastPathComponent }
        XCTAssertEqual(nested, ["Season 1/e1.mkv", "Season 1/e2.mkv", "Season 1/e10.mkv", "Season 2/e1.mkv", "Season 10/e1.mkv"])
    }

    func testFolderNeighborsIgnoreFoldersNamedLikeVideos() throws {
        let folder = try scratchFolder("dirs")
        let first = try touch(folder, "a.mp4")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("b.mov"), withIntermediateDirectories: true)
        try touch(folder, "c.mp4")
        let names = PlaylistImport.neighbors(of: first).map(\.lastPathComponent)
        XCTAssertEqual(names, ["a.mp4", "c.mp4"])
    }

    /// Shuffle, a whole round played, the last file removed, then Previous: the file it steps back to must not
    /// come up again as "next".
    func testPreviousAfterRemovingTheLastShuffledFileMovesToADifferentFile() {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) }
        }
        var bad = 0
        for seed in 1...200 {
            var rng = Seeded(state: UInt64(seed))
            var list = Playlist.explicit((1...4).map { URL(fileURLWithPath: "/tmp/bh8/p\($0).mp4") })
            list.setShuffle(true, using: &rng)
            while list.hasNext { list.advance(using: &rng) }
            let last = list.current!
            list.remove([last], using: &rng)          // the model closes the player here: nothing is playing now
            let stale = list.current
            guard let previous = list.retreat() else { continue }
            _ = stale
            if list.shuffleQueue.contains(previous) { bad += 1 }
        }
        XCTAssertEqual(bad, 0, "Previous landed on a file that was also queued to play next, in \(bad) of 200 shuffles")
    }

    /// Random edits, steps and shuffle toggles never leave the list inconsistent.
    func testPlaylistInvariantsSurviveRandomOperations() {
        struct Seeded: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) }
        }
        var rng = Seeded(state: 8)
        func file(_ i: Int) -> URL { URL(fileURLWithPath: "/tmp/bh8/f\(i).mp4") }
        var pool = 0
        for round in 0..<300 {
            var list = Playlist.explicit((0..<6).map { _ in pool += 1; return file(pool) })
            var log: [String] = []
            for step in 0..<120 {
                if list.items.isEmpty { var fresh = Playlist.explicit((0..<3).map { _ in pool += 1; return file(pool) }); fresh.repeatMode = list.repeatMode; list = fresh }   // the model starts a new list when it is empty
                let op = Int(rng.next() % 11)
                switch op {
                case 0: list.advance(using: &rng); log.append("advance")
                case 1: list.retreat(); log.append("retreat")
                case 2: let victims = Set(list.items.filter { _ in rng.next() % 4 == 0 }); list.remove(victims, using: &rng); log.append("remove \(victims.count)")
                case 3: pool += 1; list.insert([file(pool), file(pool + 1)], at: Int(rng.next() % 9), using: &rng); pool += 1; log.append("insert")
                case 4: if list.count > 1 { list.move(from: IndexSet(integer: Int(rng.next() % UInt64(list.count))), to: Int(rng.next() % UInt64(list.count + 1))); log.append("move") }
                case 5: list.playNext(list.items.filter { _ in rng.next() % 3 == 0 }); log.append("playNext")
                case 6: list.setShuffle(!list.isShuffled, using: &rng); log.append("shuffle")
                case 7: list.repeatMode = list.repeatMode.next; log.append("repeat")
                case 8: if let u = list.items.randomElement(using: &rng) { list.jump(to: u); log.append("jump") }
                case 9: if rng.next() % 6 == 0 { list.clear(keepingCurrent: rng.next() % 2 == 0); log.append("clear") }
                default: if list.isShuffled, let u = list.current { list.remove([u], using: &rng); log.append("remove current") }
                }
                let items = Set(list.items)
                let context = "round \(round) step \(step) after \(log.suffix(6))"
                XCTAssertEqual(items.count, list.items.count, "duplicates: \(context)")
                if list.items.isEmpty { continue }
                guard XCTAssertNoThrowReturning(list.current != nil, "no current: \(context)") else { return }
                XCTAssertTrue(list.shuffleQueue.allSatisfy(items.contains), "queue holds a removed file: \(context)")
                XCTAssertTrue(list.shuffleHistory.allSatisfy(items.contains), "history holds a removed file: \(context)")
                XCTAssertEqual(Set(list.shuffleQueue).count, list.shuffleQueue.count, "queue has duplicates: \(context)")
                if list.isShuffled {
                    XCTAssertFalse(list.shuffleQueue.contains(list.current!), "playing file is queued again: \(context) cur=\(list.index) \(list.items.map(\.lastPathComponent)) q=\(list.shuffleQueue.map(\.lastPathComponent)) h=\(list.shuffleHistory.map(\.lastPathComponent))")
                }
                if list.hasNext, list.isShuffled == false { XCTAssertNotNil(list.current) }
                if list.hasNext {
                    var copy = list
                    XCTAssertNotNil(copy.advance(using: &rng), "hasNext but advance gave nothing: \(context)")
                }
                if list.hasPrevious {
                    var copy = list
                    XCTAssertNotNil(copy.retreat(), "hasPrevious but retreat gave nothing: \(context)")
                }
            }
        }
    }
}

private func XCTAssertNoThrowReturning(_ condition: Bool, _ message: String) -> Bool {
    if !condition { XCTFail(message) }
    return condition
}
