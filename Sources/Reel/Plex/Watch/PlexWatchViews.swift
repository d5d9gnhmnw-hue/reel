import AppKit
import SwiftUI

/// The one title you stopped last, on the whole width.
struct PlexStage: View {
    let desk: PlexDesk
    let one: PlexDetails
    let height: CGFloat
    let width: CGFloat
    let isFocused: Bool
    let isStale: Bool
    let play: () -> Void

    var body: some View {
        let pixels = Self.pixels(width)
        ZStack(alignment: .bottomLeading) {
            picture(pixels)
            LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.75), location: 0.7),
                                   .init(color: Color(nsColor: .windowBackgroundColor), location: 1)], startPoint: .top, endPoint: .bottom)
            if one.wide == nil { still }
            VStack(alignment: .leading, spacing: 8) {
                Text(one.episode?.showTitle ?? one.title.title).font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundStyle(.hdrWhite).lineLimit(1)
                Text(Self.facts(one)).font(.system(size: 13)).monospacedDigit().foregroundStyle(.hdrPrimary).lineLimit(1)
                HStack(spacing: 14) {
                    PlexPlayButton(word: one.title.place > 0 ? "Resume" : "Play", isFocused: isFocused, act: play).disabled(isStale)
                    PlexProgressBar(fraction: Self.fraction(one)).frame(width: 220).opacity(one.title.place > 0 ? 1 : 0)
                }
                .padding(.top, 4)
            }
            // Beside the still, not over it.
            .padding(.trailing, one.wide == nil ? stillSize.width + 28 : 0)
            .padding(.horizontal, 28)
            .padding(.bottom, 12)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    @ViewBuilder private func picture(_ pixels: Int) -> some View {
        if let wide = one.wide {
            PlexArt(pictures: desk.pictures, key: PlexPictureKey(server: desk.server.id, path: wide, size: .wide(pixels)), ground: one.title.ground)
                .backgroundExtensionEffect()
        } else {
            // No wide picture: the poster's color as ground, the still at the right.
            Rectangle().fill(PlexArt.ground(one.title.ground))
        }
    }

    /// Below the toolbar, whatever the height of the stage.
    private var stillSize: CGSize {
        let tall = max(100, height - 96)
        return one.episode == nil ? CGSize(width: tall * 2 / 3, height: tall) : CGSize(width: min(tall * 16 / 9, width * 0.34), height: min(tall, width * 0.34 * 9 / 16))
    }

    private var still: some View {
        PlexArt(pictures: desk.pictures, key: one.title.picture.map { PlexPictureKey(server: desk.server.id, path: $0, size: one.episode == nil ? .standard : .still) })
            .frame(width: stillSize.width, height: stillSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.trailing, 28)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// Few sizes, so that a resize asks for no new picture at every point.
    static func pixels(_ points: CGFloat) -> Int {
        let pixels = Int(points * (NSScreen.main?.backingScaleFactor ?? 2))
        return min(2560, max(1, (pixels + 639) / 640) * 640)
    }

    static func fraction(_ one: PlexDetails) -> Double { one.title.duration > 0 ? Double(one.title.place / one.title.duration) : 0 }

    static func facts(_ one: PlexDetails) -> String {
        var parts: [String] = []
        if let episode = one.episode { parts.append("\(PlexWords.number(episode)) · \(one.title.title)") }
        let place = Double(one.title.place), length = Double(one.title.duration)
        if place > 0 {
            parts.append("\(PlexWords.time(place)) watched")
            if length > place { parts.append("\(PlexWords.time(length - place)) left") }
        } else if one.episode != nil {
            parts.append("Next episode")
        } else if length > 0 {
            parts.append(PlexWords.time(length))
        }
        return parts.joined(separator: " · ")
    }
}

/// A card of what else is started: the moment where you stopped, if the server has a picture of it.
struct PlexStartedCard: View {
    static let width: CGFloat = 208
    static let height: CGFloat = 117

