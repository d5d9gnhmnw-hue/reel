import Foundation

/// A podcast feed (RSS 2.0 with the iTunes tags), read with the bounded XML reader: title, episodes with dates and
/// durations, and where each episode streams from.
struct PodcastFeed: Equatable {
    struct Episode: Identifiable, Equatable {
        var id: String          // guid, or the enclosure address when the feed has none
        var title: String
        var date: Date?
        var duration: Double?   // seconds
        var audio: URL
        var summary: String
        var bytes: Int64?
    }

    var title: String
    var author: String?
    var episodes: [Episode]
    /// Episodes after the first `maxEpisodes`: the feed has them, the list does not.
    var leftOut = 0

    static let maxEpisodes = 500
    /// Long-running shows publish feeds of several megabytes. Only `maxEpisodes` items are built, however many the feed holds.
    static let maxBytes = 16 * 1024 * 1024
    static let xmlLimits = BoundedXML.Limits(maxBytes: maxBytes, maxNodes: 60_000, repeatedElement: "item", maxRepeated: maxEpisodes)
    static let maxTitle = 200
    static let maxSummary = 400

    enum Failure: Error, LocalizedError, Equatable {
        case notAFeed, noEpisodes, unreadable
        var errorDescription: String? {
            switch self {
            case .notAFeed: "This address is not a podcast feed"
            case .noEpisodes: "The feed has no episodes that Reel can play"
            case .unreadable: "The feed could not be read"
            }
        }
    }

    static func parse(_ data: Data, base: URL? = nil) throws -> PodcastFeed {
        let root: XMLNode
        do { root = try BoundedXML.parse(data, limits: xmlLimits) } catch { throw Failure.unreadable }
        guard root.local == "rss", let channel = root.child("channel") else { throw Failure.notAFeed }
        var episodes: [Episode] = []
        var usedIDs = Set<String>()
        for item in channel.all("item").prefix(maxEpisodes) {
            guard let enclosure = item.child("enclosure"), let raw = enclosure.attribute("url"), raw.count <= 4096,
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL,
                  case .allowed(let entry) = NetworkSource.decision(for: url), entry.id == "web" else { continue }   // a feed names web episodes only: never a camera, a multicast group or a file server
            let title = clip(item.child("title")?.trimmed ?? "", maxTitle)
            let guid = item.child("guid")?.trimmed ?? ""
            // Feeds repeat guids (or leave them out): an episode must still be its own row and its own played mark.
            var id = guid.isEmpty ? url.absoluteString : String(guid.prefix(512))
            if !usedIDs.insert(id).inserted {
                id = url.absoluteString
                var n = 2
                while !usedIDs.insert(id).inserted { id = "\(url.absoluteString)#\(n)"; n += 1 }
            }
            episodes.append(Episode(id: id,
                                    title: title.isEmpty ? url.deletingPathExtension().lastPathComponent : title,
                                    date: item.child("pubdate").flatMap { date(from: $0.trimmed) },
                                    duration: item.child("duration").flatMap { duration(from: $0.trimmed) },
                                    audio: url,
                                    summary: clip(plainText(item.child("summary")?.trimmed ?? item.child("description")?.trimmed ?? ""), maxSummary),
                                    bytes: enclosure.attribute("length").flatMap { Int64($0) }))
        }
        guard !episodes.isEmpty else { throw Failure.noEpisodes }
        return PodcastFeed(title: clip(channel.child("title")?.trimmed ?? "Podcast", maxTitle), author: channel.child("author")?.trimmed.nilIfEmpty, episodes: episodes, leftOut: root.leftOut)
    }

    /// "120 episodes", or "First 500 of 1500 episodes" when the feed holds more than are listed.
    var countText: String { leftOut > 0 ? "First \(episodes.count) of \(episodes.count + leftOut) episodes" : "\(episodes.count) episodes" }

