import SwiftUI

/// What the search pages get from outside. Tests and captures put their own here.
@MainActor
enum PlexFind {
    static var house: () -> PlexHouse = { .shared }
    static var localFiles: @Sendable (String) async -> [URL] = PlexLocalFiles.shared.find
    static var pause = PlexSearchModel.pause

    private static var pages: [ObjectIdentifier: Weak] = [:]
    private struct Weak { weak var model: PlexSearchModel? }

    /// The model of the results page of one window, for the keys of its search field.
    static func model(of navigation: PlexNavigation) -> PlexSearchModel? { pages[ObjectIdentifier(navigation)]?.model }
    static func register(_ model: PlexSearchModel, for navigation: PlexNavigation) { pages[ObjectIdentifier(navigation)] = Weak(model: model) }

    static func model(desk: PlexDesk) -> PlexSearchModel {
        let made = PlexSearchModel(desk: desk, libraries: house().libraries)
        made.localFiles = localFiles
        made.pause = pause
        return made
    }

    /// The window this is the navigation of.
    static func window(of navigation: PlexNavigation) -> PlexWindow? { house().windows.first { $0.navigation === navigation } }

    /// Return and a double-click: a film and a show as on the wall (their page, once it is written), an episode and a file play.
    static func open(_ found: PlexFound, in window: PlexWindow, desk: PlexDesk) {
        if case .title(let title) = found, title.kind == .movie || title.kind == .show { PlexCommands.open(title, in: window) } else { play(found, from: .resume, desk: desk) }
    }

    /// Command-Return, and Play in the menu of a result. A show does not play as a whole, as on its wall.
    static func play(_ found: PlexFound, from start: PlexStart, desk: PlexDesk) {
        switch found {
        case .title(let title):
            if title.kind == .episode {
                // The same one is on its way: pressing again does not make it wait longer.
                if let waiting, waiting.item == title.id, waiting.start == start { opensBefore = opens(); return }
                calledOff()
                waiting = (title.id, start)
                opensBefore = opens()
                // A result has only the episode's own name. The player says the show too, and keeps its choices for the show.
                let mine = asked
                Task {
                    let playable = await named(title, desk)
                    guard mine == asked else { return }
                    waiting = nil
                    // (Something else was asked for meanwhile, from a wall, a page or the Finder: that is the last word.)
                    guard isStillLast else { return }
                    PlexPlayer.play([playable], from: start, server: desk.server.id)
                }
            } else if title.kind != .show {
                calledOff()
                PlexPlayer.play([PlexCommands.playable(title)], from: start, server: desk.server.id)
            }
        case .file(let url):
            calledOff()
            WindowManager.shared.open([url])
        }
    }

    /// Of several presses while a name is asked for, the last one counts.
    private static var asked = 0
    /// The episode whose name is asked for.
    private static var waiting: (item: PlexItemID, start: PlexStart)?
    private static func calledOff() { asked += 1; waiting = nil }
    /// What each player has been asked to open, without what Reel opened by itself.
    private static var opensBefore: [ObjectIdentifier: PlayerModel.OpenTicket] = [:]
    private static func opens() -> [ObjectIdentifier: PlayerModel.OpenTicket] {
        Dictionary(uniqueKeysWithValues: WindowManager.shared.controllers.map { (ObjectIdentifier($0.model), $0.model.presentRequest()) })
    }
    /// (A drive or a station that was asked before the episode and answers only now is not newer.)
    private static var isStillLast: Bool {
        WindowManager.shared.controllers.map(\.model).allSatisfy { $0.isUnchanged(since: opensBefore[ObjectIdentifier($0)] ?? .init(request: 0, opens: 0)) }
    }
    /// How long Play waits for the name of a show.
    static let patience = Duration.seconds(2)

