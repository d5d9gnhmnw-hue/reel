import SwiftUI

/// Watch, the libraries, and at the bottom the server and how it is reached. The system's sidebar: its glass, its selection (shown by color).
struct PlexSidebar: View {
    let house: PlexHouse
    let navigation: PlexNavigation

    var body: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { selected }, set: { if let new = $0 { navigation.go(to: new) } })) {
                if PlexPage.watch.isOffered { row("Watch", "play.circle").tag(PlexPlace.watch) }
                if !house.libraries.isEmpty {
                    Section {
                        ForEach(house.libraries) { library in
                            row(library.title, library.kind == .show ? "tv" : "film")
                                .tag(PlexPlace.library(library.id))
                                .contextMenu { Button("Open in New Window") { house.show(.library(library.id), inNewWindow: true) } }
                        }
                    } header: {
                        Text("Libraries").hdrControl(inLightWindows: false)
                    }
                }
            }
            .listStyle(.sidebar)
            if let desk = house.desk { server(desk.server) }
        }
    }

    /// One weight for every row, said at the row itself: otherwise the system makes a chosen one bold, and does not always take it back. What is chosen is shown by its color.
    private func row(_ title: String, _ symbol: String) -> some View { HDRSidebarLabel(title: title, symbol: symbol).labelStyle(OneWeight()) }

    private struct OneWeight: LabelStyle {
        func makeBody(configuration: Configuration) -> some View { Label { configuration.title.fontWeight(.regular) } icon: { configuration.icon } }
    }

    /// A film or a show is a page of its library, which stays marked.
    private var selected: PlexPlace? {
        switch navigation.place {
        case .watch, .library: navigation.place
        default: navigation.behind.last { if case .library = $0 { true } else { $0 == .watch } }
        }
    }

    private func server(_ server: PlexServerInfo) -> some View {
        Menu {
            ForEach(house.servers) { one in
                Toggle(one.name, isOn: Binding(get: { one.id == server.id }, set: { _ in if one.id != server.id { house.use(one) } }))   // HDR-exempt: a menu item
            }
            if house.servers.count > 1 { Divider() }
            Button("Settings…") { PlexSettingsPane.open() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "server.rack").hdrSymbol().foregroundStyle(.hdrSecondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.name).font(.system(size: 12, weight: .medium)).foregroundStyle(.hdrPrimary).lineLimit(1)
                    Text(house.line).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