    private static func clip(_ s: String, _ n: Int) -> String {
        let t = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" })
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    /// Feed descriptions carry HTML; the list shows the words.
    static func plainText(_ html: String) -> String {
        var out = ""
        var inTag = false
        for ch in html.prefix(20_000) {
            if ch == "<" { inTag = true } else if ch == ">" { inTag = false; out.append(" ") } else if !inTag { out.append(ch) }
        }
        return out.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&quot;", with: "\"")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "1:02:03", "45:10" or "2710" (seconds).
    static func duration(from text: String) -> Double? {
        let parts = text.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 && $0!.isFinite }) else { return nil }
        let values = parts.compactMap { $0 }
        let seconds = values.reduce(0) { $0 * 60 + $1 }
        return seconds > 0 && seconds < 60 * 60 * 100 ? seconds : nil
    }

    static func date(from text: String) -> Date? {
        let formats = ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm Z", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in formats {
            formatter.dateFormat = format
            if let d = formatter.date(from: text) { return d }
        }
        return nil
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Subscriptions and played state, in the app's own defaults. A feed address that carries a secret (a private feed's
/// token, a login) is kept in the Keychain, not in the defaults; the list shows the redacted address.
struct PodcastSubscription: Codable, Equatable, Identifiable {
    var id: String            // hash of the redacted address
    var title: String
    var shownAddress: String
    /// The full address, only when it holds nothing secret; otherwise nil and the Keychain has it.
    var address: String?
    var played: Set<String> = []
    var lastRefreshed: Date?
}

final class PodcastStore: @unchecked Sendable {
    static let shared = PodcastStore(secrets: StateIsolation.isActive ? nil : KeychainSecrets())
    private let defaults: UserDefaults
    private let secrets: CredentialVault.Persistent?
    private let lock = NSLock()
    private let key = "podcastSubscriptions"
    /// The private addresses written or read in this run, by subscription (without a Keychain, the only place they are).
    private var known: [String: String] = [:]
    /// How often one was written or forgotten: an answer that was asked for before that is not kept.
    private var changes = 0
    /// One reader at a time: a second one finds what the first was given instead of asking again.
    private let reader = DispatchQueue(label: "reel.podcast.secrets", qos: .userInitiated)

    init(defaults: UserDefaults = StateIsolation.defaults, secrets: CredentialVault.Persistent?) {
        self.defaults = defaults
        self.secrets = secrets
    }

    var subscriptions: [PodcastSubscription] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    private func load() -> [PodcastSubscription] {
        guard let data = defaults.data(forKey: key), let list = try? JSONDecoder().decode([PodcastSubscription].self, from: data) else { return [] }
        return list
    }

    private func save(_ list: [PodcastSubscription]) { defaults.set(try? JSONEncoder().encode(list), forKey: key) }

    static func id(for url: URL) -> String { String(NetworkSource.redacted(url).hashValueStable) }

    @discardableResult
    func subscribe(to url: URL, title: String) -> PodcastSubscription {
        let clean = NetworkSource.stripped(url)
        let shown = NetworkSource.redacted(url)
        let id = Self.id(for: url)
        let secret = clean.absoluteString != shown || NetworkSource.credentials(in: url) != nil
        lock.lock(); defer { lock.unlock() }
        var list = load()
        if secret {
            let login = NetworkSource.Credentials(user: url.absoluteString, password: "")
            secrets?.write(login, origin: "podcast:\(id)")
            known[id] = url.absoluteString
            changes += 1
        }
        var entry = list.first { $0.id == id } ?? PodcastSubscription(id: id, title: title, shownAddress: shown, address: secret ? nil : clean.absoluteString)
        entry.title = title
        list.removeAll { $0.id == id }
        list.insert(entry, at: 0)
        save(list)
        return entry
    }

    /// The address, if that takes no question to the Keychain.
    func knownAddress(of subscription: PodcastSubscription) -> URL? {
        if let a = subscription.address { return URL(string: a) }
        return lock.withLock { known[subscription.id] }.flatMap { URL(string: $0) }
    }

