import Foundation

/// One released version from CHANGELOG.md.
struct ChangelogEntry: Identifiable, Equatable {
    let version: String
    let date: String
    let lines: [String]
    var id: String { version }

    /// The lines of one kind, prefix removed ("Fixed: two windows…" is listed as "Two windows…" under Fixed).
    struct Section: Equatable {
        enum Kind: Int, CaseIterable, Comparable {
            /// Lines with no "Added:", "Changed:" or "Fixed:" start (the first versions); shown first, without a heading.
            case general, added, changed, fixed

            static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }

            var heading: String? {
                switch self {
                case .general: nil
                case .added: "Added"
                case .changed: "Changed"
                case .fixed: "Fixed"
                }
            }
        }

        let kind: Kind
        let lines: [String]
    }

    /// The lines grouped as Added, then Changed, then Fixed (lines without a prefix first), each group in file order.
    var sections: [Section] {
        var byKind: [Section.Kind: [String]] = [:]
        for raw in lines {
            let (kind, text) = Self.classify(raw)
            byKind[kind, default: []].append(text)
        }
        return Section.Kind.allCases.compactMap { kind in byKind[kind].map { Section(kind: kind, lines: $0) } }
    }

    /// Which group a line belongs to and the text to show for it.
    static func classify(_ raw: String) -> (Section.Kind, String) {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("! ") { line = String(line.dropFirst(2)) }
        for (prefix, kind) in [("Added:", Section.Kind.added), ("New:", .added), ("Changed:", .changed), ("Fixed:", .fixed)] where line.hasPrefix(prefix) {
            let rest = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            guard let first = rest.first else { return (kind, line) }
            return (kind, first.uppercased() + rest.dropFirst())
        }
        // The early versions wrote "Fixed the first frames…" without a colon: still a fix, kept word for word.
        if line.hasPrefix("Fixed ") { return (.fixed, line) }
        return (.general, line)
    }
}

/// Reads CHANGELOG.md: "## Unreleased" then "## <version> — <date>" sections, newest first,
/// each holding "- " bullet lines.
enum Changelog {
    /// Turns the file's text into released entries. An empty or missing Unreleased section is
    /// ignored, and so are Unreleased lines (they have not shipped yet).
    static func parse(_ text: String) -> [ChangelogEntry] {
        var entries: [ChangelogEntry] = []
        var current: (version: String, date: String, lines: [String])?
        func flush() {
            if let c = current { entries.append(ChangelogEntry(version: c.version, date: c.date, lines: c.lines)) }
            current = nil
        }
        // True right after a bullet, until a blank line or heading: text there continues that bullet.
        var inBullet = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                flush()
                inBullet = false
                let heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                if heading.caseInsensitiveCompare("Unreleased") == .orderedSame { continue }
                // "1.2.3 — 2026-12-01"; an en dash or a spaced hyphen is an easy slip to make.
                var parts = [heading]
                for separator in [" — ", " – ", " - "] where parts.count == 1 {
                    let split = heading.components(separatedBy: separator)
                    if split.count > 1 { parts = [split[0], split.dropFirst().joined(separator: separator)] }
                }
                let version = parts[0].trimmingCharacters(in: .whitespaces)
                guard !version.isEmpty else { continue }
                current = (version, parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "", [])
            } else if current != nil, line.hasPrefix("- ") || line.hasPrefix("* ") {
                let bullet = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !bullet.isEmpty { current?.lines.append(bullet) }
                inBullet = !bullet.isEmpty
            } else if line.isEmpty || line.hasPrefix("#") {
                inBullet = false
            } else if inBullet, current != nil, let last = current?.lines.indices.last {
                current?.lines[last] += " " + line
            }
        }
        flush()
        return entries
    }

    /// The bundled file, or the source tree's copy when running from `swift run` / a debug build.
    static func loadText() -> String? {
        if let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
           let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        // Debug builds only: #filePath would put the builder's folder, and with it the account name, into the shipped program.
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CHANGELOG.md")
        return try? String(contentsOf: source, encoding: .utf8)
        #else
        return nil
        #endif
    }

    static func load() -> [ChangelogEntry] { loadText().map(parse).map(newestFirst) ?? [] }

    /// Highest version first, whatever order the file lists them in (equal versions keep the file's order).
    static func newestFirst(_ entries: [ChangelogEntry]) -> [ChangelogEntry] {
        func parts(_ v: String) -> [Int] { normalized(v).split(separator: ".").map { Int($0) ?? 0 } }
        return entries.enumerated().sorted { a, b in
            let x = parts(a.element.version), y = parts(b.element.version)
            if x != y { return x.lexicographicallyPrecedes(y) == false }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// "0.1" and "0.1.0" are the same version.
    static func normalized(_ version: String) -> String {
        var parts = version.split(separator: ".").map(String.init)
        while parts.count < 3 { parts.append("0") }
        return parts.prefix(3).joined(separator: ".")
    }
}
