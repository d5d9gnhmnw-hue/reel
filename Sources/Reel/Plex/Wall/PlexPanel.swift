import SwiftUI

/// Command-1 over the Plex window: what the window does and how fast.
struct PlexPanel: View {
    let rows: [(String, String)]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(rows, id: \.0) { row in
                GridRow {
                    Text(row.0).foregroundStyle(.hdrSecondary).gridColumnAlignment(.trailing)
                    Text(row.1).foregroundStyle(.hdrPrimary)
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(14)
    }
}

/// The panel as the wall shows it: a box of a fixed width, so changing numbers move nothing.
struct PlexPanelHost: View {
    let rows: [(String, String)]
    let hdr: HDRInterface

    var body: some View {
        PlexPanel(rows: rows)
            .frame(width: 420, alignment: .leading)
            .reelGlass(cornerRadius: Radius.card, tint: .black.opacity(0.4))
            .environment(\.hdrInterface, hdr)
    }
}

/// The round glass button over the poster under the pointer.
struct PlexWallPlayButton: View {
    let hdr: HDRInterface
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill").hdrSymbol().font(.system(size: 13)).foregroundStyle(.hdrWhite)
                .frame(width: 32, height: 32)
                .reelGlass(cornerRadius: 16, tint: .black.opacity(0.3), interactive: true)
        }
        .buttonStyle(.plain)
        .help("Play")
        .environment(\.hdrInterface, hdr)
    }
}
