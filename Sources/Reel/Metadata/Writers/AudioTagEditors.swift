import Foundation

/// MP3: only the ID3v2 frames of the edited fields are replaced (and the matching fields of an ID3v1 block at the end). Every other
/// frame and every byte of sound stay as they are.
enum ID3Editor {
    private static func synchsafe(_ value: Int) -> [UInt8] { [UInt8((value >> 21) & 127), UInt8((value >> 14) & 127), UInt8((value >> 7) & 127), UInt8(value & 127)] }
    private static func unsynchsafe(_ bytes: [UInt8], _ at: Int) throws -> Int {
        guard bytes[at..<at + 4].allSatisfy({ $0 < 128 }) else { throw EditSource.unsupported("its tag is not written correctly") }
        return Int(bytes[at]) << 21 | Int(bytes[at + 1]) << 14 | Int(bytes[at + 2]) << 7 | Int(bytes[at + 3])
    }

    private struct Frame { var id: String; var whole: [UInt8]; var body: [UInt8] }

    /// Every frame of a tag, only when the tag can be read to its end with certainty: after the last frame there is nothing but zeros.
    private static func read(_ body: [UInt8], version: Int, extended: Bool) throws -> [Frame] {
        let unreadable = EditSource.unsupported("its tag cannot be read to the end")
        var start = 0
        if extended {   // an extended header (checksum, limits): not needed again, but it has to be there
            guard body.count >= 6 else { throw unreadable }
            if version == 4 {
                start = try unsynchsafe(body, 0)
                guard start >= 6, body[4] == 1 else { throw unreadable }
            } else {
                let length = Int(body.be(0, 4))
                guard length == 6 || length == 10 else { throw unreadable }
                start = length + 4
            }
            guard start <= body.count else { throw unreadable }
        }
        /// Version 4 counts a frame's size in 7-bit bytes; some programs wrote plain numbers, as in version 3.
        func frames(sevenBit: Bool) -> [Frame]? {
            var out: [Frame] = []
            var at = start
            while at + 10 <= body.count, body[at] != 0 {
                let id = body.ascii(at, 4)
                guard id.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
                var length = Int(body.be(at + 4, 4))
                if sevenBit {
                    guard let value = try? unsynchsafe(body, at + 4) else { return nil }
                    length = value
                }
                guard length <= body.count - at - 10 else { return nil }
                out.append(Frame(id: id, whole: Array(body[at..<at + 10 + length]), body: Array(body[at + 10..<at + 10 + length])))
                at += 10 + length
            }
            return body[at...].allSatisfy({ $0 == 0 }) ? out : nil
        }
        if version == 3 {
            guard let out = frames(sevenBit: false) else { throw unreadable }
            return out
        }
        // The standard reading comes first: when it reaches the end, only zeros are outside its frames, so nothing can get lost.
        if let proper = frames(sevenBit: true) { return proper }
        guard let plain = frames(sevenBit: false) else { throw unreadable }
        // Written again the way the standard says, so that every program reads them alike.
        return plain.map { frame in
            var whole = frame.whole
            whole.replaceSubrange(4..<8, with: synchsafe(frame.body.count))
            return Frame(id: frame.id, whole: whole, body: frame.body)
        }
    }

    /// The fields of the 128-byte block at the end as frames of a version 4 tag.
    private static func oldFrames(_ block: [UInt8]) -> [Frame] {
        func text(_ at: Int, _ length: Int) -> [UInt8] {
            var raw = Array(block[at..<at + length].prefix { $0 != 0 })
            while raw.last == 0x20 { raw.removeLast() }   // many programs filled the fields up with spaces
            return [UInt8](String(raw.map { Character(UnicodeScalar($0)) }).utf8)
        }
        func frame(_ id: String, _ body: [UInt8]) -> Frame {
            Frame(id: id, whole: [UInt8].latin(id) + synchsafe(body.count) + [0, 0] + body, body: body)
        }
        var out: [Frame] = []
        for (id, at, length) in [("TIT2", 3, 30), ("TPE1", 33, 30), ("TALB", 63, 30), ("TDRC", 93, 4)] {
            let value = text(at, length)
            if !value.isEmpty { out.append(frame(id, [3] + value)) }
        }
        let numbered = block[125] == 0 && block[126] != 0
        let comment = text(97, numbered ? 28 : 30)
        if !comment.isEmpty { out.append(frame("COMM", [3] + [UInt8].latin("eng") + [0] + comment)) }
        if numbered { out.append(frame("TRCK", [3] + [UInt8]("\(block[126])".utf8))) }
        // Readers turn the number into the style's name.
        if block[127] < 192 { out.append(frame("TCON", [3] + [UInt8]("\(block[127])".utf8))) }
        return out
    }

