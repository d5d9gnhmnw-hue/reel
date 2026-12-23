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
    var body: some View {
        ViewThatFits(in: .vertical) {
            content(icon: true, recentCount: 6)
            content(icon: false, recentCount: 4)
            content(icon: false, recentCount: 2)
            content(icon: false, recentCount: 0)
        }
        .padding(40)
        .foregroundStyle(.hdrWhite)
        .onAppear { continueWatching.refresh(); recents.verifyRemote() }
        .onDisappear { continueWatching.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in continueWatching.refresh(); recents.verifyRemote() }
        .onChange(of: model.preferences.resumePlayback) { _, _ in continueWatching.refresh() }
        .onChange(of: model.preferences.showContinueWatching) { _, _ in continueWatching.refresh() }
    }

    private func content(icon: Bool, recentCount: Int) -> some View {
        VStack(spacing: 22) {
            if icon {
                Image(systemName: "film.stack")
                    .font(.system(size: 64, weight: .thin))
                    .foregroundStyle(hdr.color(.welcomeArtwork, sdr: .white.opacity(0.9), opacity: 0.9))
                    .accessibilityHidden(true)
            }
            VStack(spacing: 6) {
                Text("Reel")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(hdr.color(.welcomeTitle))
                    .accessibilityAddTraits(.isHeader)
                Text("Drop a video here, or open one. MKV, AVI, WebM, MP4, MOV, TS and more.")
                    .font(.callout)
                    .foregroundStyle(.hdrWhite(0.78))
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button { WindowManager.shared.showOpenPanel() } label: {
                    Label("Open…", systemImage: "folder")
                        .frame(minWidth: 120)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                Button { WindowManager.shared.showOpenURLSheet() } label: {
                    Label("Open URL…", systemImage: "link")
                        .frame(minWidth: 120)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
            ContinueWatchingSection(model: model, store: continueWatching)
            if recentCount > 0, !recents.existingURLs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.hdrWhite(0.78))
                        .padding(.leading, 6)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(recents.existingURLs.prefix(recentCount), id: \.self) { url in
                        Button { model.open(url) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: MediaTypes.audio.contains(url.pathExtension.lowercased()) ? "waveform" : "play.rectangle")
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
                .frame(width: 440)
                .padding(10)
                .reelGlass(cornerRadius: 14)
            }
        }
    }
}
