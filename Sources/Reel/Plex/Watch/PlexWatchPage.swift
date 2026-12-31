import AppKit
import SwiftUI

/// Go on with what you were watching; then see what is new.
struct PlexWatchPage: View {
    let desk: PlexDesk
    let navigation: PlexNavigation
    var model: PlexWatchModel?
    var look: @MainActor (PlexTitle) -> Void = { _ in }

    var body: some View {
        PlexWatchContent(model: model ?? PlexWatchPages.model(for: navigation, desk: desk), navigation: navigation, look: look)
    }
}

private struct PlexWatchContent: View {
    @Bindable var model: PlexWatchModel
    let navigation: PlexNavigation
    let look: @MainActor (PlexTitle) -> Void
    @FocusState private var hasKeys: Bool
    @State private var position = ScrollPosition()
    @State private var isUp = false

    static let margin: CGFloat = 28

    private var isStale: Bool { PlexHouse.shared.isStale }

    var body: some View {
        GeometryReader { geometry in
            let columns = max(1, Int((geometry.size.width - 2 * Self.margin + 20) / (PlexNewPoster.width + 20)))
            Group {
                if !model.isShown, let failure = model.failure {
                    // (With the window's notice up, its button is the one.)
                    PlexStatePage(error: failure, words: PlexWords.failed(failure, server: model.desk.server.name), button: PlexHouse.shared.error == nil ? failure.button : nil) {
                        if failure.button != nil { PlexHouse.shared.act(on: failure); model.ask() }
                    }
                } else if model.isShown, model.isEmpty {
                    Text("Nothing here yet. Add films or shows to your server and they appear here.")
                        .foregroundStyle(.hdrSecondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    page(geometry.size, columns: columns)
                        .focusable()
                        .focusEffectDisabled()
                        .focused($hasKeys)
                        .onKeyPress(phases: [.down, .repeat]) { press($0, columns: columns) }
                        // (Also when it comes after a page that said why there was nothing: Return is Resume's.)
                        .onAppear { if !model.watch.isWriting { hasKeys = true } }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let refusal = model.refusal { PlexNotice(words: refusal, button: "Try Again") { model.tryAgain() } }
        }
        .background(PlexWindowProbe { model.watch.attach($0) })
        .onAppear { model.appeared(); hasKeys = true }
        .onDisappear { model.isInFront = false }
        // The server is back after it did not answer.
        .onChange(of: PlexHouse.shared.seenAt) { model.serverAnswered() }
    }

    private func page(_ size: CGSize, columns: Int) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if model.isShown {
                        top(size)
                        if !model.others.isEmpty { alsoStarted { ForEach(model.others) { one in card(one).id(PlexWatchModel.Selection.card(one.id)) } } }
                    } else {
                        boxes(size)
                    }
                    ForEach(model.groups) { group in
                        heading(group.heading)
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(PlexNewPoster.width), spacing: 20, alignment: .topLeading), count: columns), alignment: .leading, spacing: 20) {
                            ForEach(group.titles) { title in poster(title).id(PlexWatchModel.Selection.poster(title.id)) }
                        }
                        .padding(.horizontal, Self.margin)
                        .padding(.bottom, 32)
                    }
                }
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .ignoresSafeArea(.container, edges: model.stage == nil && model.isShown ? [] : .top)
            .scrollPosition($position)
            .onAppear {
                if model.scrolled > 1 { position.scrollTo(y: model.scrolled) }
                isUp = true
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in if isUp, model.isInFront { model.scrolled = y } }
            .onChange(of: model.selection) { _, selection in
                if selection == .stage { scroll.scrollTo("top", anchor: .top) } else { scroll.scrollTo(selection) }
            }
        }
    }

    @ViewBuilder private func top(_ size: CGSize) -> some View {
        if let one = model.stage {
            PlexStage(desk: model.desk, one: one, height: Self.stageHeight(size.height), width: size.width, isFocused: model.selection == .stage, isStale: isStale) { model.play(one, from: .resume) }
                .contextMenu { menu(one) }
                .id("top")
                .padding(.bottom, 24)
        } else {
            Color.clear.frame(height: 16).id("top")
        }
    }

    /// 45 percent of the window, 360 in a window of the usual size.
    static func stageHeight(_ window: CGFloat) -> CGFloat { min(520, max(200, (window * 0.45).rounded())) }

    private func heading(_ words: String) -> some View {
        Text(words).font(.system(size: 17, weight: .semibold)).foregroundStyle(.hdrPrimary).padding(.horizontal, Self.margin).padding(.bottom, 12)
    }

    private func alsoStarted(@ViewBuilder _ cards: @escaping () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Also Started")
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) { cards() }
                    .padding(.horizontal, Self.margin)
                    .padding(.vertical, 3)
                }
                .mask(HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.margin)
                })
                .onChange(of: model.selection) { _, selection in if case .card = selection { scroll.scrollTo(selection) } }
            }
            .padding(.bottom, 29)
        }
    }

    /// The first look: the stage, the headings and the boxes where they will stand, in their final size, so that the answer pushes nothing away.
    @ViewBuilder private func boxes(_ size: CGSize) -> some View {
        let empty = PlexDetails(title: PlexTitle(id: PlexItemID("0")!, title: " ", sortTitle: ""))
        Rectangle().fill(.hdrWhite(0.07)).mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
            .frame(height: Self.stageHeight(size.height))
            .padding(.bottom, 24)
        alsoStarted {
            ForEach(0..<6, id: \.self) { _ in
                PlexStartedCard(desk: model.desk, one: empty, isSelected: false).hidden()
                    .overlay(alignment: .top) { box(radius: 8).frame(width: PlexStartedCard.width, height: PlexStartedCard.height) }
            }
        }
        .allowsHitTesting(false)
        heading(PlexNewGroup.heading(line: model.line, now: model.now()))
        HStack(spacing: 20) {
            ForEach(0..<max(1, Int((size.width - 2 * Self.margin + 20) / (PlexNewPoster.width + 20))), id: \.self) { _ in
                PlexNewPoster(desk: model.desk, title: empty.title, isSelected: false).hidden()
                    .overlay(alignment: .top) { box(radius: 6).frame(width: PlexNewPoster.width, height: PlexNewPoster.width * 1.5) }
            }
        }
        .padding(.horizontal, Self.margin)
        .padding(.bottom, 32)
    }

    private func box(radius: CGFloat) -> some View { RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.hdrWhite(0.07)) }

    private func card(_ one: PlexDetails) -> some View {
        PlexStartedCard(desk: model.desk, one: one, isSelected: model.selection == .card(one.id))
            // One click resumes, as on the welcome screen.
            .onTapGesture { take(.card(one.id)); if !isStale { model.play(one, from: .resume) } }
            .contextMenu { menu(one) }
    }

    private func poster(_ title: PlexTitle) -> some View {
        PlexNewPoster(desk: model.desk, title: title, isSelected: model.selection == .poster(title.id))
            .onTapGesture(count: 2) { take(.poster(title.id)); model.activate(.poster(title.id), open: go) }
            .simultaneousGesture(TapGesture().onEnded { take(.poster(title.id)) })
            .contextMenu {
                Button("Open") { go(to: title.kind == .show ? .show(title.id) : .film(title.id)) }
                if title.kind == .movie { Button("Play") { model.play(PlexDetails(title: title), from: .resume) }.disabled(isStale) }
                Divider()
                Button("Mark as Watched") { model.mark(title.id, kind: title.kind, watched: true) }.disabled(isStale)
                Button("Mark as Unwatched") { model.mark(title.id, kind: title.kind, watched: false) }.disabled(isStale)
            }
    }

    /// A film without a page of its own plays (`PlexPage`), as from its wall.
    private func go(to place: PlexPlace) {
        if case .film(let id) = place, !PlexPage.film.isOffered {
            if let title = model.title(id) { model.play(PlexDetails(title: title), from: .resume) }
        } else {
            navigation.go(to: place)
        }
    }

    private func take(_ selection: PlexWatchModel.Selection) {
        model.selection = selection
        hasKeys = true
    }

    @ViewBuilder private func menu(_ one: PlexDetails) -> some View {
        Button("Resume") { model.play(one, from: .resume) }.disabled(isStale)
        Button("Start from Beginning") { model.play(one, from: .beginning) }.disabled(isStale)
        if let episode = one.episode { Button("Go to Show") { navigation.go(to: .show(episode.show)) } }
        Divider()
        Button("Mark as Watched") { model.mark(one.id, kind: one.title.kind, watched: true) }.disabled(isStale)
        Button("Remove from Continue Watching") { model.takeOut(one.id) }.disabled(isStale)
    }

    private func press(_ press: KeyPress, columns: Int) -> KeyPress.Result {
        switch press.key {
        case .leftArrow: model.move(-1)
        case .rightArrow: model.move(1)
        case .upArrow: model.moveVertically(-1, columns: columns)
        case .downArrow: model.moveVertically(1, columns: columns)
        case .return:
            guard !isStale else { return .handled }
            if press.modifiers.contains(.command) { model.playSelected() } else { model.activate(model.selection, open: go) }
        case .space:
            if press.phase == .down, let title = model.selectedTitle { look(title) }
        default: return .ignored
        }
        return .handled
    }
}
