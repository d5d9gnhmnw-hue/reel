import SwiftUI

/// In the player's window while a title opens: its wide picture, darkened, and after a second the spinner with what Reel waits for.
struct SourceOpening: View {
    let model: PlayerModel
    @State private var waits = false

    var body: some View {
        ZStack {
            if let picture = model.sourceCurtain {
                Color.clear.overlay { Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill).opacity(0.35) }.clipped()
            }
            if waits {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.large).tint(HDRForeground(.white))
                    Text(model.sourceAnswered ? "Opening the file…" : "Asking the server…").font(.callout).foregroundStyle(.hdrSecondary)
                }
            }
        }
        .allowsHitTesting(false)
        .task(id: model.url) {
            waits = false
            try? await Task.sleep(for: .seconds(1))
            waits = !Task.isCancelled
        }
    }
}

/// In place of the failure card for a title: what its source says, else what Reel can say. The same card, with one button at most.
struct SourceFailureCard: View {
    let card: SourceCard
    /// Texts the card may come to say: the room for the longest is taken from the start, so that the button does not move.
    var mayAlsoSay: [String] = []
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").hdrSymbol()
                .font(.system(size: 30))
                .foregroundStyle(.hdr(.yellow))
                .accessibilityHidden(true)
            Text(card.heading)
                .font(.headline)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            ZStack(alignment: .top) {
                ForEach(mayAlsoSay, id: \.self) { text($0).hidden() }
                text(card.text)
            }
            if let button = card.button {
                Button(button) { if let action = card.action { action() } else { retry() } }
                    .buttonStyle(.hdrGlass)
                    .padding(.top, 4)
            }
        }
        .foregroundStyle(.hdrPrimary)
        .frame(maxWidth: 392)
        .padding(24)
        .reelGlass(cornerRadius: Radius.card, tint: Color.black.opacity(SolidSurface.scrim))
        .padding(.bottom, 80)
        .accessibilityElement(children: .contain)
    }

    private func text(_ words: String) -> some View {
        Text(words)
            .font(.callout)
            .foregroundStyle(.hdrSecondary)
            .multilineTextAlignment(.center)
    }
}

extension PlayerModel {
    var sourceCurtain: CGImage? { url.flatMap { SourceItems.provider(for: $0)?.curtain($0) } }

    /// What the failure card says for a title; nil for a file or a web address.
    func sourceCard(for message: String) -> SourceCard? {
        guard let item = failedAddress, item.isSourceItem else { return nil }
        // While the server is asked whether it is back the card stands as it came; a no is said on the same card, with the same button.
        if let card = networkPlayback.waitingCard { return card }
        if let words = networkPlayback.serverSaidNo, words == message { return SourceCard(heading: Self.cannotPlay(item), text: words, button: "Try Again") }
        if let card = SourceItems.provider(for: item)?.card(item) { return card }
        // What the source said is meant for people, also behind "5 more tries did not work." (there it is cut after 120 characters); the wording below is for what FFmpeg says.
        if let words = networkPlayback.sourceWords, message == words || message.hasSuffix(words.prefix(120)) { return SourceCard(heading: Self.cannotPlay(item), text: words, button: "Try Again") }
        let plain = FailureWording.plain(for: message, fileExists: true, isRemote: true)
        // (Nobody typed an address.)
        let text = plain.hasPrefix("Reel could not reach the server") ? "Reel could not reach the server. Check that it is on, then try again." : plain
        return SourceCard(heading: Self.cannotPlay(item), text: text, button: "Try Again")
    }

    private static func cannotPlay(_ item: URL) -> String { "“\(item.shownName)” cannot be played right now" }
}
