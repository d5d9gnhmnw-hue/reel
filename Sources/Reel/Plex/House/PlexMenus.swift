import AppKit
import SwiftUI

/// Window, Xelp Streaming and File, Open Other.
struct PlexWindowMenuItem: View {
    var title = PlexFeature.name
    var hasShortcut = true

    var body: some View {
        if hasShortcut {
            Button(title) { PlexHouse.shared.show() }.keyboardShortcut("p", modifiers: [.command, .shift])
        } else {
            Button(title) { PlexHouse.shared.show() }
        }
    }
}

/// View, Show and Hide Sidebar.
struct PlexSidebarMenuItem: View {
    var body: some View {
        let window = PlexHouse.shared.front
        let isThere = window?.house.showsServer == true
        Button(MenuTitles.title(MenuTitles.sidebar, isOn: window?.facts.showsSidebar == true)) { window?.toggleSidebar() }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(!isThere)
            .help(MenuReasons.when(!isThere, window == nil ? MenuReasons.noPlexWindow : MenuReasons.notConnected))
    }
}

extension MenuReasons {
    static let notConnected = "Connect to your server first"
    static let noPlexSignIn = "Sign in first"
    static let noPlexTitle = "Select a film or show first"
    static let noPlexFilm = "Open the show and choose an episode"
    static let noPlexPage = "Only a show opens in a window of its own"
    static let noPlexLibrary = "Open a library first"
    static let plexSleeps = "Your server does not answer"
    static let plexStarts = "Your server is starting up"
}

/// Why the items of the menu are off; nil: on.
@MainActor
struct PlexMenuState {
    var server: String?
    var search: String?
    var loadAgain: String?
    var look: String?
    var open: String?
    var newWindow: String?
    var play: String?
    var mark: String?
    var arrange: String?

    /// `selection`: what is meant; nil: what is selected on the wall.
    init(_ window: PlexWindow?, selection: Set<PlexItemID>? = nil) {
        guard let window else {
            let why = MenuReasons.noPlexWindow
            (server, search, loadAgain, look, open, newWindow, play, mark, arrange) = (why, why, why, why, why, why, why, why, why)
            return
        }
        let house = window.house
        guard house.showsServer else {
            let why = house.signIn == .signedIn ? MenuReasons.notConnected : MenuReasons.noPlexSignIn
            (server, search, loadAgain, look, open, newWindow, play, mark, arrange) = (why, why, why, why, why, why, why, why, why)
            return
        }
        search = window.canSearch ? nil : MenuReasons.noPlexLibrary
        let library = PlexCommands.library(window)
        let nothing = (selection ?? window.facts.selection).isEmpty ? MenuReasons.noPlexTitle : nil
        // The last seen pages stay usable while the server sleeps (design 13.1); a film and a mark need it.
        var sleeps: String?
        if house.isStale { if case .starting = house.error { sleeps = MenuReasons.plexStarts } else { sleeps = MenuReasons.plexSleeps } }
        look = nothing
        // (Without a page of its own, opening a film plays it.)
        let plays = library?.kind == .movie && !PlexPage.film.isOffered
        open = nothing ?? (plays ? sleeps : nil)
        newWindow = window.navigation.isOnTitle ? nil : nothing ?? (plays ? MenuReasons.noPlexPage : nil)
        play = sleeps ?? nothing ?? (library?.kind == .show ? MenuReasons.noPlexFilm : nil)
        mark = sleeps ?? nothing
        arrange = library == nil ? MenuReasons.noPlexLibrary : nil
    }
}

/// The feature's menu in the menu bar. It does not come and go with the front window; what has nothing to work on is off, with a reason.
struct PlexMenuItems: View {
    private var house = PlexHouse.shared

