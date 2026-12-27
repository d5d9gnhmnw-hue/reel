import AppKit
import Observation
import SwiftUI

/// What the look shows: the wide picture, and on its darkened lower part what the film is.
struct PlexLook: View {
    let model: PlexFilmModel
    /// The server sleeps: nothing can be played.
    let isStale: () -> Bool
    let play: () -> Void
    static let posterRoom: CGFloat = 270

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            content
                .id(model.id)
                .transition(.opacity)
        }
        .animation(model.isHeld ? nil : .easeInOut(duration: 0.12), value: model.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.hdrWhite(0.12), lineWidth: 1) }
    }

    private var content: some View {
        let title = model.title
        let isEpisode = title?.kind == .episode
        return ZStack(alignment: .bottomLeading) {
            PlexWidePicture(model: model)
            LinearGradient(stops: [.init(color: .black.opacity(0), location: 0.15), .init(color: .black.opacity(0.65), location: 0.55), .init(color: .black.opacity(0.92), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            // Without a wide picture the poster stands beside the words, as bright as it is.
            if model.wide == nil, let poster = model.poster {
                Image(decorative: poster, scale: 1).resizable().scaledToFit()   // HDR-exempt: the picture is content, shown as it is
                    .clipShape(.rect(cornerRadius: 8))
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(title?.title ?? " ")
                    .font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundStyle(.hdrWhite).lineLimit(2)
                Text(facts).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1)
                Text(summary).font(.system(size: 13)).foregroundStyle(.hdrSecondary)
                    .lineLimit(isEpisode ? 9 : 3, reservesSpace: true)
                    .frame(maxWidth: 620, alignment: .leading)
                HStack(spacing: 12) {
                    Button(action: play) { PlexPlayWords(resumes: model.canResume) }
                        .buttonStyle(.hdrGlassProminent)
                        .controlSize(.large)
                        .disabled(!model.mayStart(isStale: isStale()))
                    Text(PlexFilmWords.timeLeft(place: model.place, of: model.duration)).font(.system(size: 13)).monospacedDigit().foregroundStyle(.hdrSecondary)
                }
                .padding(.top, 6)
            }
            .padding(28)
            .padding(.trailing, model.wide == nil && model.poster != nil ? PlexLook.posterRoom : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var facts: String {
        guard let title = model.title else { return " " }
        let quality = model.version.map { [PlexFilmWords.resolution(width: $0.width, height: $0.height), PlexFilmWords.range($0.range)].filter { !$0.isEmpty }.joined(separator: " ") } ?? ""
        return [PlexFilmWords.facts(title, model.details), quality].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var summary: String {
        if let details = model.details { return details.summary.isEmpty ? PlexFilmWords.noSummary : details.summary }
        return model.error?.sentence ?? " "
    }
}

/// The symbol and the word of the one prominent button.
struct PlexPlayWords: View {
    let resumes: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "play.fill").hdrSymbol()
            Text(resumes ? "Resume" : "Play")
        }
        .frame(width: 108)
    }
}

/// The wide picture in the room it is given; without one, the title's own color.
struct PlexWidePicture: View {
    let model: PlexFilmModel
    var body: some View {
        Color.clear.overlay {
            if let wide = model.wide {
                Image(decorative: wide, scale: 1).resizable().scaledToFill()   // HDR-exempt: the picture is content, shown as it is
            } else {
                ground
            }
        }
        .clipped()
    }

    private var ground: some View {
        let color = model.title?.ground ?? 0
        func part(_ shift: UInt32) -> Double { color == 0 ? 0.16 : Double(color >> shift & 0xFF) / 255 * 0.55 }
        return LinearGradient(colors: [Color(red: part(16), green: part(8), blue: part(0)), Color(red: part(16) * 0.35, green: part(8) * 0.35, blue: part(0) * 0.35)],   // HDR-exempt: stands in for a picture
                              startPoint: .top, endPoint: .bottom)
    }
}
