import Foundation
import zlib

/// MKV: only the title, the tags, the chapter list and the cover attachment are rewritten. Tracks, clusters, every other attachment
/// and every element this code does not know stay byte for byte. Positions that move are corrected in the seek index and the cue index.
enum MatroskaEditor {
    enum ID {
        static let ebml: UInt64 = 0x1A45_DFA3, segment: UInt64 = 0x1853_8067
        static let seekHead: UInt64 = 0x114D_9B74, seek: UInt64 = 0x4DBB, seekID: UInt64 = 0x53AB, seekPosition: UInt64 = 0x53AC
        static let info: UInt64 = 0x1549_A966, title: UInt64 = 0x7BA9
        static let tracks: UInt64 = 0x1654_AE6B, cluster: UInt64 = 0x1F43_B675, cues: UInt64 = 0x1C53_BB6B
        static let chapters: UInt64 = 0x1043_A770, attachments: UInt64 = 0x1941_A469, tags: UInt64 = 0x1254_C367
        static let void: UInt64 = 0xEC, crc: UInt64 = 0xBF
        static let edition: UInt64 = 0x45B9, editionOrdered: UInt64 = 0x45DD, editionUID: UInt64 = 0x45BC
        static let atom: UInt64 = 0xB6, atomUID: UInt64 = 0x73C4, atomStart: UInt64 = 0x91, atomEnd: UInt64 = 0x92, display: UInt64 = 0x80, chapString: UInt64 = 0x85, chapLanguage: UInt64 = 0x437C
        static let attachedFile: UInt64 = 0x61A7, fileName: UInt64 = 0x466E, fileMime: UInt64 = 0x4660, fileData: UInt64 = 0x465C, fileUID: UInt64 = 0x46AE
        static let tag: UInt64 = 0x7373, targets: UInt64 = 0x63C0, simpleTag: UInt64 = 0x67C8, tagName: UInt64 = 0x45A3, tagString: UInt64 = 0x4487
        static let cuePoint: UInt64 = 0xBB, cueTrackPositions: UInt64 = 0xB7, cueClusterPosition: UInt64 = 0xF1, cueCodecState: UInt64 = 0xEA, cueReference: UInt64 = 0xDB
        static let clusterPosition: UInt64 = 0xA7, simpleBlock: UInt64 = 0xA3, blockGroup: UInt64 = 0xA0
        static let targetType: UInt64 = 0x68CA, trackUIDTarget: UInt64 = 0x63C5, editionTarget: UInt64 = 0x63C9, chapterTarget: UInt64 = 0x63C4, attachmentTarget: UInt64 = 0x63C6
        static let level1: Set<UInt64> = [seekHead, info, tracks, cluster, cues, chapters, attachments, tags, segment, ebml]
    }

    struct Element {
        var id: UInt64
        var offset: Int
        var header: Int
        var size: Int
        var body: Range<Int> { offset + header..<offset + header + size }
        var end: Int { offset + header + size }
    }

    // MARK: EBML

    static func vint(_ bytes: [UInt8], _ at: Int, id: Bool) -> (value: UInt64, width: Int, unknown: Bool)? {
        guard at < bytes.count, bytes[at] != 0 else { return nil }
        let width = bytes[at].leadingZeroBitCount + 1
        guard width <= (id ? 4 : 8), at + width <= bytes.count else { return nil }
        var value = bytes.be(at, width)
        if id { return (value, width, false) }
        value &= (UInt64(1) << UInt64(7 * width)) - 1
        return (value, width, value == (UInt64(1) << UInt64(7 * width)) - 1)
    }

    static func children(_ bytes: [UInt8]) throws -> [Element] {
        var out: [Element] = []
        var at = 0
        while at < bytes.count {
            guard let id = vint(bytes, at, id: true), let size = vint(bytes, at + id.width, id: false), !size.unknown,
                  size.value <= UInt64(bytes.count - at - id.width - size.width) else { throw EditSource.damaged }
            out.append(Element(id: id.value, offset: at, header: id.width + size.width, size: Int(size.value)))
            at = out.last!.end
        }
        return out
    }

    private static func idBytes(_ id: UInt64) -> [UInt8] { .be(id, (64 - id.leadingZeroBitCount + 7) / 8) }

    static func element(_ id: UInt64, _ body: [UInt8]) -> [UInt8] {
        var width = 1
        while UInt64(body.count) >= (UInt64(1) << UInt64(7 * width)) - 1 { width += 1 }
        return idBytes(id) + .be(UInt64(body.count) | UInt64(1) << UInt64(7 * width), width) + body
    }

    static func uint(_ id: UInt64, _ value: UInt64, width: Int? = nil) -> [UInt8] {
        element(id, .be(value, width ?? max(1, (64 - value.leadingZeroBitCount + 7) / 8)))
    }

    static func string(_ id: UInt64, _ value: String) -> [UInt8] { element(id, [UInt8](value.utf8)) }

