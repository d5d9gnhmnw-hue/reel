import XCTest
@testable import Reel

/// Hunt X6, area 2: the disc parsers (table of contents, track names, Video CD sectors) with hostile and truncated input.
final class BugHuntX6OpticalTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x6-optical-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func disc(files: [String], toc: String? = nil) throws -> URL {
        let d = dir.appendingPathComponent("disc-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        for f in files { FileManager.default.createFile(atPath: d.appendingPathComponent(f).path, contents: Data(count: 4)) }
        let plist = toc ?? "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>Sessions</key><array><dict><key>Leadout Block</key><integer>1000</integer><key>Track Array</key><array><dict><key>Point</key><integer>1</integer><key>Start Block</key><integer>0</integer></dict></array></dict></array></dict></plist>"
        try Data(plist.utf8).write(to: d.appendingPathComponent(".TOC.plist"))
        return d
    }

    /// Whatever the file names, track numbers are unique (they are the rows' identities and the menu's choices) and titles are clean.
    func testTrackNumbersAreUniqueForAnyFileNames() throws {
        let stems = ["1 A", "1 B", "2 A", "2 B", "3 C", "3 D", "02 x", "2 y", "10 z", "10 w", "no number", "another", "999 big", "1000 too big", "7", "7 ", " 7", "٣ arabic", "1\u{202E}evil", "line\nbreak", String(repeating: "L", count: 500)]
        var g = SystemRandomNumberGenerator()
        for round in 0..<60 {
            let names = (0..<Int.random(in: 1...14, using: &g)).map { _ in stems.randomElement(using: &g)! }
            let unique = Array(Set(names)).map { $0 + ".aiff" }
            let url = try disc(files: unique)
            guard let d = AudioCD.detect(url) else { continue }
            let numbers = d.tracks.map(\.number)
            XCTAssertEqual(Set(numbers).count, numbers.count, "round \(round): duplicate track numbers \(numbers) for \(unique.sorted())")
            for t in d.tracks {
                XCTAssertLessThanOrEqual(t.title.count, 120)
                XCTAssertFalse(t.title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "\u{202E}" })
            }
        }
    }

    func testTheTableOfContentsParserNeverTrapsOnHostilePropertyLists() throws {
        func plist(_ body: String) -> String { "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\">\(body)</plist>" }
        let huge = "<integer>9223372036854775807</integer>", negative = "<integer>-9223372036854775808</integer>", real = "<real>1e308</real>", nan = "<real>nan</real>"
        var bodies: [String] = []
        for a in [huge, negative, real, nan, "<integer>0</integer>", "<string>x</string>", "<true/>"] {
            for b in [huge, negative, real, nan, "<integer>75</integer>"] {
                bodies.append("<dict><key>Sessions</key><array><dict><key>Leadout Block</key>\(a)<key>Track Array</key><array><dict><key>Point</key><integer>1</integer><key>Start Block</key>\(b)</dict><dict><key>Point</key><integer>2</integer><key>Start Block</key>\(a)</dict></array></dict></array></dict>")
            }
        }
        bodies.append("<array/>"); bodies.append("<dict><key>Sessions</key><string>no</string></dict>")
        bodies.append("<dict><key>Sessions</key><array>" + String(repeating: "<dict><key>Track Array</key><array><dict><key>Point</key><integer>1</integer></dict></array></dict>", count: 5000) + "</array></dict>")
        bodies.append(String(repeating: "<array>", count: 3000) + String(repeating: "</array>", count: 3000))
        for body in bodies {
            let url = dir.appendingPathComponent("toc-\(UUID().uuidString.prefix(6)).plist")
            try Data(plist(body).utf8).write(to: url)
            if let toc = AudioCD.parseTOC(url) {
                for t in toc.tracks { XCTAssertTrue((1...99).contains(t.number)); if let s = t.seconds { XCTAssertTrue(s.isFinite && s >= 0) } }
            }
        }
        // Truncated and garbage binary data.
        let good = Data(plist("<dict><key>Sessions</key><array><dict><key>Track Array</key><array><dict><key>Point</key><integer>1</integer></dict></array></dict></array></dict>").utf8)
        for cut in stride(from: 0, to: good.count, by: 7) {
            let url = dir.appendingPathComponent("cut-\(cut).plist"); try good.prefix(cut).write(to: url); _ = AudioCD.parseTOC(url)
        }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            var bytes = Data((0..<Int.random(in: 0...3000, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
            if Bool.random(using: &rng) { bytes = Data("bplist00".utf8) + bytes }
            let url = dir.appendingPathComponent("rnd-\(UUID().uuidString.prefix(6)).plist"); try bytes.write(to: url); _ = AudioCD.parseTOC(url)
        }
    }

    func testAnEnormousTableOfContentsFileIsReadOnlyUpToItsLimit() throws {
        let url = dir.appendingPathComponent("big.plist")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        try h.write(contentsOf: Data("<?xml version=\"1.0\"?><plist><dict><key>Sessions</key><array>".utf8))
        let chunk = Data(repeating: 0x20, count: 1 << 20)
        for _ in 0..<40 { try h.write(contentsOf: chunk) }
        try h.close()
        let start = Date()
        XCTAssertNil(AudioCD.parseTOC(url))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testVideoCDSectorParsingOnTruncatedAndHostileFiles() throws {
        var g = SystemRandomNumberGenerator()
        for round in 0..<200 {
            var raw = [UInt8](repeating: 0, count: Int.random(in: 0...(2352 * 6), using: &g))
            for i in raw.indices { raw[i] = UInt8.random(in: 0...255, using: &g) }
            if raw.count >= 12 && Bool.random(using: &g) { for (i, b) in VCDSectors.syncPattern.enumerated() { raw[i] = b } }
            if raw.count >= 12 && Bool.random(using: &g) { raw.replaceSubrange(0..<4, with: [0x52, 0x49, 0x46, 0x46]); raw.replaceSubrange(8..<12, with: [0x43, 0x44, 0x58, 0x41]) }
            let url = dir.appendingPathComponent("AVSEQ\(String(format: "%02d", round % 99 + 1)).DAT")
            try Data(raw).write(to: url)
            _ = VCDSectors.layout(head: Array(raw.prefix(64)), fileSize: Int64(raw.count))
            if let source = VCDSectorSource(url: url, interrupt: IOInterruptToken()) {
                var buf = [UInt8](repeating: 0, count: 5000)
                var total: Int64 = 0
                for _ in 0..<50 { let n = source.read(into: &buf, capacity: buf.count); if n <= 0 { break }; total += Int64(n) }
                XCTAssertLessThanOrEqual(total, source.totalBytes)
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    func testAbsurdNumbersOfTracksAreCapped() throws {
        let names = (1...400).map { "\($0 % 1000) Song \($0).aiff" }
        let url = try disc(files: names)
        let d = try XCTUnwrap(AudioCD.detect(url))
        XCTAssertLessThanOrEqual(d.tracks.count, AudioCD.maxTracks)
        let v = dir.appendingPathComponent("vcd", isDirectory: true).appendingPathComponent("MPEGAV", isDirectory: true)
        try FileManager.default.createDirectory(at: v, withIntermediateDirectories: true)
        for i in 1...300 { FileManager.default.createFile(atPath: v.appendingPathComponent(String(format: "AVSEQ%03d.DAT", i)).path, contents: Data(count: 10)) }
        let vcd = try XCTUnwrap(VideoCD.detect(dir.appendingPathComponent("vcd")))
        XCTAssertLessThanOrEqual(vcd.tracks.count, VideoCD.maxTracks)
    }
}
