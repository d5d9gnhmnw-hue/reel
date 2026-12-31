import Foundation
import Observation

/// One result: a title of the server, or a file of the Library on this Mac.
enum PlexFound: Hashable, Sendable, Identifiable {
    case title(PlexTitle)
    case file(URL)

    var id: String {
        switch self {
        case .title(let title): "t" + title.id.raw
        case .file(let url): "f" + url.path
        }
    }
}

/// A group of results and at most six of them.
struct PlexFoundGroup: Identifiable, Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case films = "Films", shows = "Shows", episodes = "Episodes", mac = "On This Mac"
        /// Posters side by side; the others are lines.
        var isPosters: Bool { self == .films || self == .shows }
    }
    let kind: Kind
    let items: [PlexFound]
    var id: Kind { kind }
}

/// The search of one page: the titles that are here at once, the folders of this Mac when they have answered, the server a moment after the last letter. None waits for another, and an
/// older answer never replaces a newer one.
@MainActor
@Observable
final class PlexSearchModel {
    nonisolated static let pause = 0.3
    nonisolated static let perGroup = 6
    /// How long a Return waits for the list of the last letter.
    static let returnHolds = 2.0

    private(set) var text = ""
    /// The words `groups` was made for: a moment behind `text`.
    private(set) var listed = ""
    private(set) var groups: [PlexFoundGroup] = []
    private var asksServer = false
    private var asksMac = false
    /// The server or the folders of this Mac have not answered for `text` yet.
    var isAsking: Bool { asksServer || asksMac }
    private(set) var error: PlexError?
    /// The result the keys are on or that was clicked, by its id: a result keeps its outline when others come above it.
    private(set) var chosen: String?
    /// Goes up when the keys moved, or the chosen result did: it must be in view then. (Not after a click: the page would move under the pointer.)
    private(set) var steps = 0

    @ObservationIgnored let desk: PlexDesk
    /// How far down the page was, for the way back.
    @ObservationIgnored var scrolled: CGFloat = 0
    @ObservationIgnored var libraries: [PlexLibrary]
    @ObservationIgnored var localFiles: @Sendable (String) async -> [URL] = PlexLocalFiles.shared.find
    @ObservationIgnored var pause = PlexSearchModel.pause
    /// How many posters stand side by side: as many Down and Up go on.
    @ObservationIgnored var columns = PlexSearchModel.perGroup
    /// Goes up with every new text.
    @ObservationIgnored private var turn = 0
    /// The turn `here` belongs to, and the newest look at the titles.
    @ObservationIgnored private var hereTurn = 0
    @ObservationIgnored private var looks = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var again: Task<Void, Never>?
    @ObservationIgnored private var askedAgain = false
    @ObservationIgnored private var here: [PlexTitle] = []
    @ObservationIgnored private var there: [PlexTitle] = []
    @ObservationIgnored private var files: [URL] = []
    /// How many titles of each library have the words.
    @ObservationIgnored private var hits: [String: Int] = [:]
    /// The column Down and Up stay in, also through rows that are shorter.
    @ObservationIgnored private var column = 0
    /// A Return that came before the list of its words.
    @ObservationIgnored private var wanted: (words: String, until: Date, open: (PlexFound) -> Void)?

    init(desk: PlexDesk, libraries: [PlexLibrary]) {
        self.desk = desk
        self.libraries = libraries
    }

    /// All results in the order of the page: what the arrows go through and Return takes the first of.
    var flat: [PlexFound] { groups.flatMap(\.items) }

    /// Nothing found, and nothing more to come.
    var isEmpty: Bool { groups.isEmpty && !isAsking && !text.isEmpty && listed == text }

    /// Where the chosen result is in `flat`.
    var cursor: Int? {
        get { chosen.flatMap { id in flat.firstIndex { $0.id == id } } }
        set { chosen = newValue.flatMap { flat.indices.contains($0) ? flat[$0].id : nil } }
    }

