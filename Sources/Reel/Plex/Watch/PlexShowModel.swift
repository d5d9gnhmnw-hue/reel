import AppKit
import Observation

/// One show of one window: all its episodes, which one is next, the marks.
@MainActor
@Observable
final class PlexShowModel {
    /// More than this many at once asks first (design 12.4).
    static let asksAbove = 10

    private(set) var show: PlexDetails?
    private(set) var episodes: [PlexDetails] = [] {
        didSet { layout = PlexShowLayout(seasons: episodes.map { $0.episode?.season ?? 0 }) }
    }
    private(set) var layout = PlexShowLayout(seasons: [])
    private(set) var isShown = false
    private(set) var failure: PlexError?
    var selection: PlexItemID?
    private(set) var refusal: String?
    /// Goes up when the list should be brought to the selection.
    private(set) var reveals = 0

    @ObservationIgnored let desk: PlexDesk
    @ObservationIgnored let id: PlexItemID
    @ObservationIgnored let watch = PlexPageWatch()
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    @ObservationIgnored var play: @MainActor ([PlexPlayable], Int, PlexStart, PlexServerKey) -> Void = { PlexPlayer.play($0, startingAt: $1, from: $2, server: $3) }
    @ObservationIgnored var report: @MainActor (PlexError, PlexDesk) async -> Void = { await PlexHouse.shared.failed($0, of: $1) }
    /// The question before many are marked; true: yes.
    @ObservationIgnored var confirm: @MainActor (String, NSWindow?) async -> Bool = PlexShowModel.alert
    @ObservationIgnored private(set) var askedAt: Date?
    @ObservationIgnored private var somethingPlayed = false
    /// The first answer after something was played may move the list to the next episode; a question that failed or was overtaken leaves that to the one after it.
    @ObservationIgnored private var follows = false
    @ObservationIgnored private var asking = 0
    /// When it was asked again because the server was back, and has not been answered since.
    @ObservationIgnored private var askedAgainAt: Date?
    /// The episodes as the server said them last; `episodes` is this with what was changed by hand since.
    @ObservationIgnored private var answer: [PlexDetails] = []
    @ObservationIgnored private var held = PlexHeldChanges()
    @ObservationIgnored private var token: NSObjectProtocol?
    @ObservationIgnored private var retry: (@MainActor () -> Void)?
    @ObservationIgnored private var fades: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The person has chosen a row: what arrives later does not move it.
    @ObservationIgnored private var hasChosen = false

    /// What was seen last of a few shows, so that one opens at once, also when the server sleeps.
    private static var seen: [Seen] = []
    private struct Seen {
        weak var desk: PlexDesk?
        let id: PlexItemID
        let show: PlexDetails?
        var episodes: [PlexDetails]
    }

    static func forgetSeen() { seen = [] }

    init(desk: PlexDesk, id: PlexItemID) {
        self.desk = desk
        self.id = id
        watch.front = { [weak self] in self?.cameToTheFront() }
        // (The server knows the new place by now.)
        watch.played = { [weak self] in
            self?.somethingPlayed = true
            if self?.isInFront == true { self?.askIfOld() }
        }
        token = PlexHandChange.listen(to: desk) { [weak self] in self?.heard($0) }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }

    // MARK: What is shown

    /// The one partly watched, else the first unwatched, else the first. Specials only when there is nothing else.
    static func next(of episodes: [PlexDetails]) -> Int? {
        let regular = episodes.indices.filter { (episodes[$0].episode?.season ?? 0) != 0 }
        for among in [regular, Array(episodes.indices)] {
            if let partly = among.last(where: { episodes[$0].title.place > 0 }) { return partly }
            if let unwatched = among.first(where: { episodes[$0].title.watched == .no }) { return unwatched }
        }
        return episodes.isEmpty ? nil : regular.first ?? 0
    }

    var next: PlexDetails? { Self.next(of: episodes).map { episodes[$0] } }
    var selected: Int? { selection.flatMap { id in episodes.firstIndex { $0.id == id } } }
    var unwatched: Int { episodes.count { $0.title.watched != .yes } }
    /// By its number, not by its places: the list may be another one since the season was looked up.
    private func episodes(of season: PlexShowLayout.Season) -> [PlexDetails] { episodes.filter { ($0.episode?.season ?? 0) == season.number } }

    struct Part: Identifiable {
        struct Row: Identifiable {
            let index: Int
            let one: PlexDetails
            var id: PlexItemID { one.id }
        }
        let season: PlexShowLayout.Season
        let unwatched: Int
        let rows: [Row]
        var id: Int { season.number }
    }

    /// What is in view, with everything it is drawn from. SwiftUI asks once more for a row after the list has become shorter: it then gets what the row was, and never a place in
    /// a list that is gone (that ended the app).
    func parts(offset: CGFloat, viewport: CGFloat) -> [Part] {
        layout.visible(offset: offset, viewport: viewport).map { found in
            let season = layout.seasons[found.season]
            return Part(season: season, unwatched: unwatched(in: season), rows: found.rows.map { Part.Row(index: $0, one: episodes[$0]) })
        }
    }