    static func plan(_ source: EditSource, edit: TagEdit) throws -> EditPlan {
        var plan = EditPlan()
        var version = 4
        var oldTotal = 0
        var frames: [Frame] = []
        if source.size >= 10, try source.bytes(0, 3) == [UInt8].latin("ID3") {
            let head = try source.bytes(0, 10)
            version = Int(head[3])
            guard version == 3 || version == 4 else { throw EditSource.unsupported("its tag is an old kind") }
            guard head[5] & 0x90 == 0 else { throw EditSource.unsupported("its tag is stored in a way Reel cannot rewrite") }
            let size = try unsynchsafe(head, 6)
            oldTotal = 10 + size
            frames = try read(try source.bytes(10, UInt64(size)), version: version, extended: head[5] & 0x40 != 0)
        } else if !edit.changes.isEmpty || edit.newCover != nil, source.size >= 128, try source.bytes(source.size - 128, 3) == [UInt8].latin("TAG") {
            // Players stop looking at the old block at the end once there is a tag in front: its fields go into the new one.
            frames = oldFrames(try source.bytes(source.size - 128, 128))
        }

        func frame(_ id: String, _ body: [UInt8]) -> Frame {
            let size = version == 4 ? synchsafe(body.count) : [UInt8].be(UInt64(body.count), 4)
            return Frame(id: id, whole: [UInt8].latin(id) + size + [0, 0] + body, body: body)
        }
        func encoded(_ text: String, terminated: Bool = false) -> [UInt8] {
            if version == 4 { return [UInt8](text.utf8) + (terminated ? [0] : []) }
            return [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } + (terminated ? [0, 0] : [])
        }
        let encoding: UInt8 = version == 4 ? 3 : 1
        /// Comment frames without a description are the file's comment; the others (iTunes settings and such) are not.
        /// FFmpeg, and with it yt-dlp, writes the comment as a user text named "comment".
        func plainComment(_ f: Frame) -> Bool {
            if f.id == "TXXX", let encoding = f.body.first {
                let rest = Array(f.body.dropFirst()), wide = encoding == 1 || encoding == 2
                let end = wide ? stride(from: 0, to: rest.count - 1, by: 2).first { rest[$0] == 0 && rest[$0 + 1] == 0 } : rest.firstIndex(of: 0)
                return end.flatMap { String(bytes: rest[..<$0], encoding: wide ? (encoding == 1 ? .utf16 : .utf16BigEndian) : .utf8) }?.lowercased() == "comment"
            }
            guard f.id == "COMM", f.body.count >= 5 else { return false }
            let rest = Array(f.body[4...])
            return f.body[0] == 1 || f.body[0] == 2 ? rest.starts(with: [0, 0]) || rest.starts(with: [0xFF, 0xFE, 0, 0]) || rest.starts(with: [0xFE, 0xFF, 0, 0]) : rest.first == 0
        }
        func put(_ ids: [String], matching: (Frame) -> Bool, _ new: Frame?) {
            let at = frames.firstIndex { ids.contains($0.id) && matching($0) }
            frames.removeAll { ids.contains($0.id) && matching($0) }
            if let new { frames.insert(new, at: min(at ?? frames.count, frames.count)) }
        }
        for (key, value) in edit.changes {
            var id = ""
            switch key {
            case "title": id = "TIT2"
            case "artist": id = "TPE1"
            case "album": id = "TALB"
            case "track": id = "TRCK"
            case "date": id = version == 3 && value.count == 4 && Int(value) != nil ? "TYER" : "TDRC"
            case "comment":
                put(["COMM", "TXXX"], matching: plainComment, value.isEmpty ? nil : frame("COMM", [encoding] + [UInt8].latin("eng") + encoded("", terminated: true) + encoded(value)))
                continue
            default: continue
            }
            let ids = key == "date" ? ["TYER", "TDRC", "TDAT", "TIME"] : [id]
            put(ids, matching: { _ in true }, value.isEmpty ? nil : frame(id, [encoding] + encoded(value)))
        }

        if edit.touchesCover {
            func kind(_ f: Frame) -> UInt8? {
                guard f.id == "APIC", let zero = f.body.dropFirst().firstIndex(of: 0), zero + 1 < f.body.count else { return nil }
                return f.body[zero + 1]
            }
            let pictures = frames.filter { $0.id == "APIC" }
            // The front cover (or an unnamed picture), and for Remove also the one the sheet shows: the first.
            var covers = frames.indices.filter { frames[$0].id == "APIC" && [0, 3].contains(kind(frames[$0]) ?? 255) }
            let shown = frames.firstIndex { $0.id == "APIC" }
            if let shown, edit.newCover == nil || covers.isEmpty, !covers.contains(shown) { covers.insert(shown, at: 0) }
            // A new picture goes in front of the others, so that it is the one shown.
            let at = shown ?? frames.count
            for i in covers.reversed() { frames.remove(at: i) }
            if covers.count > 1, pictures.count > 1 { plan.losses.append("\(covers.count - 1) more cover picture\(covers.count == 2 ? "" : "s")") }
            if let cover = edit.newCover {
                let mime = cover.isPNG ? "image/png" : "image/jpeg"
                frames.insert(frame("APIC", [0] + [UInt8].latin(mime) + [0, 3, 0] + [UInt8](cover.data)), at: min(at, frames.count))
            }
        }

        var body = frames.flatMap(\.whole)
        // The sound stays where it was when the new tag fits in the old one.
        let room = max(0, oldTotal - 10)
        body += [UInt8](repeating: 0, count: body.count <= room ? room - body.count : 1024)
        guard body.count < 1 << 28 else { throw EditSource.unsupported("its tag is too large") }
        if !frames.isEmpty || oldTotal > 0 {
            plan.replace(0, UInt64(oldTotal), with: [UInt8].latin("ID3") + [UInt8(version), 0, 0] + synchsafe(body.count) + body)
        }

        // The old-style block at the very end, which some players prefer.
        if source.size >= UInt64(oldTotal) + 128, try source.bytes(source.size - 128, 3) == [UInt8].latin("TAG") {
            var block = try source.bytes(source.size - 128, 128)
            var changed = false
            func set(_ at: Int, _ length: Int, _ value: String) {
                var bytes = value.unicodeScalars.prefix(length).map { $0.value < 256 ? UInt8($0.value) : UInt8(ascii: "?") }
                bytes += [UInt8](repeating: 0, count: length - bytes.count)
                if Array(block[at..<at + length]) != bytes { block.replaceSubrange(at..<at + length, with: bytes); changed = true }
            }
            for (key, value) in edit.changes {
                switch key {
                case "title": set(3, 30, value)
                case "artist": set(33, 30, value)
                case "album": set(63, 30, value)
                case "date": set(93, 4, value)
                case "comment": set(97, block[125] == 0 && block[126] != 0 ? 28 : 30, value)
                case "track":
                    let number = UInt8(value.split(separator: "/").first.map(String.init) ?? "") ?? 0
                    if block[125] == 0, block[126] != 0 || number != 0 { block[126] = number; changed = true }
                default: break
                }
            }
            if changed { plan.replace(source.size - 128, 128, with: block) }
        }
        return plan
    }
}

