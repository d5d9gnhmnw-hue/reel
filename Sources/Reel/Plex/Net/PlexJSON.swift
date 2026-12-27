import Foundation

/// Reads what a server or plex.tv sent, within limits: bytes, depth, count of values and time (PLAN.md 2.8). Unknown fields are ignored.
enum PlexJSON {
    static let deepest = 40
    static let mostValues = 600_000
    static let mostItems = 1_500
    static let longestRead = 10.0

    static func decode<Answer: Decodable>(_ type: Answer.Type, from data: Data, maxBytes: Int = 4 << 20, seconds: Double = longestRead) throws(PlexError) -> Answer {
        guard data.count <= maxBytes else { throw .tooLarge }
        if Answer.self == PlexNothing.self, let nothing = PlexNothing() as? Answer { return nothing }
        try check(data)
        let decoder = JSONDecoder()
        decoder.userInfo[deadlineKey] = ContinuousClock.now + .seconds(seconds)
        do {
            return try decoder.decode(type, from: data)
        } catch is PlexTooSlow {
            throw .tooLarge
        } catch {
            throw .notUnderstood(what: String(describing: type))
        }
    }

    /// Before the reader that builds objects sees it: how deep it nests and how many values it holds.
    static func check(_ data: Data) throws(PlexError) {
        var depth = 0, values = 0, inText = false, escaped = false
        for byte in data {
            if inText {
                if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inText = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inText = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; values += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ","): values += 1
            default: continue
            }
            if depth > deepest { throw .notUnderstood(what: "nesting") }
            if values > mostValues { throw .tooLarge }
        }
    }

    fileprivate static let deadlineKey = CodingUserInfoKey(rawValue: "reel.plex.deadline")!
}

private struct PlexTooSlow: Error {}

/// A list read item by item: a bad one is left out and counted, and after `PlexJSON.mostItems` the rest is not read.
struct PlexList<Element: Decodable>: Decodable {
    var items: [Element] = []
    var leftOut = 0

    private struct Skip: Decodable { init(from decoder: any Decoder) throws {} }

    init() {}

    init(from decoder: any Decoder) throws {
        // (One thing that is not in a list is a list of one.)
        guard var list = try? decoder.unkeyedContainer() else { items = [try Element(from: decoder)]; return }
        let deadline = decoder.userInfo[PlexJSON.deadlineKey] as? ContinuousClock.Instant
        while !list.isAtEnd {
            if let deadline, ContinuousClock.now > deadline { throw PlexTooSlow() }
            if items.count >= PlexJSON.mostItems {
                leftOut += max(0, (list.count ?? 0) - list.currentIndex)
                break
            }
            // (`superDecoder` moves on whether the item can be read or not.)
            let one = try list.superDecoder()
            do {
                items.append(try Element(from: one))
            } catch let slow as PlexTooSlow {
                throw slow
            } catch {
                leftOut += 1
            }
        }
    }
}

extension PlexList: Sendable where Element: Sendable {}
