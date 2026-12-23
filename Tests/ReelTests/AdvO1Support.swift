import CFFmpeg
import XCTest
@testable import Reel

/// Helpers for the adversarial Edit Details cases. The parsers here are written on their own (not the writer's), so a mistake in the
/// writer's reading of a format cannot hide itself.
class AdvO1Case: XCTestCase {
    var folder: URL!
    var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        folder = Fixtures.dir.appendingPathComponent("adv-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    @discardableResult
    func run(_ tool: String, _ args: [String], in directory: URL? = nil) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = directory ?? folder
        let out = Pipe(), errors = folder.appendingPathComponent("errors-\(UUID().uuidString.prefix(6)).txt")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        p.standardOutput = out; p.standardError = try FileHandle(forWritingTo: errors)
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let message = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: errors)
        if p.terminationStatus != 0 { throw NSError(domain: "tool", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(tool) \(args.joined(separator: " ")): \(message)"]) }
        return data
    }

    func ffmpeg(_ args: [String], to name: String) throws -> URL {
        try run(Fixtures.ffmpeg, ["-nostdin", "-v", "error", "-y"] + args + [name])
        return folder.appendingPathComponent(name)
    }

    let picture = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=6"]
    let tone = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6"]
    var h264: [String] { picture + tone + ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac"] }

    enum Outcome: CustomStringConvertible {
        case saved, asks([String]), refused(String)
        var description: String {
            switch self { case .saved: "saved"; case .asks(let what): "asks about \(what)"; case .refused(let why): "refused: \(why)" }
        }
        var isSaved: Bool { if case .saved = self { true } else { false } }
    }

    /// What a person sees: saved, a question, or a refusal. A question is answered with "Save Anyway" only when `anyway`.
    func edit(_ url: URL, _ changes: [(key: String, value: String)] = [], cover: MetadataEdits.Cover = .keep, chapters: [ChapterEdit]? = nil, anyway: Bool = false) -> Outcome {
        do {
            let prepared = try MetadataWriter.prepare(url: url, changes: changes, cover: cover, chapters: chapters)
            if !prepared.droppedTags.isEmpty, !anyway { MetadataWriter.discard(prepared); return .asks(prepared.droppedTags) }
            try MetadataWriter.commit(prepared)
            return prepared.droppedTags.isEmpty ? .saved : .asks(prepared.droppedTags)
        } catch { return .refused(error.localizedDescription) }
    }

    func leftovers() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.contains("reel-edit") } }

    /// Every packet of every stream (time, size, content hash), from ffprobe.
    func packets(_ url: URL) throws -> [String] {
        let probe = Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe")
        return String(decoding: try run(probe, ["-v", "error", "-of", "compact", "-show_entries", "packet=stream_index,pts,dts,duration,size,flags,data_hash", "-show_data_hash", "md5", url.path]), as: UTF8.self)
            .split(separator: "\n").map(String.init)
    }

    // MARK: EBML

    struct Node { var id: UInt64; var at: Int; var body: Range<Int>; var end: Int { body.upperBound } }

    static let masters: Set<UInt64> = [0x1853_8067]

    static func ebml(_ d: [UInt8], _ range: Range<Int>) -> [Node] {
        var out: [Node] = [], at = range.lowerBound
        while at < range.upperBound {
            guard d[at] != 0 else { break }
            let iw = d[at].leadingZeroBitCount + 1
            guard at + iw < range.upperBound else { break }
            var id: UInt64 = 0; for i in 0..<iw { id = id << 8 | UInt64(d[at + i]) }
            let s = at + iw
            guard d[s] != 0 else { break }
            let sw = d[s].leadingZeroBitCount + 1
            guard s + sw <= range.upperBound else { break }
            var size = UInt64(d[s]) & ((1 << UInt64(8 - sw)) - 1); for i in 1..<max(sw, 1) { size = size << 8 | UInt64(d[s + i]) }
            let unknown = size == (UInt64(1) << UInt64(7 * sw)) - 1
            let start = s + sw
            let end = unknown ? range.upperBound : min(range.upperBound, start + Int(size))
            out.append(Node(id: id, at: at, body: start..<end))
            at = end
        }
        return out
    }