    /// The episode with its show's name, as its own page plays it; after `patience`, or without an answer, under its own name.
    private static func named(_ title: PlexTitle, _ desk: PlexDesk) async -> PlexPlayable {
        let plain = PlexCommands.playable(title)
        let question = Task { try? await desk.queries.details(title.id) }
        // (Not a group, which would wait for a question that does not hear that it is given up.)
        return await withCheckedContinuation { done in
            var waiting: CheckedContinuation<PlexPlayable, Never>? = done
            func answer(_ playable: PlexPlayable) { waiting?.resume(returning: playable); waiting = nil }
            Task { let details = await question.value; answer(details.map { PlexWords.playable($0) } ?? plain) }
            Task { try? await Task.sleep(for: patience); question.cancel(); answer(plain) }
        }
    }

    /// The menu of a result: the words of the wall's menu, as far as they apply here.
    static func menu(_ found: PlexFound, in window: PlexWindow, desk: PlexDesk) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ words: String, _ why: String? = nil, _ act: @escaping @MainActor () -> Void) {
            let item = PlexResultMenuItem(words, act: act)
            (item.isEnabled, item.toolTip) = (why == nil, why)
            menu.addItem(item)
        }
        switch found {
        case .title(let title):
            if title.kind == .movie || title.kind == .show {
                add("Open") { open(found, in: window, desk: desk) }
                if PlexCommands.hasPage(title) { add("Open in New Window") { window.house.show(PlexCommands.page(of: title), inNewWindow: true) } }
            }
            if title.kind != .show {
                let why = window.house.isStale ? MenuReasons.plexSleeps : nil
                add("Play", why) { play(found, from: .resume, desk: desk) }
                add("Start from Beginning", why) { play(found, from: .beginning, desk: desk) }
            }
        case .file: add("Play") { play(found, from: .resume, desk: desk) }
        }
        return menu
    }

    /// The heading of a group of films or shows: the whole wall of that kind, narrowed to the words.
    static func openWall(_ library: PlexLibrary?, words: String, in navigation: PlexNavigation) {
        guard let library else { return }
        navigation.go(to: .library(library.id))
        navigation.searchText = words
    }

    /// Failures that concern the whole window: its notice says them, with the one button. The others are about this one question.
    static func concernsTheWindow(_ error: PlexError) -> Bool {
        switch error {
        case .notSignedIn, .signInExpired, .noNetwork, .localNetworkDenied, .unreachable, .starting, .certificateRefused, .certificateIncomplete, .encryptionUnavailable: true
        case .busy, .refused, .ended, .gone, .tooLarge, .notUnderstood, .canceled: false
        }
    }
}

@MainActor
private final class PlexResultMenuItem: NSMenuItem {
    private let act: @MainActor () -> Void