/// The Vorbis comment block used by FLAC and Ogg.
enum VorbisComments {
    private static let names: [String: [String]] = [
        "title": ["TITLE"], "artist": ["ARTIST"], "album": ["ALBUM"], "date": ["DATE", "YEAR"], "track": ["TRACKNUMBER", "TRACK"], "comment": ["COMMENT", "DESCRIPTION"],
    ]

    /// Rewrites the comments at the start of `block` (after `skip` bytes) and keeps whatever follows them.
    static func rewrite(_ block: [UInt8], skip: Int, edit: TagEdit) throws -> [UInt8] {
        var at = skip
        func length() throws -> Int {
            guard at + 4 <= block.count else { throw EditSource.damaged }
            let value = Int(block.le(at, 4)); at += 4
            guard value <= block.count - at else { throw EditSource.damaged }
            return value
        }
        let vendorLength = try length()
        let vendor = Array(block[at..<at + vendorLength]); at += vendorLength
        guard at + 4 <= block.count else { throw EditSource.damaged }
        let count = Int(block.le(at, 4)); at += 4
        var comments: [[UInt8]] = []
        for _ in 0..<count {
            let n = try length()
            comments.append(Array(block[at..<at + n])); at += n
        }
        for (key, value) in edit.changes {
            guard let wanted = names[key] else { continue }
            func matches(_ comment: [UInt8]) -> Bool {
                guard let equals = comment.firstIndex(of: UInt8(ascii: "=")) else { return false }
                return wanted.contains(String(decoding: comment[..<equals], as: UTF8.self).uppercased())
            }
            let where_ = comments.firstIndex(where: matches)
            comments.removeAll(where: matches)
            if !value.isEmpty { comments.insert([UInt8]("\(wanted[0])=\(value)".utf8), at: min(where_ ?? comments.count, comments.count)) }
        }
        var out = Array(block[..<skip]) + [UInt8].le(UInt64(vendor.count), 4) + vendor + [UInt8].le(UInt64(comments.count), 4)
        for comment in comments { out += [UInt8].le(UInt64(comment.count), 4) + comment }
        return out + block[at...]
    }
}

