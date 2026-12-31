import SwiftUI

/// The picture a sound-only file gets in a player window: big album art, title, artist, album, details, the format line, and
/// (View ▸ Show Lyrics) the lyrics beside them. The background is one blurred 24-pixel copy of the art: drawn once, never animated.
/// Nothing in here moves by itself, so a playing track costs the window nothing beyond the control bar's own clock.
struct MusicNowPlayingView: View {
    let model: PlayerModel
    @Environment(\.reelA11y) private var a11y

    /// Room the control bar takes at the bottom (it fades away; the layout does not move when it does).
    private static let bottomReserve: CGFloat = ControlBarLayout.reservedHeight

    private enum Arrangement { case wide, tall, mini }

    private func arrangement(for size: CGSize) -> Arrangement {
        if size.height < 250 || size.width < 330 { return .mini }
        return size.width >= size.height * 1.3 ? .wide : .tall
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let kind = arrangement(for: size)
            let usable = max(60, size.height - Self.bottomReserve)
            // Every page starts at the top of the usable area; the room for the control bar stays at the bottom.
            ZStack(alignment: .top) {
                MusicBackdrop(backdrop: model.music.backdrop, solid: a11y.solidSurfaces)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                switch kind {
                case .wide:
                    let side = min(usable - 48, size.width * 0.44)
                    HStack(alignment: .center, spacing: 32) {
                        MusicArtView(art: model.music.art?.image, side: side)
                        MusicTextColumn(model: model, alignment: .leading, showsLyricsPage: true)
                            .frame(maxWidth: .infinity, maxHeight: usable - 24, alignment: .leading)
                    }
                    .padding(.horizontal, 40)
                    .frame(width: size.width, height: usable)
                case .tall:
                    let lyricsOpen = model.music.showsLyrics && model.music.hasLyrics
                    let side = min(size.width - 80, usable * (lyricsOpen ? 0.30 : 0.52))
                    VStack(spacing: 18) {
                        MusicArtView(art: model.music.art?.image, side: max(80, side))
                        MusicTextColumn(model: model, alignment: .center, showsLyricsPage: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 28)
                    .frame(width: size.width, height: usable)
                case .mini:
                    let side = max(48, min(usable - 28, 150))
                    HStack(spacing: 16) {
                        MusicArtView(art: model.music.art?.image, side: side, corner: 8)
                        MusicTextColumn(model: model, alignment: .leading, showsLyricsPage: false, compact: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 20)
                    // (In a very low window the column is taller than the room: it starts at the top, the title whole.)
                    .frame(width: size.width)
                    .frame(minHeight: usable)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Now Playing")
    }
}

/// The calm background: the art squashed to 24 × 24, blurred, and darkened. Plain dark when there is no art, or when Reduce
/// Transparency / Increase Contrast ask for solid surfaces.
private struct MusicBackdrop: View {
    let backdrop: ArtBackdrop?
    let solid: Bool

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.09)   // HDR-exempt: window background behind the art
            if let backdrop, !solid {
                Image(decorative: backdrop.small, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .blur(radius: 48, opaque: true)
                    .saturation(1.15)
                    .overlay(Color.black.opacity(0.46))   // HDR-exempt: scrim that keeps the text readable on any art
                    .scaleEffect(1.25)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct MusicArtView: View {
    let art: CGImage?
    let side: CGFloat
    var corner: CGFloat = 14

    var body: some View {
        Group {
            if let art {
                Image(decorative: art, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .accessibilityLabel("Album art")
            } else {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(.hdrWhite(0.07))
                    .overlay {
                        Image(systemName: "music.note").hdrSymbol()
                            .font(.system(size: side * 0.34, weight: .thin))
                            .foregroundStyle(.hdrWhite(0.5))
                    }
                    .accessibilityLabel("No album art")
            }
        }
        .frame(width: side, height: side)
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)   // HDR-exempt: shadow
    }
}

/// Tags, format line and lyrics. Reads the playing time only where it must (the lyrics page and a CUE sheet's track names), so a
/// plain track does not redraw with the clock.
private struct MusicTextColumn: View {
    let model: PlayerModel
    let alignment: HorizontalAlignment
    let showsLyricsPage: Bool
    var compact = false

    private var textAlignment: TextAlignment { alignment == .center ? .center : .leading }
    private var frameAlignment: Alignment { alignment == .center ? .center : .leading }

    var body: some View {
        let lyricsOpen = showsLyricsPage && model.music.showsLyrics && model.music.hasLyrics
        VStack(alignment: alignment, spacing: 6) {
            if model.music.cue != nil {
                CueTrackText(model: model, alignment: alignment, compact: compact)
            } else {
                MusicTitleBlock(title: model.musicTitle, artist: model.musicArtist, album: model.musicAlbum, detail: model.musicDetail,
                                alignment: alignment, compact: compact)
            }
            if let format = model.musicFormatLine {
                Text(format)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.hdrWhite(0.55))
                    .lineLimit(1)
                    .padding(.top, 4)
                    .accessibilityLabel("Format, \(format)")
            }
            if lyricsOpen, let lyrics = model.music.lyrics {
                LyricsPage(model: model, lyrics: lyrics)
                    .padding(.top, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .multilineTextAlignment(textAlignment)
    }
}

private struct MusicTitleBlock: View {
    let title: String
    let artist: String?
    let album: String?
    let detail: String?
    let alignment: HorizontalAlignment
    let compact: Bool

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            Text(title)
                .font(.system(size: compact ? 17 : 28, weight: .semibold))
                .foregroundStyle(.hdrWhite)
                .lineLimit(compact ? 2 : 3)
            if let artist {
                Text(artist)
                    .font(.system(size: compact ? 13 : 19, weight: .regular))
                    .foregroundStyle(.hdrWhite(0.85))
                    .lineLimit(2)
            }
            if let album {
                Text(album)
                    .font(.system(size: compact ? 12 : 15, weight: .regular))
                    .foregroundStyle(.hdrWhite(0.62))
                    .lineLimit(2)
            }
            if let detail, !compact {
                Text(detail)
                    .font(.system(size: 12, weight: .regular).monospacedDigit())
                    .foregroundStyle(.hdrWhite(0.5))
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A CUE sheet's track names follow the playing time (the file is one long track list).
private struct CueTrackText: View {
    let model: PlayerModel
    let alignment: HorizontalAlignment
    let compact: Bool

    var body: some View {
        MusicTitleBlock(title: model.musicTitle, artist: model.musicArtist, album: model.musicAlbum, detail: model.musicDetail, alignment: alignment, compact: compact)
    }
}

/// Synced lyrics: one line each, the current one in full white and the rest dimmed (color marks the line, the type does not change),
/// following the music; a click on a line goes there. Plain lyrics are a page to scroll.
private struct LyricsPage: View {
    let model: PlayerModel
    let lyrics: Lyrics
    @Environment(\.reelA11y) private var a11y

    var body: some View {
        if lyrics.isSynced {
            SyncedLyrics(model: model, lyrics: lyrics, reduceMotion: a11y.reduceMotion)
        } else {
            ScrollView {
                Text(lyrics.plain)
                    .font(.system(size: 16))
                    .foregroundStyle(.hdrWhite(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .accessibilityLabel("Lyrics")
        }
    }
}

private struct SyncedLyrics: View {
    let model: PlayerModel
    let lyrics: Lyrics
    let reduceMotion: Bool

    var body: some View {
        let current = model.lyricLine
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { index, line in
                        if !line.text.isEmpty {
                            Text(line.text)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(index == current ? .hdrWhite : .hdrWhite(0.38))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture { model.seek(to: line.time) }
                                .id(index)
                                .accessibilityLabel(line.text)
                                .accessibilityAddTraits(index == current ? [.isButton, .isSelected] : .isButton)
                        }
                    }
                }
                .padding(.vertical, 40)
            }
            .scrollIndicators(.hidden)
            .onChange(of: current) { _, new in
                guard let new else { return }
                if reduceMotion { proxy.scrollTo(new, anchor: .center) } else { withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(new, anchor: .center) } }
            }
        }
        .accessibilityLabel("Lyrics")
    }
}