    func unwatched(in season: PlexShowLayout.Season) -> Int { episodes[season.episodes.clamped(to: episodes.indices)].count { $0.title.watched != .yes } }

    /// "2021 · Crime · 24 episodes, 9 unwatched".
    var facts: String {
        var parts: [String] = []
        if let year = show?.title.year, year > 0 { parts.append(String(year)) }
        if let genre = show?.genres.first { parts.append(genre) }
        if isShown { parts.append(PlexWords.count(episodes.count, "episode") + (unwatched > 0 ? ", \(unwatched) unwatched" : "")) }
        return parts.joined(separator: " · ")
    }

    /// The episode Resume means, named: "S2 E5 · The Long Way · 31 min left".
    static func named(_ one: PlexDetails) -> String {
        var parts = [one.episode.map(PlexWords.number), one.title.title].compactMap { $0 }
        if one.title.place > 0, one.title.duration > one.title.place { parts.append("\(PlexWords.time(Double(one.title.duration - one.title.place))) left") }
        return parts.joined(separator: " · ")
    }

    // MARK: Asking

    /// The page is what its window shows.
    @ObservationIgnored var isInFront = false

    func appeared() {
        isInFront = true
        if askedAt == nil { ask() } else { askIfOld() }
    }

    /// The server has answered somebody: what failed here, or was left open by a mark that failed, is asked for again.
    /// Once a minute while it goes on failing: a server that answers everybody but this page would else be asked without end.
    func serverAnswered() {
        guard failure != nil || askedAt == .distantPast, askedAgainAt.map({ now().timeIntervalSince($0) > PlexWatchModel.asksAgainAfter }) ?? true else { return }
        askedAgainAt = now()
        ask()
    }

    func cameToTheFront() { if askedAt != nil { askIfOld() } }

    private func askIfOld() {
        guard somethingPlayed || askedAt.map({ now().timeIntervalSince($0) > PlexWatchModel.asksAgainAfter }) ?? true else { return }
        ask()
    }

    func ask() {
        askedAt = now()
        if somethingPlayed { follows = true }
        somethingPlayed = false
        asking += 1
        let mine = asking
        if !isShown, let kept = Self.seen.first(where: { $0.desk === desk && $0.id == id }) {
            (show, answer, isShown) = (kept.show, kept.episodes, true)
            rebuild()
            open()
        }
        work = Task { [weak self] in await self?.load(mine) }
    }

    func settle() async { await work?.value }

    private func load(_ mine: Int) async {
        let queries = desk.queries, id = id
        do throws(PlexError) {
            let head = try await queries.details(id)
            guard mine == asking else { return }
            show = head
            let found = try await queries.episodes(of: id)
            guard mine == asking else { return }
            let first = !isShown, before = next?.id
            answer = found
            held.answered(mine)
            isShown = true
            failure = nil
            askedAgainAt = nil
            rebuild()
            Self.seen.removeAll { $0.desk == nil || $0.desk === desk && $0.id == id }
            Self.seen.append(Seen(desk: desk, id: id, show: show, episodes: episodes))
            if Self.seen.count > 8 { Self.seen.removeFirst() }
            // At the first answer, and when something of this show was played: to the episode one is at. Otherwise nothing moves under the person.
            if first || follows && next?.id != before || selected == nil || !hasChosen { open() }
            follows = false
        } catch {
            guard mine == asking, error != .canceled else { return }
            failure = error
            askedAt = .distantPast
            if PlexWords.concernsTheWindow(error) { await report(error, desk) }
        }
    }

    /// The server's answer with what was changed by hand since.
    private func rebuild() {
        guard isShown else { return }
        var found = answer
        for change in held.all {
            guard case .watched(let watched) = change.what else { continue }
            let isWhole = change.items.contains(id)
            for index in found.indices where isWhole || change.items.contains(found[index].id) { (found[index].title.watched, found[index].title.place) = (watched ? .yes : .no, 0) }
        }
        if found != episodes { episodes = found }
        if let at = Self.seen.firstIndex(where: { $0.desk === desk && $0.id == id }) { Self.seen[at].episodes = found }
    }

    /// A change by hand, made here, in Watch or in another window; or what became of it.
    private func heard(_ change: PlexHandChange) {
        held.heard(change, asking: asking)
        // (Whether a title was taken when the connection broke only the server can say.)
        if change.isRefused, askedAt != nil { askedAt = .distantPast }
        rebuild()
    }

    private func open() {
        guard let next = next?.id, next != selection else { return }
        selection = next
        hasChosen = false
        reveals += 1
    }

    // MARK: Choosing and playing

    func select(_ id: PlexItemID) {
        selection = id
        hasChosen = true
    }

    /// Keys: rows up and down, a season left and right.
    func move(by step: Int) {
        guard !episodes.isEmpty else { return }
        choose(min(max(0, (selected ?? -1) + step), episodes.count - 1))
    }