/// FLAC: only the comment and picture blocks are replaced; the sound and every other block stay.
enum FLACEditor {
    static func plan(_ source: EditSource, edit: TagEdit) throws -> EditPlan {
        var start: UInt64 = 0
        if source.size >= 10, try source.bytes(0, 3) == [UInt8].latin("ID3") {
            let head = try source.bytes(0, 10)
            start = 10 + head[6..<10].reduce(0) { $0 << 7 | UInt64($1 & 127) } + (head[5] & 0x10 != 0 ? 10 : 0)
        }
        guard try source.bytes(start, 4) == [UInt8].latin("fLaC") else { throw EditSource.damaged }
        struct Block { var type: UInt8; var body: [UInt8] }
        var blocks: [Block] = []
        var at = start + 4
        var last = false
        while !last {
            let head = try source.bytes(at, 4)
            last = head[0] & 0x80 != 0
            let length = head.be(1, 3)
            blocks.append(Block(type: head[0] & 0x7F, body: try source.bytes(at + 4, length)))
            at += 4 + length
        }
        let oldLength = at - start - 4
        var plan = EditPlan()

        if !edit.changes.isEmpty {
            if let i = blocks.firstIndex(where: { $0.type == 4 }) { blocks[i].body = try VorbisComments.rewrite(blocks[i].body, skip: 0, edit: edit) }
            else {
                let vendor = [UInt8]("Reel".utf8)
                blocks.insert(Block(type: 4, body: try VorbisComments.rewrite([UInt8].le(UInt64(vendor.count), 4) + vendor + [UInt8].le(0, 4), skip: 0, edit: edit)), at: min(1, blocks.count))
            }
        }
        if edit.touchesCover {
            func kind(_ b: Block) -> UInt64 { b.body.count >= 4 ? b.body.be(0, 4) : 255 }
            var covers = blocks.indices.filter { blocks[$0].type == 6 && [0, 3].contains(kind(blocks[$0])) }
            let shown = blocks.firstIndex { $0.type == 6 }
            if let shown, edit.newCover == nil || covers.isEmpty, !covers.contains(shown) { covers.insert(shown, at: 0) }
            let place = shown ?? blocks.count
            if covers.count > 1 { plan.losses.append("\(covers.count - 1) more cover picture\(covers.count == 2 ? "" : "s")") }
            for i in covers.reversed() { blocks.remove(at: i) }
            if let cover = edit.newCover {
                let mime = [UInt8]((cover.isPNG ? "image/png" : "image/jpeg").utf8)
                var body: [UInt8] = [UInt8].be(3, 4) + [UInt8].be(UInt64(mime.count), 4) + mime + [UInt8].be(0, 4)
                body += [UInt8].be(UInt64(cover.width), 4) + [UInt8].be(UInt64(cover.height), 4) + [UInt8].be(24, 4) + [UInt8].be(0, 4) + [UInt8].be(UInt64(cover.data.count), 4)
                body += [UInt8](cover.data)
                blocks.insert(Block(type: 6, body: body), at: min(place, blocks.count))
            }
        }
        // Padding takes up the difference, so the sound does not move when it need not.
        blocks.removeAll { $0.type == 1 }
        let used = blocks.reduce(UInt64(0)) { $0 + 4 + UInt64($1.body.count) }
        let room = oldLength >= used + 4 ? oldLength - used - 4 : 4096
        if oldLength != used { blocks.append(Block(type: 1, body: [UInt8](repeating: 0, count: Int(min(room, 0xFF_FFFF))))) }
        var out: [UInt8] = []
        for (i, block) in blocks.enumerated() {
            guard block.body.count <= 0xFF_FFFF else { throw EditSource.unsupported("the picture is larger than a FLAC file can hold") }
            out += [block.type | (i == blocks.count - 1 ? 0x80 : 0)] + [UInt8].be(UInt64(block.body.count), 3) + block.body
        }
        plan.replace(start + 4, oldLength, with: out)
        return plan
    }
}