    /// May wait for the person: macOS asks before a new build reads a secret. The lock is not held while it does. A refusal is not remembered.
    func address(of subscription: PodcastSubscription) -> URL? {
        if let found = knownAddress(of: subscription) { return found }
        let before = lock.withLock { changes }
        guard let read = secrets?.read(origin: "podcast:\(subscription.id)")?.user else { return nil }
        lock.withLock { if changes == before { known[subscription.id] = read } }
        return URL(string: read)
    }

    /// `address`, away from the main thread.
    func reading(_ subscription: PodcastSubscription) async -> URL? {
        await withCheckedContinuation { done in reader.async { done.resume(returning: self.address(of: subscription)) } }
    }

    func unsubscribe(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        save(load().filter { $0.id != id })
        secrets?.remove(origin: "podcast:\(id)")
        known[id] = nil
        changes += 1
        saveStarted(loadStarted().filter { $0.subscription != id })
    }

    func setPlayed(_ played: Bool, episode: String, in id: String) {
        lock.lock(); defer { lock.unlock() }
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        if played { list[i].played.insert(episode) } else { list[i].played.remove(episode) }
        save(list)
    }

    func noteRefreshed(_ id: String, title: String) {
        lock.lock(); defer { lock.unlock() }
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].lastRefreshed = Date()
        list[i].title = title
        save(list)
    }

    /// An episode the owner started. Kept on disk, newest last: most are finished in a later run of the app.
    private struct Started: Codable {
        var key: String
        var subscription: String
        /// Nil for a name that holds a secret: it is not written down.
        var episode: String?
        /// The name left out is the sound file's own address: the address that played says it again.
        var isAddress: Bool?
    }

    private let startedKey = "podcastPlaying"
    static let startedLimit = 64
    /// The names that were left out above, for this run.
    private var unwritten: [String: String] = [:]

    private func loadStarted() -> [Started] {
        defaults.data(forKey: startedKey).flatMap { try? JSONDecoder().decode([Started].self, from: $0) } ?? []
    }

    private func saveStarted(_ list: [Started]) { defaults.set(try? JSONEncoder().encode(list), forKey: startedKey) }

    private static func holdsSecret(_ name: String) -> Bool {
        guard name.contains("://") else { return false }
        // A login or a secret query value; a "#" part, a space or an accent is none. What cannot be read as an address is not written.
        guard let url = URL(string: name) else { return true }
        return NetworkSource.credentials(in: url) != nil || !StreamHistory.secretValues(in: url).isEmpty
    }

    /// The owner started an episode from the podcast window: remember where it belongs, so finishing it can mark it played.
    func notePlaying(stream: URL, subscription: String, episode: String) {
        lock.lock(); defer { lock.unlock() }
        let key = NetworkSource.storageKey(stream)
        let secret = Self.holdsSecret(episode)
        unwritten[key] = secret ? episode : nil
        var list = loadStarted().filter { $0.key != key }
        list.append(Started(key: key, subscription: subscription, episode: secret ? nil : episode, isAddress: secret && episode == stream.absoluteString))
        saveStarted(Array(list.suffix(Self.startedLimit)))
    }

    /// An episode finished playing: mark it played in the subscription it came from.
    func markFinished(streamURL: URL) {
        let key = NetworkSource.storageKey(streamURL)
        let hit: (subscription: String, episode: String)? = lock.withLock {
            guard let started = loadStarted().first(where: { $0.key == key }),
                  let name = started.episode ?? unwritten[key] ?? (started.isAddress == true ? streamURL.absoluteString : nil) else { return nil }
            return (started.subscription, name)
        }
        if let hit { setPlayed(true, episode: hit.episode, in: hit.subscription) }
    }
}

extension String {
    /// A hash that is the same in every run (Swift's own is seeded per process).
    var hashValueStable: UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}
