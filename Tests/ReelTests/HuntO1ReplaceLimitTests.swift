import XCTest
@testable import Reel

/// Edit Details: the replace step on other drives, a full disk, and an original that another program touches.
final class HuntO1ReplaceLimitTests: AdvO1Case {
    private func small(_ name: String) throws -> URL { try ffmpeg(h264 + ["-metadata", "title=Old"], to: name) }
    private final class Box: @unchecked Sendable { var done = false; var url: URL?; var at = 0.0 }

    /// The copy is overwritten in place after its bytes were compared but before the writer is finished.
    func testACopyChangedWhileItIsChecked() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=80", "-f", "lavfi", "-i", "sine=duration=80", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-c:a", "aac"], to: "c.mkv")
        for (name, limit) in [("middle", 0.8), ("late", 0.95)] {
            let before = try packets(url), box = Box(), folder = self.folder!
            var outcome = "saved"
            do {
                let made = try MetadataWriter.prepare(url: url, changes: [("title", "New \(name)")], cover: .keep, progress: { value in
                    guard value > limit, value < 1, !box.done, let copy = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first(where: { $0.contains("reel-edit") }) else { return }
                    box.done = true; box.at = value
                    let h = try! FileHandle(forWritingTo: folder.appendingPathComponent(copy))
                    try! h.seek(toOffset: 60_000); try! h.write(contentsOf: Data(repeating: 0, count: 40_000)); try! h.close()
                })
                try MetadataWriter.commit(made)
            } catch { outcome = "refused \(error.localizedDescription)" }
            let after = try packets(url)
            print("O1 copy changed \(name) (at \(box.at)): \(outcome), packets the same \(after == before)")
            XCTAssertTrue(after == before || outcome != "saved", "\(name): a copy that changed after it was compared was used")
        }
    }

    private func volume(_ kind: String, megabytes: Int, _ body: (URL) throws -> Void) throws {
        let image = folder.appendingPathComponent("\(kind)-\(megabytes).dmg"), mount = folder.appendingPathComponent("mount-\(megabytes)-\(kind.filter(\.isLetter))")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", kind, "-volname", "HUNTO1", image.path])
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        try body(mount)
    }

    /// Drives with coarse times: the question stays open for a while, then Save Anyway.
    func testSaveAnywayAfterAWhileOnOtherDrives() throws {
        let source = try small("e.mkv")
        for kind in ["ExFAT", "MS-DOS FAT32", "HFS+", "APFS"] {
            try volume(kind, megabytes: 60) { mount in
                let url = mount.appendingPathComponent("e.mkv")
                try FileManager.default.copyItem(at: source, to: url)
                let before = try packets(url)
                for title in ["New", String(repeating: "long", count: 3000)] {
                    let made = try MetadataWriter.prepare(url: url, changes: [("title", title)], cover: .keep)
                    Thread.sleep(forTimeInterval: 3)
                    sync()
                    // Other files come and go, so that the system forgets what it knew about the copy.
                    for i in 0..<300 { try Data([1]).write(to: mount.appendingPathComponent("n\(i)")) }
                    for i in 0..<300 { try FileManager.default.removeItem(at: mount.appendingPathComponent("n\(i)")) }
                    var outcome = "saved"
                    do { try MetadataWriter.commit(made) } catch { outcome = "refused: \(error.localizedDescription)" }
                    print("O1 \(kind) title \(title.count): \(outcome) \(try FileManager.default.contentsOfDirectory(atPath: mount.path).sorted().prefix(6))")
                    XCTAssertEqual(outcome, "saved", kind)
                    XCTAssertEqual(try packets(url), before)
                }
            }
        }
    }

    /// The disk fills up after the copy is made: the attributes no longer fit.
    func testTheDiskFillsUpBeforeTheReplace() throws {
        let source = try small("e.mkv")
        for kind in ["APFS", "HFS+"] {
            try volume(kind, megabytes: 40) { mount in
                let url = mount.appendingPathComponent("e.mkv")
                try FileManager.default.copyItem(at: source, to: url)
                let fork = [UInt8](repeating: 7, count: 3_000_000)
                XCTAssertEqual(setxattr(url.path, "com.apple.ResourceFork", fork, fork.count, 0, 0), 0)
                let original = try Data(contentsOf: url)
                let made = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep)
                let filler = open(mount.appendingPathComponent("filler").path, O_CREAT | O_WRONLY, 0o600)
                let block = [UInt8](repeating: 1, count: 65536); while Darwin.write(filler, block, block.count) > 0 {}
                let small = [UInt8](repeating: 1, count: 512); while Darwin.write(filler, small, small.count) > 0 {}
                fsync(filler); close(filler)
                var outcome = "saved"
                do { try MetadataWriter.commit(made) } catch { outcome = "refused: \(error.localizedDescription)" }
                let names = try FileManager.default.contentsOfDirectory(atPath: mount.path).sorted()
                print("O1 full before replace \(kind): \(outcome), fork \(getxattr(url.path, "com.apple.ResourceFork", nil, 0, 0, 0)), \(names)")
                if outcome == "saved" { XCTAssertEqual(getxattr(url.path, "com.apple.ResourceFork", nil, 0, 0, 0), fork.count, kind) } else { XCTAssertEqual(try Data(contentsOf: url), original, kind) }
                XCTAssertEqual(names.filter { $0.contains("reel-edit") }, [], kind)
            }
        }
    }

    /// Another program changes, removes, replaces or renames the original while the question is open and while the copy is made.
    func testTheOriginalIsTouchedMeanwhile() throws {
        let fm = FileManager.default
        for (name, act) in [("grown", { (u: URL) in let h = try FileHandle(forWritingTo: u); try h.seekToEnd(); try h.write(contentsOf: Data([1])); try h.close() }),
                            ("same size", { u in let h = try FileHandle(forWritingTo: u); try h.seek(toOffset: 9000); try h.write(contentsOf: Data([1, 2, 3])); try h.close() }),
                            ("removed", { u in try fm.removeItem(at: u) }),
                            ("renamed", { u in try fm.moveItem(at: u, to: u.deletingLastPathComponent().appendingPathComponent("other-\(UUID().uuidString.prefix(4)).mkv")) }),
                            ("safe-saved", { u in let d = try Data(contentsOf: u); try d.write(to: u, options: .atomic) }),
                            ("cut", { u in try FileHandle(forWritingTo: u).truncate(atOffset: 5000) })] as [(String, (URL) throws -> Void)] {
            for stage in ["during", "waiting"] {
                let url = try small("t.mkv")
                var expected: Data?
                var outcome = "saved"
                do {
                    let made = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep, afterWriting: { _ in if stage == "during" { try! act(url); expected = try? Data(contentsOf: url) } })
                    if stage == "waiting" { try act(url); expected = try? Data(contentsOf: url) }
                    try MetadataWriter.commit(made)
                } catch { outcome = "refused: \(error.localizedDescription)" }
                print("O1 original \(name) \(stage): \(outcome)")
                XCTAssertNotEqual(outcome, "saved", "\(name) \(stage)")
                XCTAssertEqual(try? Data(contentsOf: url), expected, "\(name) \(stage)")
                XCTAssertEqual(leftovers(), [], "\(name) \(stage)")
            }
        }
    }

    /// Two edits of one file at once, and a quit while the batch is in its last step.
    func testTwoEditsAtOnceAndQuitAtEveryMoment() throws {
        let url = try small("two.mkv"), before = try packets(url)
        let one = try MetadataWriter.prepare(url: url, changes: [("title", "One")], cover: .keep), two = try MetadataWriter.prepare(url: url, changes: [("title", "Two")], cover: .keep)
        try MetadataWriter.commit(one)
        XCTAssertThrowsError(try MetadataWriter.commit(two))
        XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "One"); XCTAssertEqual(leftovers(), [])
        var tally: [String: Int] = [:]
        for round in 0..<60 {
            let urls = try (0..<3).map { i -> URL in let u = folder.appendingPathComponent("q\(i).mkv"); try? FileManager.default.removeItem(at: u); try FileManager.default.copyItem(at: url, to: u); return u }
            let ended = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { var q = BatchEditing.Request(); q.changes = [("title", "Batch \(round)")]; _ = BatchEditing.run(urls: urls, request: q); ended.signal() }
            Thread.sleep(forTimeInterval: Double(round) * 0.006)
            let start = Date(); BatchWork.endAllAndWait(); let took = Date().timeIntervalSince(start)
            XCTAssertEqual(leftovers(), [], "round \(round)")
            for u in urls { XCTAssertEqual(try packets(u), before, "round \(round)"); tally[MediaDetails.load(u)?.tag("title")?.hasPrefix("Batch") == true ? "changed" : "as before", default: 0] += 1 }
            XCTAssertLessThan(took, 5); ended.wait()
            XCTAssertEqual(leftovers(), [], "round \(round) at the end")
        }
        print("O1 quit \(tally)")
    }
}
