import Foundation

/// How often the playlist panel builds its pieces. `Reel --scale-bench` prints these next to the main-thread gaps, and the tests assert on them
/// ("advancing to the next track does not rebuild the list", "a row is not drawn again when another row changes"). Plain counters on the
/// main thread: one add per build.
@MainActor
enum ListDiagnostics {
    /// PlaylistPanel.body
    static var panelBodies = 0
    /// The list inside the panel (its body builds the ForEach over every row id)
    static var listBodies = 0
    /// The search field, the footer
    static var searchBodies = 0
    static var footerBodies = 0
    /// PlaylistRow.body, one per row drawn
    static var rowBodies = 0

    static var summary: String { "panel \(panelBodies), list \(listBodies), search \(searchBodies), footer \(footerBodies), rows \(rowBodies)" }
    static func reset() { panelBodies = 0; listBodies = 0; searchBodies = 0; footerBodies = 0; rowBodies = 0 }
}