    init(_ words: String, act: @escaping @MainActor () -> Void) {
        self.act = act
        super.init(title: words, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not from a file") }

    @objc private func run() { act() }
}

/// Results in groups, where no wall can narrow itself.
struct PlexSearchPage: View {
    let desk: PlexDesk
    let navigation: PlexNavigation
    let text: String
    @State private var held: PlexSearchModel?
    @State private var waits = false
    @State private var position = ScrollPosition()
    @State private var isUp = false

    init(desk: PlexDesk, navigation: PlexNavigation, text: String) {
        (self.desk, self.navigation, self.text) = (desk, navigation, text)
        // (Back from a result: the page as it was left. One the server did not answer is asked for anew.)
        if let kept = navigation.results, kept.desk === desk, kept.error == nil, kept.text == PlexSearchModel.words(text) { _held = State(initialValue: kept) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let model = held { results(model).padding(28) }
            }
            .scrollPosition($position)
            .onAppear {
                if let kept = held, kept.scrolled > 1 { position.scrollTo(y: kept.scrolled) }
                isUp = true
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in if isUp, case .search = navigation.place { held?.scrolled = y } }
            .onChange(of: held?.steps) { if let chosen = held?.chosen { proxy.scrollTo(chosen) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { if let held { PlexResultKeys(model: held) } }
        .task(id: text) {
            let model = held ?? PlexFind.model(desk: desk)
            held = model
            navigation.results = model
            PlexFind.register(model, for: navigation)
            model.type(text)
            waits = false
            try? await Task.sleep(for: .seconds(1))
            waits = !Task.isCancelled
        }
        // (A library that was still being read has brought titles.)
        .task(id: versions) { held?.titlesChanged() }
        // (Said where the window says such things: it moves nothing and has Try Again.)
        .onChange(of: held?.error) { _, error in
            guard let error, held?.mayAskAgain == true, PlexFind.concernsTheWindow(error) else { return }
            Task { await PlexFind.house().failed(error, of: desk) }
        }
        .onChange(of: PlexFind.house().error) { _, error in if error == nil { held?.askAgain() } }
    }

    private var versions: [Int] { (held?.libraries ?? []).map { desk.catalog($0).version } }

    @ViewBuilder private func results(_ model: PlexSearchModel) -> some View {
        VStack(alignment: .leading, spacing: 32) {
            ForEach(model.groups) { group in
                VStack(alignment: .leading, spacing: 12) {
                    heading(group.kind, model)
                    if group.kind.isPosters {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: PlexResultCard.width, maximum: PlexResultCard.width), spacing: PlexResultCard.space, alignment: .top)], alignment: .leading, spacing: PlexResultCard.space) {
                            ForEach(group.items) { item in cell(item, model) { PlexResultCard(desk: desk, found: item, isOn: isOn(item, model)) } }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(group.items) { item in cell(item, model) { PlexResultRow(desk: desk, found: item, isOn: isOn(item, model)) } }
                        }
                        .frame(maxWidth: 620, alignment: .leading)
                    }
                }
            }
            // (The slot of the spinner is always there: nothing moves when it comes, or when a sentence does.)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(HDRForeground(.white)).opacity(model.isAsking && waits ? 1 : 0)
                Text(Self.lastLine(model)).font(.system(size: 13)).foregroundStyle(.hdrSecondary).lineLimit(2)
            }
            .frame(height: 36)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Int.self) { PlexResultCard.columns(in: $0.size.width) } action: { model.columns = $0 }
    }

    /// Under the results: that there are none, or that the server could not be asked (when the window does not say so already).
    static func lastLine(_ model: PlexSearchModel) -> String {
        guard let error = model.error else { return model.isEmpty ? "Nothing found for “\(model.text)”." : "" }
        let notAsked = "Your server could not be asked."
        if model.isEmpty { return "Nothing here for “\(model.text)”. " + notAsked }
        return model.mayAskAgain && PlexFind.concernsTheWindow(error) ? "" : notAsked
    }

    @ViewBuilder private func heading(_ kind: PlexFoundGroup.Kind, _ model: PlexSearchModel) -> some View {
        let words = Text(kind.rawValue).font(.system(size: 17, weight: .semibold)).foregroundStyle(.hdrPrimary)
        if kind.isPosters {
            Button { PlexFind.openWall(model.library(of: kind), words: model.text, in: navigation) } label: {
                HStack(spacing: 6) {
                    words
                    Image(systemName: "chevron.forward").hdrSymbol().font(.system(size: 12, weight: .semibold)).foregroundStyle(.hdrSecondary)
                }
            }
            .buttonStyle(.plain)
            .help("Show All on the Wall")
        } else {
            words
        }
    }

    private func isOn(_ item: PlexFound, _ model: PlexSearchModel) -> Bool { model.chosen == item.id }

    /// A click selects and gives the page the keys, a double-click opens, as on the wall (design 4.3).
    private func cell<Content: View>(_ item: PlexFound, _ model: PlexSearchModel, @ViewBuilder content: () -> Content) -> some View {
        content().overlay {
            PlexDragHandle(found: item) { window in
                model.choose(item)
                PlexSearchKeys.giveKeys(in: window, model: model)
            } open: { window in
                PlexFind.open(item, in: window, desk: desk)
            } menu: { window in
                PlexFind.menu(item, in: window, desk: desk)
            }
        }
        .id(item.id)
    }
}
