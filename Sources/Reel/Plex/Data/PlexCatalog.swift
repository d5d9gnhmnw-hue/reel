import Foundation
import Observation

/// The titles of one library in one order, for the wall. Lives on the main actor and only swaps finished arrangements: asking the store,
/// ordering and narrowing all happen elsewhere.
@MainActor
@Observable
final class PlexCatalog {
    private(set) var count = 0
    /// Goes up with every arrangement that is swapped in.
    private(set) var version = 0
    private(set) var sort = PlexSort.title
    private(set) var show = PlexShow.everything
    /// Only what is there in this one; nil: all.
    private(set) var quality: PlexQuality?
    /// Whether the qualities are known, when they matter for this order.
    private(set) var qualities = PlexArrangement.Qualities.known
    /// Why there may be nothing, or nothing new: the last asking failed.
    private(set) var failure: PlexError?

    @ObservationIgnored private let store: any PlexTitleStoring
    @ObservationIgnored private var arrangement = PlexArrangement.empty
    /// The places in `arrangement` that a search leaves; nil: all.
    @ObservationIgnored private var narrowed: [Int]?
    @ObservationIgnored private var text = ""
    /// Goes up with everything that is asked for. One piece of work runs at a time and does the newest, so that an older answer never
    /// replaces a newer one, and a list that changes all the time is still shown.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var done = 0
    @ObservationIgnored private var working = false
    @ObservationIgnored private var listener: Task<Void, Never>?
    /// Titles that were reported as seen.
    @ObservationIgnored private var reported: Set<PlexItemID> = []
    /// What a wall said last that it shows.
    @ObservationIgnored private var inView = 0..<0

    /// Where the wall stood when the person went to another page, for the way back.
    @ObservationIgnored var left: PlexWallPlace?
    /// The person chose another order (from the menu).
    @ObservationIgnored var keepOrder: (PlexSort) -> Void = { _ in }

    init(store: any PlexTitleStoring) { self.store = store }

    deinit { listener?.cancel() }

    /// The same titles for another window, with an order and a search of its own.
    func companion() -> PlexCatalog { PlexCatalog(store: store) }

    /// All titles by name, whatever this list is narrowed to.
    func everything() async -> PlexArrangement { await store.arranged(.title, show: .everything) }

    /// nil: not here yet; the cell shows its box.
    func title(at index: Int) -> PlexTitle? {
        let place = narrowed.map { $0.indices.contains(index) ? $0[index] : -1 } ?? index
        return arrangement.titles.indices.contains(place) ? arrangement.titles[place] : nil
    }

    /// What can be seen, and how fast it moves (screens a second). Costs nothing for what was reported before.
    func wants(_ visible: Range<Int>, velocity: Double) {
        guard velocity == 0, let live = store as? any PlexLiveStore else { return }
        inView = visible
        let new = visible.compactMap { title(at: $0)?.id }.filter { !reported.contains($0) }
        guard !new.isEmpty else { return }
        reported.formUnion(new)
        Task { await live.seen(new) }
    }

    /// The quality stays what it is.
    func arrange(_ sort: PlexSort, show: PlexShow) { arrange(sort, show: show, quality: quality) }

    func arrange(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) {
        self.sort = sort
        self.show = show
        self.quality = quality
        make()
    }

    func narrow(_ text: String) {
        self.text = text
        make()
    }

    /// Looks for news (when the window comes to the front): one request, and one more for the marks of what is in view when the library did not
    /// change, because somebody may have watched a film on another device.
    func check() {
        guard let live = store as? any PlexLiveStore else { return }
        Task {
            await live.check()
            failure = await live.trouble()
            guard failure == nil else { return }
            reported = []
            wants(inView, velocity: 0)
        }
    }

    /// A mark set by hand, all the way: on every wall at once, then to the server, and taken back when the server does not take it.
    func mark(_ items: [PlexItemID], watched: Bool, through reports: any PlexReporting) async throws(PlexError) {
        let mark = watched ? PlexWatched.yes : .no, live = store as? any PlexLiveStore
        await store.set(mark, place: 0, of: items)
        do throws(PlexError) {
            try await reports.mark(items, watched: watched, when: Date())
        } catch {
            await live?.takeBack(mark, of: items)
            throw error
        }
        await live?.taken(mark, of: items)
    }

    /// Only shown, not sent: it holds until the server says the same.
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) {
        Task { [store] in await store.set(watched, place: place, of: items) }
    }

    /// This title was just played here: its mark is asked for, also when the wall does not show it (In Progress).
    func renew(_ item: PlexItemID) {
        guard let live = store as? any PlexLiveStore else { return }
        Task { await live.renew([item]) }
    }

    /// Everything is asked for again.
    func loadAgain() {
        reported = []
        Task {
            do throws(PlexError) {
                try await store.loadAgain()
                failure = nil
            } catch {
                failure = error
            }
        }
    }

    private func make() {
        asked += 1
        guard !working else { return }
        working = true
        Task { [store] in
            // (Listening starts before the first asking, so that nothing is missed in between.)
            if listener == nil { listen(to: await store.changes()) }
            while done != asked {
                let now = (asked: asked, sort: sort, show: show, quality: quality, text: text)
                let made = await store.arranged(now.sort, show: now.show, quality: now.quality)
                let left = await Self.places(in: made, matching: now.text)
                let failed = await (store as? any PlexLiveStore)?.trouble()
                done = now.asked
                // Something else is wanted meanwhile: it is made next. New titles alone do not hold this one back.
                guard sort == now.sort, show == now.show, quality == now.quality, text == now.text else { continue }
                failure = failed
                // (Nothing at all and a reason for it is no empty library.)
                if made.titles.isEmpty, failed != nil, version == 0 { continue }
                arrangement = made
                narrowed = left
                if qualities != made.qualities { qualities = made.qualities }
                count = left?.count ?? made.titles.count
                version += 1
            }
            working = false
        }
    }

    private func listen(to changes: AsyncStream<Void>) {
        listener = Task { [weak self] in
            for await _ in changes { self?.make() }
        }
    }

    /// Away from the main thread.
    private nonisolated static func places(in arrangement: PlexArrangement, matching text: String) async -> [Int]? {
        await Task.detached(priority: .userInitiated) {
            let key = PlexArrangement.folded(text)
            return key.isEmpty ? nil : arrangement.keys.indices.filter { arrangement.keys[$0].contains(key) }
        }.value
    }
}

/// What a wall kept when it was taken away.
struct PlexWallPlace {
    struct Held { let id: PlexItemID, fromTop: CGFloat }
    /// Each window has its own place; the list of the first window is used again by the next one.
    let window: ObjectIdentifier
    let sort: PlexSort, show: PlexShow, quality: PlexQuality?
    /// The titles in view, the first first.
    let held: [Held]
    let atTop: Bool
    let selection: PlexWallSelection
}
