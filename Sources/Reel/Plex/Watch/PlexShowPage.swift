import AppKit
import SwiftUI

/// One list of all episodes, opened at the next one.
struct PlexShowPage: View {
    let desk: PlexDesk
    let navigation: PlexNavigation
    let id: PlexItemID
    var model: PlexShowModel?
    var look: @MainActor (PlexTitle) -> Void = { _ in }

    var body: some View {
        PlexShowContent(model: model ?? PlexShowPages.model(for: navigation, desk: desk, id: id), navigation: navigation, look: look).id(id)
    }
}

private struct PlexShowContent: View {
    @Bindable var model: PlexShowModel
    let navigation: PlexNavigation
    let look: @MainActor (PlexTitle) -> Void
    @FocusState private var hasKeys: Bool
    @State private var position = ScrollPosition(edge: .top)
    @State private var offset: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @State private var revealed = -1
    /// The server has said nothing for a while.
    @State private var isSlow = false

    private var isStale: Bool { PlexHouse.shared.isStale }

    var body: some View {
        Group {
            if !model.isShown, let failure = model.failure {
                PlexStatePage(error: failure, words: failure == .gone ? "This show is no longer on the server." : PlexWords.failed(failure, server: model.desk.server.name),
                              button: failure == .gone ? "Back" : PlexHouse.shared.error == nil ? failure.button : nil) {
                    if failure == .gone { navigation.back() } else if failure.button != nil { PlexHouse.shared.act(on: failure); model.ask() }
                }
            } else {
                // (Also when it comes after a page that said why there was nothing: Return is Resume's.)
                list.onAppear { if !model.watch.isWriting { hasKeys = true } }
            }
        }
        .overlay(alignment: .bottom) {
            if let refusal = model.refusal { PlexNotice(words: refusal, button: "Try Again") { model.tryAgain() } }
        }
        .background(PlexWindowProbe { model.watch.attach($0) })
        .onAppear { model.appeared(); hasKeys = true }
        .onDisappear { model.isInFront = false }
        .onChange(of: model.show?.title.title, initial: true) { _, title in if let title { navigation.pageTitle = title } }
        .onChange(of: PlexHouse.shared.seenAt) { model.serverAnswered() }
    }

