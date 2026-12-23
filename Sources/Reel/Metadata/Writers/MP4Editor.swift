import Foundation

/// MP4, M4A, M4V and MOV: only the movie box (`moov`) is rewritten, and in it only the tags, the cover and the chapters. The picture,
/// sound, color, 3D, Dolby Vision and every box this code does not know stay byte for byte.
enum MP4Editor {
    /// A box in memory: either a leaf with its payload or a container with a prefix (version and flags) and children.
    final class Box {
        var type: String
        var prefix: [UInt8] = []
        var payload: [UInt8] = []
        var children: [Box]?
        /// Bytes after the last child (QuickTime user data ends in four zero bytes).
        var tail: [UInt8] = []

        init(_ type: String, payload: [UInt8] = []) { self.type = type; self.payload = payload }
        init(_ type: String, prefix: [UInt8] = [], children: [Box]) { self.type = type; self.prefix = prefix; self.children = children }

        var size: Int {
            let body = children.map { prefix.count + $0.reduce(0) { $0 + $1.size } + tail.count } ?? payload.count
            return body + (body + 8 > Int(UInt32.max) ? 16 : 8)
        }
        func write(into out: inout [UInt8]) {
            let total = size
            if total > Int(UInt32.max) { out += .be(1, 4) + .latin(type) + .be(UInt64(total), 8) } else { out += .be(UInt64(total), 4) + .latin(type) }
            if let children {
                out += prefix
                for child in children { child.write(into: &out) }
                out += tail
            } else { out += payload }
        }
        var bytes: [UInt8] { var out: [UInt8] = []; out.reserveCapacity(size); write(into: &out); return out }
        func child(_ type: String) -> Box? { children?.first { $0.type == type } }
        func all(_ type: String) -> [Box] { children?.filter { $0.type == type } ?? [] }
        func path(_ types: String...) -> Box? { types.reduce(Box?.some(self)) { $0?.child($1) } }
        func remove(_ box: Box) { children?.removeAll { $0 === box } }
        func add(_ box: Box) { children?.append(box) }
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "udta", "edts", "tref", "moof", "traf", "mfra"]

    static func parse(_ bytes: [UInt8], _ start: Int, _ end: Int, into parent: Box, depth: Int = 0) throws {
        var offset = start
        while offset + 8 <= end {
            var size = Int(bytes.be(offset, 4)), header = 8
            let type = bytes.ascii(offset + 4, 4)
            if size == 1 {
                guard offset + 16 <= end, bytes.be(offset + 8, 8) >= 16, bytes.be(offset + 8, 8) <= UInt64(end - offset) else { throw EditSource.damaged }
                size = Int(bytes.be(offset + 8, 8)); header = 16
            }
            if size == 0 { size = end - offset }
            guard size >= header, offset + size <= end else {
                // QuickTime ends some user data with four zero bytes (or junk too short to be a box).
                break
            }
            let body = offset + header, bodyEnd = offset + size
            let box: Box
            if containers.contains(type), depth < 8 {
                box = Box(type, children: [])
                try parse(bytes, body, bodyEnd, into: box, depth: depth + 1)
            } else if type == "meta", depth < 8 {
                // ISO meta has version and flags before its children; QuickTime's does not.
                let skip = bodyEnd - body >= 8 && bytes.ascii(body + 4, 4) == "hdlr" ? 0 : min(4, bodyEnd - body)
                box = Box(type, prefix: Array(bytes[body..<body + skip]), children: [])
                try parse(bytes, body + skip, bodyEnd, into: box, depth: depth + 1)
            } else {
                box = Box(type, payload: Array(bytes[body..<bodyEnd]))
            }
            parent.add(box)
            offset += size
        }
        if offset < end {
            guard parent.type != "moov" || bytes[offset..<end].allSatisfy({ $0 == 0 }) else { throw EditSource.damaged }
            parent.tail = Array(bytes[offset..<end])
        }
    }

    struct TopBox {
        var type: String
        var offset: UInt64
        var size: UInt64
        var header: UInt64
        var sizeIsZero = false
        var end: UInt64 { offset + size }
    }

    static func topLevel(_ source: EditSource) throws -> [TopBox] {
        var boxes: [TopBox] = []
        var offset: UInt64 = 0
        while offset < source.size {
            guard source.size - offset >= 8 else {
                guard try source.bytes(offset, source.size - offset).allSatisfy({ $0 == 0 }) else { throw EditSource.damaged }
                break
            }
            let head = try source.bytes(offset, 8)
            var size = head.be(0, 4), header: UInt64 = 8, zero = false
            if size == 1 {
                guard source.size - offset >= 16 else { throw EditSource.damaged }
                size = try source.bytes(offset + 8, 8).be(0, 8); header = 16
                guard size >= 16 else { throw EditSource.damaged }
            } else if size == 0 { size = source.size - offset; zero = true }
            guard size >= header, size <= source.size - offset else { throw EditSource.damaged }
            boxes.append(TopBox(type: head.ascii(4, 4), offset: offset, size: size, header: header, sizeIsZero: zero))
            offset += size
        }
        return boxes
    }

