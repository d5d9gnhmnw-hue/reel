import Foundation

/// What is selected on a wall: by the titles' numbers, so it holds through a new order.
struct PlexWallSelection: Equatable, Sendable {
    private(set) var ids: Set<PlexItemID> = []
    /// Where the keys are, and where a Shift range starts.
    private(set) var cursor: PlexItemID?
    private(set) var anchor: PlexItemID?

    enum Move: Sendable { case left, right, up, down, home, end, pageUp, pageDown }

    /// A click, or a jump of the keys: one title; Command adds or removes; Shift takes everything from the anchor to here.
    mutating func select(_ index: Int, command: Bool = false, shift: Bool = false, count: Int, id: (Int) -> PlexItemID?, place: (PlexItemID) -> Int?) {
        guard (0..<count).contains(index), let here = id(index) else { return }
        if shift, let anchor, let from = place(anchor) {
            let range = min(from, index)...max(from, index)
            ids = Set(range.compactMap(id)).union(command ? ids : [])
            cursor = here
            return
        }
        if command {
            if ids.remove(here) == nil { ids.insert(here) }
        } else {
            ids = [here]
        }
        cursor = here
        anchor = here
    }

    /// The index the keys go to; nil when there is nothing to go to.
    func target(_ move: Move, from cursor: Int?, count: Int, columns: Int, page: Int, firstVisible: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let at = cursor else { return move == .end ? count - 1 : move == .home ? 0 : min(count - 1, max(0, firstVisible)) }
        switch move {
        case .left: return max(0, at - 1)
        case .right: return min(count - 1, at + 1)
        case .up: return at >= columns ? at - columns : at
        case .down: return at + columns < count ? at + columns : at / columns < (count - 1) / columns ? count - 1 : at
        case .home: return 0
        case .end: return count - 1
        case .pageUp: return max(at % columns, at - columns * page)
        case .pageDown: return min(count - 1, at + columns * page)
        }
    }

    /// A frame drawn over the wall: what it touches, added to what was there when it began with Command or Shift.
    mutating func frame(_ indexes: [Int], keeping: Set<PlexItemID>, id: (Int) -> PlexItemID?) {
        let touched = indexes.compactMap(id)
        ids = keeping.union(touched)
        if let last = touched.last { cursor = last; anchor = touched.first }
    }

    mutating func all(count: Int, id: (Int) -> PlexItemID?) {
        ids = Set((0..<count).compactMap(id))
        if cursor == nil { cursor = id(0); anchor = cursor }
    }

    mutating func clear() { ids = []; cursor = nil; anchor = nil }

    /// After a new order or filter: what is not shown any more is not selected.
    mutating func keep(_ shown: (PlexItemID) -> Bool) {
        ids = ids.filter(shown)
        if let cursor, !shown(cursor) { self.cursor = nil }
        if let anchor, !shown(anchor) { self.anchor = nil }
    }
}

/// Letters typed on the wall: the word grows while the keys follow each other within a second.
struct PlexTypeAhead: Sendable {
    private var typed = ""
    private var last = 0.0

    mutating func add(_ letters: String, at time: Double) -> String {
        if time - last > 1 { typed = "" }
        last = time
        typed += letters
        return PlexArrangement.folded(typed)
    }

    func running(at time: Double) -> Bool { !typed.isEmpty && time - last <= 1 }

    /// The first title at or after `key` in a wall sorted by title (binary search; no scan).
    static func index(of key: String, count: Int, sortTitle: (Int) -> String?) -> Int? {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            // (The wall's own comparison: digits and signs do not stand in the order of their characters.)
            if PlexTitleStore.order(sortTitle(middle) ?? "", key) == .orderedAscending { low = middle + 1 } else { high = middle }
        }
        return count == 0 ? nil : min(low, count - 1)
    }
}

/// The words of a wall: under a poster, beside the scroll bar, and when there is nothing.
enum PlexWallWords {
    /// The second line of a cell. `quality`: with the best one in front, "4K · 1998". (Short for shows: it has to fit under the smallest poster.)
    static func second(_ title: PlexTitle, quality: Bool) -> String {
        var line = second(title)
        guard quality, let best = title.quality.best else { return line }
        if title.kind == .show, case .partly(let left) = title.watched, left > 0 { line = "\(left) left" }
        return line.isEmpty ? best.words : "\(best.words) · \(line)"
    }

    static func second(_ title: PlexTitle) -> String {
        if title.kind == .show, case .partly(let left) = title.watched, left > 0 { return "\(left) unwatched" }
        let year = title.year > 0 ? String(title.year) : ""
        guard title.watched == .yes else { return year }
        return year.isEmpty ? "✓" : "\(year)  ✓"
    }

    /// The part of the bar along the poster's lower edge; nil: none.
    static func progress(_ title: PlexTitle) -> Double? {
        guard title.kind != .show, case .partly = title.watched, title.duration > 0, title.place > 0 else { return nil }
        return min(1, Double(title.place / title.duration))
    }

    /// Where one is, while the scroll bar is dragged.
    static func label(_ title: PlexTitle, sort: PlexSort, calendar: Calendar = .current) -> String {
        switch sort {
        case .title:
            guard let first = PlexArrangement.folded(title.sortTitle).first else { return "#" }
            return first.isLetter ? String(first).uppercased() : "#"
        case .year: return title.year > 0 ? String(title.year) : "—"
        case .added:
            guard title.addedAt > 0 else { return "—" }
            let parts = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(title.addedAt)))
            let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
            return "\(months[(parts.month ?? 1) - 1]) \(parts.year ?? 0)"
        case .duration:
            let minutes = Int(title.duration) / 60
            return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
        case .quality: return title.quality.best?.words ?? "—"
        }
    }

    /// Under a wall that shows some: a reading of the qualities broke off, so others may be missing. The words of the empty wall.
    static func brokenOff(count: Int, sort: PlexSort, quality: PlexQuality?, known: PlexArrangement.Qualities) -> String? {
        guard count > 0, known == .unknown, let asked = quality ?? (sort == .quality ? .uhd : nil) else { return nil }
        return nothing(.everything, quality: asked, known: known)
    }

    /// A search that finds nothing says so: the library itself is not empty.
    static func nothing(_ show: PlexShow, search: String = "", quality: PlexQuality? = nil, known: PlexArrangement.Qualities = .known) -> String {
        if let quality, known == .looking { return "Looking for titles in \(quality.words)…" }
        if quality != nil, known == .unknown { return "The quality could not be read from the server. Choose \(PlexFeature.shortName) ▸ Load Again to try once more." }
        if !PlexArrangement.folded(search).isEmpty { return "Nothing found." }
        if let quality {
            return switch show {
            case .everything: "Nothing in \(quality.words) here."
            case .unwatched: "Nothing unwatched in \(quality.words) here."
            case .inProgress: "Nothing in progress in \(quality.words)."
            }
        }
        return switch show {
        case .everything: "This library is empty."
        case .unwatched: "Nothing unwatched here."
        case .inProgress: "Nothing in progress."
        }
    }
}
