import XCTest
@testable import Reel

final class HuntO1RandomTagTests: AdvO1Case {
    typealias Rng = HuntO1RandomMatroskaTests.Rng

    // MARK: MP3

    struct Tag { var frames: [(id: String, flags: [UInt8], body: [UInt8])]; var end: Int }
    /// `plain`: sizes as plain numbers.
    static func readTag(_ d: [UInt8], plain: Bool) -> Tag? {
        guard d.count > 10, Array(d[0..<3]) == text("ID3") else { return nil }
        func s(_ a: Int) -> Int { Int(d[a]) << 21 | Int(d[a + 1]) << 14 | Int(d[a + 2]) << 7 | Int(d[a + 3]) }
        func b(_ a: Int) -> Int { Int(d[a]) << 24 | Int(d[a + 1]) << 16 | Int(d[a + 2]) << 8 | Int(d[a + 3]) }
        let end = 10 + s(6); var at = 10; var out: [(id: String, flags: [UInt8], body: [UInt8])] = []
        if d[5] & 0x40 != 0 { at += d[3] == 4 ? s(10) : b(10) + 4 }
        while at + 10 <= end, d[at] != 0 {
            let n = plain ? b(at + 4) : s(at + 4)
            guard at + 10 + n <= end else { return nil }
            out.append((String(decoding: d[at..<at + 4], as: UTF8.self), Array(d[at + 8..<at + 10]), Array(d[at + 10..<at + 10 + n]))); at += 10 + n
        }
        return Tag(frames: out, end: end)
    }

