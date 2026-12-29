import AppKit
import Foundation

/// The windows of last time, each where it was: place, size, sidebar, search and scroll position (design 4.3). What was seen last comes from disk;
/// the server is asked only once the window is there.
@MainActor
enum PlexRestoration {
    static let key = "plexWindowsOfLastTime"

    struct Saved: Codable, Equatable {
        var server: String
        var name: String
        var owned: Bool
        /// From the back to the front.
        var windows: [Window]
    }

    struct Window: Codable, Equatable {
        var frame: String
        var place: PlexPlace
        /// The wall beneath a film or a show.
        var library: String?
        var search = ""
        var sidebarHidden = false
        /// The first poster in view and how far below the top it stood.
        var anchor: String?
        var anchorTop = 0.0
        var sort = PlexSort.title
        var show = PlexShow.everything
        /// (Optional, so that windows an older Reel saved can still be read.)
        var quality: PlexQuality?
    }

    static var house: () -> PlexHouse = { .shared }
    /// Whether macOS is set to bring windows back ("Close windows when quitting an application" off).
    static var systemKeepsWindows: () -> Bool = { CFPreferencesCopyAppValue("NSQuitAlwaysKeepsWindows" as CFString, kCFPreferencesCurrentApplication) as? Bool == true }
    static var remembered: (PlexDesk) async -> [PlexLibrary]? = { await ($0.queries as? any PlexRemembering)?.seenLibraries() }

    /// Tests: the windows are there and the server has not been asked yet.
    static var shown: () -> Void = {}

    private(set) static var bringsWindow = false
    private(set) static var job: Task<Void, Never>?
    private static var quitWatch: NSObjectProtocol?
    /// The desk of last time and what it reaches its server through.
    private static weak var cameBack: PlexDesk?
    private static weak var later: PlexLaterClient?

    /// Once, when Reel has started (`PlexHouse.launched`).
    static func launched() {
        // (The wall's drag watches the mouse from the first window on, `PlexWindow.init`: nobody does for a person who never opens one.)
        watchQuit()
        guard systemKeepsWindows(), let saved = load(), !saved.windows.isEmpty else { Preferences.shared.defaults.removeObject(forKey: key); return }
        bringsWindow = true
        job = Task { await restore(saved) }
    }

