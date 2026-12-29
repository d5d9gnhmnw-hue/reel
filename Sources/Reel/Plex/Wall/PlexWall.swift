import SwiftUI

/// The posters of a library: the same view for films, shows and the results of a search.
struct PlexWall: View {
    let desk: PlexDesk
    let catalog: PlexCatalog
    /// What the page has narrowed the catalog to (`catalog.narrow`): the wall then starts at the first result, and says what was not found.
    var search = ""
    /// Space on the title that is selected.
    var look: (PlexTitle) -> Void = { _ in }
    /// The menu of a click with the other button.
    var menu: (Set<PlexItemID>) -> NSMenu? = { _ in nil }
    /// A double-click, or Return.
    let open: (PlexTitle) -> Void

    var body: some View {
        // (In a place of its own under the posters: it covers none of them.)
        VStack(spacing: 0) {
            posters
            if let words = PlexWallWords.brokenOff(count: catalog.count, sort: catalog.sort, quality: catalog.quality, known: catalog.qualities) {
                Text(words).font(.callout).foregroundStyle(.hdrSecondary).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 40).padding(.horizontal, 24)
            }
        }
    }

    private var posters: some View {
        // Read here, so that a new arrangement reaches the grid.
        PlexWallRepresentable(desk: desk, catalog: catalog, search: search, version: catalog.version, open: open, look: look, menu: menu)
            .overlay {
                if catalog.version > 0, catalog.count == 0 {
                    VStack(spacing: 12) {
                        Text(PlexWallWords.nothing(catalog.show, search: search, quality: catalog.quality, known: catalog.qualities)).foregroundStyle(.hdrSecondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 24)
                        if catalog.show != .everything || catalog.quality != nil {
                            Button("Show Everything") { catalog.arrange(catalog.sort, show: .everything, quality: nil) }
                        }
                    }
                }
            }
    }
}

private struct PlexWallRepresentable: NSViewRepresentable {
    let desk: PlexDesk
    let catalog: PlexCatalog
    let search: String
    /// Only so that SwiftUI calls `updateNSView` when it changes.
    let version: Int
    let open: (PlexTitle) -> Void
    let look: (PlexTitle) -> Void
    let menu: (Set<PlexItemID>) -> NSMenu?

    func makeNSView(context: Context) -> NSScrollView {
        let grid = PlexWallGrid(catalog: catalog, server: desk.server.id, pictures: desk.pictures)
        let scroll = grid.scroller()
        update(grid, context)
        // The keys belong to the wall as soon as it is there.
        DispatchQueue.main.async { [weak grid] in if let grid, grid.window?.firstResponder === grid.window { grid.window?.makeFirstResponder(grid) } }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let grid = scroll.documentView as? PlexWallGrid { update(grid, context) }
    }

    private func update(_ grid: PlexWallGrid, _ context: Context) {
        grid.open = open
        grid.look = look
        grid.menuFor = menu
        let server = desk.server.id
        grid.play = { PlexPlayer.play([PlexPlayable(item: $0.id, title: $0.title, duration: Double($0.duration))], from: .resume, server: server) }
        grid.show(catalog, search: search, server: server, pictures: desk.pictures, environment: context.environment)
    }
}
