import Foundation

// Edit Details changes a file by copying it byte for byte and replacing only the pieces that hold the edited details. Each format
// has a planner (MP4Editor, MatroskaEditor, ID3Editor, FLACEditor, OggEditor, RIFFEditor) that reads the original and says which byte
// ranges to replace with what. Nothing is re-muxed, so nothing the planner does not touch can be lost.

/// Replace `length` bytes at `start` of the original with `replacement` (`length` 0 inserts; `start` at the end appends).
struct EditSplice {
    var start: UInt64
    var length: UInt64
    var replacement: [UInt8]
}

struct EditPlan {
    var splices: [EditSplice] = []
    /// What the new file cannot hold, in words for the "Save Anyway" question.
    var losses: [String] = []

    mutating func replace(_ start: UInt64, _ length: UInt64, with bytes: [UInt8]) { splices.append(EditSplice(start: start, length: length, replacement: bytes)) }
}

/// The edit to make, already cleaned and checked.
struct TagEdit {
    var changes: [(key: String, value: String)]
    var removeCover: Bool
    var newCover: CoverPicture?
    var chapters: [ChapterEdit]?
    var duration: Double

    var touchesCover: Bool { removeCover || newCover != nil }
    func value(_ key: String) -> String? { changes.first { $0.key == key }?.value }
}

/// A file read by position. Every read that reaches past the end means a damaged or cut-short file.
final class EditSource {
    static let damaged = MetadataEditError("This file is damaged or cut short, or does not say how long it is, so its details cannot be edited safely. The file was not changed.")
    static func unsupported(_ why: String) -> MetadataEditError {
        MetadataEditError("Reel cannot change the details of this file without risking something in it (\(why)). The file was not changed.")
    }
    /// Largest single piece a planner may hold in memory (headers, indexes, tag blocks).
    static let largestPiece: UInt64 = 512 * 1_048_576

    let handle: FileHandle
    let size: UInt64

    init(_ url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    func data(_ offset: UInt64, _ count: UInt64) throws -> Data {
        guard count <= Self.largestPiece else { throw Self.unsupported("a part of it is too large") }
        guard offset <= size, count <= size - offset else { throw Self.damaged }
        if count == 0 { return Data() }
        try handle.seek(toOffset: offset)
        var out = Data(capacity: Int(count))
        while out.count < Int(count) {
            guard let chunk = try handle.read(upToCount: Int(count) - out.count), !chunk.isEmpty else { throw Self.damaged }
            out.append(chunk)
        }
        return out
    }

    func bytes(_ offset: UInt64, _ count: UInt64) throws -> [UInt8] { [UInt8](try data(offset, count)) }
}

/// Writes the new file from the original and the plan, and checks afterwards that every byte the plan did not replace is unchanged.
enum EditSplicer {
    static let chunk: UInt64 = 4 * 1_048_576

    static func sorted(_ splices: [EditSplice], size: UInt64) throws -> [EditSplice] {
        let order = splices.enumerated().sorted { ($0.element.start, $0.element.length == 0 ? 0 : 1, $0.offset) < ($1.element.start, $1.element.length == 0 ? 0 : 1, $1.offset) }.map(\.element)
        var end: UInt64 = 0
        for splice in order {
            guard splice.start >= end, splice.start <= size, splice.length <= size - splice.start else { throw EditSource.unsupported("its parts overlap") }
            end = splice.start + splice.length
        }
        return order
    }

    static func write(_ source: EditSource, splices: [EditSplice], to url: URL, cancelled: () -> Bool, progress: (Double) -> Void) throws {
        let order = try sorted(splices, size: source.size)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw MetadataEditError("Reel cannot write in this file's folder. The file was not changed.") }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var position: UInt64 = 0
        func copy(to end: UInt64) throws {
            while position < end {
                if cancelled() { throw MetadataEditError("Canceled. The file was not changed.") }
                let count = min(chunk, end - position)
                try autoreleasepool { try out.write(contentsOf: try source.data(position, count)) }
                position += count
                progress(Double(position) / Double(max(source.size, 1)))
            }
        }
        for splice in order {
            try copy(to: splice.start)
            try out.write(contentsOf: splice.replacement)
            position = splice.start + splice.length
        }
        try copy(to: source.size)
        try out.synchronize()
    }

    /// True when the new file is the original with exactly the plan's replacements.
    static func matches(_ source: EditSource, splices: [EditSplice], output url: URL, cancelled: () -> Bool) throws -> Bool {
        let order = try sorted(splices, size: source.size)
        let out = try EditSource(url)
        var position: UInt64 = 0, written: UInt64 = 0
        func same(to end: UInt64) throws -> Bool {
            while position < end {
                if cancelled() { throw MetadataEditError("Canceled. The file was not changed.") }
                let count = min(chunk, end - position)
                let equal = try autoreleasepool { try source.data(position, count) == out.data(written, count) }
                if !equal { return false }
                position += count; written += count
            }
            return true
        }
        for splice in order {
            guard try same(to: splice.start), try out.bytes(written, UInt64(splice.replacement.count)) == splice.replacement else { return false }
            written += UInt64(splice.replacement.count)
            position = splice.start + splice.length
        }
        return try same(to: source.size) && written == out.size
    }
}

// MARK: - Byte helpers

extension Array where Element == UInt8 {
    func be(_ offset: Int, _ count: Int) -> UInt64 { var v: UInt64 = 0; for i in offset..<offset + count { v = v << 8 | UInt64(self[i]) }; return v }
    func le(_ offset: Int, _ count: Int) -> UInt64 { var v: UInt64 = 0; for i in (offset..<offset + count).reversed() { v = v << 8 | UInt64(self[i]) }; return v }
    static func be(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64((count - 1 - $0) * 8)) } }
    static func le(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64($0 * 8)) } }
    func ascii(_ offset: Int, _ count: Int) -> String { String(self[offset..<offset + count].map { Character(UnicodeScalar($0)) }) }
    static func latin(_ text: String) -> [UInt8] { text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } }
}