    var body: some View {
        let window = house.front
        let state = PlexMenuState(window)
        Group {
            // The same as the button on the start page, signed in or not. (The key belongs to the same command in the menu Window.)
            PlexWindowMenuItem(title: "Open \(PlexFeature.name)", hasShortcut: false)
            Divider()
            // (The key is Space, which a menu cannot have: it would take it from every field.)
            if PlexPage.look.isOffered { item("Look", state.look) { PlexCommands.look($0) } }
            item("Open", state.open) { PlexCommands.open($0) }
            item("Open in New Window", state.newWindow) { PlexCommands.openInNewWindow($0) }
            item("Play", state.play) { PlexCommands.play($0, from: .resume) }
            item("Start from Beginning", state.play) { PlexCommands.play($0, from: .beginning) }
            Divider()
            item("Mark as Watched", state.mark) { PlexCommands.mark($0, watched: true) }
            item("Mark as Unwatched", state.mark) { PlexCommands.mark($0, watched: false) }
            Divider()
            // (A menu in the menu bar stays on whatever it is told, and would open empty.)
            if let window, state.arrange == nil, let catalog = PlexCommands.catalog(window) {
                Menu("Arrange") { PlexArrangeChoices(catalog: catalog) }
            } else {
                item("Arrange", state.arrange) { _ in }
            }
            item("Load Again", state.loadAgain) { PlexCommands.loadAgain($0) }
                .keyboardShortcut("r", modifiers: .command)
            item("Search", state.search) { $0.focusSearch() }
        }
    }

    private func item(_ words: String, _ why: String?, _ act: @escaping @MainActor (PlexWindow) -> Void) -> some View {
        Button(words) { if let window = house.front { act(window) } }
            .disabled(why != nil)
            .help(why ?? "")
    }
}

/// What the menus do, to what is selected on the wall of one window.
@MainActor
enum PlexCommands {
    /// The wall in a view; `catalog`: the one that shows this.
    static func wall(in view: NSView?, of catalog: PlexCatalog? = nil) -> PlexWallGrid? {
        guard let view else { return nil }
        if let grid = view as? PlexWallGrid, catalog == nil || grid.catalog === catalog { return grid }
        for below in view.subviews { if let found = wall(in: below, of: catalog) { return found } }
        return nil
    }

    /// The library whose wall is in front.
    static func library(_ window: PlexWindow) -> PlexLibrary? {
        guard case .library(let id) = window.navigation.place else { return nil }
        return window.house.libraries.first { $0.id == id }
    }

    static func catalog(_ window: PlexWindow) -> PlexCatalog? { library(window).flatMap(window.catalog) }

    static func loadAgain(_ window: PlexWindow) {
        window.house.loadAgain(window)
        if let catalog = catalog(window), catalog.version > 0 { askForQualities(catalog) }
    }

    /// A wall that could not read the qualities hears nothing when the reading again finds no other titles: it asks, and is told how that reading ends. (After `loadAgain`.)
    static func askForQualities(_ catalog: PlexCatalog) {
        if catalog.qualities != .known { catalog.arrange(catalog.sort, show: catalog.show) }
    }

    /// The selected titles, in the order of the wall.
    static func selected(_ window: PlexWindow) -> [PlexTitle] {
        guard let catalog = catalog(window), let grid = wall(in: window.contentView, of: catalog), !grid.selection.ids.isEmpty else { return [] }
        return titles(grid.selection.ids, in: catalog)
    }

    static func titles(_ ids: Set<PlexItemID>, in catalog: PlexCatalog) -> [PlexTitle] {
        var found: [PlexTitle] = []
        for index in 0..<catalog.count where found.count < ids.count {
            if let title = catalog.title(at: index), ids.contains(title.id) { found.append(title) }
        }
        return found
    }

    static func page(of title: PlexTitle) -> PlexPlace { title.kind == .show ? .show(title.id) : .film(title.id) }

    /// Whether it has a page to open.
    static func hasPage(_ title: PlexTitle) -> Bool { title.kind == .show || PlexPage.film.isOffered }

    static func open(_ window: PlexWindow) {
        if let title = selected(window).first { open(title, in: window) }
    }

    static func look(_ window: PlexWindow) {
        if let title = selected(window).first { window.look(title) }
    }

    /// A double-click, Return, Open: the page of the title. A film without one plays, from where it was left.
    static func open(_ title: PlexTitle, in window: PlexWindow) {
        if hasPage(title) {
            window.navigation.go(to: page(of: title))
        } else if let desk = window.house.desk {
            // (Also when the server seemed to sleep: it is asked anew, and the player's window says what it answers.)
            PlexPlayer.play([playable(title)], from: .resume, server: desk.server.id)
        }
    }

    static func playable(_ title: PlexTitle) -> PlexPlayable { PlexPlayable(item: title.id, title: title.title, duration: Double(title.duration)) }

    /// The title that is selected, or the one whose page this is: the same as in the menu of its poster.
    static func openInNewWindow(_ window: PlexWindow) {
        if let title = selected(window).first {
            if hasPage(title) { window.house.show(page(of: title), inNewWindow: true) }
        } else if window.navigation.isOnTitle {
            window.house.show(window.navigation.place, inNewWindow: true)
        }
    }