    static func words(_ typed: String) -> String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    func type(_ typed: String) {
        let words = Self.words(typed)
        guard words != text else { return }
        text = words
        scrolled = 0
        turn += 1
        let mine = turn
        task?.cancel()
        again?.cancel()
        if wanted?.words != words { wanted = nil }
        chosen = nil
        error = nil
        askedAgain = false
        there = []
        (asksServer, asksMac) = (!words.isEmpty, !words.isEmpty)
        if words.isEmpty {
            (here, files, hits, groups, listed) = ([], [], [:], [], "")
            return
        }
        // (Until the folders have answered, what they found for the words before stays if it has these too: nothing flickers, and nothing is shown that does not belong.)
        let key = PlexArrangement.folded(words)
        files = files.filter { PlexArrangement.folded($0.deletingPathExtension().lastPathComponent).contains(key) }
        task = Task { [weak self, pause] in
            guard let self else { return }
            async let titles: Void = lookHere(words, mine)
            async let mac: Void = lookOnThisMac(words, mine)
            await ask(words, mine, after: pause)
            _ = await (titles, mac)
        }
    }

    /// The titles came or changed (a library that was still being read).
    func titlesChanged() {
        guard !text.isEmpty else { return }
        let mine = turn, words = text
        Task { [weak self] in await self?.lookHere(words, mine) }
    }

    /// The window has reached the server again, which did not answer this question: it is asked once more, and only once, so that a server that answers everything but a search is not
    /// asked without end.
    func askAgain() {
        guard error != nil, mayAskAgain else { return }
        askedAgain = true
        error = nil
        asksServer = true
        let words = text, mine = turn
        again = Task { [weak self] in await self?.ask(words, mine, after: 0) }
    }

    var mayAskAgain: Bool { !askedAgain && !text.isEmpty }

    /// (Only the words go to the server, and only after the last letter; the names of local files never do.)
    private func ask(_ words: String, _ mine: Int, after pause: Double) async {
        if pause > 0 { do { try await Task.sleep(for: .seconds(pause)) } catch { return } }
        guard mine == turn else { return }
        do throws(PlexError) {
            let answer = try await desk.queries.search(words, in: nil)
            guard mine == turn else { return }
            there = answer
        } catch {
            guard mine == turn else { return }
            self.error = error == .canceled ? nil : error
        }
        asksServer = false
        rank()
    }

    private func lookOnThisMac(_ words: String, _ mine: Int) async {
        let found = await localFiles(words)
        guard mine == turn else { return }
        files = found
        asksMac = false
        rank()
    }

    private func lookHere(_ words: String, _ mine: Int) async {
        looks += 1
        let look = looks
        var all: [[PlexTitle]] = []
        for library in libraries { all.append(await titles(of: library)) }
        let found = await Self.looked(words, in: all)
        guard mine == turn, look == looks else { return }
        here = found.titles
        hits = Dictionary(zip(libraries.map(\.id), found.hits), uniquingKeysWith: +)
        hereTurn = mine
        rank()
    }

    /// The titles of a library that are here, all of them, whatever a wall is narrowed to.
    private func titles(of library: PlexLibrary) async -> [PlexTitle] {
        let catalog = desk.catalog(library)
        // (Not waited for: a library that was never read comes from the server, and says when it is there.)
        if catalog.version == 0 { catalog.arrange(catalog.sort, show: catalog.show); return [] }
        return await catalog.everything().titles
    }

    @concurrent nonisolated static func matching(_ words: String, in titles: [PlexTitle]) async -> [PlexTitle] { await looked(words, in: [titles]).titles }

    /// Names that begin with the words first, then words inside them that do, then the rest; and how many each list has. Away from the main thread.
    @concurrent nonisolated static func looked(_ words: String, in lists: [[PlexTitle]]) async -> (titles: [PlexTitle], hits: [Int]) {
        let key = PlexArrangement.folded(words)
        var first: [PlexTitle] = [], second: [PlexTitle] = [], rest: [PlexTitle] = [], hits: [Int] = []
        for list in lists {
            let before = first.count + second.count + rest.count
            for title in list {
                let name = PlexArrangement.folded(title.title)
                guard let at = name.range(of: key) else { continue }
                if at.lowerBound == name.startIndex { first.append(title) }
                else if name.contains(" " + key) { second.append(title) }
                else { rest.append(title) }
            }
            hits.append(first.count + second.count + rest.count - before)
        }
        return (first + second + rest, hits)
    }

