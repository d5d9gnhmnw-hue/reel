import AppKit
import SwiftUI

// The system's toolbar. Its items are views of Reel's own, so that they follow "Interface HDR brightness" (the system's own symbols end at normal white);
// the search field is the system's.

@MainActor
final class PlexToolbar: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {
    static let sidebar = NSToolbarItem.Identifier("plexSidebar")
    static let places = NSToolbarItem.Identifier("plexPlaces")
    static let arrange = NSToolbarItem.Identifier("plexArrange")
    static let searchID = NSToolbarItem.Identifier("plexSearch")
    static let searchWidth = 240.0

    private unowned let window: PlexWindow
    let toolbar = NSToolbar(identifier: "plex")
    private(set) var search: NSSearchToolbarItem?
    private var items: [NSToolbarItem] = []

    init(window: PlexWindow) {
        self.window = window
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    /// Signed out there is nothing to steer; the title bar keeps its height.
    func show(_ main: Bool, canSearch: Bool = true) {
        for item in items where item.isHidden == main { item.isHidden = !main }
        guard let field = search?.searchField else { return }
        if field.isEnabled != canSearch { field.isEnabled = canSearch }
        if field.stringValue != window.navigation.searchText { field.stringValue = window.navigation.searchText }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebar, .sidebarTrackingSeparator, Self.places, .flexibleSpace, Self.arrange, Self.searchID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item: NSToolbarItem
        switch id {
        case Self.sidebar:
            item = viewItem(id, "Sidebar", PlexSidebarButton { [weak window] in window?.toggleSidebar() })
        case Self.places:
            item = viewItem(id, "Back and Forward", PlexPlaceButtons(navigation: window.navigation))
            item.isNavigational = true
        case Self.arrange:
            item = viewItem(id, "Arrange", PlexArrangeItem(house: window.house, navigation: window.navigation) { [weak window] in window?.catalog($0) })
        case Self.searchID:
            let found = NSSearchToolbarItem(itemIdentifier: id)
            found.label = "Search"
            found.preferredWidthForSearchField = Self.searchWidth
            found.searchField.delegate = self
            // Fixed, so that the field is the same in every window and nothing beside it moves.
            found.searchField.widthAnchor.constraint(lessThanOrEqualToConstant: Self.searchWidth).isActive = true
            found.searchField.placeholderString = "Search"
            search = found
            item = found
        default: return nil
        }
        item.isHidden = !window.house.showsServer
        items.append(item)
        return item
    }

    private func viewItem<Content: View>(_ id: NSToolbarItem.Identifier, _ label: String, _ view: Content) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.isBordered = true
        let host = PlexWindow.lit(view, light: window.light)
        host.frame.size = host.fittingSize
        item.view = host
        return item
    }

    func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSSearchField else { return }
        typed(field.stringValue)
    }

    /// On a wall (and on a plain list) the typing narrows it; elsewhere it searches the server.
    func typed(_ text: String) {
        if window.narrowsPage { window.navigation.searchText = text } else if window.canSearch { window.navigation.search(text) }
    }
}

private struct PlexSidebarButton: View {
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) { PlexBarSymbol(name: "sidebar.leading", width: 36) }
            .buttonStyle(.plain)
            .help("Show or Hide Sidebar")
    }
}

private struct PlexPlaceButtons: View {
    let navigation: PlexNavigation

    var body: some View {
        HStack(spacing: 2) {
            Button { navigation.back() } label: { PlexBarSymbol(name: "chevron.backward") }
                .disabled(navigation.behind.isEmpty)
                .help("Back")
            Button { navigation.forward() } label: { PlexBarSymbol(name: "chevron.forward") }
                .disabled(navigation.ahead.isEmpty)
                .help("Forward")
        }
        .buttonStyle(.plain)
    }
}

/// One symbol of the toolbar, in a box that never changes. The bar puts glass as wide as the box and 36 high around an item: alone, a symbol has a box as wide as that, so that it is
/// a circle; two beside each other share a capsule.
private struct PlexBarSymbol: View {
    let name: String
    var width = 28.0
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: name).hdrSymbol()
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(isEnabled ? .hdrPrimary : .hdrTertiary)
            .frame(width: width, height: 24)
            .contentShape(Rectangle())
    }
}

/// Sort By and Show of the wall in front; elsewhere it is there and does nothing.
private struct PlexArrangeItem: View {
    let house: PlexHouse
    let navigation: PlexNavigation
    let list: (PlexLibrary) -> PlexCatalog?

    private var catalog: PlexCatalog? {
        guard case .library(let id) = navigation.place, let library = house.libraries.first(where: { $0.id == id }) else { return nil }
        return list(library)
    }

    var body: some View {
        Menu {
            if let catalog { PlexArrangeChoices(catalog: catalog) }
        } label: {
            PlexBarSymbol(name: "line.3.horizontal.decrease", width: 36)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(catalog == nil)
        .help("Arrange")
    }
}

/// The same choices in the toolbar and in the menu bar.
struct PlexArrangeChoices: View {
    let catalog: PlexCatalog

    var body: some View {
        Section(header: Text("Sort By").hdrControl()) {
            ForEach(PlexSort.allCases, id: \.self) { sort in
                Toggle(sort.words, isOn: Binding(get: { catalog.sort == sort }, set: { _ in catalog.arrange(sort, show: catalog.show); catalog.keepOrder(sort) }))   // HDR-exempt: a menu item
            }
        }
        Section(header: Text("Show").hdrControl()) {
            ForEach(PlexShow.allCases, id: \.self) { show in
                Toggle(show.words, isOn: Binding(get: { catalog.show == show }, set: { _ in catalog.arrange(catalog.sort, show: show) }))   // HDR-exempt: a menu item
            }
        }
        Section(header: Text("Quality").hdrControl()) {
            ForEach([nil] + PlexQuality.allCases, id: \.self) { quality in
                Toggle(quality?.words ?? "Any Quality", isOn: Binding(get: { catalog.quality == quality }, set: { _ in catalog.arrange(catalog.sort, show: catalog.show, quality: quality) }))   // HDR-exempt: a menu item
            }
        }
    }
}
