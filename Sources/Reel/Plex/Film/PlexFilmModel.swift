import AppKit
import Observation

/// The files the person chose, by title, for as long as the sign-in lasts (PLAN 2.6).
final class PlexPicked: @unchecked Sendable {
    static let shared = PlexPicked()
    private let lock = NSLock()
    private var chosen: [String: Int] = [:]

    private func key(_ server: PlexServerKey, _ item: PlexItemID) -> String { server.raw + " " + item.raw }
    func set(_ version: Int?, _ server: PlexServerKey, _ item: PlexItemID) { lock.withLock { chosen[key(server, item)] = version } }
    func version(_ server: PlexServerKey, _ item: PlexItemID) -> Int? { lock.withLock { chosen[key(server, item)] } }
    func forget() { lock.withLock { chosen = [:] } }
}

/// What is known of a title that changes while it is shown.
struct PlexTitleMarks: Equatable {
    var watched: PlexWatched
    var place: Float
}

extension PlexTitle {
    var marks: PlexTitleMarks {
        get { PlexTitleMarks(watched: watched, place: place) }
        set { (watched, place) = (newValue.watched, newValue.place) }
    }
}

/// What was asked about a title, kept a little while: the next arrow finds its neighbors ready.
@MainActor
final class PlexSeen {
    struct Entry {
        var details: PlexDetails
        var wide: CGImage?
    }

    static let shared = PlexSeen()
    /// The one shown, its neighbors, and the two before.
    static let most = 5
    private struct Kept {
        /// (Weak: a desk that is gone, after a sign-out, takes what was seen with it.)
        weak var desk: PlexDesk?
        let id: PlexItemID
        var entry: Entry
    }
    private var entries: [Kept] = []
    private var loading: [PlexItemID: Task<Void, Never>] = [:]

    /// The one wide picture, at a size that serves the page and the look.
    static func wideKey(_ details: PlexDetails, _ desk: PlexDesk) -> PlexPictureKey? {
        // An episode's own picture is its still (design 8); the wide one is its show's.
        let path = details.title.kind == .episode ? details.title.picture ?? details.wide : details.wide
        return path.map { PlexPictureKey(server: desk.server.id, path: $0, size: .wide(1920)) }
    }

    /// A poster in whatever size is here already, the wall's first.
    static func poster(_ title: PlexTitle, _ desk: PlexDesk) -> CGImage? {
        guard let path = title.picture else { return nil }
        return [PlexPictureSize.standard, .small, .large].lazy.compactMap { desk.pictures.ready(PlexPictureKey(server: desk.server.id, path: path, size: $0)) }.first
    }

    func entry(_ id: PlexItemID, _ desk: PlexDesk) -> Entry? { entries.first { $0.desk === desk && $0.id == id }?.entry }

    func keep(_ entry: Entry, _ id: PlexItemID, _ desk: PlexDesk) {
        entries.removeAll { $0.id == id || $0.desk !== desk }
        entries.append(Kept(desk: desk, id: id, entry: entry))
        if entries.count > Self.most { entries.removeFirst() }
    }

    /// A mark set by hand: what was seen before is no longer so.
    func mark(_ marks: PlexTitleMarks, _ id: PlexItemID, _ desk: PlexDesk) {
        guard let known = entries.firstIndex(where: { $0.desk === desk && $0.id == id }) else { return }
        entries[known].entry.details.title.marks = marks
    }

    var isEmpty: Bool { entries.isEmpty && loading.isEmpty }

    func forget() {
        entries = []
        PlexPicked.shared.forget()
        loading.values.forEach { $0.cancel() }
        loading = [:]
    }

    /// Summary and wide picture, ahead of time. Whoever else asked for one of them no longer waits: its task ends.
    func ready(_ ids: [PlexItemID], _ desk: PlexDesk) {
        for (id, task) in loading where !ids.contains(id) { task.cancel(); loading[id] = nil }
        for id in ids where entry(id, desk) == nil && loading[id] == nil {
            loading[id] = Task { [weak self] in
                defer { self?.loading[id] = nil }
                guard let details = try? await desk.queries.details(id), !Task.isCancelled else { return }
                var wide: CGImage?
                if let key = Self.wideKey(details, desk) { wide = await desk.pictures.load(key, urgency: .ahead) }
                if !Task.isCancelled { self?.keep(Entry(details: details, wide: wide), id, desk) }
            }
        }
    }
}

