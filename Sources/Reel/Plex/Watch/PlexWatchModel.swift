import AppKit
import Observation

/// What is new, in the groups the page shows. The line between them is the last visit.
struct PlexNewGroup: Identifiable, Equatable {
    var id: String { heading }
    let heading: String
    let titles: [PlexTitle]

    static func make(_ titles: [PlexTitle], line: Date?, now: Date, calendar: Calendar = .current) -> [PlexNewGroup] {
        let week = calendar.date(byAdding: .day, value: -7, to: now) ?? now
        let month = calendar.dateInterval(of: .month, for: now)?.start ?? week
        let newest = line ?? week
        var first: [PlexTitle] = [], thisMonth: [PlexTitle] = [], older: [PlexTitle] = []
        for title in titles {
            let added = Date(timeIntervalSince1970: Double(title.addedAt))
            if added > newest { first.append(title) } else if added >= month { thisMonth.append(title) } else { older.append(title) }
        }
        return [PlexNewGroup(heading: heading(line: line, now: now, calendar: calendar), titles: first),
                PlexNewGroup(heading: "Earlier This Month", titles: thisMonth),
                PlexNewGroup(heading: "Earlier", titles: older)].filter { !$0.titles.isEmpty }
    }

    static func heading(line: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let line else { return "This Week" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: line), to: calendar.startOfDay(for: now)).day ?? 0
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), calendar: calendar, timeZone: calendar.timeZone)
        if days <= 0 { return "New Since Earlier Today" }
        if days == 1 { return "New Since Yesterday" }
        if days < 7 { return "New Since \(line.formatted(style.weekday(.wide)))" }
        return "New Since \(line.formatted(style.month(.wide).day()))"
    }
}

/// The Watch page of one window. Kept while the window is open, so that Back finds the page as it was and nothing moves on while one looks.
@MainActor
@Observable
final class PlexWatchModel {
    enum Selection: Hashable { case stage, card(PlexItemID), poster(PlexItemID) }

    static let asksAgainAfter = 60.0
    static let visitKey = "xelpLastVisit-"
    static let most = 60

    private(set) var started: [PlexDetails] = []
    private(set) var newest: [PlexTitle] = []
    /// Something was shown: from disk or from the server.
    private(set) var isShown = false
    private(set) var failure: PlexError?
    var selection = Selection.stage
    /// How far down the page was, for the way back.
    @ObservationIgnored var scrolled: CGFloat = 0
    /// A mark or a removal the server did not take.
    private(set) var refusal: String?
    /// The episode list is asked for before an episode can be played.
    private(set) var isStarting = false

    @ObservationIgnored let desk: PlexDesk
    @ObservationIgnored let watch = PlexPageWatch()
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    @ObservationIgnored var play: @MainActor ([PlexPlayable], Int, PlexStart, PlexServerKey) -> Void = { PlexPlayer.play($0, startingAt: $1, from: $2, server: $3) }
    @ObservationIgnored var report: @MainActor (PlexError, PlexDesk) async -> Void = { await PlexHouse.shared.failed($0, of: $1) }
    /// The question before a whole show is marked; true: yes.
    @ObservationIgnored var confirm: @MainActor (String, NSWindow?) async -> Bool = PlexShowModel.alert
    /// The line of this window: the visit before the first look.
    @ObservationIgnored private(set) var line: Date?
    @ObservationIgnored private(set) var askedAt: Date?
    @ObservationIgnored private var somethingPlayed = false
    @ObservationIgnored private var asking = 0
    /// When it was asked again because the server was back, and has not been answered since.
    @ObservationIgnored private var askedAgainAt: Date?
    /// When the last question was asked whose whole answer was shown: what came to the server later has not been seen.
    @ObservationIgnored private var seenUpTo: Date?
    /// What the server said last; `started` and `newest` are this with what was changed by hand since. By library, so that one that fails keeps what it had.
    @ObservationIgnored private var answer = Answer()
    @ObservationIgnored private var libraries: [PlexLibrary] = []
    @ObservationIgnored private var held = PlexHeldChanges()
    @ObservationIgnored private var token: NSObjectProtocol?
    @ObservationIgnored private var retry: (@MainActor () -> Void)?
    @ObservationIgnored private var fades: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?

