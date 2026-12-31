import AppKit
import Observation
import SwiftUI

// One window of Xelp Streaming: the system's sidebar and toolbar, and the page. Every place is one of these pages (design 4).

final class PlexWindow: NSWindow, WantsKeysBeforeMenu, ShowsOwnStatistics {
    static let defaultSize = NSSize(width: 1240, height: 800)
    static let smallestSize = NSSize(width: 860, height: 560)
    static let sidebarWidth = 220.0
    static let slideIn = 0.3

    static let frameKey = "plexWindowFrame"
    static let sidebarKey = "plexSidebarWidth"

    let house: PlexHouse
    let navigation: PlexNavigation
    let facts = PlexWindowFacts()
    var showsStatistics: Bool { get { facts.showsStatistics } set { facts.showsStatistics = newValue } }
    let light = PlexWindowLight()
    private(set) var split: NSSplitViewController!
    private(set) var sidebar: NSSplitViewItem!
    private(set) var bar: PlexToolbar!
    /// What the search of this window has narrowed, and to what.
    private var narrowed: (library: PlexLibrary, text: String)?
    private weak var narrowedDesk: PlexDesk?
    /// The lists of this window, by library: each window has an order and a search of its own (`catalog`).
    private var lists: [String: PlexCatalog] = [:]
    private weak var listsDesk: PlexDesk?
    /// The wall in front or beneath the page.
    private(set) weak var wall: PlexWallGrid?
    /// Space on a poster, a card or an episode: the title it belongs to.
    lazy var look: (PlexTitle) -> Void = { [weak self] title in if let self, PlexPage.look.isOffered { PlexLookOverlay.toggle(title, in: self) } }
    /// Closed: it follows nothing any more. (A closed window can live on for a while, and its search would narrow the others' list again.)
    private var hasClosed = false
    /// Whether the server's pages were shown the last time.
    private var wasMain = false
    private var sidebarWatch: NSKeyValueObservation?

