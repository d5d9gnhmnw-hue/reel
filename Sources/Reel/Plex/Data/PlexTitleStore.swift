import Foundation

/// A store that can also be asked to look for news, and to look again at the titles somebody sees.
protocol PlexLiveStore: PlexTitleStoring {
    /// One request: did the library change? Everything is asked for again only if it did (or was never read to its end).
    func check() async
    /// These are on the screen. Their marks are asked for if they may be old: titles from disk, and all after a `check` that found no change. Once each.
    func seen(_ items: [PlexItemID]) async
    /// Their marks are asked for now, in view or not.
    func renew(_ items: [PlexItemID]) async
    /// The server took a mark that was set here: what it answers from now on is believed.
    func taken(_ watched: PlexWatched, of items: [PlexItemID]) async
    /// The server did not take it: what was there before comes back.
    func takeBack(_ watched: PlexWatched, of items: [PlexItemID]) async
    /// Why the last asking failed, nil when it worked.
    func trouble() async -> PlexError?
}

extension PlexLiveStore {
    func renew(_ items: [PlexItemID]) async {}
}

/// All titles of one library: read from disk at once, then from the server page by page (design 15.1); ordered and filtered here,
/// never on the main thread; written back when a reading is done. The server stays the truth.
actor PlexTitleStore: PlexLiveStore {
    static let firstPage = 120
    static let page = 1_000
    /// The ids of one question about titles in view.
    static let atOnce = 120
    /// A mark that the server never took is forgotten after this long, like an unsent one.
    static let marksHold = 30.0 * 86_400
    /// Names are ordered as the Finder and Reel's Library do: "Film 2" before "Film 10". The one comparison of the wall's order; type-ahead uses it too.
    static func order(_ a: String, _ b: String) -> ComparisonResult { a.localizedStandardCompare(b) }
    static func isBefore(_ a: PlexTitle, _ b: PlexTitle) -> Bool {
        let order = order(a.sortTitle, b.sortTitle)
        return order == .orderedSame ? a.id.raw < b.id.raw : order == .orderedAscending
    }

    private let library: PlexLibrary
    private let client: any PlexServing
    private let disk: PlexDisk
    private let generation: Int
    private let writesAfter: Double

    private var titles: [PlexTitle] = []
    /// Folded names for the search, one for each title.
    private var keys: [String] = []
    /// The places of `titles` in the order of their names.
    private var byName: [Int] = []
    private var places: [PlexItemID: Int]?
    /// Built when the first color comes: one comes for every picture that is unpacked.
    private var posters: [String: Int]?
    private var marks: [PlexItemID: Held] = [:]
    /// Goes up with every mark and every word that one was taken, so that an answer can be told from an older one.
    private var turn = 0
    /// `contentChangedAt` of what is held.
    private var changedAt = 0
    private var complete = false
    /// The titles are from disk, or the library did not change since they were read (somebody may have watched one elsewhere all the same).
    private var marksMayBeOld = false
    private var askedAbout: Set<PlexItemID> = []
    private var failure: PlexError?

    private var opened = false
    private var hasReadFile = false
    private var loading: Task<PlexError?, Never>?
    private var waitingForFirst: [CheckedContinuation<Void, Never>] = []
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var revision = 0
    private var made: [Order: (revision: Int, arrangement: PlexArrangement)] = [:]
    private var writing: Task<Void, Never>?
    private var unwritten = false

    /// What the episodes of each show are there in. A list of shows does not say it, so the episodes are read, and only once somebody asks for it.
    private var episodes: [PlexItemID: PlexQualities] = [:]
    /// `changedAt` when they were read; nil: never.
    private var episodesAt: Int?
    private var readingEpisodes: Task<Void, Never>?
    /// Asked for while the shows themselves were still coming.
    private var wantsEpisodes = false
    /// An arrangement went out that said so while the titles were being read.
    private var saidLooking = false
    /// The last reading failed at this moment: not tried again for a while, unless somebody asks for news.
    private var episodesFailed: ContinuousClock.Instant?

    private struct Order: Hashable {
        let sort: PlexSort, show: PlexShow, quality: PlexQuality?
        var needsQualities: Bool { sort == .quality || quality != nil }
    }

    /// A mark set here, and what is known of it.
    private struct Held {
        var mark: PlexHandMark
        /// Questions asked before this turn know nothing of it.
        var from = 0
        /// The server has it, or has been believed since: `mark` is what it said last. Kept for this run, for answers to older questions; not on disk.
        var isTaken = false
        /// What the server says without it.
        var before: (watched: PlexWatched, place: Float)?
    }

    init(library: PlexLibrary, client: any PlexServing, disk: PlexDisk = .shared, writesAfter: Double = 5) {
        self.library = library
        self.client = client
        self.disk = disk
        self.writesAfter = writesAfter
        generation = disk.generation(client.server)
    }

    private var fileName: String { PlexDisk.name([client.server.raw, library.id]) }

    // MARK: What is shown

    /// Known from disk: at once. Never seen: when the first page is here (or the server could not be asked).
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement { await arranged(sort, show: show, quality: nil) }

    func arranged(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) async -> PlexArrangement {
        open()
        if titles.isEmpty, loading != nil { await withCheckedContinuation { waitingForFirst.append($0) } }
        let order = Order(sort: sort, show: show, quality: quality)
        let known = order.needsQualities ? lookForQualities() : .known
        if known == .looking, loading != nil { saidLooking = true }
        if let kept = made[order], kept.revision == revision, kept.arrangement.qualities == known { return kept.arrangement }
        var arrangement = arrange(order)
        arrangement.qualities = known
        // (The last two: the one that is shown and the one before it.)
        if made.count >= 2, made[order] == nil, let old = made.min(by: { $0.value.revision < $1.value.revision })?.key { made[old] = nil }
        made[order] = (revision, arrangement)
        return arrangement
    }

    private func arrange(_ order: Order) -> PlexArrangement {
        var left = order.show == .everything && order.quality == nil ? byName : byName.filter { index in
            let title = titles[index]
            if let quality = order.quality, !title.quality.has(quality) { return false }
            switch order.show {
            case .everything: return true
            case .unwatched:
                // A show is unwatched while one episode is.
                if title.kind == .show, case .partly(let left) = title.watched { return left > 0 }
                return title.watched == .no
            case .inProgress:
                if case .partly = title.watched { return true }
                return false
            }
        }
        if order.sort != .title {
            // The names are in order already: they decide between equals.
            left = left.enumerated().sorted { one, other in
                let a = titles[one.element], b = titles[other.element]
                switch order.sort {
                case .added: return (b.addedAt, one.offset) < (a.addedAt, other.offset)
                case .year: return (b.year, one.offset) < (a.year, other.offset)
                case .duration: return (a.duration, one.offset) < (b.duration, other.offset)
                case .quality: return (b.quality.rank, one.offset) < (a.quality.rank, other.offset)
                case .title: return one.offset < other.offset
                }
            }.map(\.element)
        }
        return PlexArrangement(titles: left.map { titles[$0] }, keys: left.map { keys[$0] })
    }

    func changes() async -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.stopListening(id) } }
        listeners[id] = continuation
        return stream
    }

    private func stopListening(_ id: UUID) { listeners[id] = nil }

    func trouble() async -> PlexError? { failure }

    private func publish() {
        revision += 1
        for listener in listeners.values { listener.yield() }
    }

    private func wake() {
        let waiting = waitingForFirst
        waitingForFirst = []
        for one in waiting { one.resume() }
    }

    // MARK: From disk

    /// Once: what is on disk, and then the server only when it says that something is new.
    private func open() {
        readFile()
        guard !opened else { return }
        opened = true
        // (The list of libraries may itself be the one of last time: a lower number is no news, `check` asks. 0: the server does not say.)
        if !complete || changedAt < library.changedAt || library.changedAt == 0 { _ = load(as: library.changedAt) }
    }

    /// Once: what is on disk. Asks nobody.
    private func readFile() {
        guard !hasReadFile else { return }
        hasReadFile = true
        if let data = disk.read(client.server, fileName, .titles, limit: PlexDisk.titlesLimitEach, seen: true) {
            if let content = PlexTitleFile.read(data, owner: fileName) {
                marks = content.marks.mapValues { Held(mark: $0) }
                // (Of a server that does not say when it changed nobody knows whether they still hold.)
                episodesAt = content.changedAt == 0 ? nil : content.qualitiesAt
                if library.kind == .show { episodes = Dictionary(content.titles.map { ($0.id, $0.quality) }, uniquingKeysWith: { first, _ in first }) }
                take(content.titles)
                (changedAt, complete, marksMayBeOld) = (content.changedAt, content.complete, true)
            } else {
                disk.remove(client.server, fileName, .titles)
            }
        }
    }

    /// The titles as a whole, with everything worked out that goes with them.
    private func take(_ new: [PlexTitle]) {
        titles = new
        keys = new.map { PlexArrangement.folded($0.title) }
        byName = new.indices.sorted { Self.isBefore(new[$0], new[$1]) }
        places = nil
        posters = nil
    }

    /// More at the end: only the new ones are sorted, then merged in.
    private func append(_ new: [PlexTitle]) {
        let start = titles.count
        titles += new
        keys += new.map { PlexArrangement.folded($0.title) }
        let added = (start..<titles.count).sorted { Self.isBefore(titles[$0], titles[$1]) }
        var merged: [Int] = []
        merged.reserveCapacity(titles.count)
        var i = 0, j = 0
        while i < byName.count || j < added.count {
            if j == added.count || (i < byName.count && !Self.isBefore(titles[added[j]], titles[byName[i]])) {
                merged.append(byName[i]); i += 1
            } else {
                merged.append(added[j]); j += 1
            }
        }
        byName = merged
        places = nil
        posters = nil
    }

    private func place(_ id: PlexItemID) -> Int? {
        if places == nil { places = Dictionary(titles.indices.map { (titles[$0].id, $0) }, uniquingKeysWith: { first, _ in first }) }
        return places?[id]
    }

    // MARK: From the server

    func loadAgain() async throws(PlexError) {
        open()
        (episodesAt, episodesFailed) = (nil, nil)
        if let error = await load(as: changedAt == 0 ? library.changedAt : changedAt).value { throw error }
    }

    func check() async {
        open()
        if let loading { _ = await loading.value; return }
        do {
            let answer = try await client.send(PlexRequest<PlexAnswer>(path: "/library/sections/all"))
            failure = nil
            // (The server answers again: whoever waits for the qualities asks once more.)
            if episodesFailed != nil { episodesFailed = nil; publish() }
            guard let now = answer.MediaContainer.directories.items.first(where: { $0.key == library.id }) else { return }
            // (0: the server does not say when it changed, so only reading again can tell.)
            if now.changedAt != changedAt || now.changedAt == 0 || !complete {
                _ = await load(as: now.changedAt).value
            } else {
                marksMayBeOld = true
                askedAbout = []
            }
        } catch {
            failure = error
        }
    }

    /// One reading at a time: a second asker waits for the first.
    private func load(as stamp: Int) -> Task<PlexError?, Never> {
        if let loading { return loading }
        let task = Task { () -> PlexError? in
            let error = await read(stamp)
            loading = nil
            failure = error
            wake()
            // (Also when it failed: whoever shows nothing learns why.)
            if error != nil { publish() }
            if wantsEpisodes, error == nil { _ = lookForQualities() }
            // Whoever was told that it is being looked for hears how it ended, also when nothing is new.
            if saidLooking { saidLooking = false; publish() }
            return error
        }
        loading = task
        return task
    }

    // MARK: Qualities

    /// Films say it in their list. For shows the episodes are read when somebody first asks, and again when the library has changed since.
    private func lookForQualities() -> PlexArrangement.Qualities {
        guard library.kind == .show else {
            // (Not whole: a first reading, or the file of an older Reel.)
            return complete ? .known : loading != nil ? .looking : .unknown
        }
        if readingEpisodes != nil { return .looking }
        if loading != nil { wantsEpisodes = true; return .looking }
        if complete, episodesAt == changedAt { return .known }
        if !complete { return .unknown }
        if let failed = episodesFailed, failed.duration(to: .now) < .seconds(30) { return .unknown }
        wantsEpisodes = false
        episodesFailed = nil
        readingEpisodes = Task {
            let isWhole = await readEpisodes(as: changedAt)
            readingEpisodes = nil
            if !isWhole { episodesFailed = .now }
            publish()
        }
        return .looking
    }

    /// Page by page; each page is shown as it comes. false: it broke off.
    private func readEpisodes(as stamp: Int) async -> Bool {
        var found: [PlexItemID: PlexQualities] = [:], ids: Set<PlexItemID> = []
        var start = 0, requests = 0, wasFull = false
        while requests < 400 {
            guard disk.generation(client.server) == generation else { return false }
            requests += 1
            var request = PlexRequest<PlexAnswer>(path: "/library/sections/\(library.id)/all", maxBytes: 16 << 20, seconds: 30)
            request.query = [("type", "4"), ("sort", "titleSort"), ("excludeElements", "Genre,Country,Director,Writer,Role"), ("excludeFields", "summary,tagline")]
            guard let container = try? await client.send(request.page(start: start, size: Self.page)).MediaContainer else { return false }
            let came = container.items.items.count + container.items.leftOut
            var isNew = false, changed: Set<PlexItemID> = []
            for one in container.items.items where ids.insert(one.title.id).inserted {
                isNew = true
                guard let show = one.episode?.show, !one.title.quality.isEmpty else { continue }
                found[show, default: []].formUnion(one.title.quality)
                if episodes[show]?.isSuperset(of: one.title.quality) != true { episodes[show, default: []].formUnion(one.title.quality); changed.insert(show) }
            }
            start += came
            if !changed.isEmpty { put(changed); publish() }
            // (As with the titles: nothing after a full page is a hole; after a short one the stated total was too high.)
            if came == 0, wasFull, let total = container.totalSize, start < total { return false }
            wasFull = came >= Self.page
            if came == 0 || (!isNew && !container.items.items.isEmpty) { break }
            if let total = container.totalSize, start >= total, came < Self.page { break }
        }
        guard disk.generation(client.server) == generation else { return false }
        // What is not there any more goes only now.
        let old = episodes
        episodes = found
        put(Set(old.keys).union(found.keys).filter { old[$0] != found[$0] })
        episodesAt = stamp
        write()
        return true
    }

    private func put(_ shows: Set<PlexItemID>) {
        for show in shows { if let index = place(show) { titles[index].quality = episodes[show] ?? [] } }
    }

    private func read(_ stamp: Int) async -> PlexError? {
        // Nothing to show yet: each page is shown as it comes. Otherwise the old list stays until the new one is whole.
        let progressive = titles.isEmpty
        var found: [PlexTitle] = [], ids: Set<PlexItemID> = [], viewed: [PlexItemID: Double] = [:]
        /// The turn in which each of `found` was asked for.
        var turns: [Int] = []
        var start = 0, requests = 0, wasFull = false, stated: Int?
        let marksBefore = unsentMarks
        let grounds = Dictionary(titles.compactMap { title in title.picture.flatMap { title.ground == 0 ? nil : ($0, title.ground) } }, uniquingKeysWith: { first, _ in first })
        while found.count < PlexTitleFile.most, requests < 400 {
            guard disk.generation(client.server) == generation else { return .canceled }
            let size = requests == 0 ? Self.firstPage : Self.page
            requests += 1
            var request = PlexRequest<PlexAnswer>(path: "/library/sections/\(library.id)/all", maxBytes: 16 << 20, seconds: 30)
            // (A wish, not a promise (api.md 3.5): what a wall does not show is left out. `Media` says the quality of a film.)
            request.query = [("type", library.kind == .show ? "2" : "1"), ("sort", "titleSort"), ("excludeElements", "Genre,Country,Director,Writer,Role"),
                             ("excludeFields", "summary,tagline")]
            let container: PlexAnswer.Container, asked = turn
            do {
                container = try await client.send(request.page(start: start, size: size)).MediaContainer
            } catch {
                // What came of a first reading is kept, marked as not whole.
                if progressive, !titles.isEmpty { write() }
                return error
            }
            let came = container.items.items.count + container.items.leftOut
            stated = container.totalSize ?? stated
            // Nothing after a full page, though the server says that there is more: a hole, not the end. The old list stays, and the next check reads again.
            // (After a short page it is the end: some state a total that is too high.)
            if came == 0, wasFull, let stated, start < stated {
                if progressive, !titles.isEmpty { write() }
                return .notUnderstood(what: "list")
            }
            wasFull = came >= size
            var new: [PlexTitle] = []
            for item in container.items.items where ids.insert(item.title.id).inserted {
                var title = item.title
                title.ground = title.picture.flatMap { grounds[$0] } ?? 0
                if library.kind == .show { title.quality = episodes[title.id] ?? [] }
                if marks[title.id] != nil { viewed[title.id] = item.lastViewedAt }
                new.append(title)
            }
            found += new
            turns += repeatElement(asked, count: new.count)
            start += came
            if progressive, !new.isEmpty {
                var shown = new
                for index in shown.indices { apply(&shown[index], viewed: viewed[shown[index].id], asked: asked) }
                append(shown)
                publish()
                wake()
            }
            // The end: nothing came, nothing new came (paging ignored, a page twice), or a short page at the stated total.
            if came == 0 || (new.isEmpty && !container.items.items.isEmpty) { break }
            if let total = container.totalSize, start >= total, came < size { break }
        }
        guard disk.generation(client.server) == generation else { return .canceled }
        for index in found.indices where marks[found[index].id] != nil { apply(&found[index], viewed: viewed[found[index].id], asked: turns[index]) }
        // (The episodes may have been read meanwhile: what they said last counts, not what was known when the page came.)
        if library.kind == .show { for index in found.indices { found[index].quality = episodes[found[index].id] ?? [] } }
        // Everything is left alone when nothing changed.
        var same = false
        if !progressive, found.count == titles.count { same = found.allSatisfy { title in place(title.id).map { titles[$0] } == title } }
        let newStamp = changedAt != stamp || !complete
        (changedAt, complete, marksMayBeOld) = (stamp, true, false)
        if !progressive, !same {
            take(found)
            publish()
        }
        if progressive || !same || newStamp || unsentMarks != marksBefore { write() }
        return nil
    }

    func seen(_ items: [PlexItemID]) async {
        guard marksMayBeOld else { return }
        var left = items.filter { place($0) != nil && !askedAbout.contains($0) }[...]
        askedAbout.formUnion(left)
        // (A large window with small posters shows more than one question can hold.)
        while !left.isEmpty {
            guard disk.generation(client.server) == generation, await askForMarks(Array(left.prefix(Self.atOnce))) else { return askedAbout.subtract(left) }
            left = left.dropFirst(Self.atOnce)
        }
    }

    func renew(_ items: [PlexItemID]) async {
        let mine = items.filter { place($0) != nil }
        if !mine.isEmpty { _ = await askForMarks(mine) }
    }

    /// false: no answer.
    private func askForMarks(_ ask: [PlexItemID]) async -> Bool {
        let asked = turn
        var request = PlexRequest<PlexAnswer>(path: "/library/metadata/" + ask.map(\.raw).joined(separator: ","))
        request.query = [("excludeElements", "Media,Genre,Country,Director,Writer,Role")]
        do {
            let answer = try await client.send(request)
            var changed = false
            let marksBefore = unsentMarks
            for item in answer.MediaContainer.items.items {
                guard let index = place(item.title.id) else { continue }
                var title = item.title
                title.ground = titles[index].picture == title.picture ? titles[index].ground : 0
                // (Not asked for here: this is about the marks.)
                title.quality = titles[index].quality
                apply(&title, viewed: item.lastViewedAt, asked: asked)
                // (The name stays: its place in the order comes with the next whole reading.)
                title.title = titles[index].title
                title.sortTitle = titles[index].sortTitle
                if title != titles[index] {
                    if title.picture != titles[index].picture { posters = nil }
                    titles[index] = title
                    changed = true
                }
            }
            failure = nil
            if changed { publish() }
            if changed || unsentMarks != marksBefore { writeSoon() }
            return true
        } catch {
            return false
        }
    }

    // MARK: Marks and colors

    func set(_ watched: PlexWatched, place where_: Float, of items: [PlexItemID]) async {
        // (A mark from the Watch page is no reason to read a whole library that nobody has opened.)
        readFile()
        turn += 1
        var changed = false
        for id in items {
            guard let index = place(id) else { continue }
            let old = marks[id].flatMap { $0.isTaken ? nil : $0.before }
            marks[id] = Held(mark: PlexHandMark(watched: watched, place: where_, when: Date().timeIntervalSince1970), from: turn,
                             before: old ?? (titles[index].watched, titles[index].place))
            titles[index].watched = watched
            titles[index].place = where_
            changed = true
        }
        if changed { publish(); write() }
    }

    func taken(_ watched: PlexWatched, of items: [PlexItemID]) async {
        turn += 1
        let before = unsentMarks
        // (Not one that was set anew meanwhile.)
        for id in items where marks[id]?.mark.watched == watched { (marks[id]!.isTaken, marks[id]!.from) = (true, turn) }
        if unsentMarks != before { writeSoon() }
    }

    func takeBack(_ watched: PlexWatched, of items: [PlexItemID]) async {
        var changed = false
        for id in items {
            guard let held = marks[id], !held.isTaken, held.mark.watched == watched else { continue }
            marks[id] = nil
            guard let before = held.before, let index = place(id) else { continue }
            (titles[index].watched, titles[index].place) = before
            changed = true
        }
        if changed { publish(); write() }
    }

    /// Marks the server is not known to have: these are kept on disk.
    private var unsentMarks: Int { marks.values.count { !$0.isTaken } }

    /// The server's answer to a question of the turn `asked`, and a mark set here: the mark holds until the server has it, or somebody has watched since.
    private func apply(_ title: inout PlexTitle, viewed: Double?, asked: Int) {
        guard let held = marks[title.id] else { return }
        let mark = held.mark
        // Asked before: it knows nothing of the mark.
        if asked < held.from { return (title.watched, title.place) = (mark.watched, mark.place) }
        let agrees = switch (title.watched, mark.watched) {
        case (.no, .no), (.yes, .yes): true
        case (.partly, .partly): abs(title.place - mark.place) < 2
        default: false
        }
        if held.isTaken || agrees || (viewed ?? 0) > mark.when + 5 || Date().timeIntervalSince1970 - mark.when > Self.marksHold {
            // The server is believed from now on. (What it said stays for this run: a page that was asked for earlier may still come.)
            marks[title.id] = Held(mark: PlexHandMark(watched: title.watched, place: title.place, when: mark.when), from: asked, isTaken: true)
        } else {
            marks[title.id]!.before = (title.watched, title.place)
            (title.watched, title.place) = (mark.watched, mark.place)
        }
    }

    /// The average color of a poster, found when it was decoded. In the next arrangement that is asked for, and in the next writing.
    func ground(_ color: UInt32, of picture: String) {
        if posters == nil { posters = Dictionary(titles.indices.compactMap { at in titles[at].picture.map { ($0, at) } }, uniquingKeysWith: { first, _ in first }) }
        guard let index = posters?[picture], titles[index].ground != color else { return }
        titles[index].ground = color
        revision += 1
        writeSoon(after: writesAfter * 6)
    }

    // MARK: To disk

    private func writeSoon(after: Double? = nil) {
        unwritten = true
        guard writing == nil else { return }
        let wait = after ?? writesAfter
        writing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            await self?.writeIfNeeded()
        }
    }

    private func writeIfNeeded() {
        writing = nil
        if unwritten { write() }
    }

    private func write() {
        unwritten = false
        let content = PlexTitleFile.Content(changedAt: changedAt, complete: complete, titles: titles, marks: marks.filter { !$0.value.isTaken }.mapValues(\.mark),
                                           qualitiesAt: episodesAt)
        disk.write(PlexTitleFile.data(content, owner: fileName), client.server, fileName, .titles, generation: generation)
    }
}
