import CryptoKit
import Foundation

/// A mark the person set here that the server has not been seen to know yet.
struct PlexHandMark: Sendable, Equatable {
    var watched: PlexWatched
    var place: Float
    /// Seconds since 1970.
    var when: Double
}

/// The titles of one library as a file: what a wall needs and nothing else, so that 20,000 are read in a moment. Anything that is not exactly
/// what was written here (damaged, of another library, of an older Reel) reads as nothing.
enum PlexTitleFile {
    /// 2: with the qualities. Version 1 is still read: its titles and marks stand, and the server is asked for the rest.
    static let version: UInt16 = 2
    static let oldest: UInt16 = 1
    private static let magic: UInt32 = 0x5258_5054   // "RXPT"
    static let most = 100_000

    struct Content: Equatable {
        var changedAt = 0
        /// false: the reading was interrupted; what is here is shown and everything is asked for again.
        var complete = true
        var titles: [PlexTitle] = []
        var marks: [PlexItemID: PlexHandMark] = [:]
        /// `changedAt` of the library when the qualities of its shows were read; nil: never.
        var qualitiesAt: Int?
    }

    static func data(_ content: Content, owner: String) -> Data {
        var out = PlexBytes()
        out.data.reserveCapacity(content.titles.count * 128 + 64)
        out.add(magic)
        out.add(version)
        out.add(owner)
        out.add(Int64(content.changedAt))
        out.add(UInt8(content.complete ? 1 : 0))
        out.add(Int64(content.qualitiesAt ?? -1))
        out.add(UInt32(content.titles.count))
        for title in content.titles { out.add(title) }
        out.add(UInt32(content.marks.count))
        for (id, mark) in content.marks {
            out.add(id.raw)
            out.add(mark.watched)
            out.add(mark.place.bitPattern)
            out.add(mark.when.bitPattern)
        }
        out.data.append(contentsOf: SHA256.hash(data: out.data))
        return out.data
    }

    static func read(_ data: Data, owner: String) -> Content? {
        let checkLength = SHA256.byteCount
        guard data.count > checkLength, Data(SHA256.hash(data: data.dropLast(checkLength))) == data.suffix(checkLength) else { return nil }
        var from = PlexByteReader(data.dropLast(checkLength))
        guard from.integer(UInt32.self) == magic, let version = from.integer(UInt16.self), (oldest...Self.version).contains(version), from.text() == owner,
              let changed = from.integer(Int64.self), let complete = from.integer(UInt8.self), let qualitiesAt = version > 1 ? from.integer(Int64.self) : -1,
              let count = from.integer(UInt32.self), count <= most else { return nil }
        var content = Content(changedAt: Int(changed), complete: complete == 1 && version > 1, qualitiesAt: qualitiesAt < 0 ? nil : Int(qualitiesAt))
        content.titles.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let title = from.title(version) else { return nil }
            content.titles.append(title)
        }
        guard let marked = from.integer(UInt32.self), marked <= most else { return nil }
        for _ in 0..<marked {
            guard let id = from.text().flatMap(PlexItemID.init), let watched = from.watched(), let place = from.integer(UInt32.self), let when = from.integer(UInt64.self) else { return nil }
            content.marks[id] = PlexHandMark(watched: watched, place: Float(bitPattern: place), when: Double(bitPattern: when))
        }
        return from.isAtEnd ? content : nil
    }
}

struct PlexBytes {
    var data = Data()

    mutating func add<Value: FixedWidthInteger>(_ value: Value) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

    mutating func add(_ text: String) {
        let bytes = text.utf8.prefix(Int(UInt16.max))
        add(UInt16(bytes.count))
        data.append(contentsOf: bytes)
    }

    mutating func add(_ watched: PlexWatched) {
        switch watched {
        case .no: add(UInt8(0)); add(UInt32(0))
        case .yes: add(UInt8(1)); add(UInt32(0))
        case .partly(let left): add(UInt8(2)); add(UInt32(clamping: left))
        }
    }

    mutating func add(_ title: PlexTitle) {
        add(title.id.raw)
        add(UInt8(title.kind == .movie ? 0 : title.kind == .show ? 1 : title.kind == .season ? 2 : 3))
        add(title.title)
        add(title.sortTitle == title.title ? "" : title.sortTitle)
        add(title.year)
        add(title.addedAt)
        add(title.updatedAt)
        add(title.duration.bitPattern)
        add(title.place.bitPattern)
        add(title.watched)
        add(title.picture ?? "")
        add(title.ground)
        add(title.quality.rawValue)
    }
}

/// Every read is checked against the end.
struct PlexByteReader {
    private let data: Data
    private var at: Data.Index

    init(_ data: Data) { self.data = data; at = data.startIndex }

    var isAtEnd: Bool { at == data.endIndex }

    private mutating func take(_ count: Int) -> Data? {
        guard data.endIndex - at >= count else { return nil }
        defer { at += count }
        return data[at..<(at + count)]
    }

    mutating func integer<Value: FixedWidthInteger>(_ type: Value.Type) -> Value? {
        guard let bytes = take(MemoryLayout<Value>.size) else { return nil }
        return Value(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Value.self) })
    }

    mutating func text() -> String? {
        guard let count = integer(UInt16.self), let bytes = take(Int(count)) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    mutating func watched() -> PlexWatched? {
        guard let kind = integer(UInt8.self), let left = integer(UInt32.self) else { return nil }
        switch kind {
        case 0: return .no
        case 1: return .yes
        case 2: return .partly(left: Int(left))
        default: return nil
        }
    }

    mutating func title(_ version: UInt16 = PlexTitleFile.version) -> PlexTitle? {
        guard let id = text().flatMap(PlexItemID.init), let kind = integer(UInt8.self), kind < 4, let name = text(), let sortName = text(),
              let year = integer(Int16.self), let added = integer(UInt32.self), let updated = integer(UInt32.self), let duration = integer(UInt32.self),
              let place = integer(UInt32.self), let watched = watched(), let picture = text(), let ground = integer(UInt32.self),
              let quality = version > 1 ? integer(UInt8.self) : 0 else { return nil }
        return PlexTitle(id: id, kind: [.movie, .show, .season, .episode][Int(kind)], title: name, sortTitle: sortName.isEmpty ? name : sortName, year: year,
                         addedAt: added, updatedAt: updated, duration: Float(bitPattern: duration), place: Float(bitPattern: place), watched: watched,
                         picture: PlexClean.path(picture), ground: ground, quality: PlexQualities(rawValue: quality))
    }
}