    init(house: PlexHouse, place: PlexPlace = .watch) {
        self.house = house
        navigation = PlexNavigation(place)
        super.init(contentRect: NSRect(origin: .zero, size: Self.defaultSize), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = PlexFeature.name
        isReleasedWhenClosed = false
        // A new window is a window, also in full screen: as with Reel's other ones.
        tabbingMode = .disallowed
        appearance = NSAppearance(named: .darkAqua)
        build()
        // Its posters can be dragged: from the first window on the mouse is watched for that (once).
        PlexDrag.install()
        setContentSize(Self.defaultSize)
        contentMinSize = Self.smallestSize
        center()
        sync()
    }

    private func build() {
        let split = NSSplitViewController()
        let side = PlexHostController(view: Self.lit(PlexSidebar(house: house, navigation: navigation), light: light))
        let sidebar = NSSplitViewItem(sidebarWithViewController: side)
        sidebar.minimumThickness = 180
        sidebar.maximumThickness = 300
        sidebar.allowsFullHeightLayout = true
        let page = NSHostingController(rootView: PlexRootView(house: house, navigation: navigation, light: light, wallMoved: { [weak self] in self?.settleWall() },
                                                               open: { [weak self] in if let self { PlexCommands.open($0, in: self) } },
                                                               look: { [weak self] in self?.look($0) },
                                                               catalog: { [weak self] in self?.catalog($1) ?? $0.catalog($1) },
                                                               menu: { [weak self] in self.flatMap { [ids = $0] window in PlexCommands.contextMenu(window, for: ids) } }))
        page.sizingOptions = []
        let content = NSSplitViewItem(viewController: page)
        content.automaticallyAdjustsSafeAreaInsets = true
        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(content)
        self.split = split
        self.sidebar = sidebar
        contentViewController = split
        let width = Preferences.shared.rememberWindow ? Preferences.shared.defaults.double(forKey: Self.sidebarKey) : 0
        split.splitView.setPosition(width > 0 ? min(max(width, sidebar.minimumThickness), sidebar.maximumThickness) : Self.sidebarWidth, ofDividerAt: 0)
        sidebar.isCollapsed = !house.showsServer
        wasMain = house.showsServer
        // (It slides, so it is shut some time after the event that shut it.)
        sidebarWatch = sidebar.observe(\.isCollapsed) { [weak self] _, _ in DispatchQueue.main.async { self?.lookAtFacts() } }
        bar = PlexToolbar(window: self)
        toolbar = bar.toolbar
        toolbarStyle = .unified
    }

    /// A view of SwiftUI that lies outside the content's own tree (the sidebar, a toolbar item): it gets the brightness the page works out for the window.
    static func lit<Content: View>(_ view: Content, light: PlexWindowLight) -> NSHostingView<PlexLit<Content>> {
        NSHostingView(rootView: PlexLit(light: light, content: view))   // HDR-exempt: the window's brightness is handed in (PlexLit)
    }

    /// Follows what is shown: the sidebar, the title, the count, what of the toolbar applies.
    private func sync() {
        guard !hasClosed else { return }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor in self?.sync() }
        }
        lookAtFacts()
    }

    private func apply() {
        if !PlexPage.watch.isOffered, navigation.place == .watch, house.showsServer, let first = house.libraries.first { navigation.settle(on: first.id) }
        let main = house.showsServer
        if main != wasMain {
            wasMain = main
            if isVisible, main {
                NSAnimationContext.runAnimationGroup { group in
                    group.duration = Self.slideIn
                    sidebar.animator().isCollapsed = false
                }
            } else {
                sidebar.isCollapsed = !main
            }
        }
        // Narrowed first: the count under the title is of what is left.
        narrow()
        let (name, count) = heading
        if title != name { title = name }
        if subtitle != count { subtitle = count }
        bar.show(main, canSearch: canSearch)
    }

    /// What is typed narrows the wall, or the plain list of episodes; elsewhere it searches the server, once that page is there.
    var narrowsPage: Bool {
        switch navigation.place {
        case .library: true
        case .show: !PlexPage.show.isOffered
        default: false
        }
    }
    var canSearch: Bool { narrowsPage || PlexPage.search.isOffered }

    /// The place, and under it how many (design 4.2).
    var heading: (String, String) {
        guard house.desk != nil, house.showsServer else { return (PlexFeature.name, "") }
        switch navigation.place {
        case .watch: return (PlexPage.watch.isOffered ? "Watch" : PlexFeature.name, "")
        case .library(let id):
            guard let library = house.libraries.first(where: { $0.id == id }), let catalog = catalog(library) else { return (PlexFeature.name, "") }
            // ("0 films in 4K" would be a claim while nobody knows yet.)
            let isKnown = catalog.version > 0 && (catalog.count > 0 || catalog.quality == nil || catalog.qualities == .known)
            return (library.title, isKnown ? Self.count(catalog.count, kind: library.kind, show: catalog.show, quality: catalog.quality) : "")
        case .film: return (navigation.pageTitle ?? "Film", navigation.pageCount ?? "")
        case .show: return (navigation.pageTitle ?? "Show", "")
        case .search: return ("Search", "")
        }
    }

    static func count(_ count: Int, kind: PlexKind, show: PlexShow, quality: PlexQuality? = nil) -> String {
        let what = (kind == .show ? "show" : "film") + (count == 1 ? "" : "s")
        let which = switch show {
        case .everything: ""
        case .unwatched: "unwatched "
        case .inProgress: "started "
        }
        return "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(which)\(what)" + (quality.map { " in \($0.words)" } ?? "")
    }

    /// The list of a library as this window shows it. The titles are the same for all windows, and so is a mark; the order and the search are each window's own. The first window that
    /// shows a library has the desk's list, another one a companion of it.
    func catalog(_ library: PlexLibrary) -> PlexCatalog? {
        guard let desk = house.desk else { return nil }
        if listsDesk !== desk { (lists, listsDesk) = ([:], desk) }
        if let known = lists[library.id] { return known }
        let first = desk.catalog(library)
        let isTaken = house.windows.contains { $0 !== self && $0.lists[library.id] === first }
        let made = isTaken || hasClosed ? first.companion() : first
        lists[library.id] = made
        // (The order is the person's way through a library: the next start has it again. By kind, so that nothing of a server stays in the settings. A filter is not kept: films would seem to be missing.)
        let key = "xelpOrder-\(library.kind)"
        if let sort = StateIsolation.defaults.string(forKey: key).flatMap(PlexSort.init), sort != made.sort { made.arrange(sort, show: made.show) }
        made.keepOrder = { StateIsolation.defaults.set($0.rawValue, forKey: key) }
        return made
    }

    /// Only what changed is handed on: every narrowing is a new list. What was narrowed is whole again when the window goes on to another library.
    private func narrow() {
        let library = library
        let text = library == nil ? "" : navigation.wallSearch
        if let old = narrowed, old.library.id != library?.id || narrowedDesk !== house.desk {
            narrowed = nil
            if let desk = narrowedDesk, desk === house.desk { catalog(old.library)?.narrow("") }
        }
        guard let library, let desk = house.desk, text != narrowed?.text ?? "" else { return }
        narrowed = text.isEmpty ? nil : (library, text)
        narrowedDesk = desk
        catalog(library)?.narrow(text)
    }

    /// The window closes. Its lists are free for the next one, whole.
    func leftItsPlace() {
        hasClosed = true
        if let old = narrowed { lists[old.library.id]?.narrow("") }
        (narrowed, lists) = (nil, [:])
    }

    // MARK: The wall beneath a page

    /// The library whose wall is in front or beneath the page.
    private var library: PlexLibrary? { navigation.library.flatMap { id in house.libraries.first { $0.id == id } } }

    /// (While one wall replaces another both are there for a moment.)
    private func findWall() {
        guard let library, let catalog = catalog(library) else { wall = nil; return }
        if wall?.window !== self || wall?.catalog !== catalog { wall = PlexCommands.wall(in: contentView, of: catalog) }
    }

    /// The wall is what is seen: not beneath a page, and not behind the page of a sign-in.
    var isOnWall: Bool { house.showsServer && navigation.isOnWall }

    /// Called when SwiftUI has put the wall or a page in front. A wall beneath a page draws nothing, follows no pointer and gets no keys; it has them again when it is back.
    func settleWall() {
        findWall()
        guard let wall else { return }
        let isSeen = isOnWall
        // (First the keys: AppKit would hand those of a hidden view to the next one, the search field.)
        if !isSeen, firstResponder === wall { makeFirstResponder(nil) }
        // (Still seen for the moment before a film's poster flies; its keys and clicks are gone all the same.)
        let shows = isSeen || house.showsServer && navigation.wallStays
        if let scroll = wall.enclosingScrollView, scroll.isHidden == shows {
            scroll.isHidden = !shows
            // (Back from a show: what was marked among its episodes is a mark of its poster too.)
            if isSeen, case .show = navigation.ahead.last { wall.catalog.check() }
        }
        if isSeen, firstResponder === self { makeFirstResponder(wall) }
        lookAtFacts()
    }

    /// AppKit calls this after every event: whatever was switched or selected by it, the menu bar knows before it opens.
    override func update() {
        super.update()
        lookAtFacts()
    }

    private func lookAtFacts() {
        if isOnWall { findWall() }
        facts.look(isFullScreen: styleMask.contains(.fullScreen), showsSidebar: house.showsServer && !sidebar.isCollapsed, selection: isOnWall ? wall?.selection.ids ?? [] : [])
    }

    override func sendEvent(_ event: NSEvent) {
        // (A wall that was made beneath a page takes the keys by itself.)
        if event.type == .keyDown, !isOnWall, firstResponder is PlexWallGrid { makeFirstResponder(nil) }
        super.sendEvent(event)
    }

    // MARK: Size and place

    private static func room() -> (all: [CGRect], main: CGRect) {
        let all = NSScreen.screens.map(\.visibleFrame)
        return (all, NSScreen.main?.visibleFrame ?? all.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
    }

    /// The first window comes back where the last one was, as the player and the Library do. (Kept in Reel's own settings, so that tests and debug runs leave nothing behind.)
    func takeLastPlace() {
        guard Preferences.shared.rememberWindow, let saved = Preferences.shared.defaults.string(forKey: Self.frameKey).map(NSRectFromString), saved.width >= 100, saved.height >= 100 else { return }
        let screens = Self.room()
        setFrame(WindowFrameMemory.clamp(saved, screens: screens.all, main: screens.main), display: false)
    }

    func savePlace() {
        guard Preferences.shared.rememberWindow else { return }
        if !styleMask.contains(.fullScreen), !isMiniaturized { Preferences.shared.defaults.set(NSStringFromRect(frame), forKey: Self.frameKey) }
        if let width = sidebarNow { Preferences.shared.defaults.set(width, forKey: Self.sidebarKey) }
    }

    /// nil while it is shut.
    private var sidebarNow: Double? {
        guard !sidebar.isCollapsed, let width = split.splitView.arrangedSubviews.first?.frame.width, width >= sidebar.minimumThickness else { return nil }
        return width
    }

    func cascade(from other: PlexWindow) {
        setFrame(other.frame.offsetBy(dx: 24, dy: -24), display: false)
        if let width = other.sidebarNow { split.splitView.setPosition(width, ofDividerAt: 0) }
    }

    func toggleSidebar() { if house.showsServer { split.toggleSidebar(nil) } }

    func focusSearch() { if house.showsServer, canSearch { bar.search?.beginSearchInteraction() } }

    /// Escape: back; on the page that waits for the browser, its Cancel.
    private func goBack() {
        if house.showsServer { navigation.back() } else if case .waiting = house.entry { house.cancelSignIn() }
    }

    /// The keys of the window that no page takes (design 4.3).
    private func takes(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let letter = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == [.command, .control] {
            switch letter {
            case "f": toggleFullScreen(nil)
            case "s": toggleSidebar()
            default: return false
            }
            return true
        }
        guard flags == .command else { return false }
        switch letter {
        case "1": showsStatistics.toggle()
        case "f": focusSearch()
        case "[": if house.showsServer { navigation.back() }
        case "]": if house.showsServer { navigation.forward() }
        default: return false
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, takes(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if takes(event) { return }
        // Escape that no page and no field wanted (AppKit makes no Cancel of it for a window on its own).
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { goBack(); return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) { goBack() }
}

/// What the menu bar asks the window in front about. SwiftUI hears of a change only in something it can observe, and a window is no such thing.
@MainActor
@Observable
final class PlexWindowFacts {
    var showsStatistics = false
    private(set) var isFullScreen = false
    private(set) var showsSidebar = false
    /// What is selected on the wall that is seen.
    private(set) var selection: Set<PlexItemID> = []

    /// (Only what is new is written: this runs after every event.)
    func look(isFullScreen: Bool, showsSidebar: Bool, selection: Set<PlexItemID>) {
        if self.isFullScreen != isFullScreen { self.isFullScreen = isFullScreen }
        if self.showsSidebar != showsSidebar { self.showsSidebar = showsSidebar }
        if self.selection != selection { self.selection = selection }
    }
}

/// What the page's brightness is, for the parts of the window that stand beside it.
@MainActor
@Observable
final class PlexWindowLight {
    var hdr = HDRInterface.off
}

struct PlexLit<Content: View>: View {
    let light: PlexWindowLight
    let content: Content

    var body: some View {
        content
            .hdrDefaults()
            .environment(\.hdrInterface, light.hdr)
            .preferredColorScheme(.dark)
            .reelA11yEnvironment()
    }
}

private final class PlexHostController: NSViewController {
    private let hosted: NSView

    init(view: NSView) {
        hosted = view
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() { view = hosted }
}

private struct PlexLightReader: View {
    let light: PlexWindowLight
    @Environment(\.hdrInterface) private var hdr

    var body: some View {
        Color.clear.onChange(of: hdr, initial: true) { _, now in light.hdr = now }
    }
}

struct PlexRootView: View {
    let house: PlexHouse
    let navigation: PlexNavigation
    let light: PlexWindowLight
    /// The wall came in front, went beneath a page, or is another one.
    var wallMoved: @MainActor () -> Void = {}
    /// A double-click or Return on a poster, Space on one, and the menu of those that are selected.
    var open: @MainActor (PlexTitle) -> Void = { _ in }
    var look: @MainActor (PlexTitle) -> Void = { _ in }
    /// The window's own list of a library.
    var catalog: @MainActor (PlexDesk, PlexLibrary) -> PlexCatalog = { $0.catalog($1) }
    var menu: @MainActor (Set<PlexItemID>) -> NSMenu? = { _ in nil }

    var body: some View {
        ZStack {
            if let desk = house.desk {
                let isShown = house.showsServer
                pages(desk, isShown: isShown)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(!isShown ? 0 : house.isStale ? 0.45 : 1)
                    .allowsHitTesting(isShown)
                    .overlay(alignment: .bottom) {
                        if isShown, let words = house.notice {
                            PlexNotice(words: words, button: house.noticeButton, isBusy: house.connecting) { house.actOnNotice() }
                        }
                    }
            }
            if !house.showsServer { PlexEntryView(house: house) }
        }
        .background(PlexLightReader(light: light))
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
    }

    /// The wall of the library, and over it the page that was opened from it. The wall is not taken apart (design 14): Back finds it where it was, with what was selected.
    private func pages(_ desk: PlexDesk, isShown: Bool) -> some View {
        ZStack {
            if let library = navigation.library.flatMap({ id in house.libraries.first { $0.id == id } }) {
                wall(desk, library, isSeen: isShown && navigation.isOnWall, stays: isShown && navigation.wallStays)
            }
            if !navigation.isOnWall || house.libraries.allSatisfy({ .library($0.id) != navigation.place }) { page(desk).id(pageID) }
        }
    }

    private func wall(_ desk: PlexDesk, _ library: PlexLibrary, isSeen: Bool, stays: Bool) -> some View {
        let catalog = catalog(desk, library)
        return PlexWall(desk: desk, catalog: catalog, search: navigation.wallSearch, look: look, menu: menu, open: open)
            // Never seen, and the server does not give it: why, with the way on. (The notice beneath may say it already; then no second button.)
            .overlay {
                if catalog.version == 0, let why = catalog.failure {
                    PlexStatePage(error: why, words: why.sentence, button: house.error == nil ? why.button ?? "Try Again" : nil, isBusy: house.connecting) { house.act(on: why) }
                }
            }
            // Under the toolbar; beside the sidebar, not under it: the wall works out its columns from its own width.
            .ignoresSafeArea(.container, edges: .vertical)
            // Where the notice stands, which goes first.
            .overlay(alignment: .bottom) {
                if PlexPage.search.isOffered, house.notice == nil { PlexSearchMore(desk: desk, navigation: navigation, library: library) }
            }
            .task { if catalog.version == 0 { catalog.arrange(catalog.sort, show: catalog.show) } }
            .opacity(isSeen || stays ? 1 : 0)
            .allowsHitTesting(isSeen)
            // (After this update, when the wall and the page are where they belong.)
            .onChange(of: [isSeen, stays], initial: true) { DispatchQueue.main.async(execute: wallMoved) }
            .id(ObjectIdentifier(catalog))
    }

    /// The letters of a search are one page, not a new one each, and so are the films that the arrows go through.
    private var pageID: AnyHashable {
        switch navigation.place {
        case .search: "search"
        case .film: "film"
        default: navigation.place
        }
    }

    @ViewBuilder private func page(_ desk: PlexDesk) -> some View {
        switch navigation.place {
        case .watch: if PlexPage.watch.isOffered { PlexWatchPage(desk: desk, navigation: navigation, look: look) } else { PlexNoLibraryPage(house: house) }
        case .library: gone
        case .film(let id): PlexFilmPage(desk: desk, navigation: navigation, id: id)
        case .show(let id):
            if PlexPage.show.isOffered { PlexShowPage(desk: desk, navigation: navigation, id: id, look: look) } else { PlexPlainEpisodes(desk: desk, house: house, navigation: navigation, show: id) }
        case .search(let text): PlexSearchPage(desk: desk, navigation: navigation, text: text)
        }
    }

    @ViewBuilder private var gone: some View {
        let words = "This library is no longer on the server."
        if PlexPage.watch.isOffered {
            PlexStatePage(error: .gone, words: words, button: "Go to Watch") { navigation.go(to: .watch) }
        } else {
            PlexStatePage(error: .gone, words: words, button: house.libraries.isEmpty ? nil : "Open Another Library") { if let first = house.libraries.first { navigation.go(to: .library(first.id)) } }
        }
    }
}
