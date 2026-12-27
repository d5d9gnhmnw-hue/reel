import Foundation

/// One value, however it is written: a number as text, yes as 1. (How a server writes its first answers is not documented field by field, and the account's list of servers is not
/// documented at all: a field that is written differently, or is not there, must never be why a server, a library or a film is missing.)
struct PlexLoose: Decodable, Sendable {
    private enum Kept: Sendable { case text(String), number(Double), yes(Bool), nothing }
    private let kept: Kept

    init(from decoder: any Decoder) {
        guard let box = try? decoder.singleValueContainer() else { kept = .nothing; return }
        kept = if let text = try? box.decode(String.self) { .text(text) }
            else if let yes = try? box.decode(Bool.self) { .yes(yes) }
            else if let number = try? box.decode(Double.self) { .number(number) }
            else { .nothing }
    }

    var text: String? {
        switch kept {
        case .text(let text): text
        case .number(let number): whole.map(String.init) ?? String(number)
        case .yes, .nothing: nil
        }
    }

    var number: Double? {
        switch kept {
        case .number(let number): number
        case .text(let text): Double(text.trimmingCharacters(in: .whitespaces)).flatMap { $0.isFinite ? $0 : nil }
        case .yes, .nothing: nil
        }
    }

    var whole: Int? { number.flatMap { abs($0) < 9e15 && $0 == $0.rounded() ? Int($0) : nil } }

    var yes: Bool? {
        switch kept {
        case .yes(let yes): yes
        case .number(let number): number != 0
        case .text(let text):
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "1", "true", "yes": true
            case "0", "false", "no", "": false
            default: nil
            }
        case .nothing: nil
        }
    }
}

/// nil: not there, or nothing of that kind can be read from it. (As it is usually written comes first: a list of 20,000 titles goes through here.)
extension KeyedDecodingContainer {
    func words(_ key: Key) -> String? { do { return try decodeIfPresent(String.self, forKey: key) } catch { return loose(key)?.text } }
    func amount(_ key: Key) -> Double? { do { return try decodeIfPresent(Double.self, forKey: key) } catch { return loose(key)?.number } }
    func whole(_ key: Key) -> Int? { do { return try decodeIfPresent(Int.self, forKey: key) } catch { return loose(key)?.whole } }
    func yes(_ key: Key) -> Bool? { do { return try decodeIfPresent(Bool.self, forKey: key) } catch { return loose(key)?.yes } }
    private func loose(_ key: Key) -> PlexLoose? { (try? decodeIfPresent(PlexLoose.self, forKey: key)) ?? nil }
}
