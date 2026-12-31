import AppKit
import SwiftUI

/// What a page keeps while it stands, made with the first frame: that frame already has everything the wall knows.
@MainActor
private final class PlexFilmStand {
    private var made: PlexFilmModel?
    /// Where the poster and the wide picture lie, for the way back.
    var poster: CGRect?
    var backdrop: CGRect?
    /// They are asked once more on the way back: scrolling tells nobody.
    weak var posterView: PlexAnchorView?
    weak var backdropView: PlexAnchorView?
    weak var window: NSWindow?
    var hasArrived = false
    let scroll = PlexFilmScroll()
    /// What is asked for besides the page's own question: news of this film.
    var asking: Task<Void, Never>?
    /// When it was asked again because the server was back, and has not been answered since.
    var askedAgainAt: Date?

    /// A server that answers everybody but this page would else be asked without end.
    func mayAskAgain() -> Bool {
        guard askedAgainAt.map({ Date().timeIntervalSince($0) > PlexWatchModel.asksAgainAfter }) ?? true else { return false }
        askedAgainAt = Date()
        return true
    }

    func model(_ desk: PlexDesk, _ navigation: PlexNavigation, _ id: PlexItemID) -> PlexFilmModel {
        if let made { return made }
        let window = Self.window(of: navigation)
        let library = window?.house.libraries.first { $0.id == navigation.library }
        let model = PlexFilmModel(desk: desk, catalog: library.flatMap { window?.catalog($0) }, id: id)
        made = model
        return model
    }

    static func window(of navigation: PlexNavigation) -> PlexWindow? {
        NSApp?.windows.lazy.compactMap { $0 as? PlexWindow }.first { $0.navigation === navigation }
    }
}

/// How far the page is scrolled. On its own, so that only the picture follows it and nothing else is worked out again.
@MainActor
@Observable
final class PlexFilmScroll { var by: CGFloat = 0 }

/// A film (design 9): its wide picture fills the room, its poster stands on the edge of picture and page, and below are what it is about and
/// what this Mac does with its file. Every line has its place before the server has answered.
struct PlexFilmPage: View {
    let desk: PlexDesk
    let navigation: PlexNavigation
    let id: PlexItemID
    @State private var stand = PlexFilmStand()
    /// The words and the wide picture fade in while the poster flies.
    @State private var isThere = false
    /// The server has said nothing for a while: the page says so instead of only boxes.
    @State private var isSlow = false
    /// Seconds.
    static let slowAfter = 6.0
    /// Tests: false, and the page is never told where its poster lies.
    static var posterTells = true

    static let posterSize = CGSize(width: 180, height: 270)
    static let played = Notification.Name.plexPlayed
    /// The page is one column below this (a window of about 1,000 points, less the sidebar).
    static let twoColumns: CGFloat = 760

    private var model: PlexFilmModel { stand.model(desk, navigation, id) }
    private var house: PlexHouse? { (stand.window as? PlexWindow ?? PlexFilmStand.window(of: navigation))?.house }

    var body: some View {
        let model = model
        Group {
            if model.isGone {
                PlexStatePage(error: .gone, words: PlexFilmWords.gone, button: "Back") { navigation.back() }
            } else {
                // (Unseen while the wall still stands over its place: nothing of the page lies on the posters.)
                page(model).opacity(navigation.wallStays ? 0 : 1)
            }
        }
        .background {
            PlexFilmKeys(step: { step(model, $0, held: $1) }, play: { play(model, from: .resume) },
                         attached: { stand.window = $0 }, cameToFront: { load(model) })
        }
        .task(id: model.id) {
            navigation.pageTitle = model.title?.title
            // (A held arrow passes films by: the server is asked for the one it stops at.)
            if model.isHeld { try? await Task.sleep(for: PlexLookOverlay.rest) }
            if !Task.isCancelled { await ask(model) }
        }
        .task(id: model.id) {
            isSlow = false
            try? await Task.sleep(for: .seconds(Self.slowAfter))
            if !Task.isCancelled { isSlow = true }
        }
        .onChange(of: model.id) { stand.scroll.by = 0 }
        .onChange(of: model.title?.title) { _, name in navigation.pageTitle = name }
        .onChange(of: model.position, initial: true) { _, count in navigation.pageCount = count }
        // (Back and Forward between two films: the same page.)
        .onChange(of: id) { _, new in model.go(to: new) }
        // The server is there again.
        .onChange(of: house?.error) { old, new in if old != nil, new == nil, stand.mayAskAgain() { load(model) } }
        // Something was played, and the server knows by now where it stopped (posted by the house; the window comes to the front before that).
        .onReceive(NotificationCenter.default.publisher(for: Self.played)) { _ in load(model) }
        .onChange(of: model.isGone, initial: true) { _, gone in if gone { navigation.wallLeaves() } }
        // (Should the poster never be laid out, the words still come.)
        .task { try? await Task.sleep(for: .seconds(0.6)); isThere = true }
        .gesture(MagnifyGesture().onEnded { if $0.magnification < 0.8 { navigation.back() } })
        .onDisappear { leave(model) }
    }

