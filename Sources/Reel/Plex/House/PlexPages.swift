import SwiftUI

/// The switch of each page. One whose name stands in `unfinished` is left out, and nothing leads to it: this is the only place that says so.
/// Without `film` a film plays from its poster; without `show` a show opens as a plain list of its episodes; without `watch` a window starts at the first library, and the row is not in
/// the sidebar; without `search` typing only narrows a wall; without `look` Space does nothing.
enum PlexPage: CaseIterable {
    /// The start page, and its row in the sidebar.
    case watch
    /// The page of one film.
    case film
    /// The page of one show.
    case show
    /// Space on a poster (`PlexWindow.look`).
    case look
    /// Searching the whole server, where there is no wall to narrow.
    case search

    static let unfinished: Set<PlexPage> = [
        // .watch,    // Watch/PlexWatchPage.swift
        // .show,     // Watch/PlexShowPage.swift
        // .film,     // Film/PlexFilmPage.swift
        // .look,     // Film/PlexLook.swift
        // .search,   // Find/PlexSearch.swift
    ]

    #if DEBUG
    /// Tests and captures of the finished window: every page counts as written.
    nonisolated(unsafe) static var offersAll = false
    /// And of the window without some of them, as with their names in `unfinished`.
    nonisolated(unsafe) static var off: Set<PlexPage> = []
    var isOffered: Bool { Self.offersAll || !Self.unfinished.contains(self) && !Self.off.contains(self) }
    #else
    var isOffered: Bool { !Self.unfinished.contains(self) }
    #endif
}

extension PlexPlace {
    /// False where the page is left out: a window of last time may have stood there. (A show and Watch have something that stands in for them.)
    @MainActor var isOffered: Bool {
        switch self {
        case .film: PlexPage.film.isOffered
        case .search: PlexPage.search.isOffered
        default: true
        }
    }
}

/// The page where the window starts, as long as Watch is not there: the first library takes its place as soon as there is one (`PlexNavigation.settle`).
struct PlexNoLibraryPage: View {
    let house: PlexHouse

    var body: some View {
        if house.libraries.isEmpty, house.seenAt != nil, house.error == nil {
            PlexStatePage(error: .gone, words: "There are no films or shows on this server.", button: "Load Again", isBusy: house.connecting) { house.tryAgain() }
        } else {
            Color.clear
        }
    }
}

/// The line under a page that says that something did not work: how far Reel got, for the person to copy. Only in the trial copy.
struct PlexDetailLine: View {
    #if DEBUG
    nonisolated(unsafe) static var isForced = false
    static var isShown: Bool { TrialCopy.isRunning || isForced }
    #else
    static var isShown: Bool { TrialCopy.isRunning }
    #endif

    var body: some View {
        if Self.isShown, let line = PlexTraceSeen.shared.line {
            Text(line)
                .font(.system(size: 11))
                .foregroundStyle(.hdrSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(width: 560)
        }
    }
}
