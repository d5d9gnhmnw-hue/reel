import SwiftUI

extension PlexPlayable {
    /// "The Harbor", "Northline · S2 E5 · The Long Way".
    init(_ details: PlexDetails) {
        let title = details.title
        self.init(item: title.id, title: details.episode.map { "\($0.showTitle) · S\($0.season) E\($0.number) · \(title.title)" } ?? title.title,
                  duration: Double(title.duration), parts: max(1, details.versions.first?.parts.count ?? 1))
    }
}

/// All episodes of a show, as a plain list: until the page of a show is there (`PlexPage.show`). A double-click or Return plays the episode, and the ones after it follow.
struct PlexPlainEpisodes: View {
    let desk: PlexDesk
    let house: PlexHouse
    let navigation: PlexNavigation
    let show: PlexItemID
    @State private var episodes: [PlexDetails] = []
    @State private var isHere = false
    @State private var error: PlexError?
    @State private var selection: Set<PlexItemID> = []
    @FocusState private var hasKeys: Bool

    private var found: [PlexDetails] {
        let words = PlexArrangement.folded(navigation.searchText)
        return words.isEmpty ? episodes : episodes.filter { PlexArrangement.folded($0.title.title).contains(words) }
    }

    var body: some View {
        let found = found
        ScrollViewReader { scroll in
            list(found)
                .onChange(of: isHere) {
                    // It opens at the next one, ready for Return.
                    guard let next = episodes.first(where: { $0.title.watched != .yes }) ?? episodes.first else { return }
                    selection = [next.id]
                    scroll.scrollTo(next.id, anchor: .center)
                    hasKeys = true
                }
        }
    }

    private func list(_ found: [PlexDetails]) -> some View {
        List(found, selection: $selection) { PlexPlainEpisode(episode: $0) }
            .scrollContentBackground(.hidden)
            .focused($hasKeys)
            .contextMenu(forSelectionType: PlexItemID.self) { chosen in
                Button("Play") { play(chosen, from: .resume) }.disabled(house.isStale)
                Button("Start from Beginning") { play(chosen, from: .beginning) }.disabled(house.isStale)
                Divider()
                Button("Mark as Watched") { mark(chosen, watched: true) }.disabled(house.isStale)
                Button("Mark as Unwatched") { mark(chosen, watched: false) }.disabled(house.isStale)
            } primaryAction: { play($0, from: .resume) }
            .overlay {
                if let error, episodes.isEmpty {
                    PlexStatePage(error: error, words: error.sentence, button: "Load Again", isBusy: house.connecting) { house.tryAgain() }
                } else if isHere, found.isEmpty {
                    Text(episodes.isEmpty ? "This show has no episodes." : PlexWallWords.nothing(.everything, search: navigation.searchText)).foregroundStyle(.hdrSecondary)
                }
            }
            // (Also after an episode was played: its place and its mark are new.)
            .task(id: house.news) { await load() }
    }

    private func load() async {
        do throws(PlexError) {
            let new = try await desk.queries.episodes(of: show)
            if new != episodes { episodes = new }
            navigation.pageTitle = new.first?.episode?.showTitle
            (isHere, error) = (true, nil)
        } catch {
            guard error != .canceled else { return }
            self.error = error
            await house.failed(error, of: desk)
        }
    }

    /// From the first of `chosen` on, to the end of the show.
    private func play(_ chosen: Set<PlexItemID>, from start: PlexStart) {
        guard let first = episodes.firstIndex(where: { chosen.contains($0.id) }) else { return }
        PlexPlayer.play(episodes.map { PlexPlayable($0) }, startingAt: first, from: start, server: desk.server.id)
    }

    private func mark(_ chosen: Set<PlexItemID>, watched: Bool) {
        let ids = episodes.map(\.id).filter(chosen.contains)
        guard !ids.isEmpty else { return }
        PlexCommands.send(ids, watched: watched, to: desk, navigation.library.flatMap { id in house.libraries.first { $0.id == id } }.map(desk.catalog), house) { await load() }
    }
}

private struct PlexPlainEpisode: View {
    let episode: PlexDetails

    var body: some View {
        let title = episode.title
        HStack(spacing: 14) {
            Text(episode.episode.map { "S\($0.season) E\($0.number)" } ?? "")
                .monospacedDigit().foregroundStyle(.hdrSecondary).frame(width: 84, alignment: .leading)
            Text(title.title).foregroundStyle(.hdrPrimary).lineLimit(1)
            Spacer(minLength: 12)
            Text(state(title)).foregroundStyle(.hdrSecondary).monospacedDigit()
            Text(title.duration > 0 ? Self.length(title.duration) : "").foregroundStyle(.hdrSecondary).monospacedDigit().frame(width: 76, alignment: .trailing)
        }
        .frame(height: 30)
    }

    private func state(_ title: PlexTitle) -> String {
        switch title.watched {
        case .yes: "Watched"
        case .partly where title.place > 0: "Stopped at " + Self.clock(title.place)
        default: ""
        }
    }

    static func length(_ seconds: Float) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func clock(_ seconds: Float) -> String {
        let all = Int(seconds)
        return all < 3_600 ? String(format: "%d:%02d", all / 60, all % 60) : String(format: "%d:%02d:%02d", all / 3_600, all / 60 % 60, all % 60)
    }
}