    // MARK: What it does

    private func load(_ model: PlexFilmModel) {
        stand.asking?.cancel()
        stand.asking = Task { await ask(model) }
    }

    private func ask(_ model: PlexFilmModel) async {
        await model.load {
            // What concerns the whole window is said by its one notice; the page's own line stays for the rest.
            switch model.error {
            case .unreachable, .noNetwork, .starting, .notSignedIn, .signInExpired, .localNetworkDenied, .certificateRefused, .certificateIncomplete:
                if let error = model.error { await house?.failed(error, of: model.desk) }
            case nil: stand.askedAgainAt = nil
            default: break
            }
            model.readyNeighbors()
        }
    }

    private func step(_ model: PlexFilmModel, _ by: Int, held: Bool) {
        model.isHeld = held
        guard model.step(by) else { return }
        navigation.replace(.film(model.id))
        // The wall beneath goes along, so that Back finds the poster of the film that was looked at last.
        if let window = stand.window as? PlexWindow, let grid = PlexWallSpot.wall(window, model.catalog), let index = model.index {
            if grid.cursorIndex != index - by { grid.select(index - by) }
            grid.go(by > 0 ? .right : .left, shift: false)
            if grid.cursorIndex != index { grid.select(index) }
        }
    }

    private func isStale() -> Bool { house?.isStale ?? false }

    static func canPlay(_ model: PlexFilmModel, isStale: Bool) -> Bool { model.version != nil && !isStale }
    private func canPlay(_ model: PlexFilmModel) -> Bool { Self.canPlay(model, isStale: isStale()) }

    private func play(_ model: PlexFilmModel, from start: PlexStart) {
        if canPlay(model) { PlexFilmPlay.play(model, from: start) }
    }

    private func mark(_ model: PlexFilmModel, watched: Bool) { Self.mark(model, model.id, watched: watched, house: house) }

    /// The film is named when the mark is asked for: Try Again after an arrow still means that one.
    static func mark(_ model: PlexFilmModel, _ id: PlexItemID, watched: Bool, house: PlexHouse?) {
        let desk = model.desk
        house?.forgetRefusedMark()
        Task {
            do throws(PlexError) {
                try await model.mark(watched: watched, of: id)
            } catch {
                await house?.markFailed(error, of: desk) { mark(model, id, watched: watched, house: house) }
            }
        }
    }

    // MARK: The flight

    /// The poster has its place: it flies there from the wall it was opened from.
    private func arrive(_ model: PlexFilmModel, to frame: CGRect, in window: NSWindow) {
        stand.poster = frame
        guard !stand.hasArrived else { return navigation.wallLeaves() }
        stand.hasArrived = true
        var flew = false
        if case .library = navigation.behind.last, let window = window as? PlexWindow, let grid = PlexWallSpot.wall(window, model.catalog), let index = model.index,
           let from = PlexWallSpot.poster(index, on: grid) {
            flew = PlexFlight.shared.fly(model.id, image: model.poster, from: from, to: frame, in: window, seconds: PlexFlight.out)
            // (The wall goes now: what it showed fades over the page.)
            PlexFlight.shared.fadeAway(PlexWallSpot.pictures(on: grid, without: flew ? index : nil), in: window)
        }
        navigation.wallLeaves()
        (window as? PlexWindow)?.settleWall()   // (in the same moment as the poster flies off, not a turn later)
        withAnimation(.easeOut(duration: flew ? 0.25 : PlexFlight.fade).delay(flew ? 0.1 : 0)) { isThere = true }
    }

    /// Back to the wall: the same in reverse. It was never taken apart, so the poster's place is where it was.
    private func leave(_ model: PlexFilmModel) {
        stand.asking?.cancel()
        // (Back before the page had arrived: no poster flew out, so none flies back.)
        guard stand.hasArrived, navigation.isOnWall, let window = stand.window as? PlexWindow ?? PlexFilmStand.window(of: navigation), let from = stand.posterView?.place ?? stand.poster else { PlexFlight.shared.land(); return }
        if let wide = model.wide, let backdrop = stand.backdropView?.place ?? stand.backdrop { PlexFlight.shared.fadeAway([(wide, backdrop, 0)], in: window, goesDown: true) }
        guard let grid = PlexWallSpot.wall(window, model.catalog), let index = model.index, let to = PlexWallSpot.poster(index, on: grid) else { PlexFlight.shared.land(); return }
        let cell = grid.cells[index]
        let hide: (Float) -> Void = { opacity in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cell?.picture.opacity = opacity
            CATransaction.commit()
        }
        hide(0)
        PlexFlight.shared.fly(model.id, image: model.poster, from: from, to: to, in: window, seconds: PlexFlight.back, radius: (8, 6)) { hide(1) }
    }