    /// An empty filler exactly `length` bytes long (0, or at least 2).
    static func void(_ length: Int) -> [UInt8] {
        guard length >= 2 else { return [] }
        if length < 10 { return [UInt8(ID.void), 0x80 | UInt8(length - 2)] + [UInt8](repeating: 0, count: length - 2) }
        return [UInt8(ID.void), 0x01] + .be(UInt64(length - 9), 7) + [UInt8](repeating: 0, count: length - 9)
    }

    private static func body(_ bytes: [UInt8], _ element: Element) -> [UInt8] { Array(bytes[element.body]) }
    private static func whole(_ bytes: [UInt8], _ element: Element) -> [UInt8] { Array(bytes[element.offset..<element.end]) }
    private static func first(_ bytes: [UInt8], _ id: UInt64) throws -> [UInt8]? { try children(bytes).first { $0.id == id }.map { body(bytes, $0) } }
    private static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }

    // MARK: Layout

    /// One level-1 element of the segment.
    struct Part {
        var id: UInt64
        /// Position and length in the original file (nil for a new element).
        var at: UInt64?
        var length: UInt64 = 0
        var header: Int = 0
        /// New bytes; nil keeps the original ones.
        var bytes: [UInt8]?
        var newLength: UInt64 { bytes.map { UInt64($0.count) } ?? length }
    }

    struct Layout {
        var segmentAt: UInt64
        var dataStart: UInt64
        var sizeWidth: Int
        /// nil when the segment's size is left open.
        var segmentSize: UInt64?
        var parts: [Part]
    }

    private static func header(_ source: EditSource, _ at: UInt64) throws -> (id: UInt64, width: Int, size: UInt64, sizeWidth: Int, unknown: Bool) {
        let head = try source.bytes(at, min(12, source.size - at))
        guard let id = vint(head, 0, id: true), let size = vint(head, id.width, id: false) else { throw EditSource.damaged }
        return (id.value, id.width, size.value, size.width, size.unknown)
    }

    static func layout(_ source: EditSource) throws -> Layout {
        let first = try header(source, 0)
        guard first.id == ID.ebml, !first.unknown, first.size < source.size else { throw EditSource.damaged }
        var at = UInt64(first.width + first.sizeWidth) + first.size
        let segment = try header(source, at)
        guard segment.id == ID.segment else { throw EditSource.damaged }
        let dataStart = at + UInt64(segment.width + segment.sizeWidth)
        let end = segment.unknown ? source.size : dataStart + segment.size
        guard end <= source.size else { throw EditSource.damaged }
        guard end == source.size else { throw EditSource.unsupported("more than one part is stored in it") }
        var layout = Layout(segmentAt: at, dataStart: dataStart, sizeWidth: segment.sizeWidth, segmentSize: segment.unknown ? nil : segment.size, parts: [])
        at = dataStart
        while at < end {
            let h = try header(source, at)
            let headerLength = h.width + h.sizeWidth
            var length: UInt64
            if h.unknown {
                // A cluster left open (a live recording): it runs until the next level-1 element.
                guard h.id == ID.cluster else { throw EditSource.damaged }
                var inner = at + UInt64(headerLength)
                while inner < end {
                    let child = try header(source, inner)
                    if ID.level1.contains(child.id) { break }
                    guard !child.unknown, child.size <= end - inner - UInt64(child.width + child.sizeWidth) else { throw EditSource.damaged }
                    inner += UInt64(child.width + child.sizeWidth) + child.size
                }
                length = inner - at
            } else {
                guard h.size <= end - at - UInt64(headerLength) else { throw EditSource.damaged }
                length = UInt64(headerLength) + h.size
            }
            layout.parts.append(Part(id: h.id, at: at, length: length, header: headerLength))
            at += length
            guard layout.parts.count < 2_000_000 else { throw EditSource.unsupported("it has too many parts") }
        }
        return layout
    }

    static func content(_ source: EditSource, _ part: Part) throws -> [UInt8] {
        guard let at = part.at else { throw EditSource.damaged }
        return try source.bytes(at + UInt64(part.header), part.length - UInt64(part.header))
    }

    // MARK: Planning

    /// `audio`: a music file (.mka), whose own tags may sit at the song's level instead of the film's.
    static func plan(_ source: EditSource, edit: TagEdit, audio: Bool = false) throws -> EditPlan {
        var layout = try layout(source)
        guard let firstCluster = layout.parts.firstIndex(where: { $0.id == ID.cluster }) else { throw EditSource.damaged }
        var plan = EditPlan()
        var changed: [UInt64: [UInt8]?] = [:]   // element id → new element (nil: removed)

        func current(_ id: UInt64) throws -> [[UInt8]] { try layout.parts.filter { $0.id == id }.map { try content(source, $0) } }
        /// One element replaces all of an id's elements.
        func set(_ id: UInt64, _ new: [UInt8]?) { changed[id] = .some(new) }

        if let title = edit.value("title") {
            guard let info = try current(ID.info).first else { throw EditSource.damaged }
            var body: [UInt8] = []
            for child in try children(info) where child.id != ID.title && child.id != ID.crc && child.id != ID.void { body += whole(info, child) }
            if !title.isEmpty { body += string(ID.title, title) }
            set(ID.info, element(ID.info, body))
        }

        var goneChapterUIDs = Set<[UInt8]>()
        if let chapters = edit.chapters {
            let (new, gone, losses) = try chapterElement(try current(ID.chapters), chapters: chapters, duration: edit.duration)
            goneChapterUIDs = gone
            plan.losses += losses
            set(ID.chapters, new)
        }

        let tagElements = try current(ID.tags)
        if !edit.changes.isEmpty || !goneChapterUIDs.isEmpty {
            let (new, changedTags, lost) = try tagElement(tagElements, edit: edit, goneChapters: goneChapterUIDs, audio: audio)
            plan.losses += lost
            if changedTags { set(ID.tags, new) }
        }

        if edit.touchesCover {
            let (new, extra) = try attachmentElement(try current(ID.attachments), edit: edit)
            if extra > 0 { plan.losses.append("\(extra) more cover picture\(extra == 1 ? "" : "s")") }
            set(ID.attachments, new)
        }
        if changed.isEmpty { return plan }
        try arrange(source, layout: &layout, firstCluster: firstCluster, changed: changed, into: &plan)
        return plan
    }

    /// Puts the new elements in place. The clusters do not move unless the elements before them no longer fit where they were.
    private static func arrange(_ source: EditSource, layout: inout Layout, firstCluster: Int, changed: [UInt64: [UInt8]?], into plan: inout EditPlan) throws {
        var head = Array(layout.parts[..<firstCluster])
        var tail = Array(layout.parts[firstCluster...])
        let headStart = layout.dataStart
        let headLength = (tail[0].at ?? headStart) - headStart
        var appended: [Part] = []
        var handled = Set<UInt64>()

        for i in head.indices {
            guard let new = changed[head[i].id] else { continue }
            let id = head[i].id
            if let new, !handled.contains(id) { head[i].bytes = new } else { head[i].bytes = [] }
            handled.insert(id)
        }
        // Behind the clusters an element keeps its place only as filler (nothing before it may move); the new one goes to the end.
        for i in tail.indices {
            guard let new = changed[tail[i].id] else { continue }
            let id = tail[i].id
            let isLast = i == tail.count - 1
            tail[i].bytes = isLast ? [] : void(Int(tail[i].length))
            if let new, !handled.contains(id) { appended.append(Part(id: id, bytes: new)) }
            handled.insert(id)
        }
        for (id, new) in changed where !handled.contains(id) {
            guard let new else { continue }
            if id == ID.info { throw EditSource.damaged }
            head.append(Part(id: id, bytes: new))
        }

        // The seek index is rewritten below; old filler is dropped.
        let oldSeek = head.first { $0.id == ID.seekHead }
        var seekEntries: [(id: UInt64, old: UInt64?)] = []
        if let oldSeek {
            let body = try content(source, oldSeek)
            for entry in try children(body) where entry.id == ID.seek {
                let inner = Array(body[entry.body])
                guard let id = try first(inner, ID.seekID), let position = try first(inner, ID.seekPosition), id.count <= 4, position.count <= 8 else { continue }
                seekEntries.append((id.be(0, id.count), position.be(0, position.count)))
            }
        }
        head.removeAll { $0.id == ID.void || $0.id == ID.crc || ($0.bytes?.isEmpty == true) }

        // Does it fit before the clusters? If not, the movable elements go to the end, largest first. The seek indexes and the cue
        // index name positions, so they are written again from where everything ends up, and that can change their size: repeat
        // until nothing changes.
        func seekEntry(_ id: UInt64, _ position: UInt64) -> [UInt8] { element(ID.seek, element(ID.seekID, idBytes(id)) + uint(ID.seekPosition, position, width: 8)) }
        func seekSize(_ entries: [(id: UInt64, old: UInt64?)]) -> UInt64 { UInt64(element(ID.seekHead, entries.flatMap { seekEntry($0.id, 0) }).count) }
        /// The elements the seek index names: what it named before (if still there) and the parts of the header that are new or moved.
        func targets() -> [(id: UInt64, old: UInt64?)] {
            var out: [(id: UInt64, old: UInt64?)] = []
            for entry in seekEntries where changed[entry.id] == nil { out.append(entry) }
            for id in [ID.info, ID.tracks, ID.chapters, ID.attachments, ID.tags, ID.cues] {
                // An unchanged element behind the clusters that the index did not name stays unnamed: naming it would change what players see.
                let present = head.contains { $0.id == id } || appended.contains { $0.id == id }
                if present, !out.contains(where: { $0.id == id }) { out.append((id, nil)) }
            }
            return out
        }
        func needsSeek() -> Bool { oldSeek != nil || !appended.isEmpty }

        var rewritten: [UInt64: [UInt8]] = [:]   // original position of an index → its new bytes
        func length(_ part: Part) -> UInt64 { part.at.flatMap { rewritten[$0] }.map { UInt64($0.count) } ?? part.newLength }
        func headSize() -> UInt64 {
            (needsSeek() ? seekSize(targets()) : 0) + head.filter { $0.id != ID.seekHead || $0.at != oldSeek?.at }.reduce(0) { $0 + length($1) }
        }
        func fits() -> Bool { let size = headSize(); return size == headLength || size + 2 <= headLength }

        var delta: UInt64 = 0
        var headOrder: [Part] = []
        var padding: [UInt8] = []
        var moved: [UInt64: UInt64] = [:]     // old position → new position, both from the start of the segment's data
        var newPosition: [UInt64: UInt64] = [:]   // element id → first new position
        var total: UInt64 = 0
        var stood: [UInt64: UInt64] = [:]   // original position → element id
        for part in layout.parts { if let at = part.at { stood[at - headStart] = part.id } }
        /// Where an index entry that named element `id` at `old` has to point now; nil when that element is gone. An entry that was
        /// already wrong is pointed at the element it names.
        func position(_ id: UInt64, _ old: UInt64) -> UInt64? {
            if changed[id] != nil { return newPosition[id] }
            return (stood[old] == id ? moved[old] : newPosition[id]) ?? old
        }
        var settled = false
        for _ in 0..<8 where !settled {
            while !fits() {
                guard let move = head.indices.filter({ [ID.tags, ID.attachments, ID.chapters].contains(head[$0].id) }).max(by: { length(head[$0]) < length(head[$1]) }) else { break }
                appended.append(head.remove(at: move))
            }
            let size = headSize()
            // What the elements behind the header move by (0 whenever everything fits where it was).
            delta = fits() ? 0 : size + 4096 - headLength
            padding = void(Int(headLength + delta - size))
            moved = [:]; newPosition = [:]
            var cursor: UInt64 = needsSeek() ? seekSize(targets()) : 0
            headOrder = head.filter { $0.id != ID.seekHead || $0.at != oldSeek?.at }
            for part in headOrder {
                if let at = part.at { moved[at - headStart] = cursor }
                if newPosition[part.id] == nil { newPosition[part.id] = cursor }
                cursor += length(part)
            }
            cursor += UInt64(padding.count)
            for part in tail {
                if let old = part.at { moved[old - headStart] = cursor }
                if newPosition[part.id] == nil, part.bytes?.first != UInt8(ID.void), part.bytes?.isEmpty != true { newPosition[part.id] = cursor }
                cursor += length(part)
            }
            for part in appended {
                if let old = part.at { moved[old - headStart] = cursor }
                if newPosition[part.id] == nil { newPosition[part.id] = cursor }
                cursor += length(part)
            }
            total = cursor

            var next: [UInt64: [UInt8]] = [:]
            for part in headOrder + tail + appended where part.bytes == nil && (part.id == ID.cues || part.id == ID.seekHead) {
                guard let at = part.at else { continue }
                let body = try content(source, part)
                let new: [UInt8]?
                if part.id == ID.cues { new = try cues(body, moved: moved) } else { new = try remapped(body, position: position) }
                if let new { next[at] = new }
            }
            settled = next == rewritten
            rewritten = next
        }
        guard settled, fits() || delta > 0 else { throw EditSource.unsupported("its indexes cannot be brought up to date") }

        var seek: [UInt8] = []
        if needsSeek() {
            var entries: [UInt8] = []
            for target in targets() {
                guard let place = target.old.map({ position(target.id, $0) }) ?? newPosition[target.id] else { continue }
                entries += seekEntry(target.id, place)
            }
            seek = element(ID.seekHead, entries)
            // An entry for an element that is gone leaves a hole, filled so that nothing behind it shifts.
            seek += void(Int(seekSize(targets())) - seek.count)
            guard UInt64(seek.count) == seekSize(targets()) else { throw EditSource.unsupported("its indexes cannot be brought up to date") }
        }
        func written(_ part: Part) throws -> [UInt8]? { part.at.flatMap { rewritten[$0] } ?? part.bytes }
        let headBytes = try headOrder.reduce(into: seek) { out, part in
            if let bytes = try written(part) { out += bytes } else if let at = part.at { out += try source.bytes(at, part.length) }
        } + padding

        // Splices: the header as one piece (kept bytes inside it are written again), then what changed behind it.
        plan.replace(headStart, headLength, with: headBytes)
        for part in tail {
            if let at = part.at, let bytes = try written(part) { plan.replace(at, part.length, with: bytes) }
        }
        var end: [UInt8] = []
        for part in appended {
            if let bytes = try written(part) { end += bytes } else if let at = part.at { end += try source.bytes(at, part.length) }
        }
        if !end.isEmpty { plan.replace(source.size, 0, with: end) }
        for part in tail where part.id == ID.cluster && part.bytes == nil {
            guard let at = part.at, let new = moved[at - headStart], new != at - headStart else { continue }
            try moveClusterPosition(source, part, from: at - headStart, to: new, into: &plan)
        }
        if let old = layout.segmentSize, old != total {
            var width = layout.sizeWidth
            while total >= (UInt64(1) << UInt64(7 * width)) - 1 { width += 1 }
            guard width <= 8 else { throw EditSource.unsupported("it is too large") }
            plan.replace(headStart - UInt64(layout.sizeWidth), UInt64(layout.sizeWidth), with: .be(total | UInt64(1) << UInt64(7 * width), width))
        }
    }

    /// A cluster may say where it is (its Position element): that is brought up to date in place, with the cluster's checksum.
    private static func moveClusterPosition(_ source: EditSource, _ part: Part, from old: UInt64, to new: UInt64, into plan: inout EditPlan) throws {
        guard let at = part.at else { return }
        let bodyStart = at + UInt64(part.header), end = at + part.length
        var cursor = bodyStart
        var checksum: UInt64?
        while cursor < end {
            let child = try header(source, cursor)
            let headerLength = UInt64(child.width + child.sizeWidth)
            guard !child.unknown, headerLength + child.size <= end - cursor else { throw EditSource.damaged }   // a header can run past the cluster's end
            if child.id == ID.simpleBlock || child.id == ID.blockGroup { return }
            if child.id == ID.crc, cursor == bodyStart, child.size == 4 { checksum = cursor + headerLength }
            if child.id == ID.clusterPosition, child.size <= 8 {
                let value = try source.bytes(cursor + headerLength, child.size)
                guard value.be(0, value.count) == old else { return }
                guard child.size == 8 || new < UInt64(1) << (8 * child.size) else { throw EditSource.unsupported("its parts cannot say where they are any more") }
                let bytes = [UInt8].be(new, Int(child.size))
                plan.replace(cursor + headerLength, child.size, with: bytes)
                if let checksum {
                    guard part.length < EditSource.largestPiece else { throw EditSource.unsupported("a part of it is too large") }
                    var covered = try source.bytes(checksum + 4, end - checksum - 4)
                    covered.replaceSubrange(Int(cursor + headerLength - checksum - 4)..<Int(cursor + headerLength + child.size - checksum - 4), with: bytes)
                    plan.replace(checksum, 4, with: .le(UInt64(crc32(0, covered, uInt(covered.count))), 4))
                }
                return
            }
            cursor += headerLength + child.size
        }
    }

    /// Another seek index, with its positions brought up to date; nil when it already is.
    private static func remapped(_ body: [UInt8], position: (UInt64, UInt64) -> UInt64?) throws -> [UInt8]? {
        var out: [UInt8] = []
        var changed = false
        for entry in try children(body) where entry.id != ID.crc && entry.id != ID.void {
            let inner = Array(body[entry.body])
            guard entry.id == ID.seek, let id = try first(inner, ID.seekID), let old = try first(inner, ID.seekPosition), id.count <= 4, old.count <= 8 else {
                throw EditSource.unsupported("its second index is not written in the usual way")
            }
            let was = old.be(0, old.count)
            let place = position(id.be(0, id.count), was)
            if place != was { changed = true }
            if let place { out += element(ID.seek, element(ID.seekID, id) + uint(ID.seekPosition, place, width: 8)) }
        }
        return changed ? element(ID.seekHead, out) : nil
    }

    /// The cue index with the clusters' new positions; nil when none moved.
    private static func cues(_ body: [UInt8], moved: [UInt64: UInt64]) throws -> [UInt8]? {
        var out: [UInt8] = []
        var changed = false
        for point in try children(body) where point.id != ID.crc {
            guard point.id == ID.cuePoint else { out += whole(body, point); continue }
            let inner = Array(body[point.body])
            var rebuilt: [UInt8] = []
            for child in try children(inner) where child.id != ID.crc {
                guard child.id == ID.cueTrackPositions else { rebuilt += whole(inner, child); continue }
                let positions = Array(inner[child.body])
                var next: [UInt8] = []
                for field in try children(positions) where field.id != ID.crc {
                    if field.id == ID.cueCodecState, Array(positions[field.body]).contains(where: { $0 != 0 }) { throw EditSource.unsupported("its index stores codec positions") }
                    if field.id == ID.cueReference { throw EditSource.unsupported("its index refers from one part to another") }
                    guard field.id == ID.cueClusterPosition, field.size <= 8 else { next += whole(positions, field); continue }
                    let old = positions.be(field.body.lowerBound, field.size)
                    let value = moved[old] ?? old
                    if value != old { changed = true }
                    next += uint(ID.cueClusterPosition, value, width: max(field.size, (64 - value.leadingZeroBitCount + 7) / 8))
                }
                rebuilt += element(ID.cueTrackPositions, next)
            }
            out += element(ID.cuePoint, rebuilt)
        }
        return changed ? element(ID.cues, out) : nil
    }

    // MARK: Chapters, tags, attachments

    private static func chapterElement(_ old: [[UInt8]], chapters: [ChapterEdit], duration: Double) throws -> (new: [UInt8]?, gone: Set<[UInt8]>, losses: [String]) {
        var gone = Set<[UInt8]>()
        var editions = 0, ordered = false, extraNames = false, nested = false, other = false, languagesDiffer = false
        /// What the first edition says about itself (number, name, flags) and how the chapter names are marked (language, country).
        var editionFacts: [UInt8] = []
        var marks: [UInt8]?
        for body in old {
            for edition in try children(body) where edition.id == ID.edition {
                editions += 1
                let inner = Array(body[edition.body])
                for child in try children(inner) {
                    if child.id == ID.editionOrdered {
                        if inner[child.body].contains(where: { $0 != 0 }) { ordered = true; continue }
                    }
                    if editions == 1, child.id != ID.atom, child.id != ID.crc, child.id != ID.void { editionFacts += whole(inner, child) }
                    guard child.id == ID.atom else { continue }
                    let atom = Array(inner[child.body])
                    var displays = 0
                    for field in try children(atom) {
                        switch field.id {
                        case ID.atomUID: gone.insert(Array(atom[field.body]))
                        case ID.display:
                            displays += 1
                            let display = Array(atom[field.body])
                            var these: [UInt8] = []
                            for part in try children(display) where part.id != ID.chapString && part.id != ID.crc && part.id != ID.void { these += whole(display, part) }
                            if let marks, marks != these { languagesDiffer = true }
                            if marks == nil { marks = these }
                        case ID.atom: nested = true
                        case ID.atomStart, ID.atomEnd, ID.crc, ID.void: break
                        case 0x98 where !atom[field.body].contains { $0 != 0 }: break     // not hidden
                        case 0x4598 where atom[field.body].last == 1: break               // enabled
                        default: other = true
                        }
                    }
                    if displays > 1 { extraNames = true }
                }
            }
        }
        var losses: [String] = []
        if ordered { losses.append("the ordered chapter playback") }
        if editions > 1 { losses.append("\(editions - 1) more chapter edition\(editions == 2 ? "" : "s")") }
        if nested { losses.append("chapters inside chapters") }
        if extraNames { losses.append("chapter names in other languages") } else if languagesDiffer { losses.append("the different languages of the chapter names") }
        if other { losses.append("hidden or linked chapter settings") }
        guard !chapters.isEmpty else { return (nil, gone, losses) }
        guard duration.isFinite, duration < 1e10, chapters.allSatisfy({ $0.start >= 0 && $0.start < 1e10 }) else { throw EditSource.damaged }
        var atoms: [UInt8] = []
        for (i, chapter) in chapters.enumerated() {
            let start = UInt64((chapter.start * 1_000_000_000).rounded())
            let end = i + 1 < chapters.count ? UInt64((chapters[i + 1].start * 1_000_000_000).rounded()) : UInt64((max(duration, chapter.start) * 1_000_000_000).rounded())
            let uid = UInt64.random(in: 1...UInt64(Int64.max))
            var atom = uint(ID.atomUID, uid) + uint(ID.atomStart, start) + uint(ID.atomEnd, end)
            if !chapter.title.isEmpty { atom += element(ID.display, string(ID.chapString, chapter.title) + (marks ?? string(ID.chapLanguage, "und"))) }
            atoms += element(ID.atom, atom)
        }
        return (element(ID.chapters, element(ID.edition, editionFacts + atoms)), gone, losses)
    }

    /// The names a field goes by in Matroska tags.
    private static let names: [String: [String]] = [
        "title": ["TITLE"], "artist": ["ARTIST"], "album": ["ALBUM"], "date": ["DATE", "YEAR"], "track": ["PART_NUMBER", "TRACK"], "comment": ["COMMENT"],
    ]
    private static let written: [String: String] = ["artist": "ARTIST", "album": "ALBUM", "date": "DATE", "track": "PART_NUMBER", "comment": "COMMENT"]

    private struct TagTarget {
        /// How far up the collection the tag speaks: 50 (a film, an episode, an album) unless it says otherwise; 30 a song, 60 a season, 70 a series.
        var level: UInt64 = 50
        /// About one track, edition, chapter or attachment, not about the file.
        var narrow = false
        var chapter: [UInt8]?
    }

    private static func target(of tag: [UInt8]) throws -> TagTarget {
        var out = TagTarget()
        for part in try children(tag) where part.id == ID.targets {
            let targets = Array(tag[part.body])
            for field in try children(targets) {
                if field.id == ID.targetType, field.size <= 8 { out.level = targets.be(field.body.lowerBound, field.size) }
                if [ID.trackUIDTarget, ID.editionTarget, ID.chapterTarget, ID.attachmentTarget].contains(field.id), targets[field.body].contains(where: { $0 != 0 }) { out.narrow = true }
                if field.id == ID.chapterTarget { out.chapter = Array(targets[field.body]) }
            }
        }
        return out
    }

    /// The levels that are the file's own: the film's or episode's, or, in a music file that marks its songs, the song's.
    private static func ownLevels(_ old: [[UInt8]], audio: Bool) throws -> (levels: Set<UInt64>, song: Bool) {
        guard audio else { return ([50], false) }
        for body in old {
            for tag in try children(body) where tag.id == ID.tag {
                let target = try target(of: Array(body[tag.body]))
                if target.level == 30, !target.narrow { return ([30], true) }
            }
        }
        return ([50], false)
    }

    private static func name(of simpleTag: [UInt8]) throws -> String { try first(simpleTag, ID.tagName).map(text)?.uppercased() ?? "" }

    /// The tags with the edited fields taken out of the file's own entries and written again in one entry of their own. Entries about
    /// a series, a season or a single track stay as they are.
    private static func tagElement(_ old: [[UInt8]], edit: TagEdit, goneChapters: Set<[UInt8]>, audio: Bool) throws -> (new: [UInt8]?, changed: Bool, losses: [String]) {
        let remove = Set(edit.changes.flatMap { names[$0.key] ?? [] })
        let own = try ownLevels(old, audio: audio)
        var changed = false
        var lostChapterTags = false
        var out: [UInt8] = []
        for body in old {
            for tag in try children(body) where tag.id != ID.crc && tag.id != ID.void {
                guard tag.id == ID.tag else { out += whole(body, tag); continue }
                let inner = Array(body[tag.body])
                let target = try target(of: inner)
                if let chapter = target.chapter, goneChapters.contains(chapter) { lostChapterTags = true; changed = true; continue }
                if target.narrow || !own.levels.contains(target.level) { out += whole(body, tag); continue }
                var kept: [UInt8] = []
                var simple = 0, removed = false
                for part in try children(inner) where part.id != ID.crc {
                    if part.id == ID.simpleTag {
                        if remove.contains(try name(of: Array(inner[part.body]))) { removed = true; continue }
                        simple += 1
                    }
                    kept += whole(inner, part)
                }
                if removed { changed = true; if simple > 0 { out += element(ID.tag, kept) } }
                else { out += whole(body, tag) }
            }
        }
        var added: [UInt8] = []
        for change in edit.changes where !change.value.isEmpty {
            guard let name = written[change.key] else { continue }
            added += element(ID.simpleTag, string(ID.tagName, name) + string(ID.tagString, change.value))
        }
        if !added.isEmpty { out += element(ID.tag, element(ID.targets, own.song ? uint(ID.targetType, 30) : []) + added); changed = true }
        return (out.isEmpty ? nil : element(ID.tags, out), changed, lostChapterTags ? ["tags about single chapters"] : [])
    }

    private static func isImage(_ attached: [UInt8]) throws -> Bool { try first(attached, ID.fileMime).map(text)?.lowercased().hasPrefix("image/") == true }

    private static func isNamedCover(_ attached: [UInt8]) throws -> Bool {
        guard let name = try first(attached, ID.fileName).map(text)?.lowercased() else { return true }
        return ["cover", "poster", "folder"].contains { name.hasPrefix($0) }
    }

    /// Every attached file, in the file's order.
    private static func attached(_ old: [[UInt8]]) throws -> [[UInt8]] {
        try old.flatMap { body in try children(body).filter { $0.id == ID.attachedFile }.map { Array(body[$0.body]) } }
    }

    /// Which attached files a change of cover takes away. The picture the sheet shows is the first one, whatever it is called:
    /// Remove takes that one and every picture named as a cover; a new cover takes the named ones (or the shown one if none is named).
    private static func replacedCovers(_ files: [[UInt8]], edit: TagEdit) throws -> Set<Int> {
        guard edit.touchesCover else { return [] }
        let images = try files.indices.filter { try isImage(files[$0]) }
        let named = try images.filter { try isNamedCover(files[$0]) }
        var out = Set(named)
        if let shown = images.first, edit.newCover == nil || named.isEmpty { out.insert(shown) }
        return out
    }

    private static func attachmentElement(_ old: [[UInt8]], edit: TagEdit) throws -> (new: [UInt8]?, extraCovers: Int) {
        let files = try attached(old)
        let gone = try replacedCovers(files, edit: edit)
        let shown = try files.indices.first { try isImage(files[$0]) }
        var added: [UInt8] = []
        if let cover = edit.newCover {
            let file = string(ID.fileName, cover.isPNG ? "cover.png" : "cover.jpg") + string(ID.fileMime, cover.isPNG ? "image/png" : "image/jpeg")
                + element(ID.fileData, [UInt8](cover.data)) + uint(ID.fileUID, UInt64.random(in: 1...UInt64(Int64.max)))
            added = element(ID.attachedFile, file)
        }
        var out: [UInt8] = []
        var index = 0
        for body in old {
            for file in try children(body) where file.id != ID.crc && file.id != ID.void {
                guard file.id == ID.attachedFile else { out += whole(body, file); continue }
                // The new picture goes in front of the first picture, so that it is the one shown.
                if index == shown { out += added; added = [] }
                if !gone.contains(index) { out += whole(body, file) }
                index += 1
            }
        }
        out += added
        return (out.isEmpty ? nil : element(ID.attachments, out), max(0, gone.count - 1))
    }

    // MARK: Check

    /// What is wrong with the new file that was not wrong with the original, nil when nothing: tracks, attached files, the tags
    /// that are not the edit's business, and every position in the seek and cue indexes.
    static func fault(original: EditSource, new: EditSource, edit: TagEdit, audio: Bool) throws -> String? {
        let a = try layout(original), b = try layout(new)
        func contents(_ source: EditSource, _ layout: Layout, _ id: UInt64) throws -> [[UInt8]] { try layout.parts.filter { $0.id == id }.map { try content(source, $0) } }
        guard try contents(original, a, ID.tracks) == contents(new, b, ID.tracks) else { return "a track's description changed" }

        let files = try attached(contents(original, a, ID.attachments))
        let gone = try replacedCovers(files, edit: edit)
        let expected = files.indices.filter { !gone.contains($0) }.map { files[$0] }
        var found = try attached(contents(new, b, ID.attachments))
        if let cover = edit.newCover, let at = try found.firstIndex(where: { try first($0, ID.fileData) == [UInt8](cover.data) && !expected.contains($0) }) { found.remove(at: at) }
        guard found == expected else { return "an attached file changed" }

        let oldTags = try contents(original, a, ID.tags)
        let own = try ownLevels(oldTags, audio: audio)
        let remove = Set(edit.changes.flatMap { names[$0.key] ?? [] })
        /// Every entry with what it is about, without those the edit replaces.
        func rows(_ tags: [[UInt8]], ignoring: Bool) throws -> [[UInt8]: Int] {
            var out: [[UInt8]: Int] = [:]
            for body in tags {
                for tag in try children(body) where tag.id == ID.tag {
                    let inner = Array(body[tag.body])
                    let target = try target(of: inner)
                    if ignoring, edit.chapters != nil, target.chapter != nil { continue }
                    let about = try children(inner).filter { $0.id == ID.targets }.flatMap { whole(inner, $0) }
                    for part in try children(inner) where part.id == ID.simpleTag {
                        if ignoring, !target.narrow, own.levels.contains(target.level), remove.contains(try name(of: Array(inner[part.body]))) { continue }
                        out[about + whole(inner, part), default: 0] += 1
                    }
                }
            }
            return out
        }
        let now = try rows(contents(new, b, ID.tags), ignoring: false)
        for (row, count) in try rows(oldTags, ignoring: true) where now[row, default: 0] < count { return "a tag that was not edited changed" }

        let before = try indexFaults(original, a), after = try indexFaults(new, b)
        guard after.cues == before.cues, after.wrongCues <= before.wrongCues else { return "the seek points of the picture are wrong" }
        guard after.wrongSeeks <= before.wrongSeeks else { return "the index of its parts is wrong" }
        return nil
    }

    private static func indexFaults(_ source: EditSource, _ layout: Layout) throws -> (cues: Int, wrongCues: Int, wrongSeeks: Int) {
        var at: [UInt64: UInt64] = [:]   // position from the start of the segment's data → element id
        for part in layout.parts { if let start = part.at { at[start - layout.dataStart] = part.id } }
        var count = 0, wrongCues = 0, wrongSeeks = 0
        for part in layout.parts where part.id == ID.cues {
            let body = try content(source, part)
            for point in try children(body) where point.id == ID.cuePoint {
                let inner = Array(body[point.body])
                for track in try children(inner) where track.id == ID.cueTrackPositions {
                    let fields = Array(inner[track.body])
                    for field in try children(fields) where field.id == ID.cueClusterPosition && field.size <= 8 {
                        count += 1
                        if at[fields.be(field.body.lowerBound, field.size)] != ID.cluster { wrongCues += 1 }
                    }
                }
            }
        }
        for part in layout.parts where part.id == ID.seekHead {
            let body = try content(source, part)
            for entry in try children(body) where entry.id == ID.seek {
                let inner = Array(body[entry.body])
                guard let id = try first(inner, ID.seekID), let position = try first(inner, ID.seekPosition), id.count <= 4, position.count <= 8 else { continue }
                if at[position.be(0, position.count)] != id.be(0, id.count) { wrongSeeks += 1 }
            }
        }
        return (count, wrongCues, wrongSeeks)
    }
}
