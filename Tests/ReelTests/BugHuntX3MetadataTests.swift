import XCTest
@testable import Reel

/// Hunt X3, area 4: Edit Details with odd values, links, orphans and hostile pictures.
final class BugHuntX3MetadataTests: XCTestCase {
    private func copy(_ source: URL, as name: String) throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("x3edit-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    private func fixtures() throws -> [(String, URL)] {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        return [
            ("mp3", try copy(Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "s.mp3")),
            ("flac", try copy(Fixtures.make("meta-s.flac", ["-vn", "-c:a", "flac"]), as: "s.flac")),
            ("mp4", try copy(Fixtures.make("meta-a.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "a.mp4")),
            ("mkv", try copy(Fixtures.make("meta-a.mkv", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "a.mkv")),
        ]
    }

    private func leftovers(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains("reel-edit") }
    }

    /// Whatever the value, the outcome is either an exact round trip or a refusal that leaves the file byte for byte alone.
    func testOddValuesNeverDamageAndNormallySucceed() throws {
        let odd: [(String, String)] = [
            ("long", String(repeating: "A long title ", count: 600)),
            ("newline", "line one\nline two"),
            ("rtl", "abc \u{202E}gnp.exe \u{200F}text"),
            ("control", "bell\u{07}tab\there\u{1B}"),
            ("nul", "before\u{0}after"),
            ("emoji", "Song 🎵 – ñ – 日本語"),
        ]
        var failures: [String] = []
        for (format, url) in try fixtures() {
            for (label, value) in odd {
                let original = try Data(contentsOf: url)
                do {
                    let prepared = try MetadataWriter.prepare(url: url, changes: [("title", value), ("comment", value)], cover: .keep)
                    try MetadataWriter.commit(prepared)
                } catch {
                    failures.append("\(format)/\(label): refused: \(error.localizedDescription)")
                    XCTAssertEqual(try Data(contentsOf: url), original, "\(format)/\(label) changed the file on a refusal")
                }
                XCTAssertEqual(leftovers(url), [], "\(format)/\(label) left a temporary file")
                XCTAssertNotNil(try? MediaProbe.probe(url), "\(format)/\(label) damaged the file")
            }
        }
        XCTAssertEqual(failures, [], "a person who types an ordinary odd value should get an edit, not a refusal")
    }

    /// A link to a file: the edit goes into the file the link points to, and the link stays a link.
    func testSymlinkStaysALinkAndTargetIsEdited() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let target = try copy(Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "real.mp3")
        let link = target.deletingLastPathComponent().appendingPathComponent("link.mp3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try MetadataWriter.commit(MetadataWriter.prepare(url: link, changes: [("title", "Via Link")], cover: .keep))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "the link was replaced by a plain file")
        XCTAssertEqual(MediaDetails.load(target)?.tag("title"), "Via Link")
    }

    /// A writer that died halfway leaves a hidden copy behind; the next edit in that folder clears old ones and never touches a fresh one.
    func testStaleTemporaryFromACrashIsSweptButFreshOneIsKept() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "s.mp3")
        let dir = url.deletingLastPathComponent()
        let stale = dir.appendingPathComponent(".s.reel-edit-deadbeef.mp3")
        let fresh = dir.appendingPathComponent(".s.reel-edit-cafef00d.mp3")
        let other = dir.appendingPathComponent(".other.reel-edit-01234567.mp3")
        for file in [stale, fresh, other] { try Data("x".utf8).write(to: file) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: other.path)
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [("title", "T")], cover: .keep))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "old leftover of this file was not removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a fresh temporary (maybe another writer's) must stay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "another file's leftover is not ours to remove")
    }

    /// A picture that is small on disk but enormous when decoded must be refused without decoding it.
    func testDecompressionBombCoverIsRefusedCheaply() {
        // 1-bit grayscale PNG, 60000 x 60000 (about 3.6 gigapixels), all white: deflates to a few KB.
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            var out = [UInt8](); let n = UInt32(body.count)
            out += [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]
            let td = Array(type.utf8) + body
            out += td
            var crc: UInt32 = 0xFFFFFFFF
            for b in td { crc ^= UInt32(b); for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1 } }
            crc ^= 0xFFFFFFFF
            out += [UInt8(crc >> 24), UInt8((crc >> 16) & 255), UInt8((crc >> 8) & 255), UInt8(crc & 255)]
            return out
        }
        let w: UInt32 = 60_000
        var ihdr = [UInt8]()
        for v in [w, w] { ihdr += [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        ihdr += [1, 0, 0, 0, 0]
        let rowBytes = Int((w + 7) / 8) + 1
        let raw = Data(count: rowBytes * Int(w))
        let deflated = (try? (raw as NSData).compressed(using: .zlib) as Data) ?? Data()
        var zlib = Data([0x78, 0x01]); zlib.append(deflated.count > 0 ? deflated : Data())
        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        png += chunk("IHDR", ihdr) + chunk("IDAT", [UInt8](zlib)) + chunk("IEND", [])
        let started = Date()
        let made = CoverPicture.make(from: Data(png))
        XCTAssertNil(made, "a gigapixel picture must be refused")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "refusing took too long: the picture was decoded first")
    }

    /// A file on a read-only disk image is refused with a sentence, and nothing is written next to it.
    func testReadOnlyDiskImageIsRefusedCleanly() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let work = Fixtures.dir.appendingPathComponent("rodmg-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let source = work.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), to: source.appendingPathComponent("s.mp3"))
        func run(_ args: [String]) -> (Int32, String) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            guard (try? p.run()) != nil else { return (-1, "") }
            let out = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            return (p.terminationStatus, String(decoding: out, as: UTF8.self))
        }
        let image = work.appendingPathComponent("ro.dmg").path
        guard run(["create", "-srcfolder", source.path, "-format", "UDRO", "-fs", "HFS+", "-volname", "ReelRO\(Int.random(in: 100...999))", "-quiet", image]).0 == 0 else { throw reelSkip("hdiutil could not make an image") }
        let mount = work.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard run(["attach", image, "-readonly", "-nobrowse", "-noverify", "-mountpoint", mount.path, "-quiet"]).0 == 0 else { throw reelSkip("the image could not be mounted") }
        defer { _ = run(["detach", mount.path, "-force", "-quiet"]) }
        let file = mount.appendingPathComponent("s.mp3")
        XCTAssertThrowsError(try MetadataWriter.prepare(url: file, changes: [("title", "x")], cover: .keep)) { error in
            XCTAssertTrue((error as? MetadataEditError)?.message.contains("read-only") == true, "\(error)")
        }
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: mount.path)) ?? []).sorted(), ["s.mp3"])
    }
}