    // MARK: What it shows

    private func page(_ model: PlexFilmModel) -> some View {
        GeometryReader { room in
            let picture = (room.size.height * 0.62).rounded()
            let isWide = room.size.width >= Self.twoColumns
            ZStack(alignment: .top) {
                backdrop(model, height: picture)
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        HStack(alignment: .bottom, spacing: 24) {
                            poster(model)
                            heading(model).padding(.bottom, 4)
                        }
                        .padding(.top, max(0, picture - 210))
                        if isWide {
                            HStack(alignment: .top, spacing: 48) {
                                about(model).frame(maxWidth: 620, alignment: .leading)
                                file(model).frame(width: 260, alignment: .leading)
                            }
                        } else {
                            about(model).frame(maxWidth: 620, alignment: .leading)
                            file(model)
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onScrollGeometryChange(for: CGFloat.self) { max(0, $0.contentOffset.y + $0.contentInsets.top) } action: { _, by in stand.scroll.by = by }
                .id(model.id)
                .transition(.opacity)
            }
            .animation(model.isHeld ? nil : .easeInOut(duration: 0.18), value: model.id)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    /// The wide picture: clear for seven tenths of its height, then gone into the window's color. It goes along when the page is scrolled, so that the title stays on its dark part.
    private func backdrop(_ model: PlexFilmModel, height: CGFloat) -> some View {
        PlexFilmPicture(model: model, scroll: stand.scroll, height: height)
            .background(PlexAnchor { view, frame, _ in (stand.backdropView, stand.backdrop) = (view, frame) })
            // Under the sidebar and whatever else lies beside the page.
            .backgroundExtensionEffect()
            .modifier(PlexScrollsAlong(scroll: stand.scroll))
            .opacity(isThere ? 1 : 0)
    }

    private func poster(_ model: PlexFilmModel) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.hdrWhite(0.08))
            if let poster = model.poster {
                Image(decorative: poster, scale: 1).resizable().scaledToFill()   // HDR-exempt: the picture is content, shown as it is
                    .frame(width: Self.posterSize.width, height: Self.posterSize.height)
                    .clipShape(.rect(cornerRadius: 8))
            }
        }
        .frame(width: Self.posterSize.width, height: Self.posterSize.height)
        .shadow(color: .black.opacity(0.45), radius: 28, y: 10)
        .opacity(PlexFlight.shared.flying.contains(model.id) ? 0 : 1)
        .background(PlexAnchor { view, frame, window in
            guard Self.posterTells else { return }
            stand.posterView = view
            arrive(model, to: frame, in: window)
        })
        .id(model.id)
    }

