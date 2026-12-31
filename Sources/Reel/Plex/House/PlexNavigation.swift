import Foundation
import Observation

/// Where one Plex window is, the way back and forward, and what is typed in its search field.
@MainActor
@Observable
final class PlexNavigation {
    private(set) var place: PlexPlace
    private(set) var behind: [PlexPlace] = []
    private(set) var ahead: [PlexPlace] = []
    /// The library whose wall is in front, or lies beneath the page that was opened from it: that wall is not taken apart, so that Back finds it as it was.
    private(set) var library: String?
    /// What the search field holds: it narrows a wall, and is the search of the other pages.
    var searchText = ""
    /// The search of the wall beneath the page.
    private var searchBeneath = ""
    /// A page of a film or a show may say what the window is called.
    var pageTitle: String?
    /// And what stands under it ("12 of 1,204").
    var pageCount: String?
    /// The results page as it was left, for Back. A new search takes its place.
    @ObservationIgnored var results: PlexSearchModel?
    /// A film was opened from the wall and its page's poster has not flown yet: the wall is still what is seen (it takes no click and no key).
    private(set) var wallStays = false
    @ObservationIgnored private var stays = 0
    /// The longest the wall waits for the page. Should the poster never be laid out, the page comes all the same.
    static var wallWaits = 0.6

    init(_ place: PlexPlace = .watch) {
        self.place = place
        if case .library(let id) = place { library = id }
    }

    /// The wall is what is seen, not what lies beneath a page.
    var isOnWall: Bool { if case .library = place { true } else { false } }

    /// The page of one film or show.
    var isOnTitle: Bool {
        switch place {
        case .film, .show: true
        default: false
        }
    }

    /// What the wall in front or beneath the page is narrowed to.
    var wallSearch: String { isOnWall ? searchText : searchBeneath }

    func go(to next: PlexPlace) {
        guard next != place else { return }
        behind.append(place)
        if behind.count > 50 { behind.removeFirst() }
        ahead = []
        arrive(next)
    }

    /// The page has gone on by itself (the arrows on a film's page): the same page, and no way back to every one of them.
    func replace(_ next: PlexPlace) { if next != place { place = next } }

    func back() {
        guard let last = behind.popLast() else { return }
        ahead.append(place)
        arrive(last, returning: true)
    }

    func forward() {
        guard let next = ahead.popLast() else { return }
        behind.append(place)
        arrive(next, returning: true)
    }

    /// Typing on a page without a wall: one place for the whole search, not one for every letter.
    func search(_ text: String) {
        searchText = text
        if case .search = place {
            if text.isEmpty { back() } else { place = .search(text) }
        } else if !text.isEmpty {
            behind.append(place)
            ahead = []
            results = nil
            wallLeaves()
            place = .search(text)
        }
    }

    /// The start page is not there yet (`PlexPage.watch`): the first library takes its place, and no way leads back to it.
    func settle(on library: String) {
        guard place == .watch else { return }
        arrive(.library(library))
    }

    /// Another server or signed out: the old places mean nothing.
    func reset() {
        behind = []
        ahead = []
        library = nil
        results = nil
        wallLeaves()
        searchText = ""
        searchBeneath = ""
        (pageTitle, pageCount) = (nil, nil)
        place = .watch
    }

    /// `returning`: by Back or Forward, so the wall that is still there keeps its search.
    private func arrive(_ next: PlexPlace, returning: Bool = false) {
        // (Said before the place changes, so that the wall is not hidden for a moment.)
        if isOnWall, case .film = next { holdWall() } else { wallLeaves() }
        if isOnWall { searchBeneath = searchText }
        let before = library
        library = Self.wall(of: next, after: behind)
        if library != before { searchBeneath = "" }
        switch next {
        case .library: searchText = returning ? searchBeneath : ""
        case .search(let text): searchText = text
        default: searchText = ""
        }
        (pageTitle, pageCount) = (nil, nil)
        place = next
    }

    /// The page is there (or there is none to wait for): the wall goes.
    func wallLeaves() { if wallStays { wallStays = false } }

    private func holdWall() {
        stays += 1
        let mine = stays
        wallStays = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.wallWaits))
            if self?.stays == mine { self?.wallLeaves() }
        }
    }

    /// A film, a show and a search belong to the library they were opened from.
    private static func wall(of place: PlexPlace, after behind: [PlexPlace]) -> String? {
        let from = behind.last { if case .library = $0 { true } else { $0 == .watch } }
        switch place {
        case .watch: return nil
        case .library(let id): return id
        default: if case .library(let id) = from { return id } else { return nil }
        }
    }
}