    private var list: some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                head.frame(height: PlexShowLayout.head)
                ForEach(model.parts(offset: offset, viewport: viewport)) { season($0) }
                if model.isShown, model.episodes.isEmpty {
                    Text("This show has no episodes on your server.").foregroundStyle(.hdrSecondary).frame(maxWidth: .infinity)
                        .offset(y: PlexShowLayout.head + 40)
                }
                if !model.isShown {
                    boxes.offset(y: PlexShowLayout.head + PlexShowLayout.heading)
                }
            }
            .frame(maxWidth: .infinity, minHeight: max(model.layout.height, PlexShowLayout.head + 3 * PlexShowLayout.row), alignment: .topLeading)
        }
        .scrollPosition($position)
        // (The container is what the toolbar leaves free: its height is not in it.)
        .onScrollGeometryChange(for: LibraryScrollMetrics.self) { LibraryScrollMetrics(offset: $0.contentOffset.y + $0.contentInsets.top, height: $0.containerSize.height) }
            action: { _, new in
                offset = new.offset
                viewport = new.height
                reveal()
            }
        .overlay(alignment: .top) { pinned }
        .focusable()
        .focusEffectDisabled()
        .focused($hasKeys)
        .onKeyPress(phases: [.down, .repeat]) { press($0) }
        .onChange(of: model.reveals) { reveal() }
        .task { try? await Task.sleep(for: .seconds(PlexFilmPage.slowAfter)); if !Task.isCancelled { isSlow = true } }
    }

    /// Brings the list to the chosen row, once it has a size.
    private func reveal() {
        guard revealed != model.reveals, viewport > 0, let index = model.selected, let top = model.layout.top(of: index) else { return }
        revealed = model.reveals
        // A row that is in view stays where it is.
        if top >= offset + PlexShowLayout.heading, top + PlexShowLayout.row <= offset + viewport { return }
        let target = model.layout.offset(showing: index, viewport: viewport)
        DispatchQueue.main.async { position.scrollTo(y: target) }
    }

    // MARK: The head

    private var head: some View {
        ZStack(alignment: .bottomLeading) {
            if let wide = model.show?.wide {
                PlexArt(pictures: model.desk.pictures, key: PlexPictureKey(server: model.desk.server.id, path: wide, size: .wide(1920)), ground: model.show?.title.ground ?? 0)
                    .backgroundExtensionEffect()
            } else {
                Rectangle().fill(PlexArt.ground(model.show?.title.ground))
            }
            LinearGradient(colors: [Color(nsColor: .windowBackgroundColor).opacity(0.35), Color(nsColor: .windowBackgroundColor)], startPoint: .top, endPoint: .bottom)
            HStack(alignment: .bottom, spacing: 20) {
                PlexArt(pictures: model.desk.pictures, key: model.show?.title.picture.map { PlexPictureKey(server: model.desk.server.id, path: $0, size: .standard) })
                    .frame(width: 120, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.show?.title.title ?? " ").font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundStyle(.hdrWhite).lineLimit(1)
                    Text(model.facts.isEmpty ? " " : model.facts).font(.system(size: 13)).monospacedDigit().foregroundStyle(.hdrSecondary).lineLimit(1)
                    Text(model.show?.summary ?? (isSlow ? PlexFilmWords.waiting : " ")).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(2).frame(maxWidth: 620, minHeight: 34, alignment: .topLeading)
                    HStack(spacing: 14) {
                        PlexPlayButton(word: (model.next?.title.place ?? 0) > 0 ? "Resume" : "Play") { model.resume() }
                            .disabled(isStale || model.next == nil)
                        Text(model.next.map(PlexShowModel.named) ?? " ").font(.system(size: 13)).monospacedDigit().foregroundStyle(.hdrPrimary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity)
        .frame(height: PlexShowLayout.head)
        .clipped()
    }

    // MARK: The list

    /// Drawn from what it is handed, never from places in the list of now (see `PlexShowModel.parts`).
    private func season(_ part: PlexShowModel.Part) -> some View {
        ZStack(alignment: .topLeading) {
            heading(part.season, unwatched: part.unwatched).offset(y: part.season.top)
            ForEach(part.rows) { found in
                row(found.one, isFirst: found.index == 0)
                    .offset(y: part.season.top + PlexShowLayout.heading + CGFloat(found.index - part.season.episodes.lowerBound) * PlexShowLayout.row)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func heading(_ season: PlexShowLayout.Season, unwatched: Int) -> some View {
        PlexSeasonHeading(name: season.name, count: season.episodes.count, unwatched: unwatched)
            .contextMenu {
                Button("Play") { model.play(season: season) }.disabled(isStale)
                Divider()
                Button("Mark Season as Watched") { model.mark(season: season, watched: true) }.disabled(isStale)
                Button("Mark Season as Unwatched") { model.mark(season: season, watched: false) }.disabled(isStale)
            }
    }

    @ViewBuilder private var pinned: some View {
        if let found = model.layout.pinned(offset: offset), model.layout.seasons.indices.contains(found.season) {
            let season = model.layout.seasons[found.season]
            heading(season, unwatched: model.unwatched(in: season))
                .background(Color(nsColor: .windowBackgroundColor))
                .offset(y: found.push)
                .frame(height: PlexShowLayout.heading, alignment: .top)
                .clipped()
        }
    }

    /// Its menu names the episode, not its place: an answer may change the list while the menu is open.
    private func row(_ one: PlexDetails, isFirst: Bool) -> some View {
        PlexEpisodeRow(desk: model.desk, one: one, isSelected: model.selection == one.id)
            .onTapGesture(count: 2) { take(one.id); if !isStale { model.play(one.id, from: .resume) } }
            .simultaneousGesture(TapGesture().onEnded { take(one.id) })
            .contextMenu {
                Button("Play") { model.play(one.id, from: .resume) }.disabled(isStale)
                Button("Start from Beginning") { model.play(one.id, from: .beginning) }.disabled(isStale)
                Divider()
                Button("Mark as Watched") { model.mark(one.id, watched: true) }.disabled(isStale)
                Button("Mark as Unwatched") { model.mark(one.id, watched: false) }.disabled(isStale)
                Button("Mark All Before as Watched") { model.markAllBefore(one.id) }.disabled(isStale || isFirst)
            }
    }

    /// The first look: rows in their size, empty.
    private var boxes: some View {
        VStack(alignment: .leading, spacing: PlexShowLayout.row - 81) {
            ForEach(0..<3, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(0.07)).frame(width: 144, height: 81).padding(.leading, 28)
            }
        }
        .padding(.top, 8)
    }

    private func take(_ id: PlexItemID) {
        model.select(id)
        hasKeys = true
    }

    private func press(_ press: KeyPress) -> KeyPress.Result {
        let page = max(1, Int(viewport / PlexShowLayout.row) - 1)
        switch press.key {
        case .upArrow: model.move(by: -1)
        case .downArrow: model.move(by: 1)
        case .leftArrow: model.moveSeason(-1)
        case .rightArrow: model.moveSeason(1)
        case .pageUp: model.move(by: -page)
        case .pageDown: model.move(by: page)
        case .home: model.move(by: -model.episodes.count)
        case .end: model.move(by: model.episodes.count)
        case .return: if !isStale { model.playSelected() }
        case .space: if press.phase == .down, let index = model.selected { look(model.episodes[index].title) }
        default: return .ignored
        }
        return .handled
    }
}