    // MARK: Planning

    static func plan(_ source: EditSource, edit: TagEdit, quickTime: Bool) throws -> EditPlan {
        let top = try topLevel(source)
        guard top.filter({ $0.type == "moov" }).count == 1, let moovAt = top.firstIndex(where: { $0.type == "moov" }) else { throw EditSource.damaged }
        let moovTop = top[moovAt]
        let original = try source.bytes(moovTop.offset + moovTop.header, moovTop.size - moovTop.header)
        let moov = Box("moov", children: [])
        try parse(original, 0, original.count, into: moov, depth: 1)
        guard moov.child("cmov") == nil else { throw EditSource.unsupported("its index is compressed") }

        // A movie box that cannot be read whole, or that holds no track, is not one to rewrite.
        guard moov.child("mvhd") != nil, !moov.all("trak").isEmpty, moov.all("trak").allSatisfy({ trackID($0) != nil && readWhole($0) }) else { throw EditSource.damaged }

        var plan = EditPlan()
        if edit.touchesCover || !edit.changes.isEmpty { editTags(moov, edit: edit, quickTime: quickTime, losses: &plan.losses) }
        var samples: [UInt8] = []
        var chapterOffsets: Box?
        if let chapters = edit.chapters { chapterOffsets = try editChapters(moov, chapters: chapters, duration: edit.duration, samples: &samples, losses: &plan.losses) }

        // The room the new movie box may take without moving anything: itself and the empty boxes right after it.
        var regionEnd = moovTop.end
        var next = moovAt + 1
        // Only boxes that hold nothing are room: some recorders keep data in a "free" box.
        while next < top.count, ["free", "skip", "wide"].contains(top[next].type), try isEmpty(source, top[next]) { regionEnd = top[next].end; next += 1 }
        let region = regionEnd - moovTop.offset
        let atEnd = regionEnd == source.size

        var newSize = UInt64(moov.size)
        let fits = newSize == region || newSize + 8 <= region
        let padding: [UInt8] = fits && region > newSize ? Box("free", payload: [UInt8](repeating: 0, count: Int(region - newSize - 8))).bytes : []
        // Everything after the region moves by this much.
        let delta: Int64 = fits || atEnd ? 0 : Int64(newSize) - Int64(region)
        newSize += UInt64(padding.count)

        if delta != 0 {
            try refuseWhatCannotMove(source, moov: moov, top: top, before: regionEnd)
            try shift(moov, by: delta, from: regionEnd)
        }
        // The chapter titles go in a data box of their own at the end of the file, in front of a fragment index, which must stay last.
        var dataAt = source.size
        if !samples.isEmpty {
            if let last = top.last, last.sizeIsZero { throw EditSource.unsupported("its picture data has no length") }
            guard source.size == (top.last?.end ?? 0) else { throw EditSource.damaged }
            if let last = top.last, last.type == "mfra", last.offset >= regionEnd { dataAt = last.offset }
            let at = try add(try add(dataAt, try signed(newSize) - signed(region)), 8)
            chapterOffsets?.payload = .be(0, 4) + .be(1, 4) + .be(at, 8)
        }
        plan.replace(moovTop.offset, region, with: moov.bytes + padding)
        if !samples.isEmpty { plan.replace(dataAt, 0, with: Box("mdat", payload: samples).bytes) }
        if delta != 0 { try shiftFragments(source, top: top, after: regionEnd, by: delta, into: &plan) }
        return plan
    }

    // MARK: Care with numbers and with what cannot be moved

    /// Numbers come from the file: one that does not fit means the file is damaged, never a crash.
    private static func signed(_ value: UInt64) throws -> Int64 {
        guard let out = Int64(exactly: value) else { throw EditSource.damaged }
        return out
    }

    private static func add(_ value: UInt64, _ delta: Int64) throws -> UInt64 {
        let (sum, overflow) = try signed(value).addingReportingOverflow(delta)
        guard !overflow, sum >= 0 else { throw EditSource.damaged }
        return UInt64(sum)
    }

    private static func isEmpty(_ source: EditSource, _ box: TopBox) throws -> Bool {
        guard box.size - box.header <= 16 * 1_048_576 else { return false }
        return try source.data(box.offset + box.header, box.size - box.header).allSatisfy { $0 == 0 }
    }

    /// False when a box inside has a rest that could not be read (and is more than the zeros QuickTime ends a list with).
    private static func readWhole(_ box: Box) -> Bool {
        box.tail.allSatisfy { $0 == 0 } && (box.children ?? []).allSatisfy(readWhole)
    }

    private static func holds(_ type: String, _ box: Box) -> Bool {
        box.type == type || (box.children ?? []).contains { holds(type, $0) }
    }