    func moveSeason(_ step: Int) {
        guard let at = selected.flatMap(layout.season(of:)) else { move(by: step); return }
        // Left in the middle of a season goes to its first episode first.
        if step < 0, selected != layout.seasons[at].episodes.lowerBound { choose(layout.seasons[at].episodes.lowerBound); return }
        choose(layout.seasons[min(max(0, at + step), layout.seasons.count - 1)].episodes.lowerBound)
    }

    private func choose(_ index: Int) {
        select(episodes[index].id)
        reveals += 1
    }

    /// All episodes are handed over, as one evening, from the chosen one.
    func play(at index: Int, from start: PlexStart) {
        guard episodes.indices.contains(index) else { return }
        play(episodes.map(PlexWords.playable), index, start, desk.server.id)
    }

    func resume() { if let index = Self.next(of: episodes) { play(at: index, from: .resume) } }
    func playSelected() { if let selected { play(at: selected, from: .resume) } }

    /// (The row menus name the episode: the list may have changed while a menu was open.)
    func play(_ id: PlexItemID, from start: PlexStart) { if let index = episodes.firstIndex(where: { $0.id == id }) { play(at: index, from: start) } }

    func play(season: PlexShowLayout.Season) {
        let all = episodes(of: season)
        if let one = all.first(where: { $0.title.watched != .yes }) ?? all.first { play(one.id, from: .resume) }
    }

    // MARK: Marks

    func mark(_ id: PlexItemID, watched: Bool) { if episodes.contains(where: { $0.id == id }) { mark([id], watched: watched) } }
    func mark(season: PlexShowLayout.Season, watched: Bool) { mark(changing: episodes(of: season), watched: watched) }

    /// Every episode before this one, in the order of the list.
    func markAllBefore(_ id: PlexItemID) { if let index = episodes.firstIndex(where: { $0.id == id }) { markAllBefore(index) } }
    func markAllBefore(_ index: Int) { if episodes.indices.contains(index) { mark(changing: Array(episodes[..<index]), watched: true) } }

    /// Only those that are not so yet.
    private func mark(changing: [PlexDetails], watched: Bool) { mark(Self.notYet(watched, changing), watched: watched) }
    private static func notYet(_ watched: Bool, _ episodes: [PlexDetails]) -> [PlexItemID] {
        episodes.filter { watched ? $0.title.watched != .yes : $0.title.watched != .no || $0.title.place > 0 }.map(\.id)
    }

    private func mark(_ items: [PlexItemID], watched: Bool) {
        guard !items.isEmpty else { return }
        guard items.count > Self.asksAbove else { send(items, watched: watched); return }
        let words = "Mark \(PlexWords.count(items.count, "episode")) as \(watched ? "watched" : "unwatched")?"
        Task { [weak self] in
            guard let self, await confirm(words, watch.window) else { return }
            send(items, watched: watched)
        }
    }

    static func alert(_ words: String, over window: NSWindow?) async -> Bool {
        let alert = ReelAlert()
        alert.messageText = words
        alert.informativeText = "Places where you stopped in them are forgotten. This changes them on your server, for your other devices too."
        alert.addButton(withTitle: "Mark")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return false }
        return await withCheckedContinuation { done in alert.beginSheetModal(for: window) { done.resume(returning: $0 == .alertFirstButtonReturn) } }
    }

    private func send(_ items: [PlexItemID], watched: Bool) {
        guard !items.isEmpty else { return }
        PlexHandChange.send(.watched(watched), of: items, to: desk) { [weak self] error in
            // (Again only those the server does not have yet.)
            self?.refused(error) { [weak self] in
                guard let self else { return }
                let all = Set(items)
                send(Self.notYet(watched, episodes.filter { all.contains($0.id) }), watched: watched)
            }
        }
    }

    private func refused(_ error: PlexError, again: @escaping @MainActor () -> Void) {
        if PlexWords.concernsTheWindow(error) {
            Task { await report(error, desk) }
            return
        }
        guard error != .canceled else { return }
        refusal = "The server did not take the mark."
        retry = again
        fades?.cancel()
        fades = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.refusal = nil }
        }
    }

    func tryAgain() {
        fades?.cancel()
        refusal = nil
        let again = retry
        retry = nil
        again?()
    }
}

/// The page's model for each window: the last show it opened, so that Back from a film finds it as it was.
@MainActor
enum PlexShowPages {
    private static var kept: [ObjectIdentifier: PlexShowModel] = [:]

    static func model(for navigation: PlexNavigation, desk: PlexDesk, id: PlexItemID) -> PlexShowModel {
        let key = ObjectIdentifier(navigation)
        if let known = kept[key], known.desk === desk, known.id == id { return known }
        let made = PlexShowModel(desk: desk, id: id)
        made.watch.closed = { kept[key] = nil }
        kept[key] = made
        return made
    }

    static func forget() {
        kept = [:]
        PlexShowModel.forgetSeen()
    }
}