    let desk: PlexDesk
    let one: PlexDetails
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PlexArt(pictures: desk.pictures, key: Self.moment(one, server: desk.server.id) ?? Self.usual(one, server: desk.server.id),
                    fallback: Self.usual(one, server: desk.server.id), ground: one.title.ground)
                .frame(width: Self.width, height: Self.height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .bottom) { PlexProgressBar(fraction: PlexStage.fraction(one)).padding(8).opacity(one.title.place > 0 ? 1 : 0) }
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? AnyShapeStyle(.hdr(.accentColor)) : AnyShapeStyle(.hdrWhite(0.12)), lineWidth: isSelected ? 3 : 1))
                .padding(.bottom, 2)
            Text(one.episode?.showTitle ?? one.title.title).font(.system(size: 12, weight: .medium)).foregroundStyle(.hdrPrimary).lineLimit(1)
            Text(Self.line(one)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.hdrSecondary).lineLimit(1)
        }
        .frame(width: Self.width, alignment: .leading)
        .contentShape(Rectangle())
    }

    static func line(_ one: PlexDetails) -> String {
        let left = Double(one.title.duration - one.title.place)
        if let episode = one.episode {
            return one.title.place > 0 ? "\(PlexWords.number(episode)) · \(PlexWords.time(left)) left" : "Next: \(PlexWords.number(episode))"
        }
        return one.title.place > 0 ? "\(PlexWords.time(left)) left" : PlexWords.time(Double(one.title.duration))
    }

    /// The server's preview picture for the time where one stopped (api.md 4.7); nil where the list did not say which file.
    static func moment(_ one: PlexDetails, server: PlexServerKey) -> PlexPictureKey? {
        guard one.title.place > 0, let part = one.versions.first?.parts.first, part.id > 0 else { return nil }
        let place = Double(one.title.place)
        guard part.duration <= 0 || place < part.duration else { return nil }
        return PlexPictureKey(server: server, path: "/library/parts/\(part.id)/indexes/sd/\(Int(place * 1000))", size: .still)
    }

    /// The episode's picture, or the film's wide one.
    static func usual(_ one: PlexDetails, server: PlexServerKey) -> PlexPictureKey? {
        (one.episode != nil ? one.title.picture ?? one.wide : one.wide ?? one.title.picture).map { PlexPictureKey(server: server, path: $0, size: .still) }
    }
}

/// A poster of what is new.
struct PlexNewPoster: View {
    static let width: CGFloat = 132

    let desk: PlexDesk
    let title: PlexTitle
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PlexArt(pictures: desk.pictures, key: title.picture.map { PlexPictureKey(server: desk.server.id, path: $0, size: .small) }, ground: title.ground)
                .frame(width: Self.width, height: Self.width * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSelected ? AnyShapeStyle(.hdr(.accentColor)) : AnyShapeStyle(.hdrWhite(0.12)), lineWidth: isSelected ? 3 : 1))
                .padding(.bottom, 2)
            Text(title.title).font(.system(size: 12)).foregroundStyle(isSelected ? AnyShapeStyle(.hdrPrimary) : AnyShapeStyle(PlexPosterWords(line: .title))).lineLimit(1)
            Text(Self.line(title)).font(.system(size: 11)).monospacedDigit().foregroundStyle(PlexPosterWords(line: .under)).lineLimit(1)
        }
        .frame(width: Self.width, alignment: .leading)
        .contentShape(Rectangle())
    }

    static func line(_ title: PlexTitle) -> String {
        if title.kind == .show, case .partly(let left) = title.watched, left > 0 { return "\(PlexWords.count(left, "episode")) left" }
        let year = title.year > 0 ? String(title.year) : title.kind == .show ? "Show" : ""
        return title.watched == .yes ? [year, "Watched"].filter { !$0.isEmpty }.joined(separator: " · ") : year
    }
}
