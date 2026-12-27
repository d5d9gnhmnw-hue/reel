import AppKit
import SwiftUI

/// One playlist entry. Every part has a fixed size, so nothing moves when the playing file or the selection changes:
/// indicator column, thumbnail, title and caption, duration column.
struct PlaylistRow: View {
    let url: URL
    let isCurrent: Bool
    let isPlaying: Bool
    let isSelected: Bool
    /// Seconds the player reports for the current file (the probe may not have run for it).
    var liveDuration: Double?
    private var metadata = PlaylistMetadata.shared
    /// Read in the body, so only this row draws again when its own file's facts change.
    private var facts: PlaylistMetadata.Facts { metadata.facts(for: url) }
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr

    static let height: CGFloat = 48
    static let thumbnailSize = CGSize(width: 64, height: 36)
    static let indicatorWidth: CGFloat = 16
    static let durationWidth: CGFloat = 54

    init(url: URL, isCurrent: Bool, isPlaying: Bool, isSelected: Bool, liveDuration: Double? = nil) {
        self.url = url
        self.isCurrent = isCurrent
        self.isPlaying = isPlaying
        self.isSelected = isSelected
        self.liveDuration = liveDuration
    }

    private var duration: Double? { (isCurrent ? liveDuration : nil) ?? facts.duration }
    private var resume: Double? {
        guard Preferences.shared.resumePlayback, !(duration.map { ContinueWatching.isSong(url, length: $0) } ?? false) else { return nil }
        return Preferences.shared.savedPosition(for: url)
    }
    private var title: String { facts.title }
    private var isMissing: Bool { facts.isMissing }

    /// Accent color marks the playing row; on a selected row the highlight is the accent, so the mark turns white there.
    private func markColor(_ element: HDRElement) -> Color { isSelected ? hdr.white() : hdr.color(element) }

    static var nowPlayingColor: Color { AccentOnDark.color }

    var body: some View {
        ListDiagnostics.rowBodies += 1
        _ = metadata.epoch
        return HStack(spacing: 8) {
            Image(systemName: isPlaying ? "speaker.wave.2.fill" : "pause.fill").hdrSymbol()
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(markColor(.nowPlayingMarker))
                .opacity(isCurrent ? 1 : 0)
                .frame(width: Self.indicatorWidth)
                .accessibilityHidden(true)
            thumbnail
                .overlay(alignment: .topTrailing) {
                    // Differentiate Without Color: a selected row also carries a check mark, not only the highlight.
                    if isSelected, a11y.differentiateWithoutColor {
                        Image(systemName: "checkmark.circle.fill").hdrSymbol()
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.hdrWhite, Color.black)
                            .padding(2)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(markColor(.nowPlayingTitle)) : AnyShapeStyle(.hdr(.primary)))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(.hdr(isSelected ? Color.white.opacity(0.8) : Color.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(duration.map { TimeFormatting.clock($0) } ?? "")
                .font(.system(size: 12, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.hdr(isSelected ? Color.white.opacity(0.8) : Color.secondary))
                .frame(width: Self.durationWidth, alignment: .trailing)
        }
        .frame(height: Self.height)
        .opacity(isMissing ? 0.55 : 1)
        .contentShape(Rectangle())
        // The row keeps its place when the list changes under it, so it follows the file it shows.
        .onAppear { metadata.request(url) }
        .onChange(of: url) { old, new in metadata.cancel(old); metadata.request(new) }
        .onDisappear { metadata.cancel(url) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Press Return to play")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var thumbnail: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: Radius.thumbnail, style: .continuous).fill(Color.white.opacity(0.1))   // HDR-exempt: the empty thumbnail tile is a background
            if facts.thumbnailVersion >= 0, let image = metadata.thumbnail(for: url) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.thumbnailSize.width, height: Self.thumbnailSize.height)
                    .clipped()
            } else {
                Image(systemName: placeholderSymbol).hdrSymbol()
                    .font(.system(size: 14))
                    .foregroundStyle(.hdrSecondary)
                    .frame(width: Self.thumbnailSize.width, height: Self.thumbnailSize.height)
            }
            if let fraction = resumeFraction {
                Rectangle().fill(.hdr(.accentColor))
                    .frame(width: Self.thumbnailSize.width * fraction, height: 3)
            }
        }
        .frame(width: Self.thumbnailSize.width, height: Self.thumbnailSize.height)
        .clipShape(RoundedRectangle(cornerRadius: Radius.thumbnail, style: .continuous))
    }

    private var placeholderSymbol: String {
        if url.isSourceItem { return "film" }
        if !url.isFileURL { return "globe" }
        if facts.isAudioOnly || MediaTypes.audio.contains(url.pathExtension.lowercased()) { return "music.note" }
        return "film"
    }

    private var resumeFraction: Double? {
        guard let resume, let duration, duration > 0 else { return nil }
        return min(1, max(0.03, resume / duration))
    }

    private var caption: String {
        if isMissing { return "Missing: \(url.shownName)" }
        if let resume { return "Resume at \(TimeFormatting.clock(resume))" }
        return Self.place(of: url)
    }

    private var accessibilityText: String {
        var parts = [title]
        if isMissing { parts.append("file is missing") }
        if let duration { parts.append(TimeFormatting.spoken(duration)) }
        if isCurrent { parts.append(isPlaying ? "now playing" : "paused") }
        if let resume { parts.append("resumes at \(TimeFormatting.spoken(resume))") }
        return parts.joined(separator: ", ")
    }

    // MARK: Text helpers (also used by the tests)

    static func title(for url: URL) -> String { PlaylistText.title(for: url) }

    /// The folder a local file sits in, or the host of a stream.
    static func place(of url: URL) -> String { PlaylistText.place(of: url) }
}

/// The words of a playlist row, free of the main thread (the search works them out for every row in the background).
enum PlaylistText {
    nonisolated static func title(for url: URL) -> String {
        if url.isSourceItem { return url.shownName }
        if let disc = OpticalTitles.shared.title(for: url) { return disc }
        let name = url.deletingPathExtension().lastPathComponent
        if !name.isEmpty, name != "/" { return name }
        return url.host ?? url.absoluteString
    }

    nonisolated static func place(of url: URL) -> String {
        if url.isFileURL { return url.deletingLastPathComponent().lastPathComponent }
        return url.isSourceItem ? PlexFeature.shortName : url.host ?? ""
    }
}