    private struct Answer {
        var started: [PlexDetails] = []
        var newest: [String: [PlexTitle]] = [:]
        var isEmpty: Bool { started.isEmpty && newest.values.allSatisfy(\.isEmpty) }
    }

    init(desk: PlexDesk) {
        self.desk = desk
        let kept = Preferences.shared.defaults.double(forKey: Self.visitKey + desk.server.id.raw)
        line = kept > 0 ? Date(timeIntervalSince1970: kept) : nil
        watch.front = { [weak self] in self?.cameToTheFront() }
        watch.closed = { [weak self] in self?.windowClosed() }
        // (The server knows the new place by now.)
        watch.played = { [weak self] in
            self?.somethingPlayed = true
            if self?.isInFront == true { self?.askIfOld() }
        }
        token = PlexHandChange.listen(to: desk) { [weak self] in self?.heard($0) }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }

    // MARK: What is shown

    var stage: PlexDetails? { started.first }
    var others: [PlexDetails] { Array(started.dropFirst().prefix(19)) }
    var groups: [PlexNewGroup] { PlexNewGroup.make(newest, line: line, now: now()) }
    var isEmpty: Bool { started.isEmpty && newest.isEmpty }

    /// Everything that can be selected, in the order of the page.
    var order: [Selection] { (stage == nil ? [] : [.stage]) + others.map { .card($0.id) } + groups.flatMap { $0.titles.map { .poster($0.id) } } }

    func item(_ selection: Selection) -> PlexDetails? {
        switch selection {
        case .stage: stage
        case .card(let id): others.first { $0.id == id }
        case .poster: nil
        }
    }

    /// What Space looks at.
    var selectedTitle: PlexTitle? { if case .poster(let id) = selection { title(id) } else { item(selection)?.title } }

    func title(_ id: PlexItemID) -> PlexTitle? { newest.first { $0.id == id } }

    // MARK: Asking

    /// The page is what its window shows.
    @ObservationIgnored var isInFront = false

    /// The page came in front of its window: the first time, or again from a film.
    func appeared() {
        isInFront = true
        if askedAt == nil { ask() } else { askIfOld() }
    }

    /// The server has answered somebody: what failed here, or was left open by a mark that failed, is asked for again.
    /// Once a minute while it goes on failing: a server that answers everybody but this page would else be asked without end.
    func serverAnswered() {
        guard failure != nil || askedAt == .distantPast, askedAgainAt.map({ now().timeIntervalSince($0) > Self.asksAgainAfter }) ?? true else { return }
        askedAgainAt = now()
        ask()
    }

    func cameToTheFront() { if askedAt != nil { askIfOld() } }

    private func askIfOld() {
        guard somethingPlayed || askedAt.map({ now().timeIntervalSince($0) > Self.asksAgainAfter }) ?? true else { return }
        ask()
    }

    func ask() {
        askedAt = now()
        somethingPlayed = false
        asking += 1
        let mine = asking
        work = Task { [weak self] in await self?.load(mine) }
    }

    /// Waits for the asking under way (tests).
    func settle() async { await work?.value }

    /// Each part by itself: a library that fails takes nothing else with it. A server that does not answer is not asked for the rest.
    private func load(_ mine: Int) async {
        if !isShown { await showSeen() }
        let queries = desk.queries, asked = now()
        var found = answer, failed: PlexError?, hasLearned = false
        var goesOn: Bool { mine == asking && failed != .canceled && !(failed.map(PlexWords.concernsTheWindow) ?? false) }
        do throws(PlexError) {
            found.started = try await queries.started(limit: 20)
            hasLearned = true
        } catch { failed = error }
        if goesOn {
            do throws(PlexError) {
                let all = try await queries.libraries()
                libraries = all
                found.newest = found.newest.filter { known in all.contains { $0.id == known.key } }
                for library in all where goesOn {
                    do throws(PlexError) {
                        found.newest[library.id] = try await queries.newest(in: library, limit: Self.most)
                        hasLearned = true
                    } catch { failed = error }
                }
            } catch { failed = error }
        }
        guard mine == asking, failed != .canceled else { return }
        if hasLearned { answer = found }
        if failed == nil {
            held.answered(mine)
            seenUpTo = asked
            askedAgainAt = nil
        }
        // (Nothing at all and a reason for it is no empty server.)
        if failed == nil || hasLearned && !found.isEmpty { isShown = true }
        failure = failed
        rebuild()
        guard let failed else { return }
        // Nothing was learned: the next look asks again.
        if !hasLearned || PlexWords.concernsTheWindow(failed) { askedAt = .distantPast }
        if PlexWords.concernsTheWindow(failed) { await report(failed, desk) }
    }

