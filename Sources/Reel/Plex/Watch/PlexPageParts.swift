import AppKit
import SwiftUI

// What the Watch page and a show's page have in common: the words, the pictures, the news that something changed.

extension Notification.Name {
    /// Something played from a server has ended or stopped, and the server knows it (posted by the house, `PlexHouse.played`).
    static let plexPlayed = Notification.Name("plexPlayed")
    /// The server answers again after it did not: pictures that did not come are asked for once more.
    static let plexBack = Notification.Name("plexBack")
    /// Something was changed by hand: the pages of the same server show it too. Object: the desk; "change": a `PlexHandChange`.
    static let plexPageMarked = Notification.Name("plexPageMarked")
}

/// A mark, or a title taken out of Continue Watching, by hand. It is told twice: when it goes to the server, and when that has answered.
struct PlexHandChange: Sendable {
    enum What: Sendable, Equatable { case watched(Bool), takenOut }

    let id = UUID()
    let what: What
    fileprivate(set) var items: Set<PlexItemID>
    /// The server has answered. `items` are then those it has taken; the others are as they were.
    fileprivate(set) var isAnswered = false
    /// The server did not take all of them.
    fileprivate(set) var isRefused = false

    init(_ what: What, of items: [PlexItemID]) {
        self.what = what
        self.items = Set(items)
    }

    /// After the server's answer.
    func answered(taken: Set<PlexItemID>) -> PlexHandChange {
        var end = self
        (end.items, end.isAnswered, end.isRefused) = (taken, true, taken != items)
        return end
    }

    @MainActor func tell(_ desk: PlexDesk) { NotificationCenter.default.post(name: .plexPageMarked, object: desk, userInfo: ["change": self]) }

    @MainActor static func listen(to desk: PlexDesk, _ heard: @escaping @MainActor (PlexHandChange) -> Void) -> NSObjectProtocol {
        // (Posted on the main thread, and heard before the poster goes on.)
        NotificationCenter.default.addObserver(forName: .plexPageMarked, object: desk, queue: nil) { note in
            guard let change = note.userInfo?["change"] as? PlexHandChange else { return }
            MainActor.assumeIsolated { heard(change) }
        }
    }

    /// Tells the pages at once, sends it, and tells them what became of it. `walls`: the libraries that may have the titles. One title at a time, so that the pages know which were
    /// taken when the server goes away in the middle.
    @MainActor static func send(_ what: What, of items: [PlexItemID], to desk: PlexDesk, walls: [PlexCatalog] = [], failed: @escaping @MainActor (PlexError) -> Void) {
        let change = PlexHandChange(what, of: items), reports = desk.reports, when = Date()
        change.tell(desk)
        let work = Task { () -> (taken: Set<PlexItemID>, failure: PlexError?) in
            var taken: Set<PlexItemID> = []
            for item in items {
                do throws(PlexError) {
                    switch what {
                    case .watched(let watched): try await reports.mark([item], watched: watched, when: when)
                    case .takenOut: try await reports.takeOutOfContinueWatching(item)
                    }
                    taken.insert(item)
                } catch {
                    return (taken, error)
                }
            }
            return (taken, nil)
        }
        // (Each wall shows it at once and takes it back by itself; they all wait for the one answer.)
        if case .watched(let watched) = what {
            let answer = OneAnswer(failure: Task { await work.value.failure })
            for wall in walls { Task { try? await wall.mark(items, watched: watched, through: answer) } }
        }
        Task {
            let (taken, failure) = await work.value
            change.answered(taken: taken).tell(desk)
            if let failure { failed(failure) }
        }
    }

    /// For a wall: the mark is sent already, this is what the server said.
    private struct OneAnswer: PlexReporting {
        let failure: Task<PlexError?, Never>
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) { if let failure = await failure.value { throw failure } }
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }
}

/// What a page holds against the server's answers: a change stays until the server has taken it and a question asked after that was answered.
struct PlexHeldChanges {
    /// `taken`: the newest question when the server had it. An answer to that one, or to an older one, may not know it yet.
    private var held: [(change: PlexHandChange, taken: Int?)] = []
    var all: [PlexHandChange] { held.map(\.change) }

    mutating func heard(_ change: PlexHandChange, asking: Int) {
        let known = held.firstIndex { $0.change.id == change.id }
        if let known { held.remove(at: known) }
        guard !change.items.isEmpty else { return }
        // (In its old place: a later change of the same title wins.)
        held.insert((change, change.isAnswered ? asking : nil), at: known ?? held.count)
    }

    /// The question `number` was answered.
    mutating func answered(_ number: Int) { held.removeAll { $0.taken.map { number > $0 } ?? false } }
}

enum PlexWords {
    /// "1 h 15 min", "42 min", "under 1 min".
    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 60 else { return "under 1 min" }
        let minutes = Int(min(seconds, 1e7) / 60)
        let (hours, rest) = (minutes / 60, minutes % 60)
        return hours == 0 ? "\(rest) min" : rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    static func number(_ episode: PlexEpisodePlace) -> String { "S\(episode.season) E\(episode.number)" }

    /// "Northline · S2 E5 · The Long Way": what the player calls it. (The player reads the show's name out of this form.)
    static func playing(_ one: PlexDetails) -> String {
        guard let episode = one.episode else { return one.title.title }
        return "\(episode.showTitle) · \(number(episode)) · \(one.title.title)"
    }

    static func count(_ count: Int, _ one: String) -> String { "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(one)\(count == 1 ? "" : "s")" }

