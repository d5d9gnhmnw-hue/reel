import AppKit
import ImageIO
import SwiftUI

/// File ▸ Open Other ▸ Browse Network…: media servers, other servers on this network, and shares mounted in Finder, in the language
/// of the playlist panel. One fixed size; going into a folder changes the list, never the window.
struct NetworkBrowserView: View {
    @Bindable var model: NetworkBrowserModel
    @State private var selection: String?
    @Environment(\.reelA11y) private var a11y

    static let size = CGSize(width: 620, height: 520)
    static let rowHeight: CGFloat = 48
    static let headerHeight: CGFloat = 48
    static let footerHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            header
            HDRDivider()
            if !model.explained { introduction } else { content }
            HDRDivider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onAppear { model.start() }
        .onExitCommand { model.back() }
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(spacing: 10) {
            Button { model.back() } label: { Image(systemName: "chevron.left").hdrSymbol().frame(width: 24, height: 24) }
                .buttonStyle(.plain)
                .foregroundStyle(.hdrWhite(model.isTop ? 0.25 : 0.9))
                .disabled(model.isTop)
                .accessibilityLabel("Back")
                .help(model.isTop ? "Already at the top" : "Back")
            Text(model.title)
                .font(.headline)
                .foregroundStyle(.hdrPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if model.isSearching || model.isLoading { ProgressView().controlSize(.small).accessibilityLabel(model.isSearching ? "Searching" : "Loading") }
            Button(model.isTop ? "Search Again" : "Reload") { model.reload() }
                .disabled(!model.explained || model.isSearching || model.isLoading)
                .frame(width: 104)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.headerHeight)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(footerText)
                .font(.footnote)
                .foregroundStyle(.hdrSecondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Play Folder") { model.playFolder(startingAt: selectedRow) }
                .disabled(model.playableRows.isEmpty)
                .frame(width: 104)
                .help(model.playableRows.isEmpty ? "Open a folder with videos or music first" : "Play every video and song in this folder, in order")
            Button("Play") { if let row = selectedRow { model.play(row) } }
                .disabled(selectedRow?.kind != .playable)
                .frame(width: 70)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.footerHeight)
    }

    private var footerText: String {
        if let message = model.message { return message }
        if !model.explained { return "Nothing is searched until you agree." }
        if model.isTop { return "\(model.servers.count) media server\(model.servers.count == 1 ? "" : "s") · \(model.services.count) other · \(model.volumes.count) mounted" }
        return "\(model.rows.count) item\(model.rows.count == 1 ? "" : "s")"
    }

    private var selectedRow: NetworkBrowserModel.Row? { model.rows.first { $0.id == selection } }

    // MARK: First use

