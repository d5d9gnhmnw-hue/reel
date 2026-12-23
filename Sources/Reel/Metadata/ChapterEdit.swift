import Foundation

/// One chapter as the Edit Details sheet holds it: where it starts (seconds) and what it is called. The end is the next start (or the
/// file's end), so a list can never overlap or leave a gap.
struct ChapterEdit: Equatable, Identifiable {
    let id: UUID
    var start: Double
    var title: String

    init(id: UUID = UUID(), start: Double, title: String) {
        self.id = id
        self.start = start
        self.title = title
    }

    static func == (a: ChapterEdit, b: ChapterEdit) -> Bool { a.start == b.start && a.title == b.title }

    static let maximumCount = 500
    static let maximumTitleLength = 200

    /// The chapters a file has now, as editable rows.
    static func from(_ chapters: [ChapterInfo]) -> [ChapterEdit] {
        chapters.map { ChapterEdit(start: $0.start, title: $0.title ?? "") }
    }

    /// Sorted by start, titles trimmed, starts rounded to the millisecond (what the file keeps).
    static func normalized(_ list: [ChapterEdit]) -> [ChapterEdit] {
        list.map { ChapterEdit(id: $0.id, start: ($0.start * 1000).rounded() / 1000, title: String($0.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumTitleLength))) }
            .sorted { $0.start < $1.start }
    }

    /// One sentence about what is wrong with the list, or nil when it can be written.
    static func problem(in list: [ChapterEdit], duration: Double) -> String? {
        if list.count > maximumCount { return "A file can hold at most \(maximumCount) chapters." }
        let sorted = normalized(list)
        for chapter in sorted {
            if !chapter.start.isFinite || chapter.start < 0 { return "A chapter cannot start before the beginning." }
            if duration > 0, chapter.start >= duration { return "A chapter starts at \(TimeFormatting.clock(chapter.start, forceHours: duration >= 3600)), after the end of the file." }
        }
        for (a, b) in zip(sorted, sorted.dropFirst()) where a.start == b.start {
            return "Two chapters start at \(TimeFormatting.clock(a.start, forceHours: duration >= 3600))."
        }
        return nil
    }

    // MARK: Times as typed

    /// "90", "1:30", "1:02:03.5"; nil when it is not a time.
    static func parseTime(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0, !part.hasPrefix("+"), !part.hasPrefix("-") else { return nil }
            if index > 0, value >= 60 { return nil }
            total = total * 60 + value
        }
        return total
    }

    static func timeText(_ seconds: Double) -> String {
        // Whole milliseconds first, so a fraction that rounds up carries into the seconds; a typed number far beyond any file stays in range.
        let clamped = min(max(0, seconds.isFinite ? seconds : 0), 4_000_000_000)
        let totalMilliseconds = Int((clamped * 1000).rounded())
        let whole = totalMilliseconds / 1000
        let milliseconds = totalMilliseconds % 1000
        let base = String(format: "%d:%02d:%02d", whole / 3600, (whole / 60) % 60, whole % 60)
        return milliseconds == 0 ? base : base + String(format: ".%03d", milliseconds)
    }

    /// A new chapter at `time`, named after its place in the list.
    static func adding(at time: Double, to list: [ChapterEdit]) -> [ChapterEdit] {
        normalized(list + [ChapterEdit(start: time, title: "Chapter \(list.count + 1)")])
    }
}
