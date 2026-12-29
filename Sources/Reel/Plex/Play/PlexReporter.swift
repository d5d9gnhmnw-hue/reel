import Foundation

/// Tells the server what is playing and where it stopped, and keeps what could not be sent (`PlexOutbox`). One for each server.
/// It has no clock of its own: the provider, which knows the player, says where the film stands every ten seconds, also while it is paused.
actor PlexReporter: PlexReporting {
    fileprivate let client: any PlexServing
    private let outbox: PlexOutbox
    private let ended: @Sendable (PlexServerKey, PlexItemID, String, String?) -> Void
    private var running: Task<Void, Never>?
    private var again = false
    /// The report that is on its way, and who waits until it is over.
    private var onItsWay: PlexOutbox.Entry?, waitsForIt: [CheckedContinuation<Void, Never>] = []
    /// Sessions the server has ended: nothing more is asked about them.
    private var over: Set<String> = []
    /// Titles (`Entry.key`) the server could not answer for, and when: the others do not wait for them.
    private var refused: [String: Date] = [:]
    /// So many in one round, then it is taken for the server's own trouble.
    private static let refusalsARound = 3

    private static let identifier = ("identifier", "com.plexapp.plugins.library")

    init(client: any PlexServing, outbox: PlexOutbox = .shared,
         ended: @escaping @Sendable (PlexServerKey, PlexItemID, String, String?) -> Void = { PlexPlayer.serverEnded($0, $1, session: $2, words: $3) }) {
        self.client = client
        self.outbox = outbox
        self.ended = ended
    }

    // MARK: What is playing

    nonisolated func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {
        let state: String?
        switch event {
        case .playing: state = "playing"
        case .paused: state = "paused"
        case .buffering: state = "buffering"
        case .ended, .failed, .closed(.some): state = "stopped"
        case .moved, .place: state = nil
        case .opening, .ready, .closed(nil): return
        }
        var finished = false
        if case .ended = event { finished = true }
        outbox.put(server: item.server.raw, item: item.item.raw, session: PlexSessions.id(item.server, item.item), state: state, place: place, length: length,
                   when: when, ended: finished, continuing: PlexContinuing.take(item))
        Task { await self.sendWaiting() }
    }

    /// Sends what waits, the oldest first, until there is nothing left or the server does not answer. A call while one is under way waits for it.
    func sendWaiting() async {
        if let running { again = true; await running.value; return }
        let task = Task {
            repeat { again = false; await outbox.inLine(server: client.server.raw) { await self.drain() } } while again
            running = nil
        }
        running = task
        await task.value
    }

    /// From the player, when an episode is opened: a mark on its show is a mark on it.
    nonisolated func belongs(_ item: PlexItemID, to show: PlexItemID) { outbox.belongs(server: client.server.raw, item: item.raw, to: show.raw) }

    /// What the server has not been told of a title. To be asked before the server is: what is on its way may arrive after its answer has left.
    nonisolated func unsent(_ item: PlexItemID) -> PlexOutbox.Entry? { outbox.last(server: client.server.raw, item: item.raw) }

    /// The place in it; nil when the server has something newer.
    func place(of unsent: PlexOutbox.Entry) async -> Double? {
        if unsent.yields { return nil }
        if unsent.deferred || unsent.repeated, Self.isNewer(try? await look(unsent.item), than: unsent) { return nil }
        return unsent.ended ? 0 : unsent.place
    }

    func waiting() async -> Int { outbox.count(server: client.server.raw) }

    /// At quit: what is unsent goes to disk first; then at most `seconds` for the server. Returns at once when nothing is unsent.
    nonisolated func flush(within seconds: Double) {
        outbox.save()
        guard outbox.count(server: client.server.raw) > 0, seconds > 0 else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { await self.sendWaiting(); done.signal() }
        _ = done.wait(timeout: .now() + seconds)
        outbox.save()
    }

    private func drain() async {
        var passed: Set<String> = []
        while passed.count < Self.refusalsARound, let entry = outbox.next(server: client.server.raw, but: passed, refused: refused) {
            if over.contains(entry.session) { outbox.drop(entry); continue }
            onItsWay = entry
            defer { onItsWay = nil; waitsForIt.forEach { $0.resume() }; waitsForIt = [] }
            do throws(PlexError) {
                try await send(entry)
                refused[entry.key] = nil
                outbox.sent(entry)
                if entry.deferred { outbox.save() }
            } catch {
                switch error {
                // The server's trouble, or a sign-in to sort out: it may well pass. But it has answered, so the others are tried.
                case .refused(let code, _) where code >= 500 || code == 401: fallthrough
                case .starting, .notUnderstood:
                    passed.insert(entry.key)
                    refused[entry.key] = Date()
                    outbox.failed(entry)
                    outbox.save()
                case .gone, .refused, .tooLarge:
                    outbox.drop(entry)   // it will not get better
                    outbox.save()
                default:
                    outbox.failed(entry)   // nobody answers: the rest waits too
                    outbox.save()
                    return
                }
            }
        }
    }

    private struct Item: Decodable, Sendable {
        struct One: Decodable, Sendable {
            let viewCount: Double?, lastViewedAt: Double?, viewOffset: Double?
            private enum Key: String, CodingKey { case viewCount, lastViewedAt, viewOffset }
            init(from decoder: any Decoder) throws {
                let box = try decoder.container(keyedBy: Key.self)
                (viewCount, lastViewedAt, viewOffset) = (box.amount(.viewCount), box.amount(.lastViewedAt), box.amount(.viewOffset))
            }
        }
        struct Container: Decodable, Sendable { let Metadata: PlexList<One>? }
        let MediaContainer: Container
    }

    private func look(_ item: String) async throws(PlexError) -> Item.One? {
        guard let id = item.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw .gone }
        let found = try await client.send(PlexRequest<Item>(path: "/library/metadata/\(id)"))
        return found.MediaContainer.Metadata?.items.first
    }

    /// Somebody went on elsewhere, or set a mark, after this had happened here.
    private static func isNewer(_ there: Item.One?, than entry: PlexOutbox.Entry) -> Bool {
        guard let there, let seen = there.lastViewedAt, seen > entry.when.timeIntervalSince1970 + 1 else { return false }
        // (A server may write down when it was told, by its own clock. So for a film that is still open here the place has to be another one, too.)
        return entry.deferred || abs((there.viewOffset ?? 0) / 1_000 - entry.place) > 1
    }

    private struct Answer: Decodable, Sendable {
        struct Container: Decodable, Sendable {
            /// Whatever it says: only that there is one counts.
            let isOver: Bool, terminationText: String?
            private enum Key: String, CodingKey { case terminationCode, terminationText }
            init(from decoder: any Decoder) throws {
                let box = try decoder.container(keyedBy: Key.self)
                isOver = box.whole(.terminationCode) != nil
                terminationText = box.words(.terminationText)
            }
        }
        let MediaContainer: Container?
    }

    private func send(_ entry: PlexOutbox.Entry) async throws(PlexError) {
        var entry = entry
        // An older report never replaces a newer one: somebody may have gone on elsewhere while the server could not be reached, or while the film stood paused here.
        if entry.deferred || entry.repeated || entry.yields {
            let there = try await look(entry.item)
            if entry.yields || Self.isNewer(there, than: entry) {
                guard entry.state == "stopped", !entry.deferred else { return }
                // The session is still open there: it is closed at the server's own place.
                entry.place = (there?.viewOffset ?? 0) / 1_000
                if let seen = there?.lastViewedAt, seen > 0 { entry.when = Date(timeIntervalSince1970: seen) }
            }
        }
        // (A time that no clock has, from a server or a damaged file, ends no Reel; and what is still to come is told as now.)
        let since = entry.when.timeIntervalSince1970, updated = Int(min(Date().timeIntervalSince1970, max(0, since.isFinite ? since : 0)))
        func milliseconds(_ seconds: Double) -> String { String(Int(min(1e9, max(0, seconds.isFinite ? seconds : 0)) * 1_000)) }
        var request = PlexRequest<Answer>(path: "/:/timeline", query: [
            ("ratingKey", entry.item), ("key", "/library/metadata/\(entry.item)"), ("state", entry.state), ("time", milliseconds(entry.place)),
            ("duration", milliseconds(entry.length)), ("updated", String(updated)),
        ])
        request.method = "POST"
        request.seconds = 8
        if entry.state == "stopped" { request.query.append(("continuing", entry.continuing ? "1" : "0")) }
        if entry.deferred { request.query.append(("offline", "1")) }
        request.headers = [("X-Plex-Session-Identifier", entry.session)]
        do {
            let answer = try await client.send(request)
            // (A stop that closes the session of a title somebody took out of Continue Watching puts it back there: it is taken out once more.)
            if entry.yields, entry.state == "stopped", outbox.isHidden(entry) { try await remove(entry.item) }
            if answer.MediaContainer?.isOver == true {
                over.insert(entry.session)
                outbox.forget(session: entry.session)
                if let server = PlexServerKey(raw: entry.server), let item = PlexItemID(entry.item) {
                    ended(server, item, entry.session, answer.MediaContainer?.terminationText)
                }
                return
            }
        } catch {
            // (An answer that says nothing has still been taken.)
            guard case .notUnderstood = error else { throw error }
        }
        // Seen to its end: a place alone sets no mark, and when the server calls something watched is not documented. So it is looked up, not assumed.
        // (Watched before: the count says nothing, but a place that stays at the end keeps it in Continue Watching.)
        if entry.ended, let after = try await look(entry.item), (after.viewCount ?? 0) == 0 || (after.viewOffset ?? 0) > 0 {
            try await scrobble(entry.item, true)
        }
    }

    // MARK: Marks

    private func scrobble(_ item: String, _ watched: Bool) async throws(PlexError) {
        var request = PlexRequest<PlexNothing>(path: watched ? "/:/scrobble" : "/:/unscrobble", query: [Self.identifier, ("key", item)])
        request.method = "PUT"
        _ = try await client.send(request)
    }

    /// A mark set by hand is the last word: no report from before it reaches the server after it.
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
        for item in items { try await lastWord(on: item, watched: watched, when: when) }
    }

    /// The same for a title taken out of Continue Watching: the clock of a paused film would put it back.
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) { try await lastWord(on: item, watched: nil, when: Date()) }

    /// `watched` nil: it is taken out of Continue Watching.
    private func lastWord(on item: PlexItemID, watched: Bool?, when: Date) async throws(PlexError) {
        let server = client.server.raw
        // (Before the server is asked: the clock of a paused film goes on meanwhile.)
        let titles = outbox.titles(server: server, of: item.raw)
        let marks = titles.compactMap { title in
            PlexItemID(title).flatMap { PlexSessions.known(client.server, $0) }.flatMap { outbox.mark(server: server, item: title, session: $0) }
        }
        // What waits stays here until the server has it; what comes after is told then.
        outbox.hold(server: server, item: item.raw)
        defer { if outbox.release(server: server, item: item.raw) { Task { await self.sendWaiting() } } }
        // A report that is on its way would reach the server afterward and undo it. (Each ends within the time limits of its requests.)
        while onItsWay?.isPart(of: item.raw) == true { await withCheckedContinuation { waitsForIt.append($0) } }
        do throws(PlexError) {
            if let watched { try await scrobble(item.raw, watched) } else { try await remove(item.raw) }
        } catch {
            marks.forEach(outbox.unmark)
            throw error
        }
        if watched == nil { titles.forEach { outbox.hide(server: server, item: $0) } }
        outbox.forget(server: server, item: item.raw, before: when)
    }

    private func remove(_ item: String) async throws(PlexError) {
        // not documented: the action is (api.md 5.2); that it is a PUT with the title's number comes from open source only.
        var request = PlexRequest<PlexNothing>(path: "/actions/removeFromContinueWatching", query: [("ratingKey", item)])
        request.method = "PUT"
        _ = try await client.send(request)
    }
}

/// One reporter for each server, for the windows and for the player: each remembers what its server has refused and ended.
enum PlexReporters {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var all: [PlexServerKey: PlexReporter] = [:]

    /// With another way to the server (after another sign-in) it is another one.
    static func reporter(for client: any PlexServing) -> PlexReporter {
        lock.withLock {
            if let known = all[client.server], known.client as AnyObject === client as AnyObject { return known }
            let new = PlexReporter(client: client)
            all[client.server] = new
            return new
        }
    }

    /// Sign Out.
    static func forget() { lock.withLock { all = [:] } }
}

/// Said by the provider just before the last report of a title whose list goes on with the next one.
enum PlexContinuing {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var items: Set<PlexItemAddress> = []
    static func set(_ item: PlexItemAddress) { _ = lock.withLock { items.insert(item) } }
    static func take(_ item: PlexItemAddress) -> Bool { lock.withLock { items.remove(item) != nil } }
    /// Sign Out.
    static func forget() { lock.withLock { items = [] } }
}