    private func heading(_ model: PlexFilmModel) -> some View {
        let title = model.title
        return VStack(alignment: .leading, spacing: 10) {
            Text(title?.title ?? " ")
                .font(.system(size: 34, weight: .semibold, design: .rounded)).foregroundStyle(.hdrWhite)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Text(title.map { PlexFilmWords.facts($0, model.details) } ?? " ").font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1)
            HStack(spacing: 10) {
                Button { play(model, from: .resume) } label: {
                    PlexPlayWords(resumes: model.canResume)
                }
                .buttonStyle(.hdrGlassProminent)
                .disabled(!canPlay(model))
                Button { play(model, from: .beginning) } label: { Text("From the Beginning").frame(width: 140) }
                    .buttonStyle(.hdrGlass)
                    .disabled(!canPlay(model) || !model.canResume)
                Menu {
                    Button("Mark as Watched") { mark(model, watched: true) }.disabled(isStale() || title?.watched == .yes)
                    Button("Mark as Unwatched") { mark(model, watched: false) }.disabled(isStale() || title?.watched == .no)
                    Divider()
                    Button("Open in New Window") { house?.show(.film(model.id), inNewWindow: true) }
                } label: {
                    // (As high as a line of text: the button is then as high as the two beside it.)
                    Image(systemName: "ellipsis").hdrSymbol().frame(height: 16)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.hdrGlass)
                .frame(width: 44)
            }
            .controlSize(.large)
            .padding(.top, 6)
            Text(PlexFilmWords.timeLeft(place: model.place, of: model.duration)).font(.system(size: 12)).monospacedDigit().foregroundStyle(.hdrSecondary)
                .frame(height: 16, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(isThere ? 1 : 0)
    }

    /// Names are plain words: no list of the server's films by a person can be asked for yet.
    private func about(_ model: PlexFilmModel) -> some View {
        let details = model.details
        let summary = details.map { $0.summary.isEmpty ? PlexFilmWords.noSummary : $0.summary } ?? (model.error == nil && !isSlow ? " " : PlexFilmWords.waiting)
        let directors = details?.directors ?? [], cast = details?.cast ?? []
        return VStack(alignment: .leading, spacing: 14) {
            PlexSummary(text: summary)
            VStack(alignment: .leading, spacing: 4) {
                Text(directors.isEmpty ? " " : "Directed by \(directors.prefix(3).joined(separator: ", "))").lineLimit(1)
                Text(cast.isEmpty ? " " : "With \(cast.prefix(6).joined(separator: ", "))").lineLimit(2, reservesSpace: true)
            }
            .font(.system(size: 13)).foregroundStyle(.hdrSecondary)
        }
        .opacity(isThere ? 1 : 0)
    }

    /// What Reel has to say that others do not: what the file is, and what this Mac does with it.
    private func file(_ model: PlexFilmModel) -> some View {
        let version = model.version
        let versions = model.details?.versions.filter { !$0.parts.isEmpty } ?? []
        // One line in place of the promise when there is nothing to promise.
        let trouble: String? = if version != nil { nil } else if model.details != nil { PlexFilmWords.noFile } else if house?.error == nil { model.error?.sentence } else { nil }
        return VStack(alignment: .leading, spacing: 6) {
            // (Nothing to head while nothing is known and the window's notice says why.)
            Text("The file").font(.system(size: 17, weight: .semibold)).foregroundStyle(.hdrPrimary).opacity(version == nil && trouble == nil && model.error != nil ? 0 : 1)
            ZStack(alignment: .leading) {
                if versions.count > 1, let version {
                    Picker("Version", selection: Binding(get: { version.id }, set: { model.choose($0) })) {
                        ForEach(versions) { Text(PlexFilmWords.choice($0, among: versions)).tag($0.id) }
                    }
                    .labelsHidden()
                    .hdrControl()
                    .frame(width: 250, alignment: .leading)
                } else {
                    Text(version.map(PlexFilmWords.quality) ?? " ").lineLimit(1)
                }
            }
            .frame(height: 24, alignment: .leading)
            Text(version.map(PlexFilmWords.rates) ?? " ").lineLimit(1)
            Text(version.map(PlexFilmWords.subtitles) ?? " ").lineLimit(1)
            Text(version.map { PlexFilmWords.parts($0) } ?? " ").lineLimit(1)
            Text(trouble ?? version.map { PlexFilmWords.promise($0, mac: model.mac) } ?? " ")
                .foregroundStyle(.hdrSecondary)
                .lineLimit(3, reservesSpace: true)
        }
        .font(.system(size: 13)).foregroundStyle(.hdrPrimary)
        .opacity(isThere ? 1 : 0)
    }
}

/// What it is about: room for five lines from the first frame on, and as many more as the server has. (The page scrolls.)
struct PlexSummary: View {
    let text: String
    static let lines = 5

    var body: some View {
        ZStack(alignment: .topLeading) {
            // (Real lines: room that a line limit reserves leaves out the space between them.)
            Text(Array(repeating: " ", count: Self.lines).joined(separator: "\n")).hidden()
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineSpacing(3)
    }
}

/// The wide picture as the page shows it: gone toward its lower edge, and dark where words stand on it.
struct PlexFilmPicture: View {
    let model: PlexFilmModel
    let scroll: PlexFilmScroll
    let height: CGFloat
    static let titleShade: CGFloat = 88

    private func shade(_ stops: [(Double, CGFloat)]) -> LinearGradient {
        LinearGradient(stops: stops.map { .init(color: .black.opacity($0.0), location: $0.1) }, startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        PlexWidePicture(model: model)
            .id(model.id)
            .transition(.opacity)
            .frame(height: height)
            .mask { shade([(1, 0), (1, 0.7), (0, 1)]) }
            // Behind the words on the lower left, so that they can be read over a light picture.
            .overlay { shade([(0, 0.35), (0.55, 0.75), (0, 1)]) }
            // And under the window's title and count, wherever the page is scrolled to.
            .overlay(alignment: .top) {
                shade([(0.65, 0), (0.6, 0.6), (0, 1)]).frame(height: Self.titleShade).offset(y: scroll.by)
            }
    }
}

private struct PlexScrollsAlong: ViewModifier {
    let scroll: PlexFilmScroll
    func body(content: Content) -> some View { content.offset(y: -scroll.by) }
}