    private var introduction: some View {
        VStack(spacing: 14) {
            Image(systemName: "network").hdrSymbol().font(.system(size: 38)).foregroundStyle(.hdrWhite(0.8)).accessibilityHidden(true)
            Text("Look for media on this network")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrPrimary)
            Text("Reel will send one standard search (UPnP/DLNA) to the devices on your local network and listen for Bonjour announcements of file servers and cameras. macOS will ask once for permission to use the local network. Nothing is searched in the background, and the search stops when you close this window. No account or internet service is used.")
                .font(.callout)
                .foregroundStyle(.hdrSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button("Search This Network") { model.explained = true; model.start() }
                .keyboardShortcut(.defaultAction)
                .frame(width: 180)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Lists

    @ViewBuilder
    private var content: some View {
        if model.isTop { topList } else { folderList }
    }

    private var topList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                sectionTitle("Media Servers")
                if model.servers.isEmpty { empty(model.isSearching ? "Searching…" : "None found") }
                ForEach(model.servers) { device in
                    line(symbol: "server.rack", title: device.name, caption: [device.manufacturer, device.model].compactMap { $0 }.joined(separator: " · "), chevron: true)
                        .onTapGesture(count: 2) { model.enter(device: device) }
                        .accessibilityAction(named: "Open") { model.enter(device: device) }
                }
                sectionTitle("Servers on This Network")
                if model.services.isEmpty { empty(model.isSearching ? "Listening…" : "None announced") }
                ForEach(model.services) { service in
                    HStack {
                        line(symbol: service.kind.symbol, title: service.name, caption: service.kind.label, chevron: false)
                        Button(service.kind.playsDirectly ? "Play" : "Connect") { model.connect(service) }
                            .frame(width: 80)
                            .padding(.trailing, 14)
                            .help(service.kind.playsDirectly ? "Play this stream server" : "Mount this share in Finder; it then shows under Mounted Volumes")
                    }
                }
                sectionTitle("Mounted Volumes")
                if model.volumes.isEmpty { empty(model.hasListedVolumes ? "No network shares are mounted in Finder" : "Looking…") }
                ForEach(model.volumes) { volume in
                    line(symbol: "externaldrive.connected.to.line.below", title: volume.name, caption: volume.url.path, chevron: true)
                        .onTapGesture(count: 2) { model.enter(volume: volume) }
                        .accessibilityAction(named: "Open") { model.enter(volume: volume) }
                }
            }
            .padding(.bottom, 8)
        }
        .accessibilityLabel("Network")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var folderList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.rows) { row in
                    HStack(spacing: 10) {
                        icon(for: row)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1).truncationMode(.middle)
                            Text(row.caption).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let d = row.duration { Text(TimeFormatting.clock(d)).font(.system(size: 12, design: .rounded)).monospacedDigit().foregroundStyle(.hdrSecondary) }
                        if row.kind == .folder { Image(systemName: "chevron.right").hdrSymbol().font(.system(size: 11, weight: .semibold)).foregroundStyle(.hdrTertiary).accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: Self.rowHeight)
                    .background(selection == row.id ? AnyShapeStyle(.hdrWhite(0.12)) : AnyShapeStyle(Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { selection = row.id }
                    .onTapGesture(count: 2) { if row.kind == .folder { model.enter(row: row); selection = nil } else { model.play(row) } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(row.title), \(row.caption)\(row.duration.map { ", " + TimeFormatting.clock($0) } ?? "")")
                    .accessibilityAddTraits(selection == row.id ? .isSelected : [])
                    .accessibilityAction(named: row.kind == .folder ? "Open" : "Play") { if row.kind == .folder { model.enter(row: row) } else { model.play(row) } }
                }
                if model.rows.isEmpty, let message = model.message, !model.isLoading {
                    empty(message)
                }
            }
        }
        .accessibilityLabel(model.title)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func icon(for row: NetworkBrowserModel.Row) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.hdrWhite(0.08))
            if let art = row.artwork { RemoteArtwork(url: art) } else { Image(systemName: row.symbol).hdrSymbol().font(.system(size: 15)).foregroundStyle(.hdrWhite(0.75)) }
        }
        .frame(width: 64, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .accessibilityHidden(true)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .foregroundStyle(.hdrPrimary)
            .frame(height: 34, alignment: .bottom)
            .padding(.horizontal, 14)
            .accessibilityAddTraits(.isHeader)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.hdrTertiary).padding(.horizontal, 14).frame(height: 30, alignment: .leading)
    }

    private func line(symbol: String, title: String, caption: String, chevron: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).hdrSymbol().font(.system(size: 15)).foregroundStyle(.hdrWhite(0.8)).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1)
                Text(caption).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if chevron { Image(systemName: "chevron.right").hdrSymbol().font(.system(size: 11, weight: .semibold)).foregroundStyle(.hdrTertiary).accessibilityHidden(true) }
        }
        .padding(.horizontal, 14)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A server's picture, loaded only from the server it belongs to (the browser checks the host), at most 512 KB, 5 s.
struct RemoteArtwork: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFill() } else { Color.clear }
        }
        .task(id: url) { image = await ArtworkLoader.shared.image(for: url) }
    }
}

/// Pictures from devices on the network, for the rows of Browse Network. A device can send a small file that describes an enormous picture, so the
/// dimensions are read first and only a thumbnail is ever unpacked: away from the main thread, one at a time.
@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSURL, NSImage>()
    /// More pixels than any cover has. A picture that claims more is not unpacked at all.
    nonisolated static let maxPixels = 16_000_000
    /// The longest side kept, in pixels: a row shows 64 by 36 points.
    nonisolated static let thumbnailSide = 256
    private nonisolated static let decoding = DispatchQueue(label: "reel.network.artwork", qos: .utility)

    init() { cache.countLimit = 400 }

    func image(for url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let data = try? await StreamResolver.fetch(url, maxBytes: 524_288, timeout: 5) else { return nil }
        let decoded: CGImage? = await withCheckedContinuation { done in Self.decoding.async { done.resume(returning: Self.decode(data)) } }
        guard let decoded else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }   // the same picture, asked for by two rows at once
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    /// The picture as a thumbnail of at most `thumbnailSide` pixels; nil for anything that is not a picture or claims more than `maxPixels`.
    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maxPixels, height <= maxPixels, width * height <= maxPixels else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: thumbnailSide, kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Owns the one Network window.
@MainActor
enum NetworkBrowserWindow {
    private static var window: NSWindow?
    private static var model: NetworkBrowserModel?

    static var current: NSWindow? { window }
    static var currentModel: NetworkBrowserModel? { model }

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let browser = NetworkBrowserModel()
        let hosting = NSHostingController(rootView: NetworkBrowserView(model: browser))
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: NetworkBrowserView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Network"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(NetworkBrowserView.size)
        panel.contentMinSize = NetworkBrowserView.size
        panel.contentMaxSize = NetworkBrowserView.size
        panel.center()
        // The center keeps the block until it is removed, so the block holds no model of its own and the close removes it.
        let tokens = ObserverTokens()
        tokens.add(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { model?.stop(); window = nil; model = nil; tokens.removeAll() }
        })
        window = panel
        model = browser
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    static func close() { window?.close() }
}
