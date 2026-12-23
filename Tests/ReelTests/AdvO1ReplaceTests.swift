import Darwin
import XCTest
@testable import Reel

/// The shared part: the hidden copy, the check at the last moment, the rename, and what the file system knows about the file.
final class AdvO1ReplaceTests: AdvO1Case {
    private func small(_ name: String = "a.mkv") throws -> URL { try ffmpeg(h264 + ["-metadata", "title=Old"], to: name) }

    // MARK: The hidden copy between the check and the replace

    /// The hidden copy goes away while the question "Save Anyway?" is on the screen (a cleaning program, the owner in Finder, another
    /// Reel that takes it for a leftover after an hour): the original must stay.
    func testAHiddenCopyThatIsGoneNeverReplacesTheOriginal() throws {
        let url = try small()
        let original = try Data(contentsOf: url)
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep)
        try FileManager.default.removeItem(at: prepared.temporary)
        var thrown: String?
        do { try MetadataWriter.commit(prepared) } catch { thrown = error.localizedDescription }
        let now = (try? Data(contentsOf: url)) ?? Data()
        print("ADV copy gone: thrown \(thrown ?? "nothing"), the file holds \(now.count) of \(original.count) bytes")
        XCTAssertEqual(now, original, "the owner's file was replaced by \(now.count) bytes")
        XCTAssertNotNil(thrown)
    }

    /// The same through the clean-up of old copies that the next edit of the same file does.
    func testTheCleanUpOfAnOldCopyCannotEmptyTheOriginal() throws {
        let url = try small()
        let original = try Data(contentsOf: url)
        let waiting = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep)
        // An hour passes with the question open; a batch looks at the same file and does not change it.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-4000)], ofItemAtPath: waiting.temporary.path)
        MetadataWriter.discard(try MetadataWriter.prepare(url: url, changes: [("artist", "x")], cover: .keep))
        try? MetadataWriter.commit(waiting)
        XCTAssertEqual(try Data(contentsOf: url).count, original.count, "Save Anyway emptied the file")
    }

    /// The hidden copy was cut or changed after it was checked.
    func testAHiddenCopyThatChangedNeverReplacesTheOriginal() throws {
        let url = try small()
        let original = try Data(contentsOf: url)
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep)
        XCTAssertEqual(truncate(prepared.temporary.path, 1000), 0)
        try? MetadataWriter.commit(prepared)
        let now = try Data(contentsOf: url)
        XCTAssertEqual(now, original, "a cut copy of \(now.count) bytes took the file's place")
    }

    // MARK: Cancel, closing and quitting

    /// Keeps the main thread busy (a plain function, so it may be called from the tests below).
    @MainActor private func holdMain(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    /// Cancel is pressed just as the copy is finished: the file must not change after Cancel.
    @MainActor func testCancelAtTheLastMomentLeavesTheFile() async throws {
        let url = try small()
        let original = try Data(contentsOf: url)
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        await model.load()
        model.edits.title = "New"
        model.save()
        await Task.yield()
        holdMain(3)                               // the writer finishes while the main thread is busy
        XCTAssertTrue(model.isBusy)
        model.cancel()                            // the sheet's Cancel button
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try Data(contentsOf: url), original, "the file was changed after Cancel")
        XCTAssertEqual(leftovers(), [])
    }

    /// The window goes away while the copy is made, or while the question is on the screen.
    @MainActor func testClosingTheSheetLeavesNoHiddenCopy() async throws {
        let url = try small()
        do {
            var model: EditDetailsModel? = EditDetailsModel(url: url, container: "matroska,webm")
            await model?.load()
            model?.edits.title = "New"
            model?.save()
            await Task.yield()
            model = nil
        }
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(leftovers(), [], "the window closed while saving: a full copy of the file stays hidden beside it")
    }

    /// Quitting while a single file is being written (the batch has its own test).
    @MainActor func testQuittingDuringASingleEditLeavesNoHiddenCopy() async throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=25:duration=8", "-c:v", "rawvideo", "-pix_fmt", "yuv420p"], to: "big.mkv")
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        await model.load()
        model.edits.title = "New"
        model.save()
        for _ in 0..<400 where leftovers().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(leftovers().isEmpty, "the copy is being written")
        BatchWork.endAllAndWait()                 // what QuitCleanup.run does; the process ends right after it
        let left = leftovers()
        model.cancel()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(left, [], "a copy of \((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) bytes stays hidden beside the file")
    }

    /// Cancel at every step of the way: the file as it was, nothing hidden.
    func testCancelAtEveryStep() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-f", "lavfi", "-i", "sine=duration=400", "-c:v", "rawvideo", "-pix_fmt", "yuv420p", "-c:a", "libmp3lame"], to: "steps.mkv")
        let original = try Data(contentsOf: url)
        var refused = 0
        var late: [Double] = []
        for step in stride(from: 0.0, through: 1.0, by: 0.05) {
            let token = IOInterruptToken()
            do {
                let made = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep, interrupt: token, progress: { if $0 >= step { token.cancel() } })
                MetadataWriter.discard(made)
                late.append(step)
            } catch { refused += 1; XCTAssertEqual(error.localizedDescription, "Canceled. The file was not changed.") }
            XCTAssertEqual(leftovers(), [], "\(step)")
        }
        print("ADV cancel: refused \(refused), finished in spite of it at \(late)")
        XCTAssertGreaterThan(refused, 15)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    // MARK: What the file system knows

    private func flags(_ url: URL) -> UInt32 { var s = stat(); lstat(url.path, &s); return s.st_flags }

    func testFlagsLinksAccessListsAndResourceForks() throws {
        // Hidden flag, resource fork, access list, download mark.
        let url = try small("marks.mkv")
        XCTAssertEqual(chflags(url.path, UInt32(UF_HIDDEN)), 0)
        let fork = [UInt8]("a resource fork".utf8), quarantine = [UInt8]("0081;00000000;Reel;".utf8), finder = [UInt8](repeating: 0, count: 8) + [0, 0x0C] + [UInt8](repeating: 0, count: 22)
        for (name, value) in [("com.apple.ResourceFork", fork), ("com.apple.quarantine", quarantine), ("com.apple.FinderInfo", finder)] { XCTAssertEqual(setxattr(url.path, name, value, value.count, 0, 0), 0, name) }
        try run("/bin/chmod", ["+a", "everyone deny writeextattr", url.path])
        let list = String(decoding: try run("/bin/ls", ["-le", url.path]), as: UTF8.self).components(separatedBy: "\n").dropFirst().joined()
        let first = edit(url, [("title", "New")])
        print("ADV marks: \(first)")
        if first.isSaved {
            XCTAssertNotEqual(flags(url) & UInt32(UF_HIDDEN), 0, "hidden flag")
            for name in ["com.apple.ResourceFork", "com.apple.quarantine", "com.apple.FinderInfo"] { XCTAssertGreaterThan(getxattr(url.path, name, nil, 0, 0, 0), 0, name) }
            XCTAssertEqual(String(decoding: try run("/bin/ls", ["-le", url.path]), as: UTF8.self).components(separatedBy: "\n").dropFirst().joined(), list)
        }
        XCTAssertEqual(leftovers(), [])

        // Links.
        let real = try small("real.mkv"), link = folder.appendingPathComponent("link.mkv"), hard = folder.appendingPathComponent("hard.mkv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try FileManager.default.linkItem(at: real, to: hard)
        let old = try Data(contentsOf: hard)
        XCTAssertTrue(edit(link, [("title", "New")]).isSaved)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(MediaDetails.load(real)?.tag("title"), "New")
        XCTAssertEqual(try Data(contentsOf: hard), old, "the other name keeps the old content")
    }

    func testAFileThatMayNotBeDeletedLeavesNothingHidden() throws {
        let url = try small("deny.mkv")
        let original = try Data(contentsOf: url)
        try run("/bin/chmod", ["+a", "everyone deny delete", url.path])
        defer { _ = try? run("/bin/chmod", ["-RN", folder.path]) }
        let outcome = edit(url, [("title", "New")])
        print("ADV deny delete: \(outcome), left \(leftovers())")
        if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original) }
        XCTAssertEqual(leftovers(), [])
    }

    func testALockSetWhileTheQuestionIsOpen() throws {
        let url = try small("lock.mkv")
        let original = try Data(contentsOf: url)
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep)
        XCTAssertEqual(chflags(url.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(url.path, 0) }
        XCTAssertThrowsError(try MetadataWriter.commit(prepared))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(leftovers(), [])
        if case .refused(let why) = edit(url, [("title", "x")]) { print("ADV locked: \(why)") } else { XCTFail("a locked file was edited") }
    }

    /// Files the system stores compressed.
    func testACompressedFileStaysWhole() throws {
        let plain = try write([UInt8](repeating: 0, count: 10), "x.bin")
        _ = plain
        let wave = try ffmpeg(["-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=4", "-c:a", "pcm_s16le"], to: "silence.wav")
        let url = folder.appendingPathComponent("packed.wav")
        try run("/usr/bin/ditto", ["--hfsCompression", wave.path, url.path])
        print("ADV compressed flag \(flags(url) & UInt32(UF_COMPRESSED))")
        let before = try packets(url)
        let outcome = edit(url, [("title", "New")])
        print("ADV compressed: \(outcome), flag \(flags(url) & UInt32(UF_COMPRESSED)), size \(try Data(contentsOf: url).count)")
        XCTAssertEqual(try packets(url), before)
        XCTAssertEqual(try Data(contentsOf: url).suffix(1000).count, 1000)
    }

    // MARK: Other volumes

    private func volume(_ kind: String, megabytes: Int, _ body: (URL) throws -> Void) throws {
        let image = folder.appendingPathComponent("\(kind)-\(megabytes).dmg"), mount = folder.appendingPathComponent("mount-\(kind)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", kind, "-volname", "ADVO1", image.path])
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        try body(mount)
    }

    func testExFATKeepsTagsAndLeavesNothingBehind() throws {
        try volume("ExFAT", megabytes: 40) { mount in
            let source = try small("e.mkv"), url = mount.appendingPathComponent("e.mkv")
            try FileManager.default.copyItem(at: source, to: url)
            let value = Array("tag data".utf8)
            XCTAssertEqual(setxattr(url.path, "user.reel.test", value, value.count, 0, 0), 0)
            let before = try packets(url)
            for title in ["New", String(repeating: "long", count: 3000)] {
                let outcome = edit(url, [("title", title)])
                print("ADV exFAT: \(outcome) \(try FileManager.default.contentsOfDirectory(atPath: mount.path).sorted())")
                XCTAssertTrue(outcome.isSaved, "\(outcome)")
            }
            XCTAssertEqual(try packets(url), before)
            XCTAssertEqual(getxattr(url.path, "user.reel.test", nil, 0, 0, 0), value.count)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mount.path).filter { $0.contains("reel-edit") }, [])
        }
    }

    func testNoRoomOnTheDisk() throws {
        try volume("HFS+", megabytes: 24) { mount in
            let source = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=1.6", "-c:v", "rawvideo", "-pix_fmt", "yuv420p"], to: "full.mkv"), url = mount.appendingPathComponent("full.mkv")
            try FileManager.default.copyItem(at: source, to: url)
            let original = try Data(contentsOf: url)
            let outcome = edit(url, [("title", "New")])
            print("ADV full disk (\(original.count) bytes): \(outcome)")
            XCTAssertFalse(outcome.isSaved)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mount.path).filter { $0.contains("reel-edit") }, [])
        }
    }

    /// How long the last step (which the sheet does on the main thread) takes for a file of a few hundred megabytes, and a name near the limit.
    func testHowLongTheReplaceTakes() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=25:duration=12", "-c:v", "rawvideo", "-pix_fmt", "yuv420p"], to: "time.mkv")
        for _ in 0..<3 {
            let made = try MetadataWriter.prepare(url: url, changes: [("title", UUID().uuidString)], cover: .keep)
            let start = Date()
            try MetadataWriter.commit(made)
            print("ADV replace took \(String(format: "%.0f", Date().timeIntervalSince(start) * 1000)) ms")
        }
        let long = try small(String(repeating: "n", count: 240) + ".mkv")
        print("ADV long name: \(edit(long, [("title", "New")]))")
    }

    // MARK: Batch

    func testTheBatchTreatsOneFileNamedTwiceAndALinkRight() throws {
        let url = try small("twice.mkv"), link = folder.appendingPathComponent("also.mkv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        var request = BatchEditing.Request()
        request.changes = [("title", "New"), ("artist", "")]
        let sound = try packets(url)
        let results = BatchEditing.run(urls: [url, link, url], request: request)
        XCTAssertEqual(results.map(\.outcome), [.changed, .unchanged, .unchanged])
        XCTAssertEqual(try packets(url), sound)
        XCTAssertEqual(leftovers(), [])
    }

    /// A file another program has open for writing but that stands still for the moment (a stalled download).
    func testAStalledDownloadIsNotTakenAway() throws {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame"], to: "stalled.mp3")
        let writer = try FileHandle(forWritingTo: url)
        try writer.seekToEnd()
        let outcome = edit(url, [("title", "New")])
        try writer.write(contentsOf: Data(repeating: 0x55, count: 5000))
        try writer.close()
        print("ADV stalled download: \(outcome); what came later is in the file: \(try contains(url, [UInt8](repeating: 0x55, count: 5000)))")
    }
}