/// Ogg (Vorbis, Opus, FLAC in Ogg): only the comment packet is rewritten; the pages after it keep their sound and get new numbers.
enum OggEditor {
    private static let crcTable: [UInt32] = (0..<256).map { i in
        var value = UInt32(i) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1 }
        return value
    }
    static func checksum(_ bytes: [UInt8]) -> UInt32 { bytes.reduce(UInt32(0)) { ($0 << 8) ^ crcTable[Int((UInt8($0 >> 24)) ^ $1)] } }

    private struct Page { var at: UInt64; var bytes: [UInt8]; var lacing: [UInt8]; var flags: UInt8; var serial: UInt64; var sequence: UInt64 }

    private static func page(_ source: EditSource, _ at: UInt64) throws -> Page {
        let head = try source.bytes(at, 27)
        guard head.ascii(0, 4) == "OggS", head[4] == 0 else { throw EditSource.damaged }
        let lacing = try source.bytes(at + 27, UInt64(head[26]))
        let length = 27 + lacing.count + lacing.reduce(0) { $0 + Int($1) }
        return Page(at: at, bytes: try source.bytes(at, UInt64(length)), lacing: lacing, flags: head[5], serial: head.le(14, 4), sequence: head.le(18, 4))
    }

    private static func sealed(_ page: [UInt8]) -> [UInt8] {
        var out = page
        out.replaceSubrange(22..<26, with: [0, 0, 0, 0])
        out.replaceSubrange(22..<26, with: [UInt8].le(UInt64(checksum(out)), 4))
        return out
    }

    static func plan(_ source: EditSource, edit: TagEdit) throws -> EditPlan {
        let first = try page(source, 0)
        guard first.flags & 2 != 0 else { throw EditSource.damaged }
        let payload = Array(first.bytes[(27 + first.lacing.count)...])
        let vorbisStart: [UInt8] = [1] + [UInt8].latin("vorbis"), flacStart: [UInt8] = [0x7F] + [UInt8].latin("FLAC")
        let vorbis = payload.starts(with: vorbisStart), opus = payload.starts(with: [UInt8].latin("OpusHead")), flac = payload.starts(with: flacStart)
        guard vorbis || opus || flac else { throw EditSource.unsupported("it holds a kind of sound Reel cannot retag") }

        // The header packets after the identification: comments (and the codebooks in Vorbis), ending at the end of a page.
        var packets: [[UInt8]] = []
        var current: [UInt8] = []
        var pages: [Page] = []
        var at = UInt64(first.bytes.count)
        var done = false
        while !done {
            let next = try page(source, at)
            guard next.serial == first.serial else { throw EditSource.unsupported("it holds more than one stream") }
            pages.append(next)
            var offset = 27 + next.lacing.count
            for (i, lace) in next.lacing.enumerated() {
                current += next.bytes[offset..<offset + Int(lace)]
                offset += Int(lace)
                guard lace < 255 else { continue }
                packets.append(current); current = []
                let complete = vorbis ? packets.count == 2 : opus ? packets.count == 1 : (packets.last!.first ?? 0) & 0x80 != 0
                if complete {
                    guard i == next.lacing.count - 1 else { throw EditSource.unsupported("its headers share a page with its sound") }
                    done = true
                }
            }
            at += UInt64(next.bytes.count)
            guard pages.count < 4096 else { throw EditSource.damaged }
        }
        let comment = flac ? packets.firstIndex { ($0.first ?? 0) & 0x7F == 4 } : 0
        guard let comment else { throw EditSource.unsupported("it has no comment block") }
        let skip = vorbis ? 7 : opus ? 8 : 4
        var replaced = try VorbisComments.rewrite(packets[comment], skip: skip, edit: edit)
        if flac {
            guard replaced.count - 4 <= 0xFF_FFFF else { throw EditSource.unsupported("its comments are too large") }
            replaced.replaceSubrange(1..<4, with: [UInt8].be(UInt64(replaced.count - 4), 3))
        }
        packets[comment] = replaced

        // Lay the header packets out on pages again.
        var written: [UInt8] = []
        var sequence = first.sequence
        var lacing: [UInt8] = [], body: [UInt8] = []
        var continued = false, ended = false
        func flush() {
            sequence += 1
            var head: [UInt8] = [UInt8].latin("OggS") + [0, continued ? 1 : 0]
            head += [UInt8].le(ended ? 0 : UInt64.max, 8) + [UInt8].le(first.serial, 4) + [UInt8].le(sequence & 0xFFFF_FFFF, 4) + [0, 0, 0, 0] + [UInt8(lacing.count)]
            written += sealed(head + lacing + body)
            continued = lacing.last == 255
            lacing = []; body = []; ended = false
        }
        for packet in packets {
            var offset = 0
            while true {
                let take = min(255, packet.count - offset)
                lacing.append(UInt8(take))
                body += packet[offset..<offset + take]
                offset += take
                if take < 255 { ended = true }
                if lacing.count == 255 { flush() }
                if take < 255 { break }
            }
        }
        if !lacing.isEmpty { flush() }

        var plan = EditPlan()
        plan.replace(UInt64(first.bytes.count), at - UInt64(first.bytes.count), with: written)
        let added = Int64(sequence) - Int64(pages.last!.sequence)
        // Every later page of the stream carries its number and a checksum over it.
        var offset = at
        var others = false
        while offset < source.size {
            let next = try page(source, offset)
            if next.flags & 2 != 0 { others = true }
            if added != 0, !others, next.serial == first.serial {
                var bytes = next.bytes
                guard sealed(bytes) == bytes else { throw EditSource.damaged }
                bytes.replaceSubrange(18..<22, with: [UInt8].le(UInt64(truncatingIfNeeded: Int64(next.sequence) + added) & 0xFFFF_FFFF, 4))
                let new = sealed(bytes)
                plan.replace(offset + 18, 8, with: Array(new[18..<26]))
            }
            offset += UInt64(next.bytes.count)
        }
        if others { throw EditSource.unsupported("it holds several recordings one after another") }
        return plan
    }
}