    struct MKV {
        var data: [UInt8]
        var segment: Node
        var parts: [Node]
        init(_ url: URL) throws {
            data = [UInt8](try Data(contentsOf: url))
            segment = AdvO1Case.ebml(data, 0..<data.count).first { $0.id == 0x1853_8067 }!
            parts = AdvO1Case.ebml(data, segment.body)
        }
        func all(_ id: UInt64) -> [Node] { parts.filter { $0.id == id } }
        func bytes(_ n: Node) -> [UInt8] { Array(data[n.body]) }
        func number(_ n: Node) -> UInt64 { data[n.body].reduce(0) { $0 << 8 | UInt64($1) } }
        func text(_ n: Node) -> String { String(decoding: data[n.body].prefix { $0 != 0 }, as: UTF8.self) }
        func kids(_ n: Node) -> [Node] { AdvO1Case.ebml(data, n.body) }

        /// Cue positions that do not name the start of a cluster, out of all.
        func wrongCues() -> (wrong: Int, all: Int) {
            var wrong = 0, count = 0
            for cues in all(0x1C53_BB6B) { for point in kids(cues) where point.id == 0xBB { for track in kids(point) where track.id == 0xB7 { for f in kids(track) where f.id == 0xF1 {
                count += 1
                let at = segment.body.lowerBound + Int(number(f))
                if at + 4 > data.count || Array(data[at..<at + 4]) != [0x1F, 0x43, 0xB6, 0x75] { wrong += 1 }
            } } } }
            return (wrong, count)
        }
        /// Seek index entries that do not point to an element of the named kind.
        func wrongSeeks() -> [String] {
            var out: [String] = []
            for head in all(0x114D_9B74) { for seek in kids(head) where seek.id == 0x4DBB {
                var id: [UInt8] = [], position = 0
                for f in kids(seek) { if f.id == 0x53AB { id = bytes(f) } else if f.id == 0x53AC { position = Int(number(f)) } }
                let at = segment.body.lowerBound + position
                if at + id.count > data.count || Array(data[at..<at + id.count]) != id { out.append(id.map { String(format: "%02X", $0) }.joined()) }
            } }
            return out
        }
        /// Tags as (type value, uid list, name, value).
        func tagList() -> [String] {
            var out: [String] = []
            for tags in all(0x1254_C367) { for tag in kids(tags) where tag.id == 0x7373 {
                var target = "", rows: [String] = []
                for f in kids(tag) {
                    if f.id == 0x63C0 { target = kids(f).map { String(format: "%X=", $0.id) + ($0.id == 0x63CA ? text($0) : "\(number($0))") }.joined(separator: ",") }
                    if f.id == 0x67C8 {
                        var name = "", value = "", language = ""
                        for g in kids(f) { if g.id == 0x45A3 { name = text(g) } else if g.id == 0x4487 { value = text(g) } else if g.id == 0x447A { language = text(g) } }
                        rows.append("\(name)\(language.isEmpty ? "" : "[\(language)]")=\(value)")
                    }
                }
                out += rows.map { "{\(target)} \($0)" }
            } }
            return out
        }
    }

    /// One EBML element with an eight-byte size, so sizes are easy to grow.
    static func el(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
        var size: [UInt8] = []; for i in (0..<8).reversed() { size.append(UInt8((body.count >> (8 * i)) & 255)) }
        size[0] = 1
        return id + size + body
    }
    static func text(_ s: String) -> [UInt8] { [UInt8](s.utf8) }
    static func num(_ v: Int, _ n: Int = 1) -> [UInt8] { (0..<n).reversed().map { UInt8((v >> (8 * $0)) & 255) } }
    static func tag(_ targets: [UInt8], _ entries: [(String, String)]) -> [UInt8] {
        el([0x73, 0x73], el([0x63, 0xC0], targets) + entries.flatMap { el([0x67, 0xC8], el([0x45, 0xA3], text($0.0)) + el([0x44, 0x87], text($0.1))) })
    }

