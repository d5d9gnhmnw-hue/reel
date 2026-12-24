import AppKit
import SwiftUI

/// File ▸ Open Other ▸ Podcast Feed…: subscriptions on the left, the episodes of the chosen feed on the right. One fixed size.
struct PodcastView: View {
    @Bindable var model: PodcastModel
    @State private var chosenEpisode: String?
    @FocusState private var addressFocused: Bool

    static let size = CGSize(width: 760, height: 520)
    static let listWidth: CGFloat = 230
    static let rowHeight: CGFloat = 56

    var body: some View {
        VStack(spacing: 0) {
            addBar
            HDRDivider()
            HStack(spacing: 0) {
                subscriptionList.frame(width: Self.listWidth)
                Rectangle().fill(.hdrWhite(0.12)).frame(width: 1)
                episodePane
            }
            HDRDivider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onAppear { addressFocused = model.subscriptions.isEmpty }
    }

    private var addBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "dot.radiowaves.left.and.right").hdrSymbol().foregroundStyle(.hdrSecondary).accessibilityHidden(true)
            TextField("Podcast feed address (https://…)", text: $model.newAddress)
                .hdrControl()
                .textFieldStyle(.plain)
                .focused($addressFocused)
                .onSubmit { model.subscribe() }
                .accessibilityLabel("Podcast feed address")
            Button("Subscribe") { model.subscribe() }
                .disabled(model.newAddress.trimmingCharacters(in: .whitespaces).isEmpty || model.isLoading)
                .frame(width: 96)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }

    private var subscriptionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.subscriptions) { subscription in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(subscription.title).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1)
                        Text(URL(string: subscription.shownAddress)?.host ?? subscription.shownAddress).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .background(model.selectedID == subscription.id ? AnyShapeStyle(.hdrWhite(0.12)) : AnyShapeStyle(Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { model.select(subscription.id) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(subscription.title)
                    .accessibilityAddTraits(model.selectedID == subscription.id ? .isSelected : [])
                    .accessibilityAction(named: "Show Episodes") { model.select(subscription.id) }
                }
                if model.subscriptions.isEmpty {
                    Text("No subscriptions yet. Paste a feed address above.")
                        .font(.callout).foregroundStyle(.hdrTertiary).padding(14)
                }
            }
        }
        .accessibilityLabel("Subscriptions")
    }

    private var episodePane: some View {
        Group {
            if let feed = model.feed {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(feed.episodes) { episode in episodeRow(episode) }
                    }
                }
                .accessibilityLabel("Episodes of \(feed.title)")
            } else if model.isLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Loading")
            } else {
                Text(model.message ?? (model.selected == nil ? "Choose a subscription, or subscribe to a feed." : ""))
                    .font(.callout).foregroundStyle(.hdrSecondary).multilineTextAlignment(.center).padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func episodeRow(_ episode: PodcastFeed.Episode) -> some View {
        let played = model.played(episode)
        let progress = model.progressText(episode)
        return HStack(spacing: 10) {
            Image(systemName: played ? "checkmark.circle.fill" : "circle").hdrSymbol()
                .font(.system(size: 13))
                .foregroundStyle(.hdrWhite(played ? 0.9 : 0.35))
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title).font(.system(size: 13)).foregroundStyle(.hdr(played ? Color.secondary : Color.primary)).lineLimit(1).truncationMode(.tail)
                Text(caption(episode, progress: progress)).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let d = episode.duration { Text(TimeFormatting.clock(d)).font(.system(size: 12, design: .rounded)).monospacedDigit().foregroundStyle(.hdrSecondary) }
        }
        .padding(.horizontal, 14)
        .frame(height: Self.rowHeight)
        .background(chosenEpisode == episode.id ? AnyShapeStyle(.hdrWhite(0.12)) : AnyShapeStyle(Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { chosenEpisode = episode.id }
        .onTapGesture(count: 2) { model.play(episode) }
        .contextMenu {
            Button("Play") { model.play(episode) }
            Button(played ? "Mark as Unplayed" : "Mark as Played") { model.setPlayed(!played, episode) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(episode.title), \(caption(episode, progress: progress))\(played ? ", played" : "")")
        .accessibilityAddTraits(chosenEpisode == episode.id ? .isSelected : [])
        .accessibilityAction(named: "Play") { model.play(episode) }
        .accessibilityAction(named: played ? "Mark as Unplayed" : "Mark as Played") { model.setPlayed(!played, episode) }
    }

    private func caption(_ episode: PodcastFeed.Episode, progress: String) -> String {
        [episode.date.map { $0.formatted(date: .abbreviated, time: .omitted) }, progress.isEmpty ? nil : progress, episode.summary.isEmpty ? nil : episode.summary]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(model.message ?? (model.feed?.countText ?? ""))
                .font(.footnote).foregroundStyle(.hdrSecondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button("Refresh") { model.refresh() }.disabled(model.selected == nil || model.isLoading).frame(width: 80)
            Button("Unsubscribe") { model.unsubscribe() }.disabled(model.selected == nil).frame(width: 100)
            Button("Play") { if let e = model.feed?.episodes.first(where: { $0.id == chosenEpisode }) { model.play(e) } }
                .disabled(model.feed?.episodes.contains { $0.id == chosenEpisode } != true).frame(width: 70)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }
}

/// Owns the one Podcasts window.
@MainActor
enum PodcastWindow {
    private static var window: NSWindow?
    private static var model: PodcastModel?

    static var current: NSWindow? { window }

    static func show(model injected: PodcastModel? = nil) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let podcasts = injected ?? PodcastModel()
        let hosting = NSHostingController(rootView: PodcastView(model: podcasts))
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: PodcastView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Podcasts"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(PodcastView.size)
        panel.contentMinSize = PodcastView.size
        panel.contentMaxSize = PodcastView.size
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil; model = nil }
        }
        window = panel
        model = podcasts
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
