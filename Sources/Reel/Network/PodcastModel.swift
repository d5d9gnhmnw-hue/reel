import Foundation
import Observation

/// File ▸ Open Other ▸ Podcast Feed…: the subscription list, the episodes of the chosen feed, played marks.
@MainActor
@Observable
final class PodcastModel {
    private(set) var subscriptions: [PodcastSubscription]
    var selectedID: String?
    private(set) var feed: PodcastFeed?
    private(set) var isLoading = false
    private(set) var message: String?
    var newAddress = ""
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The subscription whose feed is being loaded (nil while subscribing).
    @ObservationIgnored private var loadingID: String?
    @ObservationIgnored private let store: PodcastStore
    @ObservationIgnored private let fetch: (URL) async throws -> Data

    init(store: PodcastStore = .shared, fetch: @escaping (URL) async throws -> Data = { try await StreamResolver.fetch($0, maxBytes: PodcastFeed.maxBytes, timeout: 30) }) {
        self.store = store
        self.fetch = fetch
        subscriptions = store.subscriptions
    }

    var selected: PodcastSubscription? { subscriptions.first { $0.id == selectedID } }

    func played(_ episode: PodcastFeed.Episode) -> Bool { selected?.played.contains(episode.id) ?? false }

    /// "12 min left" for a started episode, "" otherwise.
    func progressText(_ episode: PodcastFeed.Episode) -> String {
        guard let at = Preferences.shared.savedPosition(for: episode.audio), let total = episode.duration ?? Preferences.shared.savedDuration(for: episode.audio), total > at else { return "" }
        return "\(max(1, Int(((total - at) / 60).rounded()))) min left"
    }

    func select(_ id: String?) {
        selectedID = id
        loadTask?.cancel()
        isLoading = false
        feed = nil
        message = nil
        if let selected { load(selected) }
    }

    func refresh() { if let selected { load(selected) } }

    private func load(_ subscription: PodcastSubscription) {
        loadTask?.cancel()
        loadingID = subscription.id
        isLoading = true
        // A login kept with the subscription goes back into this run's memory (the request carries it from there, never in the address).
        let known = store.knownAddress(of: subscription).map { NetworkLogin.adopt($0) }
        if known != nil { message = nil }
        loadTask = Task { [weak self, fetch, store] in
            var address = known
            if address == nil {
                // A private feed: macOS may ask before the Keychain hands the address out.
                let saved = await store.reading(subscription)
                guard !Task.isCancelled, let self else { return }
                guard let saved else { self.isLoading = false; return }
                self.message = nil
                address = NetworkLogin.adopt(saved)
            }
            guard let url = address else { return }
            do {
                let parsed = try await Self.read(try await fetch(url), base: url)
                guard !Task.isCancelled, let self, self.selectedID == subscription.id else { return }
                self.feed = parsed
                self.store.noteRefreshed(subscription.id, title: parsed.title)
                self.subscriptions = self.store.subscriptions
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.message = error.localizedDescription
            }
            self?.isLoading = false
        }
    }

    /// A large feed takes a while to read: not on the main thread.
    private nonisolated static func read(_ data: Data, base: URL) async throws -> PodcastFeed {
        try await Task.detached(priority: .userInitiated) { try PodcastFeed.parse(data, base: base) }.value
    }

    /// Subscribes to the address in the box: the feed must read as a podcast first.
    func subscribe() {
        guard let url = NetworkSource.parse(newAddress) else { message = "Type or paste the address of a podcast feed."; return }
        let clean = NetworkLogin.adopt(url)
        guard case .allowed = NetworkSource.decision(for: clean), ["http", "https"].contains(NetworkSource.scheme(of: clean)) else { message = "A podcast feed is a web address (http or https)."; return }
        isLoading = true
        message = nil
        loadTask?.cancel()
        loadingID = nil
        loadTask = Task { [weak self, fetch] in
            do {
                let parsed = try await Self.read(try await fetch(clean), base: clean)
                guard !Task.isCancelled, let self else { return }
                // The address as typed, so a login in it is kept in the Keychain with the subscription (the defaults only ever get the hidden address).
                let entry = self.store.subscribe(to: url, title: parsed.title)
                self.subscriptions = self.store.subscriptions
                self.newAddress = ""
                self.selectedID = entry.id
                self.feed = parsed
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.message = error.localizedDescription
            }
            self?.isLoading = false
        }
    }

    func unsubscribe() {
        guard let id = selectedID else { return }
        store.unsubscribe(id)
        subscriptions = store.subscriptions
        selectedID = nil
        feed = nil
        // The load of the feed that just went is over (a subscription being added goes on).
        if loadingID == id { loadTask?.cancel(); loadingID = nil; isLoading = false; message = nil }
    }

    func setPlayed(_ played: Bool, _ episode: PodcastFeed.Episode) {
        guard let id = selectedID else { return }
        store.setPlayed(played, episode: episode.id, in: id)
        subscriptions = store.subscriptions
    }

    func play(_ episode: PodcastFeed.Episode) {
        guard let id = selectedID else { return }
        store.notePlaying(stream: episode.audio, subscription: id, episode: episode.id)
        WindowManager.shared.openStreams([episode.audio])
    }
}