    static func play(_ window: PlexWindow, from start: PlexStart) {
        guard let desk = window.house.desk else { return }
        let titles = selected(window).filter { $0.kind == .movie || $0.kind == .episode }
        guard !titles.isEmpty else { return }
        PlexPlayer.play(titles.map(playable), from: start, server: desk.server.id)
    }

    /// More than this many at once asks first (design, PLAN 6.2).
    static let asksAbove = 10

    static func mark(_ window: PlexWindow, watched: Bool, titles: [PlexTitle]? = nil) {
        guard let desk = window.house.desk, let catalog = catalog(window) else { return }
        let ids = (titles ?? selected(window)).map(\.id)
        guard !ids.isEmpty else { return }
        let house = window.house
        guard ids.count > asksAbove else { send(ids, watched: watched, to: desk, catalog, house); return }
        let alert = ReelAlert()
        alert.messageText = "Mark \(ids.count) titles as \(watched ? "watched" : "unwatched")?"
        alert.informativeText = "This changes them on your server, for your other devices too."
        alert.addButton(withTitle: "Mark")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { send(ids, watched: watched, to: desk, catalog, house) } }
    }

    /// The marks belong to the server they were made for: when another one is in use by the time it answers, that is not told about it.
    /// `catalog`: the wall that is in front or beneath; nil: none is. `then`: for a page over the wall, after the server's answer, whatever it was. The wall looks again too:
    /// what is marked there may belong to a title of it, as an episode does to its show.
    static func send(_ ids: [PlexItemID], watched: Bool, to desk: PlexDesk, _ catalog: PlexCatalog?, _ house: PlexHouse, then: (@MainActor () async -> Void)? = nil) {
        house.forgetRefusedMark()
        // (Watch and the shows' pages follow it, at once and when it is refused.)
        let change = PlexHandChange(.watched(watched), of: ids)
        change.tell(desk)
        Task {
            do throws(PlexError) {
                if let catalog { try await catalog.mark(ids, watched: watched, through: desk.reports) } else { try await desk.reports.mark(ids, watched: watched, when: Date()) }
                change.answered(taken: change.items).tell(desk)
                if then != nil { catalog?.check() }
            } catch {
                change.answered(taken: []).tell(desk)
                // (Of several titles the server may have taken the first ones.)
                if ids.count > 1 { catalog?.check() }
                await house.markFailed(error, of: desk) { send(ids, watched: watched, to: desk, catalog, house, then: then) }
            }
            await then?()
        }
    }

    /// The menu of a poster: the same words as the menu bar, and off for the same reasons. (The wall asks for it with what was clicked.)
    static func contextMenu(_ window: PlexWindow, for ids: Set<PlexItemID>) -> NSMenu? {
        guard let catalog = catalog(window), let desk = window.house.desk else { return nil }
        let chosen = titles(ids, in: catalog)
        guard let first = chosen.first else { return nil }
        let state = PlexMenuState(window, selection: ids)
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ words: String, _ why: String?, _ act: @escaping @MainActor () -> Void) {
            let item = PlexMenuItem(words, act: act)
            item.isEnabled = why == nil
            item.toolTip = why
            menu.addItem(item)
        }
        add("Open", state.open) { open(first, in: window) }
        if hasPage(first) { add("Open in New Window", state.newWindow) { window.house.show(page(of: first), inNewWindow: true) } }
        let playable = chosen.filter { $0.kind == .movie || $0.kind == .episode }
        if !playable.isEmpty {
            let what = playable.map(Self.playable)
            add("Play", state.play) { PlexPlayer.play(what, from: .resume, server: desk.server.id) }
            add("Start from Beginning", state.play) { PlexPlayer.play(what, from: .beginning, server: desk.server.id) }
        }
        menu.addItem(.separator())
        add("Mark as Watched", state.mark) { mark(window, watched: true, titles: chosen) }
        add("Mark as Unwatched", state.mark) { mark(window, watched: false, titles: chosen) }
        return menu
    }
}

@MainActor
private final class PlexMenuItem: NSMenuItem {
    private let act: @MainActor () -> Void

    init(_ words: String, act: @escaping @MainActor () -> Void) {
        self.act = act
        super.init(title: words, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not from a file") }

    @objc private func run() { act() }
}