/// One film as a page or the look shows it: what the wall knows at once, the rest when the server answers.
@MainActor
@Observable
final class PlexFilmModel {
    let desk: PlexDesk
    @ObservationIgnored let catalog: PlexCatalog?
    private(set) var id: PlexItemID
    /// From the wall, before anything is asked.
    private(set) var known: PlexTitle?
    private(set) var details: PlexDetails?
    private(set) var poster: CGImage?
    private(set) var wide: CGImage?
    private(set) var error: PlexError?
    /// The file the person chose (`PlexVersion.id`); nil: the best one.
    private(set) var pick: Int?
    /// The place on the wall, for one version of its list.
    private struct Spot {
        var version = -1
        var index: Int?
        /// Where it stands, or stood until it left the list (marked as watched on a wall of what is not): the arrows go on from there.
        var last: Int?
        /// What the wall said last about watched and place.
        var marks: PlexTitleMarks?
    }
    @ObservationIgnored private var spot = Spot()
    /// What the server or the person said about watched and place since the wall said something new. `heard` goes up with it: that is what the views follow.
    @ObservationIgnored private var word: PlexTitleMarks?
    private var heard = 0
    /// An arrow key is held: pictures change without a fade.
    @ObservationIgnored var isHeld = false
    @ObservationIgnored let mac: MediaEngineFacts
    /// Goes up with every other film: an older answer never replaces a newer one.
    @ObservationIgnored private var turn = 0

    init(desk: PlexDesk, catalog: PlexCatalog?, id: PlexItemID, mac: MediaEngineFacts = PlexVersionChoice.thisMac()) {
        self.desk = desk
        self.catalog = catalog
        self.id = id
        self.mac = mac
        show(id, at: nil)
    }

    /// Everything that is here without asking anybody.
    private func show(_ new: PlexItemID, at place: Int?) {
        turn += 1
        id = new
        (spot, word) = (Spot(last: place), nil)
        let seen = PlexSeen.shared.entry(new, desk)
        known = onWall ?? seen?.details.title
        details = seen?.details
        wide = seen?.wide
        poster = known.flatMap { PlexSeen.poster($0, desk) }
        error = nil
        pick = PlexPicked.shared.version(desk.server.id, new)
    }

    /// Its place on the wall it came from, from 0. Looked up again with every new list: titles come in before it while a library is read, or leave.
    var index: Int? { find().index }

    private var onWall: PlexTitle? { index.flatMap { catalog?.title(at: $0) } }

    @discardableResult
    private func find() -> Spot {
        guard let catalog else { return spot }
        let (version, id) = (catalog.version, id)
        if spot.version != version {
            spot.version = version
            spot.index = spot.last.flatMap { catalog.title(at: $0)?.id == id ? $0 : nil } ?? (0..<catalog.count).first { catalog.title(at: $0)?.id == id }
            if let index = spot.index, let now = catalog.title(at: index)?.marks {
                spot.last = index
                if let old = spot.marks, old != now { word = nil }
                spot.marks = now
            }
        }
        return spot
    }

    /// The newest word counts: the server's answer and a mark until the wall says something new, and what was seen before only without a wall.
    private var marks: PlexTitleMarks? {
        _ = heard
        let wall = onWall?.marks
        return word ?? wall ?? (details?.title ?? known)?.marks
    }

    private func hear(_ marks: PlexTitleMarks) {
        find()
        word = marks
        heard += 1
    }

    var title: PlexTitle? {
        guard var title = details?.title ?? known ?? onWall else { return nil }
        if let marks { title.marks = marks }
        return title
    }

    /// What a card outside the wall knows of a title.
    func adopt(_ title: PlexTitle) {
        known = title
        poster = PlexSeen.poster(title, desk)
    }

    var version: PlexVersion? {
        guard let versions = details?.versions else { return nil }
        return versions.first { $0.id == pick && !$0.parts.isEmpty } ?? best
    }

    var best: PlexVersion? { details.flatMap { PlexVersionChoice.best(of: $0.versions, mac: mac, link: .home) } }

    func choose(_ version: Int?) {
        pick = version == best?.id ? nil : version
        PlexPicked.shared.set(pick, desk.server.id, id)
        // (The player asks nobody but its own provider: started from the wall it is that file too.)
        PlexPlayer.provider.pick(pick, desk.server.id, id)
    }

    /// Whether the look may start it: the page's rule, except that it does not wait for the server to say what the files are.
    func mayStart(isStale: Bool) -> Bool {
        guard !isStale, !isGone, let kind = title?.kind, kind == .movie || kind == .episode else { return false }
        return details == nil ? error == nil : version != nil
    }