    /// True when a track keeps its data in another file: its positions count there.
    private static func dataElsewhere(_ trak: Box) throws -> Bool {
        guard let dinf = trak.path("mdia", "minf", "dinf") else { return false }
        let payload = dinf.children.map { $0.flatMap(\.bytes) } ?? dinf.payload
        let holder = Box("dinf", children: [])
        try parse(payload, 0, payload.count, into: holder, depth: 8)
        guard let p = holder.child("dref")?.payload, p.count >= 8 else { return false }
        var at = 8
        for _ in 0..<min(p.be(4, 4), 1000) {
            guard at + 12 <= p.count else { throw EditSource.damaged }
            let size = Int(p.be(at, 4))
            guard size >= 12, size <= p.count - at else { throw EditSource.damaged }
            if p[at + 11] & 1 == 0 { return true }
            at += size
        }
        return false
    }

    private static func refuseWhatCannotMove(_ source: EditSource, moov: Box, top: [TopBox], before: UInt64) throws {
        if holds("iloc", moov) || holds("gps ", moov) { throw EditSource.unsupported("it holds items stored by position") }
        for box in top where ["meta", "meco"].contains(box.type) {
            let payload = try source.bytes(box.offset + box.header, box.size - box.header)
            // Looked for by name: a "meta" box comes with and without a version in front.
            if payload.count >= 4, (0...payload.count - 4).contains(where: { payload[$0] == 0x69 && payload[$0 + 1] == 0x6C && payload[$0 + 2] == 0x6F && payload[$0 + 3] == 0x63 }) {
                throw EditSource.unsupported("it holds items stored by position")
            }
        }
        if top.contains(where: { $0.type == "sidx" && $0.offset < before }) { throw EditSource.unsupported("an index in front of its movie box counts positions") }
        if try moov.all("trak").contains(where: dataElsewhere) { throw EditSource.unsupported("part of it is in another file") }
    }

    /// Moves every file position in the movie box that points at or past `from`.
    private static func shift(_ moov: Box, by delta: Int64, from: UInt64) throws {
        for trak in moov.all("trak") {
            guard let stbl = trak.path("mdia", "minf", "stbl") else { continue }
            for box in stbl.children ?? [] {
                switch box.type {
                case "stco": try shiftTable(box, width: 4, header: 8, by: delta, from: from)
                case "co64": try shiftTable(box, width: 8, header: 8, by: delta, from: from)
                case "saio":
                    let p = box.payload
                    guard p.count >= 8 else { throw EditSource.damaged }
                    let header = p[3] & 1 == 1 ? 16 : 8
                    try shiftTable(box, width: p[0] == 0 ? 4 : 8, header: header, by: delta, from: from)
                default: break
                }
            }
        }
    }

    private static func shiftTable(_ box: Box, width: Int, header: Int, by delta: Int64, from: UInt64) throws {
        var p = box.payload
        guard p.count >= header else { throw EditSource.damaged }
        let count = Int(p.be(header - 4, 4))
        guard count <= (p.count - header) / width else { throw EditSource.damaged }
        for i in 0..<count {
            let at = header + i * width
            let value = p.be(at, width)
            guard value >= from else { continue }
            let moved = try add(value, delta)
            guard width == 8 || moved <= UInt64(UInt32.max) else { throw EditSource.unsupported("it would need a larger index") }
            p.replaceSubrange(at..<at + width, with: [UInt8].be(moved, width))
        }
        box.payload = p
    }

    /// Fragmented files: absolute positions inside `moof` and `mfra` boxes move too.
    private static func shiftFragments(_ source: EditSource, top: [TopBox], after: UInt64, by delta: Int64, into plan: inout EditPlan) throws {
        for box in top where box.offset >= after && (box.type == "moof" || box.type == "mfra") {
            let original = try source.bytes(box.offset + box.header, box.size - box.header)
            let parsed = Box(box.type, children: [])
            try parse(original, 0, original.count, into: parsed, depth: 1)
            guard readWhole(parsed) else { throw EditSource.damaged }
            var changed = false
            for traf in parsed.all("traf") {
                guard let tfhd = traf.child("tfhd"), tfhd.payload.count >= 16, tfhd.payload[3] & 1 == 1 else { continue }
                let value = tfhd.payload.be(8, 8)
                if value >= after { tfhd.payload.replaceSubrange(8..<16, with: [UInt8].be(try add(value, delta), 8)); changed = true }
            }
            for tfra in parsed.all("tfra") {
                var p = tfra.payload
                guard p.count >= 16 else { throw EditSource.damaged }
                let wide = p[0] == 1 ? 8 : 4
                let lengths = Int(p[11])
                let entry = wide * 2 + ((lengths >> 4) & 3) + 1 + ((lengths >> 2) & 3) + 1 + (lengths & 3) + 1
                let count = Int(p.be(12, 4))
                guard count <= (p.count - 16) / entry else { throw EditSource.damaged }
                for i in 0..<count {
                    let at = 16 + i * entry + wide
                    let value = p.be(at, wide)
                    if value >= after {
                        let moved = try add(value, delta)
                        guard wide == 8 || moved <= UInt64(UInt32.max) else { throw EditSource.unsupported("it would need a larger index") }
                        p.replaceSubrange(at..<at + wide, with: [UInt8].be(moved, wide)); changed = true
                    }
                }
                tfra.payload = p
            }
            if changed {
                let body = [UInt8](parsed.bytes.dropFirst(8))
                // A box with a 64-bit size inside would come out shorter than it was.
                guard body.count == original.count else { throw EditSource.unsupported("its fragments are written in an unusual way") }
                plan.replace(box.offset + box.header, box.size - box.header, with: body)
            }
        }
    }

