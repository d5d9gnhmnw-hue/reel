import XCTest
import zlib
@testable import Reel

/// MKV files with their parts in every order a muxer may choose, checked with a reader of its own.
final class HuntO1RandomMatroskaTests: AdvO1Case {
    struct Rng { var s: UInt64; mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(max(n, 1))) }; mutating func yes(_ percent: Int) -> Bool { next(100) < percent } }

    static let seekID = 0x114D_9B74 as UInt64, clusterID = 0x1F43_B675 as UInt64, cuesID = 0x1C53_BB6B as UInt64, infoID = 0x1549_A966 as UInt64, tracksID = 0x1654_AE6B as UInt64
    static let chaptersID = 0x1043_A770 as UInt64, attachID = 0x1941_A469 as UInt64, tagsID = 0x1254_C367 as UInt64

    static func idb(_ id: UInt64) -> [UInt8] { var out: [UInt8] = []; var v = id; while v > 0 { out.insert(UInt8(v & 255), at: 0); v >>= 8 }; return out }
    /// Shortest size field.
    static func small(_ id: UInt64, _ body: [UInt8]) -> [UInt8] {
        var w = 1; while body.count >= (1 << (7 * w)) - 1 { w += 1 }
        var size: [UInt8] = []; for i in (0..<w).reversed() { size.append(UInt8((body.count >> (8 * i)) & 255)) }
        size[0] |= UInt8(1 << (8 - w))
        return idb(id) + size + body
    }
    static func minimal(_ v: Int) -> [UInt8] { var n = 1; while n < 8, v >> (8 * n) > 0 { n += 1 }; return num(v, n) }
    static func crc(_ body: [UInt8]) -> [UInt8] { let v = UInt32(crc32(0, body, uInt(body.count))); return [0xBF, 0x84] + (0..<4).map { UInt8((v >> (8 * $0)) & 255) } }

    struct Piece { var id: UInt64; var body: [UInt8]; var cluster = -1; var crc = false }

    struct Made { var bytes: [UInt8]; var clusterStarts: [Int] }

    /// Lays the pieces out; cue and seek positions are found by repeating until they settle.
    static func assemble(_ ebmlHead: [UInt8], _ pieces: [Piece], cues: [(time: [UInt8], track: [UInt8], cluster: Int, relative: [UInt8])], clusterPosition: Bool, clusterCRC: Bool,
                         sizeMode: Int, seekNames: [UInt64], secondNames: [UInt64], secondClusters: Bool, seekWide: Bool) -> Made {
        var starts = [Int](repeating: 0, count: pieces.count)
        var out: [[UInt8]] = []
        for _ in 0..<12 {
            out = []
            var next: [Int] = [], at = 0
            var seekCount = 0
            func pos(_ i: Int) -> Int { starts[i] }
            for piece in pieces {
                var body = piece.body
                if piece.id == seekID {
                    seekCount += 1
                    var names: [(UInt64, Int)] = []
                    for (j, p) in pieces.enumerated() where (seekCount == 1 ? seekNames : secondNames).contains(p.id) || (seekCount == 1 && p.id == seekID && j > 0 && pieces[j].id == seekID && pieces.firstIndex { $0.id == seekID } != j) { names.append((p.id, j)) }
                    if seekCount == 2, secondClusters { for (j, p) in pieces.enumerated() where p.id == clusterID { names.append((p.id, j)) } }
                    body = names.flatMap { small(0x4DBB, small(0x53AB, idb($0.0)) + small(0x53AC, seekWide ? num(pos($0.1), 8) : minimal(pos($0.1)))) }
                } else if piece.id == cuesID {
                    body = cues.flatMap { c in
                        let index = pieces.firstIndex { $0.cluster == c.cluster }!
                        return small(0xBB, small(0xB3, c.time) + small(0xB7, small(0xF7, c.track) + small(0xF1, minimal(pos(index))) + (c.relative.isEmpty ? [] : small(0xF0, c.relative))))
                    }
                } else if piece.id == clusterID, clusterPosition {
                    // after the timestamp
                    let kids = AdvO1Case.ebml(body, 0..<body.count), first = kids[0]
                    body = Array(body[..<first.end]) + small(0xA7, num(at, 5)) + Array(body[first.end...])
                }
                if piece.crc || (piece.id == clusterID && clusterCRC) { body = crc(body) + body }
                let whole = small(piece.id, body)
                next.append(at); at += whole.count
                out.append(whole)
            }
            let same = next == starts
            starts = next
            if same { break }
        }
        let body = out.flatMap { $0 }
        var size: [UInt8]
        switch sizeMode {
        case 0: size = [0x01] + num(body.count, 7)
        case 1: var w = 1; while body.count >= (1 << (7 * w)) - 1 { w += 1 }; size = num(body.count, w); size[0] |= UInt8(1 << (8 - w))
        default: size = [0x01] + [UInt8](repeating: 0xFF, count: 7)
        }
        return Made(bytes: ebmlHead + [0x18, 0x53, 0x80, 0x67] + size + body, clusterStarts: [])
    }

    /// What a file says, without positions.
    struct Facts {
        var clusters: [[UInt8]] = []           // children without Position and CRC
        var cues: [String] = []                // time/track/relative → cluster number
        var seeks: [UInt64: Int] = [:]
        var problems: [String] = []
        var tracks: [[UInt8]] = [], info: [[UInt8]] = [], chapters: [[UInt8]] = [], files: [[UInt8]] = [], tags: [String: Int] = [:], unknown: [[UInt8]] = []
        var count: [UInt64: Int] = [:]
    }

    static func facts(_ url: URL, unknownIDs: Set<UInt64>) throws -> Facts {
        let f = try MKV(url)
        var out = Facts()
        let origin = f.segment.body.lowerBound
        if f.parts.last.map({ $0.end }) != f.data.count { out.problems.append("the parts end at \(f.parts.last?.end ?? 0) of \(f.data.count)") }
        if f.segment.end != f.data.count { out.problems.append("segment ends at \(f.segment.end) of \(f.data.count)") }
        var number: [Int: Int] = [:], ids: [Int: UInt64] = [:]
        for p in f.parts { ids[p.at - origin] = p.id; out.count[p.id, default: 0] += 1 }
        for (i, c) in f.all(clusterID).enumerated() { number[c.at - origin] = i }
        func checkCRC(_ p: Node, _ name: String) {
            guard let first = f.kids(p).first, first.id == 0xBF else { return }
            let rest = Array(f.data[first.end..<p.end])
            if crc(rest) != Array(f.data[first.at..<first.end]) { out.problems.append("checksum of \(name) at \(p.at) is wrong") }
        }
        for p in f.parts where p.id != 0xEC && p.id != 0xBF && !unknownIDs.contains(p.id) { checkCRC(p, String(p.id, radix: 16)) }
        func rest(_ p: Node, without: Set<UInt64>) -> [UInt8] { f.kids(p).filter { !without.contains($0.id) }.flatMap { Array(f.data[$0.at..<$0.end]) } }
        for p in f.parts {
            switch p.id {
            case clusterID:
                out.clusters.append(rest(p, without: [0xA7, 0xBF]))
                if let q = f.kids(p).first(where: { $0.id == 0xA7 }), Int(f.number(q)) != p.at - origin { out.problems.append("cluster position \(f.number(q)) at \(p.at - origin)") }
            case tracksID: out.tracks.append(Array(f.data[p.body]))
            case infoID: out.info.append(rest(p, without: [0x7BA9, 0xBF, 0xEC]))
            case chaptersID: out.chapters.append(rest(p, without: [0xBF, 0xEC]))
            case attachID: for a in f.kids(p) where a.id == 0x61A7 { out.files.append(Array(f.data[a.at..<a.end])) }
            case cuesID:
                for point in f.kids(p) where point.id == 0xBB {
                    let time = f.kids(point).first { $0.id == 0xB3 }.map { f.number($0) } ?? 0
                    for t in f.kids(point) where t.id == 0xB7 {
                        var track = "", relative = "", target = -1
                        for g in f.kids(t) { if g.id == 0xF7 { track = "\(f.number(g))" } else if g.id == 0xF0 { relative = "\(f.number(g))" } else if g.id == 0xF1 { target = number[Int(f.number(g))] ?? -1 } }
                        if target < 0 { out.problems.append("cue \(time) points nowhere") }
                        out.cues.append("\(time)/\(track)/\(relative)->\(target)")
                    }
                }
            case seekID:
                for seek in f.kids(p) where seek.id == 0x4DBB {
                    var id: UInt64 = 0, position = -1
                    for g in f.kids(seek) { if g.id == 0x53AB { id = f.number(g) } else if g.id == 0x53AC { position = Int(f.number(g)) } }
                    if ids[position] != id { out.problems.append("seek entry \(String(id, radix: 16)) points to \(position) (\(ids[position].map { String($0, radix: 16) } ?? "nothing"))") }
                    out.seeks[id, default: 0] += 1
                }
            case 0xEC, 0xBF: break
            case tagsID: break
            default: out.unknown.append(Array(f.data[p.at..<p.end]))
            }
        }
        for row in f.tagList() { out.tags[row, default: 0] += 1 }
        return out
    }

    func testPartsInEveryOrder() throws {
        let font = try write([UInt8](repeating: 9, count: 700), "font.ttf"), note = try write(Self.text("read me"), "note.txt")
        let jpg = try ffmpeg(["-f", "lavfi", "-i", "color=red:size=64x64", "-frames:v", "1"], to: "cover.jpg"), back = try ffmpeg(["-f", "lavfi", "-i", "color=green:size=64x64", "-frames:v", "1"], to: "back.jpg")
        let blue = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=blue:size=64x64", "-frames:v", "1"], to: "new.png"))
        _ = try write(Self.text(";FFMETADATA1\ntitle=Old\nartist=Someone\ncomment=Remark\nMOOD=calm\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=1000\nEND=2000\ntitle=Two\n"), "meta.txt")
        func att(_ u: URL, _ mime: String, _ i: Int) -> [String] { ["-attach", u.path, "-metadata:s:t:\(i)", "mimetype=\(mime)"] }
        let base = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2", "-i", "meta.txt", "-map", "0", "-map", "1", "-map_metadata", "2", "-map_chapters", "2",
                               "-c:v", "libx264", "-preset", "ultrafast", "-g", "3", "-pix_fmt", "yuv420p", "-c:a", "aac", "-cluster_time_limit", "250"]
                              + att(font, "font/ttf", 0) + att(note, "text/plain", 1) + att(jpg, "image/jpeg", 2) + att(back, "image/jpeg", 3), to: "base.mkv")
        let file = try MKV(base)
        let head = Array(file.data[..<file.segment.at])
        var clusterNumber: [Int: Int] = [:]
        for (i, c) in file.all(Self.clusterID).enumerated() { clusterNumber[c.at - file.segment.body.lowerBound] = i }
        var cues: [(time: [UInt8], track: [UInt8], cluster: Int, relative: [UInt8])] = []
        for point in file.kids(file.all(Self.cuesID)[0]) where point.id == 0xBB {
            let time = file.bytes(file.kids(point).first { $0.id == 0xB3 }!)
            for t in file.kids(point) where t.id == 0xB7 {
                let g = file.kids(t)
                cues.append((time, file.bytes(g.first { $0.id == 0xF7 }!), clusterNumber[Int(file.number(g.first { $0.id == 0xF1 }!))]!, []))
            }
        }
        print("O1 base: \(file.all(Self.clusterID).count) clusters, \(cues.count) cues")
        func strip(_ n: Node) -> [UInt8] { file.kids(n).filter { $0.id != 0xBF }.flatMap { Array(file.data[$0.at..<$0.end]) } }
        let info = strip(file.all(Self.infoID)[0]), tracks = strip(file.all(Self.tracksID)[0]), chapters = strip(file.all(Self.chaptersID)[0]), attachments = strip(file.all(Self.attachID)[0]), tags = strip(file.all(Self.tagsID)[0])
        let clusters = file.all(Self.clusterID).map { strip($0) }
        let rounds = Int(ProcessInfo.processInfo.environment["RC_ROUNDS"] ?? "") ?? 400
        var reasons: [String: Int] = [:]
        var bad = 0
        for round in 0..<rounds {
            var r = Rng(s: UInt64(round) &* 7919 &+ 13)
            for _ in 0..<5 { _ = r.next(3) }
            let unknown = [0x4DAA, 0x1F43_B600, 0x81] as [UInt64]
            var headParts: [Piece] = [], tailParts: [Piece] = []
            func master(_ id: UInt64, _ body: [UInt8]) -> Piece { Piece(id: id, body: body, crc: r.yes(35)) }
            headParts.append(master(Self.infoID, info)); headParts.append(master(Self.tracksID, tracks))
            for (id, body) in [(Self.chaptersID, chapters), (Self.attachID, attachments), (Self.tagsID, tags), (Self.cuesID, [])] as [(UInt64, [UInt8])] {
                if r.yes(8) { continue }
                let piece = master(id, body)
                if r.yes(50) { headParts.append(piece) } else { tailParts.append(piece) }
            }
            if r.yes(20) { (r.yes(50)) ? headParts.append(master(Self.tagsID, Self.tag([], [("SECOND", "set \(round)"), ("LONG", String(repeating: "z", count: r.next(400)))]))) : tailParts.append(master(Self.tagsID, Self.tag([], [("SECOND", "set \(round)")]))) }
            for id in unknown where r.yes(20) { let p = Piece(id: id, body: (0..<r.next(60)).map { _ in UInt8(r.next(256)) }); r.yes(50) ? headParts.append(p) : tailParts.append(p) }
            func shuffle(_ a: inout [Piece]) { for i in a.indices.reversed() { a.swapAt(i, r.next(i + 1)) } }
            shuffle(&headParts); shuffle(&tailParts)
            func voids(_ a: [Piece]) -> [Piece] { a.flatMap { p in r.yes(25) ? [p, Piece(id: 0xEC, body: [UInt8](repeating: 0, count: [0, 1, 7, 8, 40, 600, 5000][r.next(7)]))] : [p] } }
            headParts = voids(headParts); tailParts = voids(tailParts)
            let hasSeek = r.yes(85), second = r.yes(35)
            if hasSeek { headParts.insert(Piece(id: Self.seekID, body: [], crc: r.yes(35)), at: r.yes(80) ? 0 : min(1, headParts.count)) }
            if hasSeek, second { tailParts.insert(Piece(id: Self.seekID, body: [], crc: r.yes(35)), at: r.next(tailParts.count + 1)) }
            var clusterParts = clusters.enumerated().map { Piece(id: Self.clusterID, body: $0.element, cluster: $0.offset) }
            // Sometimes a part sits between the clusters.
            if r.yes(20), let moved = tailParts.popLast() { clusterParts.insert(moved, at: 1 + r.next(clusterParts.count - 1)) }
            let pieces = headParts + clusterParts + tailParts
            let all: [UInt64] = [Self.infoID, Self.tracksID, Self.chaptersID, Self.attachID, Self.tagsID, Self.cuesID]
            let inHead = hasSeek ? all.filter { _ in r.yes(90) } : []
            let made = Self.assemble(head, pieces, cues: cues, clusterPosition: r.yes(40), clusterCRC: r.yes(30), sizeMode: r.next(5) == 0 ? 2 : r.next(2),
                                     seekNames: inHead, secondNames: second ? all.filter { _ in r.yes(40) } : [], secondClusters: r.yes(60), seekWide: r.yes(50))
            let url = try write(made.bytes, "r.mkv")
            let ids = Set(unknown)
            let before = try Self.facts(url, unknownIDs: ids)
            XCTAssertEqual(before.problems, [], "round \(round): the test file itself")
            let order = pieces.map { $0.cluster >= 0 ? "C" : String($0.id, radix: 16) }.joined(separator: " ")

            var changes: [(key: String, value: String)] = []
            var cover = MetadataEdits.Cover.keep, chapterEdit: [ChapterEdit]?
            func value() -> String { String(repeating: "né", count: [0, 1, 10, 60, 300, 4000][r.next(6)]) }
            switch r.next(8) {
            case 0, 1, 2: changes = [("title", value())]
            case 3: changes = [("artist", value()), ("comment", value())]
            case 4: changes = [("title", value()), ("track", "7"), ("date", "1999")]
            case 5: cover = .replace(blue)
            case 6: cover = .remove
            default: chapterEdit = r.yes(30) ? [] : (0..<(1 + r.next(30))).map { ChapterEdit(start: Double($0) * 0.06, title: "Chapter \($0) \(value().prefix(20))") }
            }
            let what = "round \(round) \(changes.map { "\($0.key)=\($0.value.count)" }) cover \(cover == .keep ? "keep" : cover == .remove ? "remove" : "new") chapters \(chapterEdit.map { "\($0.count)" } ?? "keep") order \(order)"
            let outcome = edit(url, changes, cover: cover, chapters: chapterEdit, anyway: true)
            switch outcome {
            case .refused(let why):
                reasons["refused: " + why, default: 0] += 1
                if try [UInt8](Data(contentsOf: url)) != made.bytes { XCTFail("\(what): refused but changed"); bad += 1 }
                if !why.contains("cover") { print("O1 \(what): \(why)") }
                continue
            case .asks(let losses): reasons["asked: \(losses)", default: 0] += 1
            case .saved: reasons["saved", default: 0] += 1
            }
            let after = try Self.facts(url, unknownIDs: ids)
            var wrong = after.problems
            if after.clusters != before.clusters { wrong.append("clusters differ") }
            if after.cues != before.cues { wrong.append("cues differ") }
            if after.tracks != before.tracks { wrong.append("tracks differ") }
            if after.unknown.sorted(by: { $0.lexicographicallyPrecedes($1) }) != before.unknown.sorted(by: { $0.lexicographicallyPrecedes($1) }) { wrong.append("unknown parts differ") }
            if after.info != before.info { wrong.append("info differs") }
            if chapterEdit == nil, after.chapters != before.chapters { wrong.append("chapters differ") }
            if cover == .keep, after.files != before.files { wrong.append("attachments differ") }
            for f in before.files where f.count < 1000 && !after.files.contains(f) && !(cover != .keep && (Data(f).range(of: Data("image/".utf8)) != nil)) { wrong.append("an attachment is gone") }
            let touched: [String: [String]] = ["title": ["TITLE"], "artist": ["ARTIST"], "comment": ["COMMENT"], "track": ["PART_NUMBER", "TRACK"], "date": ["DATE", "YEAR"]]
            let gone = Set(changes.flatMap { touched[$0.key] ?? [] })
            for (row, n) in before.tags where after.tags[row, default: 0] != n {
                let name = row.split(separator: " ", maxSplits: 1).last.map { String($0.prefix { $0 != "=" }) } ?? ""
                if !(row.hasPrefix("{}") && gone.contains(name.uppercased())) { wrong.append("tag \(row.prefix(60)) \(n) -> \(after.tags[row, default: 0])") }
            }
            for (id, n) in before.seeks where id != Self.clusterID && after.count[id, default: 0] > 0 && after.seeks[id, default: 0] < 1 { wrong.append("\(String(id, radix: 16)) is no longer in the index (\(n))") }
            if !wrong.isEmpty { bad += 1; XCTFail("\(what): \(wrong.prefix(6))") }
            if leftovers() != [] { XCTFail("left behind") }
        }
        for (k, v) in reasons.sorted(by: { $0.value > $1.value }) { print("O1 \(v) x \(k)") }
        print("O1 rounds \(rounds), bad \(bad)")
    }
}