    private func showSeen() async {
        guard let kept = desk.queries as? any PlexRemembering else { return }
        var seen = Answer(started: await kept.seenStarted() ?? [])
        let all = await kept.seenLibraries() ?? []
        for library in all { seen.newest[library.id] = await kept.seenNewest(in: library) ?? [] }
        guard !isShown, !seen.isEmpty else { return }
        (answer, libraries, isShown) = (seen, all, true)
        rebuild()
    }

    /// The server's answer with what was changed by hand since.
    private func rebuild() {
        guard isShown else { return }
        var begun = answer.started, fresh = Self.merged(answer.newest.values.flatMap { $0 })
        for change in held.all { Self.apply(change, &begun, &fresh) }
        if begun != started { started = begun }
        if fresh != newest { newest = fresh }
        keepSelection()
    }

    /// A change by hand, made here, on a show's page or in another window; or what became of it.
    private func heard(_ change: PlexHandChange) {
        held.heard(change, asking: asking)
        // (Whether a title was taken when the connection broke only the server can say.)
        if change.isRefused, askedAt != nil { askedAt = .distantPast }
        rebuild()
    }

    private static func apply(_ change: PlexHandChange, _ started: inout [PlexDetails], _ newest: inout [PlexTitle]) {
        switch change.what {
        case .takenOut: started.removeAll { change.items.contains($0.id) }
        case .watched(let watched):
            // Watched: it is no longer one to go on with. (Also an episode of a show that was marked as a whole.)
            if watched { started.removeAll { change.items.contains($0.id) || $0.episode.map { change.items.contains($0.show) } ?? false } }
            for index in newest.indices where change.items.contains(newest[index].id) { (newest[index].watched, newest[index].place) = (watched ? .yes : .no, 0) }
        }
    }

    static func merged(_ found: [PlexTitle]) -> [PlexTitle] {
        var ids: Set<PlexItemID> = []
        return Array(found.sorted { ($0.addedAt, $1.id.raw) > ($1.addedAt, $0.id.raw) }.filter { ids.insert($0.id).inserted }.prefix(most))
    }

    private func keepSelection() { if !order.contains(selection) { selection = order.first ?? .stage } }

    /// The date of the last visit moves on only now, so that nothing disappears while one looks, and only to the last answer: what came later was never shown.
    func windowClosed() {
        guard let seenUpTo else { return }
        Preferences.shared.defaults.set(seenUpTo.timeIntervalSince1970, forKey: Self.visitKey + desk.server.id.raw)
    }

    // MARK: Playing

    /// Resumes what a card or the stage shows. An episode brings its show along, as one evening.
    func play(_ one: PlexDetails, from start: PlexStart) {
        guard !isStarting else { return }
        let server = desk.server.id
        guard let episode = one.episode else { play([PlexWords.playable(one)], 0, start, server); return }
        isStarting = true
        let queries = desk.queries
        work = Task { [weak self] in
            let all = (try? await queries.episodes(of: episode.show)) ?? []
            guard let self else { return }
            isStarting = false
            if let index = all.firstIndex(where: { $0.id == one.id }) { play(all.map(PlexWords.playable), index, start, server) } else { play([PlexWords.playable(one)], 0, start, server) }
        }
    }

    // MARK: Marks and Continue Watching