    // MARK: Tags

    /// The names each field goes by: the iTunes list atom, QuickTime's user data atom and QuickTime's metadata keys.
    private static let fields: [String: (item: String, keys: [String])] = [
        "title": ("\u{A9}nam", ["title", "com.apple.quicktime.title", "com.apple.quicktime.displayname"]),
        "artist": ("\u{A9}ART", ["artist", "com.apple.quicktime.artist"]),
        "album": ("\u{A9}alb", ["album", "com.apple.quicktime.album"]),
        "date": ("\u{A9}day", ["date", "com.apple.quicktime.year"]),
        "track": ("trkn", ["track"]),
        "comment": ("\u{A9}cmt", ["comment", "com.apple.quicktime.comment"]),
    ]
    /// Other places the same field may already be written; they are updated with it so no old value shows through.
    private static let aliases: [String: [String]] = ["track": ["\u{A9}trk"], "date": ["yrrc"], "title": ["titl"]]

    private static func dataBox(type: UInt64, _ value: [UInt8]) -> Box { Box("data", payload: .be(type, 4) + .be(0, 4) + value) }

    private static func item(_ key: String, _ name: String, _ value: String) -> Box {
        if key == "track" {
            let parts = value.split(separator: "/", omittingEmptySubsequences: false).map { UInt16($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count <= 2, let number = parts[0], parts.count == 1 || parts[1] != nil {
                let total = parts.count == 2 ? parts[1]! : 0
                return Box("trkn", children: [dataBox(type: 0, [0, 0] + .be(UInt64(number), 2) + .be(UInt64(total), 2) + [0, 0])])
            }
            return Box("\u{A9}trk", children: [dataBox(type: 1, [UInt8](value.utf8))])
        }
        return Box(name, children: [dataBox(type: 1, [UInt8](value.utf8))])
    }

    private static func userText(_ name: String, _ value: String) -> Box? {
        let text = [UInt8](value.utf8)
        guard text.count <= Int(UInt16.max) else { return nil }
        return Box(name, payload: .be(UInt64(text.count), 2) + .be(0x55C4, 2) + text)
    }

    private static func handler(_ meta: Box) -> String? {
        guard let p = meta.child("hdlr")?.payload, p.count >= 12 else { return nil }
        return p.ascii(8, 4)
    }

    private static func keyNames(_ meta: Box) -> [String] {
        guard let p = meta.child("keys")?.payload, p.count >= 8 else { return [] }
        var names: [String] = []
        var at = 8
        for _ in 0..<min(Int(p.be(4, 4)), 10_000) {
            guard at + 8 <= p.count else { break }
            let size = Int(p.be(at, 4))
            guard size >= 8, at + size <= p.count else { break }
            names.append(String(decoding: p[at + 8..<at + size], as: UTF8.self))
            at += size
        }
        return names
    }

    /// The children of an `ilst` as boxes: every item holds `data` boxes, which the generic parser leaves as payload.
    private static func items(_ ilst: Box) -> [Box] {
        if let children = ilst.children { return children }
        let holder = Box("ilst", children: [])
        let p = ilst.payload
        var at = 0
        while at + 8 <= p.count {
            let size = Int(p.be(at, 4))
            guard size >= 8, at + size <= p.count else { break }
            holder.add(Box(p.ascii(at + 4, 4), payload: Array(p[at + 8..<at + size])))
            at += size
        }
        ilst.tail = Array(p[at...])
        ilst.payload = []
        ilst.children = holder.children
        return holder.children ?? []
    }

    private static func editTags(_ moov: Box, edit: TagEdit, quickTime: Bool, losses: inout [String]) {
        var udta = moov.child("udta")
        // User data can hold two lists: QuickTime's keys as FFmpeg writes them, and beside them the iTunes list an earlier edit added.
        let metas = moov.all("meta") + (udta?.all("meta") ?? [])
        let listed = metas.first { handler($0) == "mdir" }
        let keyed = metas.filter { handler($0) == "mdta" }
        var written = Set<String>()

        func ensureUserData() -> Box {
            if let udta { return udta }
            let made = Box("udta", children: [])
            moov.add(made); udta = made
            return made
        }
        func ensureList() -> Box {
            if let meta = listed ?? ensureUserData().all("meta").first(where: { handler($0) == "mdir" }) {
                if let ilst = meta.child("ilst") { _ = items(ilst); return ilst }
                let ilst = Box("ilst", children: [])
                meta.add(ilst)
                return ilst
            }
            var head = [UInt8](repeating: 0, count: 8)
            head += [UInt8].latin("mdirappl")
            head += [UInt8](repeating: 0, count: 9)
            let hdlr = Box("hdlr", payload: head)
            let ilst = Box("ilst", children: [])
            ensureUserData().add(Box("meta", prefix: .be(0, 4), children: [hdlr, ilst]))
            return ilst
        }

        for (key, value) in edit.changes {
            guard let field = fields[key] else { continue }
            let names = [field.item] + (aliases[key] ?? [])
            // Where it already is, in every place: replaced (or removed when the value is empty).
            if let ilst = listed?.child("ilst") {
                var list = items(ilst)
                if let at = list.firstIndex(where: { names.contains($0.type) }) {
                    list.removeAll { names.contains($0.type) }
                    if !value.isEmpty { list.insert(item(key, field.item, value), at: min(at, list.count)); written.insert(key) }
                    ilst.children = list
                }
            }
            if let udta {
                var list = udta.children ?? []
                if let at = list.firstIndex(where: { names.contains($0.type) }) {
                    list.removeAll { names.contains($0.type) }
                    if !value.isEmpty, let text = userText(key == "track" ? "\u{A9}trk" : field.item, value) { list.insert(text, at: min(at, list.count)); written.insert(key) }
                    udta.children = list
                }
            }
            for meta in keyed {
                guard let ilst = meta.child("ilst") else { continue }
                let names = keyNames(meta)
                var list = items(ilst)
                let wanted = Set(names.enumerated().filter { field.keys.contains($0.element.lowercased()) }.map { String([UInt8].be(UInt64($0.offset + 1), 4).map { Character(UnicodeScalar($0)) }) })
                guard list.contains(where: { wanted.contains($0.type) }) else { continue }
                if value.isEmpty { list.removeAll { wanted.contains($0.type) } }
                else {
                    for box in list where wanted.contains(box.type) { box.children = nil; box.payload = dataBox(type: 1, [UInt8](value.utf8)).bytes }
                    written.insert(key)
                }
                ilst.children = list
            }
            // Not there yet: added where this kind of file keeps it.
            if !value.isEmpty, !written.contains(key) {
                if quickTime, listed == nil, let text = userText(key == "track" ? "\u{A9}trk" : field.item, value) { ensureUserData().add(text) }
                else {
                    let ilst = ensureList()
                    ilst.add(item(key, field.item, value))
                }
            }
        }

        guard edit.touchesCover else { return }
        var existing: [Box] = []
        if let ilst = listed?.child("ilst") ?? udta?.child("meta")?.child("ilst") { existing = items(ilst).filter { $0.type == "covr" } }
        let pictures = existing.reduce(0) { total, box in
            var count = 0, at = 0
            let p = box.payload.isEmpty ? Array((box.children ?? []).flatMap(\.bytes)) : box.payload
            while at + 8 <= p.count { let size = Int(p.be(at, 4)); guard size >= 8 else { break }; if p.ascii(at + 4, 4) == "data" { count += 1 }; at += size }
            return total + count
        }
        if pictures > 1 { losses.append("\(pictures - 1) more cover picture\(pictures == 2 ? "" : "s")") }
        if existing.isEmpty, edit.newCover == nil { return }
        let ilst = ensureList()
        var list = items(ilst)
        let at = list.firstIndex { $0.type == "covr" } ?? list.count
        list.removeAll { $0.type == "covr" }
        if let cover = edit.newCover { list.insert(Box("covr", children: [dataBox(type: cover.isPNG ? 14 : 13, [UInt8](cover.data))]), at: min(at, list.count)) }
        ilst.children = list
    }

    // MARK: Chapters

    private static func trackID(_ trak: Box) -> UInt32? {
        guard let p = trak.child("tkhd")?.payload else { return nil }
        let at = p.first == 1 ? 20 : 12
        return p.count >= at + 4 ? UInt32(p.be(at, 4)) : nil
    }

    private static func mediaType(_ trak: Box) -> String? {
        guard let p = trak.path("mdia", "hdlr")?.payload, p.count >= 12 else { return nil }
        return p.ascii(8, 4)
    }

    /// Replaces the chapter list. Returns the new track's chunk offset box, to be filled once its position is known.
    private static func editChapters(_ moov: Box, chapters: [ChapterEdit], duration: Double, samples: inout [UInt8], losses: inout [String]) throws -> Box? {
        var chapterIDs = Set<UInt32>()
        for trak in moov.all("trak") {
            guard let tref = trak.child("tref") else { continue }
            for chap in tref.all("chap") {
                for i in stride(from: 0, to: chap.payload.count - 3, by: 4) { chapterIDs.insert(UInt32(chap.payload.be(i, 4))) }
                tref.remove(chap)
            }
            if tref.children?.isEmpty == true { trak.remove(tref) }
        }
        var lists = 0, subtitles = false
        var pictures: [UInt32] = []
        for trak in moov.all("trak") {
            guard let number = trackID(trak), chapterIDs.contains(number) else { continue }
            let kind = mediaType(trak) ?? ""
            if ["text", "sbtl"].contains(kind) {
                lists += 1
                subtitles = subtitles || kind == "sbtl" || (trak.child("tkhd")?.payload).map({ $0.count > 3 && $0[3] & 1 == 1 }) == true
                moov.remove(trak)
            } else {
                pictures.append(number)   // chapter pictures: the track stays, and the new chapter list names it again
            }
        }
        if lists > 1 { losses.append("chapter lists in other languages") }
        if subtitles { losses.append("the subtitle track that serves as chapter list") }
        if let udta = moov.child("udta") { udta.children?.removeAll { $0.type == "chpl" } }
        let pictureReferences = pictures.flatMap { [UInt8].be(UInt64($0), 4) }
        /// Sound and picture tracks name the chapter tracks.
        func refer(_ numbers: [UInt8]) {
            guard !numbers.isEmpty else { return }
            for trak in moov.all("trak") where ["vide", "soun"].contains(mediaType(trak) ?? "") && !(trackID(trak).map(pictures.contains) ?? false) {
                let chap = Box("chap", payload: numbers)
                if let tref = trak.child("tref") {
                    if tref.children == nil { tref.children = [] }
                    tref.add(chap)
                } else if let at = trak.children?.firstIndex(where: { $0.type == "mdia" }) {
                    trak.children?.insert(Box("tref", children: [chap]), at: at)
                }
            }
        }
        guard !chapters.isEmpty else { refer(pictureReferences); return nil }

        guard let mvhd = moov.child("mvhd"), mvhd.payload.count >= 100 else { throw EditSource.damaged }
        var header = mvhd.payload
        let long = header[0] == 1
        let movieScale = header.be(long ? 20 : 12, 4)
        guard movieScale > 0 else { throw EditSource.damaged }
        let nextAt = header.count - 4
        var id = UInt32(header.be(nextAt, 4))
        let used = moov.all("trak").compactMap(trackID)
        if id == 0 || id == UInt32.max || used.contains(id) { id = (used.max() ?? 0) &+ 1 }
        guard id != 0, id < UInt32.max else { throw EditSource.damaged }
        header.replaceSubrange(nextAt..<nextAt + 4, with: [UInt8].be(UInt64(id + 1), 4))
        mvhd.payload = header

        guard duration.isFinite, duration < 1e12, chapters.allSatisfy({ $0.start >= 0 && $0.start < 1e12 }) else { throw EditSource.damaged }
        let lead = UInt64((chapters[0].start * 1000).rounded())
        let end = UInt64((max(duration, chapters.last!.start) * 1000).rounded())
        var deltas: [UInt64] = [], sizes: [UInt64] = []
        for (i, chapter) in chapters.enumerated() {
            let start = UInt64((chapter.start * 1000).rounded())
            let next = i + 1 < chapters.count ? UInt64((chapters[i + 1].start * 1000).rounded()) : max(end, start + 1)
            deltas.append(next - start)
            var title = [UInt8](chapter.title.utf8)
            if title.count > 0xFFFF { title = Array(title.prefix(0xFFFF)) }
            let sample = [UInt8].be(UInt64(title.count), 2) + title + .be(12, 4) + .latin("encd") + .be(0x100, 4)
            sizes.append(UInt64(sample.count))
            samples += sample
        }
        let media = end > lead ? end - lead : 1
        let (scaled, tooLong) = media.multipliedReportingOverflow(by: movieScale), (scaledLead, tooLate) = lead.multipliedReportingOverflow(by: movieScale)
        guard !tooLong, !tooLate, scaled / 1000 < UInt64(Int64.max), scaledLead / 1000 < UInt64(Int64.max) else { throw EditSource.damaged }
        let movieLength = scaled / 1000, movieLead = scaledLead / 1000

        let matrix = [UInt8].be(0x10000, 4) + .be(0, 4) + .be(0, 4) + .be(0, 4) + .be(0x10000, 4) + .be(0, 4) + .be(0, 4) + .be(0, 4) + .be(0x4000_0000, 4)
        let tkhd = Box("tkhd", payload: [1, 0, 0, 2] + .be(0, 8) + .be(0, 8) + .be(UInt64(id), 4) + .be(0, 4) + .be(movieLength + movieLead, 8)
                       + .be(0, 8) + .be(0, 2) + .be(0, 2) + .be(0, 2) + .be(0, 2) + matrix + .be(0, 4) + .be(0, 4))
        let mdhd = Box("mdhd", payload: [1, 0, 0, 0] + .be(0, 8) + .be(0, 8) + .be(1000, 4) + .be(media, 8) + .be(0x55C4, 2) + .be(0, 2))
        let hdlr = Box("hdlr", payload: .be(0, 4) + .latin("mhlr") + .latin("text") + .be(0, 12) + [12] + .latin("Chapter text"))
        var mediaInfo: [UInt8] = [0, 0, 0, 0, 0, 0x40]
        mediaInfo += [0x80, 0, 0x80, 0, 0x80, 0, 0, 0, 0, 0]
        let gmin = Box("gmin", payload: mediaInfo)
        let text = Box("text", payload: matrix)
        let dref = Box("dref", payload: .be(0, 4) + .be(1, 4) + .be(12, 4) + .latin("url ") + .be(1, 4))
        // A text sample description: reference index 1, centered, black on black, no box, font 1, no font name.
        var entry = [UInt8](repeating: 0, count: 6)
        entry += [0, 1, 0, 0, 0, 1]
        entry += [UInt8](repeating: 0, count: 39)
        let stsd = Box("stsd", payload: .be(0, 4) + .be(1, 4) + .be(UInt64(entry.count + 8), 4) + .latin("text") + entry)
        let stts = Box("stts", payload: .be(0, 4) + .be(UInt64(deltas.count), 4) + deltas.flatMap { [UInt8].be(1, 4) + .be($0, 4) })
        let stsc = Box("stsc", payload: .be(0, 4) + .be(1, 4) + .be(1, 4) + .be(UInt64(deltas.count), 4) + .be(1, 4))
        let stsz = Box("stsz", payload: .be(0, 4) + .be(0, 4) + .be(UInt64(sizes.count), 4) + sizes.flatMap { [UInt8].be($0, 4) })
        let co64 = Box("co64", payload: .be(0, 4) + .be(1, 4) + .be(0, 8))
        let stbl = Box("stbl", children: [stsd, stts, stsc, stsz, co64])
        let minf = Box("minf", children: [Box("gmhd", payload: gmin.bytes + text.bytes), Box("dinf", payload: dref.bytes), stbl])
        var parts = [tkhd]
        if movieLead > 0 {
            let elst = Box("elst", payload: [1, 0, 0, 0] + .be(2, 4) + .be(movieLead, 8) + .be(UInt64.max, 8) + .be(0x10000, 4) + .be(movieLength, 8) + .be(0, 8) + .be(0x10000, 4))
            parts.append(Box("edts", children: [elst]))
        }
        parts.append(Box("mdia", children: [mdhd, hdlr, minf]))

        refer(.be(UInt64(id), 4) + pictureReferences)
        let lastTrak = moov.children?.lastIndex { $0.type == "trak" } ?? (moov.children?.count ?? 1) - 1
        moov.children?.insert(Box("trak", children: parts), at: lastTrak + 1)
        return co64
    }

    // MARK: Check

    /// Every position the movie box and the fragments name must be where the plan moved that byte to: chunks, encryption data, fragment
    /// bases and indexes. One that lies inside a rewritten part must lead to the same bytes there. Nil when they all do.
    static func positionFault(original: URL, new: URL, splices: [EditSplice], chaptersReplaced: Bool) throws -> String? {
        let a = try EditSource(original), b = try EditSource(new)
        let oldTop = try topLevel(a), newTop = try topLevel(b)
        let order = try EditSplicer.sorted(splices, size: a.size)
        func same(_ x: UInt64, _ y: UInt64, _ length: UInt64 = 16) throws -> Bool {
            var moved: Int64 = 0
            for splice in order {
                guard splice.start <= x else { break }
                if x - splice.start < splice.length {
                    let count = min(length, splice.start + splice.length - x)
                    return try y <= b.size && count <= b.size - y && a.data(x, count) == b.data(y, count)
                }
                moved += Int64(splice.replacement.count) - Int64(splice.length)
            }
            return try add(x, moved) == y
        }
        func movie(_ source: EditSource) throws -> Box {
            guard let top = try topLevel(source).first(where: { $0.type == "moov" }) else { throw EditSource.damaged }
            let bytes = try source.bytes(top.offset + top.header, top.size - top.header)
            let moov = Box("moov", children: [])
            try parse(bytes, 0, bytes.count, into: moov, depth: 1)
            return moov
        }
        func positions(_ box: Box) throws -> [UInt64] {
            let p = box.payload
            guard p.count >= 8 else { throw EditSource.damaged }
            let width = box.type == "co64" || (box.type == "saio" && p[0] != 0) ? 8 : 4
            let header = box.type == "saio" && p[3] & 1 == 1 ? 16 : 8
            guard p.count >= header else { throw EditSource.damaged }
            let count = Int(p.be(header - 4, 4))
            guard count <= (p.count - header) / width else { throw EditSource.damaged }
            return (0..<count).map { p.be(header + $0 * width, width) }
        }
        let before = try movie(a), after = try movie(b)
        let chapterLists = Set(before.all("trak").flatMap { $0.child("tref")?.all("chap") ?? [] }
            .flatMap { chap in stride(from: 0, to: chap.payload.count - 3, by: 4).map { UInt32(chap.payload.be($0, 4)) } })
        var tracks: [UInt32: Box] = [:]
        for trak in after.all("trak") { if let number = trackID(trak) { tracks[number] = trak } }
        for trak in before.all("trak") {
            guard let number = trackID(trak), let other = tracks[number] else { continue }   // a chapter list that was replaced
            let elsewhere = try dataElsewhere(trak)
            // The old chapter list's titles are replaced, not moved.
            if chaptersReplaced, chapterLists.contains(number), ["text", "sbtl"].contains(mediaType(trak) ?? "") { continue }
            for box in trak.path("mdia", "minf", "stbl")?.children ?? [] where ["stco", "co64", "saio"].contains(box.type) {
                guard let match = other.path("mdia", "minf", "stbl")?.child(box.type) else { return "a track lost its positions" }
                let x = try positions(box), y = try positions(match)
                let length: UInt64 = box.type == "saio" ? 8 : 16
                guard x.count == y.count, try elsewhere ? x == y : zip(x, y).allSatisfy({ try same($0, $1, length) }) else {
                    return box.type == "saio" ? "its encryption data would no longer be found" : "a position no longer leads to the same data"
                }
            }
        }
        for type in ["moof", "sidx"] {
            let x = oldTop.filter { $0.type == type }, y = newTop.filter { $0.type == type }
            guard x.count == y.count else { return "a part of it is missing" }
            for (one, two) in zip(x, y) {
                let body = try a.bytes(one.offset + one.header, one.size - one.header), next = try b.bytes(two.offset + two.header, two.size - two.header)
                if type == "sidx" {
                    guard body.count >= 24 else { throw EditSource.damaged }
                    let wide = body[0] != 0
                    guard body.count >= (wide ? 32 : 24) else { throw EditSource.damaged }
                    let first = wide ? body.be(20, 8) : body.be(16, 4), other = wide ? next.be(20, 8) : next.be(16, 4)
                    guard try same(add(one.end, signed(first)), add(two.end, signed(other))) else { return "its segment index points elsewhere" }
                    continue
                }
                let p = Box("moof", children: []), q = Box("moof", children: [])
                try parse(body, 0, body.count, into: p, depth: 1)
                try parse(next, 0, next.count, into: q, depth: 1)
                for (s, t) in zip(p.all("traf"), q.all("traf")) {
                    guard let s = s.child("tfhd"), let t = t.child("tfhd"), s.payload.count >= 16, t.payload.count >= 16, s.payload[3] & 1 == 1 else { continue }
                    guard try same(s.payload.be(8, 8), t.payload.be(8, 8)) else { return "a fragment points elsewhere" }
                }
            }
        }
        /// The fragment index: every entry names a fragment.
        func listed(_ source: EditSource, _ top: [TopBox]) throws -> [UInt64] {
            var out: [UInt64] = []
            for box in top where box.type == "mfra" {
                let body = try source.bytes(box.offset + box.header, box.size - box.header)
                let parsed = Box("mfra", children: [])
                try parse(body, 0, body.count, into: parsed, depth: 1)
                for tfra in parsed.all("tfra") {
                    let p = tfra.payload
                    guard p.count >= 16 else { throw EditSource.damaged }
                    let wide = p[0] == 1 ? 8 : 4, lengths = Int(p[11])
                    let entry = wide * 2 + ((lengths >> 4) & 3) + 1 + ((lengths >> 2) & 3) + 1 + (lengths & 3) + 1
                    let count = Int(p.be(12, 4))
                    guard count <= (p.count - 16) / entry else { throw EditSource.damaged }
                    out += (0..<count).map { p.be(16 + $0 * entry + wide, wide) }
                }
            }
            return out
        }
        let x = try listed(a, oldTop), y = try listed(b, newTop)
        guard x.count == y.count, try zip(x, y).allSatisfy({ try same($0, $1) }) else { return "the fragment index points elsewhere" }
        return nil
    }

    /// What the new movie box must still hold, box for box: every track that is not a chapter list, without its file positions.
    static func trackFacts(_ source: EditSource) throws -> [[UInt8]] {
        guard let moovTop = try topLevel(source).first(where: { $0.type == "moov" }) else { throw EditSource.damaged }
        let original = try source.bytes(moovTop.offset + moovTop.header, moovTop.size - moovTop.header)
        let moov = Box("moov", children: [])
        try parse(original, 0, original.count, into: moov, depth: 1)
        var chapterIDs = Set<UInt32>()
        for trak in moov.all("trak") {
            for chap in trak.child("tref")?.all("chap") ?? [] {
                for i in stride(from: 0, to: chap.payload.count - 3, by: 4) { chapterIDs.insert(UInt32(chap.payload.be(i, 4))) }
            }
        }
        return moov.all("trak").filter { !(trackID($0).map(chapterIDs.contains) == true && ["text", "sbtl"].contains(mediaType($0) ?? "")) }.map { trak in
            trak.remove(trak.child("tref") ?? Box("none"))
            if let stbl = trak.path("mdia", "minf", "stbl") { stbl.children?.removeAll { ["stco", "co64", "saio"].contains($0.type) } }
            return trak.bytes
        }
    }
}