    static func playable(_ one: PlexDetails) -> PlexPlayable {
        PlexPlayable(item: one.id, title: playing(one), duration: Double(one.title.duration), parts: max(1, one.versions.first?.parts.count ?? 1))
    }

    /// Words of a failure on a page that has nothing to show.
    static func failed(_ error: PlexError, server: String) -> String {
        switch error {
        case .unreachable: "\(PlexError.plain(server) ?? "The server") does not answer. It may be asleep."
        case .starting: "\(PlexError.plain(server) ?? "The server") is starting up. Reel tries again by itself."
        default: error.sentence
        }
    }

    /// What concerns the whole window, and so goes to its notice.
    static func concernsTheWindow(_ error: PlexError) -> Bool {
        switch error {
        case .unreachable, .noNetwork, .notSignedIn, .signInExpired, .starting, .localNetworkDenied, .certificateRefused, .certificateIncomplete, .encryptionUnavailable: true
        default: false
        }
    }
}

/// Tells a page when its window comes to the front or closes, and when something was played.
@MainActor
final class PlexPageWatch {
    var front: () -> Void = {}
    var closed: () -> Void = {}
    var played: () -> Void = {}
    private(set) weak var window: NSWindow?
    /// Somebody writes in the window (the search field): a page that has just been filled leaves the keys there.
    var isWriting: Bool { window?.firstResponder is NSText }
    private var tokens: [NSObjectProtocol] = []

    init() {
        observe(.plexPlayed, of: nil) { [weak self] _ in self?.played() }
    }

    deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }

    func attach(_ new: NSWindow) {
        guard new !== window else { return }
        window = new
        observe(NSWindow.didBecomeKeyNotification, of: new) { [weak self] _ in self?.front() }
        observe(NSWindow.willCloseNotification, of: new) { [weak self] _ in self?.closed() }
        observe(NSApplication.willTerminateNotification, of: nil) { [weak self] _ in self?.closed() }
    }

    private func observe(_ name: Notification.Name, of sender: AnyObject?, _ body: @escaping @MainActor (Notification) -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: sender, queue: .main) { note in
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated { body(note) }
        })
    }
}

/// The window a page is in, once it is in one.
struct PlexWindowProbe: NSViewRepresentable {
    let found: @MainActor (NSWindow) -> Void

    final class View: NSView {
        var found: (@MainActor (NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found?(window) }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.found = found
        return view
    }

    func updateNSView(_ view: View, context: Context) {}
}

/// A picture of the server in a box that has its size before the picture is there. The one shown stays until another has come; `fallback` is for
/// a picture the server does not have.
struct PlexArt: View {
    let pictures: any PlexPictureSource
    let key: PlexPictureKey?
    var fallback: PlexPictureKey?
    /// 0x00RRGGBB; 0: a faint box.
    var ground: UInt32 = 0
    @State private var image: CGImage?
    @State private var shownFor: PlexPictureKey?
    /// Goes up when the server is back and this picture never came.
    @State private var again = 0

    private struct Want: Equatable { let key, fallback: PlexPictureKey?, again: Int }

    var body: some View {
        let ready = key.flatMap(pictures.ready)
        Color.clear
            .background(ground == 0 ? AnyShapeStyle(.hdrWhite(0.07)) : AnyShapeStyle(Self.color(ground)))
            .overlay {
                if let shown = ready ?? image {
                    // HDR-exempt: the picture is content, shown as it is
                    Image(decorative: shown, scale: 1).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.12), value: shownFor)
            .task(id: Want(key: key, fallback: fallback, again: again)) { await load() }
            .onReceive(NotificationCenter.default.publisher(for: .plexBack)) { _ in if key != nil, key.flatMap(pictures.ready) == nil, shownFor != key { again += 1 } }
    }

    private func load() async {
        guard let key else { image = nil; shownFor = nil; return }
        var (found, which) = (await pictures.load(key, urgency: .inView), key)
        if found == nil, let fallback, !Task.isCancelled { (found, which) = (await pictures.load(fallback, urgency: .inView), fallback) }
        guard !Task.isCancelled, let found else { return }
        image = found
        shownFor = which
    }

    /// The ground where there is no wide picture. 0 and nil: the color is not known.
    static func ground(_ color: UInt32?) -> Color { Self.color(color.flatMap { $0 == 0 ? nil : $0 } ?? 0x506070) }

    /// The poster's average color, darkened so that white words can lie on it.
    static func color(_ ground: UInt32) -> Color {
        func part(_ shift: UInt32) -> Double { Double(ground >> shift & 0xFF) / 255 * 0.45 }
        return Color(red: part(16), green: part(8), blue: part(0))
    }
}

/// One button of a fixed width whose word may change.
struct PlexPlayButton: View {
    let word: String
    var isFocused = false
    let act: () -> Void

    var body: some View {
        Button(action: act) {
            HStack(spacing: 6) {
                Image(systemName: "play.fill").hdrSymbol()
                StableText(word, among: ["Resume", "Play"])
            }
            .frame(width: 104)
        }
        .buttonStyle(.hdrGlassProminent)
        .controlSize(.large)
        .overlay(Capsule().strokeBorder(.hdr(.accentColor), lineWidth: 3).padding(-4).opacity(isFocused ? 1 : 0))
    }
}

/// The thin bar of what was watched.
struct PlexProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.hdrWhite(0.35))
                Capsule().fill(.hdrWhite).frame(width: max(3, geometry.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 3)
    }
}