    func mark(_ item: PlexItemID, kind: PlexKind, watched: Bool) {
        guard kind == .show else { send(item, kind: kind, watched: watched); return }
        let words = "Mark every episode of \(title(item)?.title ?? "this show") as \(watched ? "watched" : "unwatched")?"
        Task { [weak self] in
            guard let self, await confirm(words, watch.window) else { return }
            send(item, kind: kind, watched: watched)
        }
    }

    private func send(_ item: PlexItemID, kind: PlexKind, watched: Bool) {
        // (Episodes are on no wall.)
        let walls = kind == .movie || kind == .show ? libraries.filter { $0.kind == kind }.map(desk.catalog) : []
        PlexHandChange.send(.watched(watched), of: [item], to: desk, walls: walls) { [weak self] error in
            self?.refused("The server did not take the mark.", error) { [weak self] in self?.send(item, kind: kind, watched: watched) }
        }
    }

    func takeOut(_ item: PlexItemID) {
        guard started.contains(where: { $0.id == item }) else { return }
        PlexHandChange.send(.takenOut, of: [item], to: desk) { [weak self] error in
            self?.refused("The server did not take it off the list.", error) { [weak self] in self?.takeOut(item) }
        }
    }

    private func refused(_ words: String, _ error: PlexError, again: @escaping @MainActor () -> Void) {
        if PlexWords.concernsTheWindow(error) {
            Task { await report(error, desk) }
            return
        }
        guard error != .canceled else { return }
        refusal = words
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

    // MARK: Keys

    /// Left and right go one; up and down go from group to group, and a row at a time among the posters.
    func move(_ step: Int) {
        let all = order
        guard let at = all.firstIndex(of: selection) else { selection = all.first ?? .stage; return }
        selection = all[min(max(0, at + step), all.count - 1)]
    }

    /// `columns`: posters in a row.
    func moveVertically(_ step: Int, columns: Int) {
        let rows = rows(columns: max(1, columns))
        guard let row = rows.firstIndex(where: { $0.contains(selection) }), let column = rows[row].firstIndex(of: selection) else { move(0); return }
        let next = rows[min(max(0, row + step), rows.count - 1)]
        selection = next[min(column, next.count - 1)]
    }

    private func rows(columns: Int) -> [[Selection]] {
        var rows: [[Selection]] = []
        if stage != nil { rows.append([.stage]) }
        if !others.isEmpty { rows.append(others.map { .card($0.id) }) }
        for group in groups {
            let all = group.titles.map { Selection.poster($0.id) }
            for start in stride(from: 0, to: all.count, by: columns) { rows.append(Array(all[start..<min(start + columns, all.count)])) }
        }
        return rows
    }

    /// Return and double-click: the stage and a card resume, a poster opens its page.
    func activate(_ selection: Selection, open: (PlexPlace) -> Void) {
        if let one = item(selection) { play(one, from: .resume); return }
        if case .poster(let id) = selection, let title = title(id) { open(title.kind == .show ? .show(id) : .film(id)) }
    }

    /// Command-Return: plays at once.
    func playSelected() {
        if let one = item(selection) { play(one, from: .resume); return }
        if case .poster(let id) = selection, let title = title(id), title.kind == .movie { play(PlexDetails(title: title), from: .resume) }
    }
}

/// The page's model for each window.
@MainActor
enum PlexWatchPages {
    private static var kept: [ObjectIdentifier: PlexWatchModel] = [:]

    static func model(for navigation: PlexNavigation, desk: PlexDesk) -> PlexWatchModel {
        let key = ObjectIdentifier(navigation)
        if let known = kept[key], known.desk === desk { return known }
        let made = PlexWatchModel(desk: desk)
        let closed = made.watch.closed
        made.watch.closed = {
            closed()
            kept[key] = nil
        }
        kept[key] = made
        return made
    }

    /// Sign Out: nothing of the account stays in memory or in the settings.
    static func forget(servers: [PlexServerKey] = []) {
        for server in Set(servers + kept.values.map(\.desk.server.id)) { Preferences.shared.defaults.removeObject(forKey: PlexWatchModel.visitKey + server.raw) }
        // (A window that closes later leaves no date behind.)
        kept.values.forEach { $0.watch.closed = {} }
        kept = [:]
    }
}