    static func watchQuit() {
        guard quitWatch == nil else { return }
        quitWatch = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { save() }
        }
    }

    // MARK: Saving

    static func save() {
        // (Quit while they were still coming: what was saved stands.)
        guard !bringsWindow else { return }
        let defaults = Preferences.shared.defaults, house = house()
        guard systemKeepsWindows(), let desk = house.desk, !house.windows.isEmpty else { defaults.removeObject(forKey: key); return }
        let ordered = NSApp.orderedWindows.compactMap { window in house.windows.first { $0 === window } }
        let front = ordered + house.windows.filter { window in !ordered.contains { $0 === window } }
        let saved = Saved(server: desk.server.id.raw, name: desk.server.name, owned: desk.server.isOwned, windows: front.reversed().map { state(of: $0) })
        defaults.set(try? JSONEncoder().encode(saved), forKey: key)
    }

    static func load() -> Saved? {
        Preferences.shared.defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    static func state(of window: PlexWindow) -> Window {
        let navigation = window.navigation
        // (Full screen is no size to come back in: the house leaves it out too.)
        var state = Window(frame: window.styleMask.contains(.fullScreen) ? "" : NSStringFromRect(window.frame), place: navigation.place, library: navigation.library, search: navigation.searchText,
                           sidebarHidden: window.sidebar.isCollapsed)
        if let catalog = PlexCommands.catalog(window) ?? navigation.library.flatMap({ id in window.house.libraries.first { $0.id == id } }).flatMap(window.catalog) {
            (state.sort, state.show, state.quality) = (catalog.sort, catalog.show, catalog.quality)
            if let grid = PlexCommands.wall(in: window.contentView, of: catalog), let first = grid.visible.first, grid.offset > 0, let title = catalog.title(at: first) {
                state.anchor = title.id.raw
                state.anchorTop = Double(grid.geometry.frame(first).minY - grid.offset)
            }
        }
        return state
    }

    // MARK: Bringing back

    private static func restore(_ saved: Saved) async {
        let house = house()
        await open(saved, in: house)
        bringsWindow = false
        // (Nothing came back: Reel opens as always.)
        if house.windows.isEmpty { WindowManager.shared.openEmptyWindowIfNeeded() }
    }

    private static func open(_ saved: Saved, in house: PlexHouse) async {
        guard await house.services.account.state() == .signedIn, let server = PlexServerKey(raw: saved.server) else {
            Preferences.shared.defaults.removeObject(forKey: key)
            return
        }
        house.signIn = .signedIn
        watch(house)
        // The last seen pages from disk, so that the window shows them before anybody is asked. No address of the server is kept: the account says it.
        let later = PlexLaterClient(server: server, name: saved.name)
        let desk = house.services.desk(PlexServerInfo(id: server, name: saved.name, isOwned: saved.owned, connections: []), later)
        if let seen = await remembered(desk), !seen.isEmpty, house.desk == nil { await bringBack(desk, seen, later, in: house) }
        // A film may have started Reel: it stays in front.
        let film = playerInFront
        for window in saved.windows { open(window, in: house, behind: film) }
        film?.makeKeyAndOrderFront(nil)
        guard !house.windows.isEmpty else { return }
        shown()
        house.connect(quietly: true)
    }

    /// The same desk goes on being used when the server answers, so that the wall is not made anew. Only once: after that, and after a sign-out, every desk is a new one.
    private static func bringBack(_ desk: PlexDesk, _ seen: [PlexLibrary], _ later: PlexLaterClient, in house: PlexHouse) async {
        let server = desk.server.id
        (house.desk, house.libraries) = (desk, seen)
        (cameBack, Self.later) = (desk, later)
        // Nothing has been reached yet, so nothing can be lost: a server that does not answer now is asleep, and its pages are dim.
        if house.windows.isEmpty {
            await house.failed(.unreachable(server: desk.server.name), of: desk)
            house.error = nil
        }
        let original = house.services.desk
        house.services.desk = { [weak house, weak desk] asked, client in
            guard asked.id == server else { return original(asked, client) }
            house?.services.desk = original
            guard let desk, house?.desk === desk else { return original(asked, client) }
            later.take(client)
            return desk
        }
        later.use { [weak house, weak desk, weak later] in await find(house, desk, later) }
    }

    /// The window finds its server the way it always does, and that hands over the client. Asked first is the account: as long as it cannot say where the server is, the window counts
    /// its own tries.
    private static func find(_ house: PlexHouse?, _ desk: PlexDesk?, _ later: PlexLaterClient?) async -> PlexError? {
        guard let house, let desk, let later, house.desk === desk else { return .canceled }
        if let job = house.job {
            await job.value
            guard house.desk === desk else { return .canceled }
            if later.isReady { return nil }
            if let error = house.error { return error }
        }
        do throws(PlexError) { _ = try await house.services.account.servers() } catch { return error }
        guard house.desk === desk else { return .canceled }
        if house.job == nil { house.connect(quietly: true) }
        await house.job?.value
        return nil
    }

    /// What the pages of last time must not lie over: the account has no such server any more, or only the question about a way without encryption helps. (Once the server has
    /// answered they are pages like others.)
    private static func settle(_ house: PlexHouse) {
        guard house.seenAt == nil, let desk = house.desk, desk === cameBack else { return }
        if house.entry == .noServer || house.entry == .choosing {
            (house.desk, house.libraries) = (nil, [])
        } else if house.error == .encryptionUnavailable {
            (house.desk, house.libraries, house.error) = (nil, [], nil)
            house.connect(quietly: true)
        }
    }

    /// For whoever needs a client before the window has one (a drag).
    static func way(of desk: PlexDesk) -> (any PlexServing)? { desk === cameBack ? later : nil }

    /// The player window in front, if one is open.
    private static var playerInFront: NSWindow? {
        NSApp.orderedWindows.first { window in window.isVisible && WindowManager.shared.controllers.contains { $0.window === window } }
    }

    /// Signing out also forgets the windows of last time: they name the server, what was open and what was searched for.
    private static func watch(_ house: PlexHouse) {
        withObservationTracking { _ = (house.signIn, house.entry, house.error) } onChange: { [weak house] in
            Task { @MainActor in
                guard let house else { return }
                if house.signIn == .signedOut { Preferences.shared.defaults.removeObject(forKey: key); return }
                settle(house)
                watch(house)
            }
        }
    }

    private static func open(_ state: Window, in house: PlexHouse, behind film: NSWindow?) {
        let shown = house.windows.count
        let start: PlexPlace
        switch state.place {
        case .watch, .library: start = state.place
        default: start = state.library.map(PlexPlace.library) ?? .watch
        }
        house.show(start, inNewWindow: true)
        guard house.windows.count > shown, let window = house.windows.last else { return }
        if let library = state.library.flatMap({ id in house.libraries.first { $0.id == id } }) { window.catalog(library)?.arrange(state.sort, show: state.show, quality: state.quality) }
        if start != state.place, state.place.isOffered { window.navigation.go(to: state.place) }
        if !state.search.isEmpty, window.navigation.place == state.place { window.navigation.searchText = state.search }
        let screens = NSScreen.screens.map(\.visibleFrame)
        let frame = NSRectFromString(state.frame)
        if frame.width >= 100, frame.height >= 100 {
            window.setFrame(WindowFrameMemory.clamp(frame, screens: screens, main: NSScreen.main?.visibleFrame ?? screens.first ?? frame), display: true)
        }
        if state.sidebarHidden { window.sidebar.isCollapsed = true }
        if let film { window.order(.below, relativeTo: film.windowNumber) }
        if let anchor = state.anchor { Task { [weak window] in await scroll(window, to: anchor, top: state.anchorTop) } }
    }

    /// Once the wall has its titles: the poster that was first in view is there again. Given up after ten seconds, or when the person has scrolled.
    private static func scroll(_ window: PlexWindow?, to anchor: String, top: Double) async {
        let until = Date().addingTimeInterval(10)
        var put: CGFloat?
        while Date() < until {
            guard let window, window.isVisible else { return }
            if let catalog = PlexCommands.catalog(window), let grid = PlexCommands.wall(in: window.contentView, of: catalog),
               grid.geometry.count == catalog.count, catalog.count > 0 {
                if let put, abs(grid.offset - put) > 1 { return }
                if let index = (0..<catalog.count).first(where: { catalog.title(at: $0)?.id.raw == anchor }) {
                    grid.scroll(to: grid.geometry.frame(index).minY - top)
                    if put != nil { return }
                    put = grid.offset
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Tests: as after a start.
    static func reset() {
        job?.cancel()
        job = nil
        bringsWindow = false
        (cameBack, later) = (nil, nil)
    }
}