/// WAV and AVI: only the RIFF INFO list is replaced. Broadcast (bext), cue, loop and every other chunk stay.
enum RIFFEditor {
    private struct Chunk { var id: String; var at: UInt64; var size: UInt64; var list: String; var total: UInt64 { 8 + size + (size & 1) } }
    private static let names: [String: [String]] = ["title": ["INAM"], "artist": ["IART"], "album": ["IPRD"], "date": ["ICRD"], "track": ["IPRT", "ITRK"], "comment": ["ICMT"]]

    static func plan(_ source: EditSource, edit: TagEdit, isAVI: Bool) throws -> EditPlan {
        let head = try source.bytes(0, 12)
        let riff = head.ascii(0, 4)
        guard riff == "RIFF" || riff == "RF64", head.ascii(8, 4) == (isAVI ? "AVI " : "WAVE") else { throw EditSource.damaged }
        var riffSize = head.le(4, 4)
        var ds64: UInt64?
        var dataSize: UInt64?
        var chunks: [Chunk] = []
        var at: UInt64 = 12
        /// A length no file of this size can have is refused before anything is added to it.
        func checked(_ length: UInt64) throws -> UInt64 {
            guard length >= 4, length <= source.size else { throw EditSource.damaged }
            return length
        }
        var end = riff == "RF64" ? source.size : min(8 + (try checked(riffSize)), source.size)
        while at + 8 <= end {
            let h = try source.bytes(at, 8)
            let id = h.ascii(0, 4)
            var size = h.le(4, 4)
            if riff == "RF64", id == "data", size == 0xFFFF_FFFF, let dataSize { size = dataSize }
            guard size <= source.size - at - 8 else { throw EditSource.damaged }
            if riff == "RF64", id == "ds64" {
                let body = try source.bytes(at + 8, 24)
                ds64 = at + 8; riffSize = try checked(body.le(0, 8)); dataSize = body.le(8, 8); end = min(8 + riffSize, source.size)
            }
            var list = ""
            if id == "LIST", size >= 4 { list = try source.bytes(at + 8, 4).ascii(0, 4) }
            chunks.append(Chunk(id: id, at: at, size: size, list: list))
            at += 8 + size + (size & 1)
        }
        let riffEnd = min(at, source.size)
        if riff == "RF64", ds64 == nil { throw EditSource.damaged }

        var plan = EditPlan()
        guard !edit.changes.isEmpty else { return plan }
        if chunks.contains(where: { $0.id.lowercased() == "id3 " }) { throw EditSource.unsupported("it keeps a second set of tags, ID3, that Reel cannot rewrite") }
        // A text list that reaches past the length the file states for itself.
        if chunks.contains(where: { $0.list == "INFO" && $0.at + 8 + $0.size > 8 + riffSize }) { throw EditSource.damaged }
        let old = chunks.first { $0.id == "LIST" && $0.list == "INFO" }
        var entries: [(id: String, value: [UInt8])] = []
        if let old {
            let body = try source.bytes(old.at + 12, old.size - 4)
            let unreadable = EditSource.unsupported("its list of texts cannot be read to the end")
            var p = 0
            while p + 8 <= body.count, body[p] != 0 {
                let id = body.ascii(p, 4)
                let size = Int(body.le(p + 4, 4))
                guard id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " ") }), size <= body.count - p - 8 else { throw unreadable }
                entries.append((id, Array(body[p + 8..<p + 8 + size])))
                p += 8 + size
                // Many programs leave out the filler byte after an odd length.
                if size & 1 == 1, p < body.count, body[p] == 0 { p += 1 }
            }
            guard p >= body.count || body[p...].allSatisfy({ $0 == 0 }) else { throw unreadable }
        }
        for (key, value) in edit.changes {
            guard let ids = names[key] else { continue }
            let place = entries.firstIndex { ids.contains($0.id) }
            entries.removeAll { ids.contains($0.id) }
            if !value.isEmpty { entries.insert((ids[0], [UInt8](value.utf8) + [0]), at: min(place ?? entries.count, entries.count)) }
        }
        var info: [UInt8] = [UInt8].latin("INFO")
        for entry in entries { info += [UInt8].latin(entry.id) + [UInt8].le(UInt64(entry.value.count), 4) + entry.value + (entry.value.count & 1 == 1 ? [0] : []) }
        let chunk: [UInt8] = entries.isEmpty ? [] : [UInt8].latin("LIST") + [UInt8].le(UInt64(info.count), 4) + info
        if old == nil, chunk.isEmpty { return plan }

        var delta: Int64 = 0
        if !isAVI {
            // Positions in a WAV file are counted inside its sound data, so chunks may move.
            if let old {
                let length = min(old.total, source.size - old.at)
                plan.replace(old.at, length, with: chunk)
                delta = Int64(chunk.count) - Int64(length)
            } else {
                let pad: [UInt8] = riffEnd & 1 == 1 ? [0] : []
                guard riffEnd == source.size else { throw EditSource.unsupported("something follows its sound") }
                plan.replace(riffEnd, 0, with: pad + chunk)
                delta = Int64(pad.count + chunk.count)
            }
        } else {
            // An AVI's index may count positions from the start of the file, so the picture data must not move.
            guard let movie = chunks.firstIndex(where: { $0.id == "LIST" && $0.list == "movi" }) else { throw EditSource.damaged }
            // Texts behind the picture data are replaced where they are: nothing an index names moves.
            if let old, old.at > chunks[movie].at {
                guard 8 + riffSize >= source.size - 1 else { throw EditSource.unsupported("there is no room for the new tags without moving its index") }
                let length = min(old.total, source.size - old.at)
                plan.replace(old.at, length, with: chunk)
                let total = UInt64(Int64(riffSize) + Int64(chunk.count) - Int64(length))
                guard total <= UInt64(UInt32.max) else { throw EditSource.unsupported("it would become too large for its format") }
                plan.replace(4, 4, with: [UInt8].le(total, 4))
                return plan
            }
            let start = old.flatMap { o in chunks.firstIndex { $0.at == o.at } } ?? chunks[..<movie].firstIndex { $0.id == "JUNK" } ?? movie
            var next = start
            var room: UInt64 = 0
            if next < movie, chunks[next].list == "INFO" { room += chunks[next].total; next += 1 }
            while next < movie, chunks[next].id == "JUNK" { room += chunks[next].total; next += 1 }
            let need = UInt64(chunk.count)
            if need == room || need + 8 <= room {
                let filler: [UInt8] = room > need ? [UInt8].latin("JUNK") + [UInt8].le(room - need - 8, 4) + [UInt8](repeating: 0, count: Int(room - need - 8)) : []
                plan.replace(chunks[start].at, room, with: chunk + filler)
            } else {
                // No room before the picture data: move it, which is safe only when the index counts from the picture data itself.
                let index = chunks.first { $0.id == "idx1" }
                let relative = try index.map { try $0.size < 16 || source.bytes($0.at + 16, 4).le(0, 4) < chunks[movie].at } ?? true
                let header = try chunks.first { $0.list == "hdrl" }.map { try source.bytes($0.at, $0.total) } ?? []
                let open = header.indices.dropLast(3).contains { header[$0] == UInt8(ascii: "i") && header.ascii($0, 4) == "indx" }
                guard relative, !open, 8 + riffSize >= source.size - 1 else { throw EditSource.unsupported("there is no room for the new tags without moving its index") }
                plan.replace(chunks[start].at, room, with: chunk)
                delta = Int64(need) - Int64(room)
            }
        }
        if delta != 0 {
            let total = UInt64(Int64(riffSize) + delta)
            if let ds64 { plan.replace(ds64, 8, with: [UInt8].le(total, 8)) }
            else {
                guard total <= UInt64(UInt32.max) else { throw EditSource.unsupported("it would become too large for its format") }
                plan.replace(4, 4, with: [UInt8].le(total, 4))
            }
        }
        return plan
    }
}