    var duration: Double { Double(title?.duration ?? 0) }
    var place: Double { Double(title?.place ?? 0) }
    var canResume: Bool { PlexFilmWords.resumes(place: place, of: duration) }
    var isGone: Bool { error == .gone }

    /// "12 of 1,204"
    var position: String? {
        guard let index, let catalog, catalog.count > 1 else { return nil }
        return PlexFilmWords.position(index + 1, of: catalog.count)
    }

    /// The film before or after on the wall; nil where the wall ends.
    func neighbor(_ step: Int) -> Int? {
        guard let catalog else { return nil }
        let spot = find()
        // (It has left the list: what came after it stands in its place now.)
        guard let from = spot.index ?? spot.last.map({ step > 0 ? $0 - 1 : $0 }) else { return nil }
        let next = from + step
        return (0..<catalog.count).contains(next) && catalog.title(at: next) != nil ? next : nil
    }

    /// false: there is no film that way.
    @discardableResult
    func step(_ step: Int) -> Bool {
        guard let next = neighbor(step), let title = catalog?.title(at: next) else { return false }
        show(title.id, at: next)
        return true
    }

    /// The look was moved on the wall itself.
    func go(to title: PlexTitle, at place: Int) { if title.id != id { show(title.id, at: place) } }

    /// The page is told to show another film.
    func go(to new: PlexItemID) { if new != id { show(new, at: nil) } }

    /// Asks the server for the words and, beside them, for the pictures: Play never waits for a poster. Ends with its task; an answer for another film is thrown away.
    /// `answered`: the server has spoken (or could not), and the wide picture is there.
    func load(_ answered: @MainActor () async -> Void = {}) async {
        let mine = turn
        async let poster: Void = loadPoster(mine)
        let isKnown = await loadDetails(mine)
        guard mine == turn, !Task.isCancelled else { return }
        guard isKnown else {
            await answered()
            return await poster
        }
        // (Once more: the wall may not have known where it is, or the server had a bad moment. One that is under way is not asked for twice.)
        async let again: Void = loadPoster(mine)
        await loadWide(mine)
        guard mine == turn, !Task.isCancelled else { return }
        await answered()
        _ = await (poster, again)
    }

    private func loadPoster(_ mine: Int) async {
        guard mine == turn, poster == nil, let path = title?.picture else { return }
        let image = await desk.pictures.load(PlexPictureKey(server: desk.server.id, path: path, size: .standard), urgency: .inView)
        if mine == turn, let image { poster = image }
    }

    private func loadDetails(_ mine: Int) async -> Bool {
        let before = marks
        do throws(PlexError) {
            let found = try await desk.queries.details(id)
            guard mine == turn else { return false }
            // (A mark set meanwhile is newer than this answer.)
            let isNewest = marks == before
            details = found
            error = nil
            if isNewest { hear(found.title.marks) }
            return true
        } catch {
            if mine == turn, error != .canceled { self.error = error }
            return false
        }
    }

    private func loadWide(_ mine: Int) async {
        guard mine == turn, var found = details else { return }
        var picture = wide
        if let key = PlexSeen.wideKey(found, desk) { picture = await desk.pictures.load(key, urgency: .inView) ?? picture } else { picture = nil }
        guard mine == turn else { return }
        wide = picture
        if let marks { found.title.marks = marks }
        PlexSeen.shared.keep(.init(details: found, wide: picture), id, desk)
    }

    /// Once the film stands: the two beside it.
    func readyNeighbors() {
        PlexSeen.shared.ready([1, -1].compactMap { neighbor($0).flatMap { catalog?.title(at: $0)?.id } }, desk)
    }

    /// A mark set by hand, on the wall at once. It throws what the server said.
    /// `item`: the film the mark was asked for, when the page may show another one by now (Try Again).
    func mark(watched: Bool, of item: PlexItemID? = nil) async throws(PlexError) {
        let id = item ?? id
        // (Watch follows it, at once and when it is refused.)
        let change = PlexHandChange(.watched(watched), of: [id])
        change.tell(desk)
        do throws(PlexError) {
            if let catalog { try await catalog.mark([id], watched: watched, through: desk.reports) } else { try await desk.reports.mark([id], watched: watched, when: Date()) }
        } catch {
            change.answered(taken: []).tell(desk)
            throw error
        }
        change.answered(taken: change.items).tell(desk)
        let marks = PlexTitleMarks(watched: watched ? .yes : .no, place: 0)
        PlexSeen.shared.mark(marks, id, desk)
        // (An arrow was pressed while the server was asked: this film was not meant.)
        if id == self.id { hear(marks) }
    }
}