    /// Appends level-1 elements at the end of the segment and corrects its size (known sizes only).
    func append(_ element: [UInt8], to url: URL) throws {
        var file = try MKV(url)
        let sizeAt = file.segment.at + 4
        XCTAssertEqual(file.data[sizeAt], 1, "an eight-byte segment size is expected")
        file.data.insert(contentsOf: element, at: file.segment.body.upperBound)
        let size = file.segment.body.count + element.count
        for i in 1..<8 { file.data[sizeAt + i] = UInt8((size >> ((7 - i) * 8)) & 255) }
        try Data(file.data).write(to: url)
    }

    /// Appends a level-1 element and names it in the seek index (in the filler ffmpeg leaves behind the index), as mkvmerge and mkvpropedit do.
    func appendNamed(_ id: [UInt8], _ body: [UInt8], to url: URL) throws {
        try append(Self.el(id, body), to: url)
        var file = try MKV(url)
        let seek = try XCTUnwrap(file.parts.first { $0.id == 0x114D_9B74 }), filler = file.parts[1], new = try XCTUnwrap(file.parts.last)
        XCTAssertEqual(filler.id, 0xEC)
        var kids = Array(file.data[seek.body]), room = filler.end - seek.at
        if let crc = file.kids(seek).first, crc.id == 0xBF { kids.removeFirst(crc.end - crc.at) }
        let position = new.at - file.segment.body.lowerBound
        let entry: [UInt8] = [0x4D, 0xBB, 0x8E, 0x53, 0xAB, 0x84] + id + [0x53, 0xAC, 0x84] + Self.num(position, 4)
        let head: [UInt8] = [0x11, 0x4D, 0x9B, 0x74, 0x40, UInt8((kids + entry).count)] + kids + entry
        room -= head.count
        XCTAssertGreaterThan(room, 10)
        file.data.replaceSubrange(seek.at..<filler.end, with: head + [0xEC, 0x40, UInt8(room - 3)] + [UInt8](repeating: 0, count: room - 3))
        try Data(file.data).write(to: url)
        XCTAssertEqual(try MKV(url).wrongSeeks(), [], "the test file itself")
    }

    // MARK: ID3

    static func synch(_ v: Int) -> [UInt8] { [UInt8((v >> 21) & 127), UInt8((v >> 14) & 127), UInt8((v >> 7) & 127), UInt8(v & 127)] }
    static func frame(_ id: String, _ body: [UInt8], synchsafe: Bool = false, flags: [UInt8] = [0, 0]) -> [UInt8] { text(id) + (synchsafe ? synch(body.count) : num(body.count, 4)) + flags + body }
    static func id3(_ version: UInt8, flags: UInt8 = 0, _ body: [UInt8]) -> [UInt8] { text("ID3") + [version, 0, flags] + synch(body.count) + body }

    /// The sound of an MP3 without any tag.
    func plainMP3(_ name: String = "plain.mp3", _ extra: [String] = []) throws -> [UInt8] {
        let url = try ffmpeg(tone + ["-c:a", "libmp3lame"] + extra + ["-id3v2_version", "0", "-write_id3v1", "0", "-map_metadata", "-1", "-fflags", "+bitexact"], to: name)
        return [UInt8](try Data(contentsOf: url))
    }

    func write(_ bytes: [UInt8], _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func contains(_ url: URL, _ bytes: [UInt8]) throws -> Bool { try Data(contentsOf: url).range(of: Data(bytes)) != nil }
}