    /// The library whose wall the heading of a group opens: the one that has the most of the words.
    func library(of kind: PlexFoundGroup.Kind) -> PlexLibrary? {
        let wanted: PlexKind = kind == .shows ? .show : .movie
        let those = libraries.filter { $0.kind == wanted }
        let most = those.map { hits[$0.id] ?? 0 }.max() ?? 0
        return those.first { hits[$0.id] ?? 0 == most }
    }

    /// What is shown stays where it is; the server's answer only adds below. (The titles that are here come within a frame or two of a letter: before that the page keeps the list of the
    /// letter before.)
    private func rank() {
        guard hereTurn == turn else { return }
        let before = cursor
        var seen: Set<PlexItemID> = []
        let all = (here + there).filter { seen.insert($0.id).inserted }
        func pick(_ kind: PlexKind) -> [PlexFound] { all.lazy.filter { $0.kind == kind }.prefix(Self.perGroup).map(PlexFound.title) }
        let made: [(PlexFoundGroup.Kind, [PlexFound])] = [
            (.films, pick(.movie)), (.shows, pick(.show)), (.episodes, pick(.episode)), (.mac, files.prefix(Self.perGroup).map(PlexFound.file)),
        ]
        groups = made.filter { !$0.1.isEmpty }.map { PlexFoundGroup(kind: $0.0, items: $0.1) }
        listed = text
        if before != nil {
            let now = cursor
            if now == nil { chosen = nil } else if now != before { steps += 1 }
        }
        if let wanted, wanted.words == text, Date() > wanted.until { self.wanted = nil }
        if let wanted, wanted.words == text, let first = flat.first {
            self.wanted = nil
            wanted.open(first)
        }
    }

    // MARK: Keys and clicks

    /// Return in the search field. When the list is still the one of the letter before, the first of the new one opens as soon as it is there.
    func openFirst(of typed: String, _ open: @escaping (PlexFound) -> Void) {
        let words = Self.words(typed)
        if listed == words, let first = flat.first { open(first) } else { wanted = (words, Date().addingTimeInterval(Self.returnHolds), open) }
    }

    /// A click.
    func choose(_ found: PlexFound) {
        wanted = nil
        chosen = found.id
        settleColumn()
    }

    /// Left and Right: one on, one back. false: before the first, the keys belong to the field again.
    func move(by step: Int) -> Bool {
        wanted = nil
        let count = flat.count
        guard count > 0 else { return false }
        let next = (cursor ?? -1) + step
        if next < 0 { chosen = nil; return false }
        cursor = min(next, count - 1)
        settleColumn()
        steps += 1
        return true
    }

    /// Down and Up: the same column of the next row, the lines of a list one by one. false: above the first row.
    func moveRow(by step: Int) -> Bool {
        guard let at = cursor, let row = rows.firstIndex(where: { $0.contains(at) }) else { return step > 0 && move(by: 1) }
        wanted = nil
        let next = row + step
        if next < 0 { chosen = nil; return false }
        guard rows.indices.contains(next) else { return true }
        cursor = min(rows[next].lowerBound + column, rows[next].upperBound - 1)
        steps += 1
        return true
    }

    /// The rows of the page, as places in `flat`.
    private var rows: [Range<Int>] {
        var rows: [Range<Int>] = [], start = 0
        for group in groups {
            let end = start + group.items.count, wide = group.kind.isPosters ? max(1, columns) : 1
            for at in stride(from: start, to: end, by: wide) { rows.append(at..<min(at + wide, end)) }
            start = end
        }
        return rows
    }

    private func settleColumn() {
        if let at = cursor, let row = rows.first(where: { $0.contains(at) }) { column = at - row.lowerBound }
    }
}