    func testMP3TagsOfEveryKind() throws {
        let sound = try plainMP3()
        var reasons: [String: Int] = [:], bad = 0
        let picture = [UInt8](try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=red:size=48x48", "-frames:v", "1"], to: "p.png")))
        for round in 0..<600 {
            var r = Rng(s: UInt64(round) &* 104729 &+ 5); for _ in 0..<5 { _ = r.next(3) }
            let version = r.yes(50) ? 3 : 4, plain = version == 3 || r.yes(35), extended = r.yes(15)
            func bytes(_ n: Int) -> [UInt8] { let kind = r.next(3); return (0..<n).map { _ in kind == 0 ? 0 : UInt8(r.next(256)) } }
            var frames: [[UInt8]] = []
            var expected: [(id: String, flags: [UInt8], body: [UInt8])] = []
            func add(_ id: String, _ body: [UInt8], _ flags: [UInt8] = [0, 0]) { frames.append(Self.frame(id, body, synchsafe: !plain, flags: flags)); expected.append((id, flags, body)) }
            for _ in 0..<(1 + r.next(8)) {
                switch r.next(12) {
                case 0: add("TIT2", [3] + Self.text("Old \(round)"))
                case 1: add("TPE1", [0] + Self.text(String(repeating: "a", count: r.next(400))) + [UInt8](repeating: 0, count: r.next(3)))
                case 2: add("PRIV", Self.text("owner") + [0] + bytes([0, 20, 127, 128, 129, 300, 5000, 20000][r.next(8)]))
                case 3: add("POPM", Self.text("me@example.invalid") + [0, 200, 0, 0, 0, 7])
                case 4: add("MCDI", bytes(804))
                case 5: add("COMM", [0] + Self.text("eng") + Self.text("iTunNORM") + [0] + Self.text(" 00000A 00000B"))
                case 6: add("COMM", [0] + Self.text("eng") + [0] + Self.text("A remark"))
                case 7: add("GEOB", [0] + Self.text("application/x") + [0] + Self.text("f") + [0] + Self.text("d") + [0] + bytes(r.next(700)))
                case 8: add("TXXX", [3] + Self.text("MOOD") + [0] + Self.text("calm"), version == 4 ? [0, 0] : [0x40, 0])
                case 9: add("UFID", Self.text("http://x") + [0] + bytes(16))
                case 10: add("APIC", [0] + Self.text("image/png") + [0, [3, 4, 0][r.next(3)], 0] + picture)
                default: add("USLT", [0] + Self.text("eng") + [0] + Self.text(String(repeating: "la ", count: r.next(600))))
                }
            }
            var body = extended ? (version == 4 ? Self.synch(6) + [1, 0] : Self.num(6, 4) + [0, 0, 0, 0, 0, 0]) : []
            body += frames.flatMap { $0 } + [UInt8](repeating: 0, count: [0, 1, 9, 10, 11, 100, 2000][r.next(7)])
            var tail: [UInt8] = []
            if r.yes(30) { tail = Self.text("TAG") + Self.text("Old title in the block at the end").prefix(30) + [UInt8](repeating: 0, count: 95) ; tail = Array(tail.prefix(128)) + [UInt8](repeating: 0, count: max(0, 128 - tail.count)) }
            let whole = Self.id3(UInt8(version), flags: extended ? 0x40 : 0, body) + sound + tail
            let url = try write(whole, "t.mp3")
            let edits: [(key: String, value: String)] = [[("title", "New")], [("title", String(repeating: "N", count: 3000))], [("comment", "Mine")], [("artist", "")], [("date", "1999"), ("track", "3/9")]][r.next(5)]
            let outcome = edit(url, edits, anyway: true)
            let now = [UInt8](try Data(contentsOf: url))
            if case .refused(let why) = outcome {
                reasons["refused v\(version) plain \(plain) ext \(extended): \(why)", default: 0] += 1
                if now != whole { bad += 1; XCTFail("round \(round): refused but changed") }
                continue
            }
            reasons["\(outcome.isSaved ? "saved" : "asked")", default: 0] += 1
            guard let tag = Self.readTag(now, plain: version == 3) else { bad += 1; XCTFail("round \(round): the new tag cannot be read"); continue }
            let ids: [String: [String]] = ["title": ["TIT2"], "comment": ["COMM"], "artist": ["TPE1"], "date": ["TYER", "TDRC"], "track": ["TRCK"]]
            let touched = Set(edits.flatMap { ids[$0.key]! })
            func kept(_ l: [(id: String, flags: [UInt8], body: [UInt8])]) -> [String] { l.filter { !touched.contains($0.id) || ($0.id == "COMM" && $0.body.count > 8 && $0.body[4] != 0 && Array($0.body[4..<8]) != [0xFF, 0xFE, 0, 0]) }.map { "\($0.id) \($0.flags) \(Data($0.body).base64EncodedString())" } }
            // Plain sizes that also read the standard way to the end: the last frame may give its closing zeros to the padding.
            var wanted = expected
            if let last = wanted.indices.last, let new = tag.frames.last(where: { $0.id == wanted[last].id }), wanted[last].body.starts(with: new.body),
               wanted[last].body.dropFirst(new.body.count).allSatisfy({ $0 == 0 }) { wanted[last].body = new.body }
            if kept(tag.frames) != kept(wanted) { bad += 1; XCTFail("round \(round) v\(version) plain \(plain): frames \(expected.map { "\($0.id) \($0.body.count)" }) became \(tag.frames.map { "\($0.id) \($0.body.count)" })") }
            if Array(now[tag.end..<tag.end + sound.count]) != sound { bad += 1; XCTFail("round \(round): the sound moved wrongly") }
        }
        for (k, v) in reasons.sorted(by: { $0.value > $1.value }) { print("O1 mp3 \(v) x \(k)") }
        print("O1 mp3 bad \(bad)")
    }

    /// Only the old block, and the old block with an APE tag in front of it.
    func testOldBlockAlone() throws {
        let sound = try plainMP3()
        func pad(_ s: String, _ n: Int) -> [UInt8] { Array((Self.text(s) + [UInt8](repeating: 0, count: n)).prefix(n)) }
        for genre in [17, 255, 0, 200] as [UInt8] {
            let block = Self.text("TAG") + pad("Old", 30) + pad("Artist", 30) + pad("Album", 30) + pad("1987", 4) + pad("Remark", 28) + [0, 9, genre]
            let url = try write(sound + block, "v1-\(genre).mp3")
            let before = MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)" }
            let outcome = edit(url, [("title", "New")])
            print("O1 v1 genre \(genre): \(outcome)\n  \(before)\n  \(MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)" })")
        }
        // Latin text and text of another alphabet.
        let block = Self.text("TAG") + Array(([0xCF, 0xE5, 0xF1, 0xED, 0xFF] + [UInt8](repeating: 0x20, count: 25)).prefix(30)) + pad("Artist", 30) + pad("Album", 30) + pad("1987", 4) + pad("Remark", 30) + [255]
        let url = try write(sound + block, "v1-cyr.mp3")
        print("O1 v1 cyr \(MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)" }) \(edit(url, [("album", "New")])) \(MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)" })")
    }

    // MARK: FLAC

    static func flacBlocks(_ d: [UInt8], _ start: Int = 0) -> (blocks: [(Int, [UInt8])], sound: Int) {
        var at = start + 4, out: [(Int, [UInt8])] = [], last = false
        while !last { last = d[at] & 0x80 != 0; let n = Int(d[at + 1]) << 16 | Int(d[at + 2]) << 8 | Int(d[at + 3]); out.append((Int(d[at] & 127), Array(d[at + 4..<at + 4 + n]))); at += 4 + n }
        return (out, at)
    }

    func testFLACBlocksInEveryOrder() throws {
        let d = [UInt8](try Data(contentsOf: ffmpeg(tone + ["-c:a", "flac", "-metadata", "title=Old", "-metadata", "artist=Someone", "-metadata", "MOOD=calm"], to: "f.flac")))
        let (blocks, start) = Self.flacBlocks(d); let sound = Array(d[start...])
        let red = [UInt8](try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=red:size=48x48", "-frames:v", "1"], to: "p.png"))), blue = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=blue:size=48x48", "-frames:v", "1"], to: "q.png"))
        func pic(_ kind: Int) -> [UInt8] { Self.num(kind, 4) + Self.num(9, 4) + Self.text("image/png") + Self.num(0, 4) + Self.num(48, 4) + Self.num(48, 4) + Self.num(24, 4) + Self.num(0, 4) + Self.num(red.count, 4) + red }
        var reasons: [String: Int] = [:]
        for round in 0..<250 {
            var r = Rng(s: UInt64(round) &* 6151 &+ 3); for _ in 0..<5 { _ = r.next(3) }
            var rest: [(Int, [UInt8])] = []
            if r.yes(85) { rest.append((4, blocks.first { $0.0 == 4 }!.1)) }
            if r.yes(50) { rest.append((2, Self.text("ABCD") + (0..<r.next(500)).map { _ in UInt8(r.next(256)) })) }
            if r.yes(40) { rest.append((3, (0..<18 * r.next(20)).map { _ in UInt8(r.next(256)) })) }
            if r.yes(30) { rest.append((77, [1, 2, 3])) }
            for _ in 0..<r.next(4) { rest.append((6, pic([3, 0, 4, 8][r.next(4)]))) }
            for _ in 0..<r.next(3) { rest.append((1, [UInt8](repeating: 0, count: [0, 1, 4, 100, 8192][r.next(5)]))) }
            for i in rest.indices.reversed() { rest.swapAt(i, r.next(i + 1)) }
            let list = [blocks[0]] + rest
            let front = r.yes(20) ? Self.id3(4, Self.frame("TIT2", [3] + Self.text("In front"), synchsafe: true)) : []
            let whole = front + Self.text("fLaC") + list.enumerated().flatMap { i, b in [UInt8(b.0) | (i == list.count - 1 ? 0x80 : 0)] + Self.num(b.1.count, 3) + b.1 } + sound
            let url = try write(whole, "x.flac")
            let kind = r.next(5)
            let outcome = kind == 3 ? edit(url, cover: .remove, anyway: true) : kind == 4 ? edit(url, cover: .replace(blue), anyway: true) : edit(url, [("title", String(repeating: "N", count: [1, 90, 100, 5000][r.next(4)]))], anyway: true)
            let now = [UInt8](try Data(contentsOf: url))
            if case .refused(let why) = outcome { reasons["refused kind \(kind): \(why)", default: 0] += 1; XCTAssertEqual(now, whole); continue }
            reasons["\(outcome)", default: 0] += 1
            XCTAssertEqual(Array(now[..<front.count]), front)
            let (after, at) = Self.flacBlocks(now, front.count)
            XCTAssertTrue(Array(now[at...]) == sound, "round \(round): the sound changed")
            func others(_ l: [(Int, [UInt8])]) -> [String] { l.filter { $0.0 != 1 && !(kind < 3 && $0.0 == 4) && !(kind > 2 && $0.0 == 6) }.map { "\($0.0) \(Data($0.1).base64EncodedString())" } }
            XCTAssertEqual(others(after), others(list), "round \(round)")
            XCTAssertEqual(after.first?.0, 0)
            if kind == 4 { XCTAssertEqual(MediaDetails.load(url)?.coverArt, blue) }
            if kind > 2 { let kinds = { (l: [(Int, [UInt8])]) in l.filter { $0.0 == 6 }.map { $0.1[3] } }; reasons["pictures \(kinds(list)) \(kind == 3 ? "remove" : "new") -> \(kinds(after))", default: 0] += 1 }
        }
        for (k, v) in reasons.sorted(by: { $0.value > $1.value }) { print("O1 flac \(v) x \(k)") }
    }

    // MARK: Ogg

    static func oggPages(_ d: [UInt8]) -> [(flags: UInt8, granule: [UInt8], number: Int, lacing: [UInt8], body: [UInt8], ok: Bool)]? {
        var at = 0, out: [(flags: UInt8, granule: [UInt8], number: Int, lacing: [UInt8], body: [UInt8], ok: Bool)] = []
        while at < d.count {
            guard at + 27 <= d.count, Array(d[at..<at + 4]) == text("OggS") else { return nil }
            let n = Int(d[at + 26]), lace = Array(d[at + 27..<at + 27 + n]), size = lace.reduce(0) { $0 + Int($1) }, end = at + 27 + n + size
            guard end <= d.count else { return nil }
            var page = Array(d[at..<end]); let stored = Array(page[22..<26]); for i in 22..<26 { page[i] = 0 }
            var c: UInt32 = 0; for b in page { c ^= UInt32(b) << 24; for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 } }
            out.append((d[at + 5], Array(d[at + 6..<at + 14]), Int(d[at + 18]) | Int(d[at + 19]) << 8 | Int(d[at + 20]) << 16 | Int(d[at + 21]) << 24, lace, Array(d[end - size..<end]), stored == (0..<4).map { UInt8((c >> (8 * $0)) & 255) }))
            at = end
        }
        return out
    }

    func testOggAroundEveryPageLimit() throws {
        for (codec, name) in [("libopus", "o.opus"), ("vorbis", "v.ogg"), ("flac", "f.oga")] {
            let source = try ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3", "-ac", "2", "-c:a", codec, "-strict", "-2", "-metadata", "title=Old", "-metadata", "artist=Someone"], to: name)
            let whole = [UInt8](try Data(contentsOf: source)), before = Self.oggPages(whole)!
            func packets(_ p: [(flags: UInt8, granule: [UInt8], number: Int, lacing: [UInt8], body: [UInt8], ok: Bool)]) -> [[UInt8]] {
                var out: [[UInt8]] = [], now: [UInt8] = []
                for page in p { var at = 0; for l in page.lacing { now += page.body[at..<at + Int(l)]; at += Int(l); if l < 255 { out.append(now); now = [] } } }
                return out
            }
            let sound = packets(before)
            var saved = 0, refused: [String: Int] = [:]
            for length in [0, 1, 100] + Array(170...240) + [4000, 64000] + Array(stride(from: 64780, through: 65100, by: 5)) + [130050, 200_000] {
                let url = try write(whole, "x-" + name)
                let outcome = edit(url, [("comment", String(repeating: "c", count: length))])
                guard outcome.isSaved else { refused["\(outcome)", default: 0] += 1; XCTAssertEqual([UInt8](try Data(contentsOf: url)), whole); continue }
                saved += 1
                guard let pages = Self.oggPages([UInt8](try Data(contentsOf: url))) else { XCTFail("\(name) \(length): pages broken"); continue }
                XCTAssertTrue(pages.allSatisfy(\.ok), "\(name) \(length): checksum")
                XCTAssertEqual(pages.map(\.number), Array(0..<pages.count), "\(name) \(length)")
                var open = false
                for (i, p) in pages.enumerated() { XCTAssertEqual(p.flags & 1 != 0, open, "\(name) \(length): page \(i) continued flag"); open = p.lacing.last == 255 }
                let now = packets(pages)
                XCTAssertEqual(now.count, sound.count); XCTAssertEqual(now.indices.filter { now[$0] != sound[$0] }, length == 0 ? [] : [1], "\(name) \(length)")
                XCTAssertEqual(pages.last?.flags, before.last?.flags)
            }
            print("O1 ogg \(name): saved \(saved), refused \(refused)")
        }
    }

    // MARK: WAV and AVI

    static func le(_ v: Int, _ n: Int = 4) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * $0)) & 255) } }
    static func chunk(_ id: String, _ b: [UInt8]) -> [UInt8] { text(id) + le(b.count) + b + (b.count & 1 == 1 ? [0] : []) }
    static func chunks(_ d: [UInt8], from: Int = 12, to: Int? = nil) -> [(id: String, body: [UInt8])]? {
        var at = from, out: [(id: String, body: [UInt8])] = []; let end = to ?? d.count
        while at + 8 <= end { let n = Int(d[at + 4]) | Int(d[at + 5]) << 8 | Int(d[at + 6]) << 16 | Int(d[at + 7]) << 24; guard at + 8 + n <= end else { return nil }; out.append((String(decoding: d[at..<at + 4], as: UTF8.self), Array(d[at + 8..<at + 8 + n]))); at += 8 + n + (n & 1) }
        return at == end ? out : nil
    }

    func testWaveChunksInEveryOrder() throws {
        var reasons: [String: Int] = [:]
        for round in 0..<300 {
            var r = Rng(s: UInt64(round) &* 1543 &+ 11); for _ in 0..<5 { _ = r.next(3) }
            let sound = (0..<(4000 + r.next(3))).map { i in UInt8(i & 63) }
            let fmt: [UInt8] = Self.le(1, 2) + Self.le(1, 2) + Self.le(8000) + Self.le(8000) + Self.le(1, 2) + Self.le(8, 2)
            var entries: [(String, [UInt8])] = []
            for (id, v) in [("INAM", "Old"), ("IART", "Someone"), ("ICMT", "Remark"), ("ISFT", "Tool"), ("IGNR", "Rock"), ("IENG", "Engineer")] where r.yes(60) { entries.append((id, Self.text(v) + (r.yes(60) ? [0] : []))) }
            let padded = r.yes(60)
            let info = Self.text("INFO") + entries.flatMap { Self.text($0.0) + Self.le($0.1.count) + $0.1 + (padded && $0.1.count & 1 == 1 ? [0] : []) }
            var before: [[UInt8]] = [], after: [[UInt8]] = []
            for c in [Self.chunk("bext", (0..<602).map { _ in UInt8(r.next(256)) }), Self.chunk("cue ", Self.le(1) + Self.le(1) + Self.le(5) + Self.text("data") + Self.le(0) + Self.le(0) + Self.le(5)), Self.chunk("LIST", Self.text("adtl") + Self.chunk("labl", Self.le(1) + Self.text("Mark") + [0])), Self.chunk("smpl", [UInt8](repeating: 0, count: 36)), Self.chunk("iXML", Self.text("<x/>"))] where r.yes(40) { r.yes(50) ? before.append(c) : after.append(c) }
            if r.yes(70) { let c = Self.chunk("LIST", info); r.yes(50) ? before.insert(c, at: r.next(before.count + 1)) : after.insert(c, at: r.next(after.count + 1)) }
            let body = Self.text("WAVE") + Self.chunk("fmt ", fmt) + before.flatMap { $0 } + Self.chunk("data", sound) + after.flatMap { $0 }
            let whole = Self.text("RIFF") + Self.le(body.count) + body
            let url = try write(whole, "x.wav")
            let title = [String(repeating: "t", count: r.next(5)), "Longer title", ""][r.next(3)]
            let outcome = edit(url, [("title", title)], anyway: true)
            let now = [UInt8](try Data(contentsOf: url))
            if case .refused(let why) = outcome { reasons["refused: \(why)", default: 0] += 1; XCTAssertEqual(now, whole); print("O1 wav refused \(round) entries \(entries.map(\.0)) padded \(padded)"); continue }
            reasons["\(outcome)", default: 0] += 1
            guard let a = Self.chunks(whole), let b = Self.chunks(now) else { XCTFail("round \(round): chunks broken"); continue }
            XCTAssertEqual(Int(now[4]) | Int(now[5]) << 8 | Int(now[6]) << 16, now.count - 8, "round \(round) length")
            func others(_ l: [(id: String, body: [UInt8])]) -> [String] { l.filter { !($0.id == "LIST" && Array($0.body.prefix(4)) == Self.text("INFO")) }.map { "\($0.id) \(Data($0.body).base64EncodedString())" } }
            XCTAssertEqual(others(a), others(b), "round \(round)")
            let lists = b.filter { $0.id == "LIST" && Array($0.body.prefix(4)) == Self.text("INFO") }
            XCTAssertLessThanOrEqual(lists.count, 1)
            let had = a.contains { $0.id == "LIST" && Array($0.body.prefix(4)) == Self.text("INFO") } ? entries.filter { $0.0 != "INAM" } : []
            let got = lists.first.flatMap { Self.chunks($0.body, from: 4)?.filter { $0.id != "INAM" } } ?? []
            if had.map({ "\($0.0) \($0.1)" }) != got.map({ "\($0.id) \($0.body)" }) { XCTFail("round \(round): texts \(had.map(\.0)) became \(got.map(\.id)) (\(outcome))") }
        }
        for (k, v) in reasons.sorted(by: { $0.value > $1.value }) { print("O1 wav \(v) x \(k)") }
    }

    func testAVITextsBehindThePicture() throws {
        let source = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2", "-c:v", "mpeg4", "-c:a", "libmp3lame", "-metadata", "title=Old", "-metadata", "artist=Someone", "-metadata", "comment=Remark"], to: "a.avi")
        let d = [UInt8](try Data(contentsOf: source)), list = Self.chunks(d)!
        func isInfo(_ c: (id: String, body: [UInt8])) -> Bool { c.id == "LIST" && Array(c.body.prefix(4)) == Self.text("INFO") }
        print("O1 avi parts \(list.map { "\($0.id):\(String(decoding: $0.body.prefix(4), as: UTF8.self)) \($0.body.count)" })")
        let info = list.first(where: isInfo)!, others = list.filter { !isInfo($0) }
        for (name, order) in [("between", others.flatMap { $0.id == "idx1" ? [info, $0] : [$0] }), ("end", others + [info]), ("plain", list)] {
            for change in [[("title", "New title")], [("album", "Fresh")], [("title", "")], [("title", "N"), ("comment", "C")]] as [[(key: String, value: String)]] {
                let body = Self.text("AVI ") + order.flatMap { Self.chunk($0.id, $0.body) }
                let whole = Self.text("RIFF") + Self.le(body.count) + body
                let url = try write(whole, "x.avi")
                let sound = try packets(url)
                let outcome = edit(url, change, anyway: true)
                let now = [UInt8](try Data(contentsOf: url))
                print("O1 avi \(name) \(change): \(outcome); lists \(Self.chunks(now)?.filter(isInfo).count ?? -1) shown \(MediaDetails.load(url)?.containerTags.map { "\($0.label)=\($0.value)" } ?? [])")
                XCTAssertEqual(try packets(url), sound)
            }
        }
    }
}
