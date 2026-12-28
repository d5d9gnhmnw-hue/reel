import SwiftUI

/// The empty window: open, drop, or pick something recent.
struct WelcomeView: View {
    let model: PlayerModel
    @Bindable private var recents = RecentFiles.shared
    @State private var continueWatching: ContinueWatchingStore
    @Environment(\.hdrInterface) private var hdr

    init(model: PlayerModel) {
        self.model = model
        _continueWatching = State(initialValue: ContinueWatchingStore(preferences: model.preferences))
    }

    /// The full welcome screen when the window has room; without it the picture goes first, then the recent list shrinks, so the cards stay.
    /// Lower still the sentence goes, then the cards, so that the title and the buttons are never cut off.
    var body: some View {
        ViewThatFits(in: .vertical) {
            content(icon: true, recentCount: 6)
            content(icon: false, recentCount: 4)
            content(icon: false, recentCount: 2)
            content(icon: false, recentCount: 0)
            content(icon: false, recentCount: 0, sentence: false)
            content(icon: false, recentCount: 0, cards: false)
            content(icon: false, recentCount: 0, cards: false, sentence: false)
        }
        .padding(.vertical, 40)
        .padding(.horizontal, 24)
        .foregroundStyle(.hdrWhite)
        .onAppear { continueWatching.refresh(); recents.verifyRemote() }
        .onDisappear { continueWatching.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in continueWatching.refresh(); recents.verifyRemote() }
        // A disk that is plugged in while the start screen shows brings its films back.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in continueWatching.refresh(); recents.verifyRemote() }
        .onChange(of: model.preferences.resumePlayback) { _, _ in continueWatching.refresh() }
        .onChange(of: model.preferences.showContinueWatching) { _, _ in continueWatching.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .reelWatchMarksChanged)) { _ in continueWatching.refresh() }
    }

    private func content(icon: Bool, recentCount: Int, cards: Bool = true, sentence: Bool = true) -> some View {
        VStack(spacing: 22) {
            if icon {
                Image(systemName: "film.stack").hdrSymbol()
                    .font(.system(size: 64, weight: .thin))
                    .foregroundStyle(hdr.color(.welcomeArtwork, sdr: .white.opacity(0.9), opacity: 0.9))
                    .accessibilityHidden(true)
            }
            VStack(spacing: 6) {
                Text("Reel")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(hdr.color(.welcomeTitle))
                    .accessibilityAddTraits(.isHeader)
                if sentence {
                    Text("Drop a video here, or open one. MKV, AVI, WebM, MP4, MOV, TS and more.")
                        .font(.callout)
                        .foregroundStyle(.hdrWhite(0.78))
                        .multilineTextAlignment(.center)
                }
            }
            // One row in the widest form the window has room for; narrow windows get the same buttons without their pictures, the narrowest in two rows.
            ViewThatFits(in: .horizontal) {
                ForEach(WelcomeButtons.forms, id: \.self) { WelcomeButtons(form: $0) }
            }
            if cards { ContinueWatchingSection(model: model, store: continueWatching) }
            if recentCount > 0, !recents.existingURLs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.hdrWhite(0.78))
                        .padding(.leading, 6)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(recents.existingURLs.prefix(recentCount), id: \.self) { url in
                        Button { model.openFromStartScreen(url) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: MediaTypes.audio.contains(url.pathExtension.lowercased()) ? "waveform" : "play.rectangle").hdrSymbol()
                                    .foregroundStyle(.hdrSecondary)
                                    .frame(width: 18)
                                    .accessibilityHidden(true)
                                Text(url.lastPathComponent)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(url.deletingLastPathComponent().lastPathComponent)
                                    .foregroundStyle(.hdrTertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(url.lastPathComponent)
                        .accessibilityHint("Opens it from \(url.deletingLastPathComponent().lastPathComponent)")
                    }
                }
                .frame(maxWidth: 440)
                .padding(10)
                .reelGlass(cornerRadius: 14)
            }
        }
    }
}

/// The buttons of the start page. Four in a row do not fit into the smallest window with their words whole ("Open URL…" became a second "Open…"): there they are two by two.
struct WelcomeButtons: View {
    enum Form { case wide, compact, twoRows }
    /// The widest first; the page takes the first that fits.
    static let forms: [Form] = [.wide, .compact, .twoRows]
    let form: Form

    var body: some View {
        Group {
            switch form {
            case .wide: HStack(spacing: 12) { opening; places }
            case .compact: HStack(spacing: 8) { opening; places }
            case .twoRows: VStack(spacing: 8) { HStack(spacing: 8) { opening }; HStack(spacing: 8) { places } }
            }
        }
        .controlSize(form == .twoRows ? .regular : .large)
    }

    @ViewBuilder private var opening: some View {
        Button { WindowManager.shared.showOpenPanel() } label: { label("Open…", "folder") }
            .buttonStyle(.hdrGlassProminent)
        Button { WindowManager.shared.showOpenURLSheet() } label: { label("Open URL…", "link") }
            .buttonStyle(.hdrGlass)
    }

    @ViewBuilder private var places: some View {
        Button { LibraryWindow.show() } label: { label("Library", "books.vertical") }
            .buttonStyle(.hdrGlass)
        // Always there: for somebody who is not signed in, its window opens with the sign-in page. Neither the Keychain nor a server is asked before that.
        if PlexFeature.isShown {
            Button { PlexHouse.shared.show() } label: { label(PlexFeature.shortName, "play.rectangle.on.rectangle") }
                .buttonStyle(.hdrGlass)
        }
    }

    @ViewBuilder private func label(_ title: String, _ symbol: String) -> some View {
        switch form {
        case .wide: Label(title, systemImage: symbol).frame(minWidth: 120)
        case .compact: Text(title)
        case .twoRows: Text(title).frame(minWidth: 84)
        }
    }
}
