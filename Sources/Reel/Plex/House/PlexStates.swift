import SwiftUI

/// A page with nothing to show: one sentence, one button.
struct PlexStatePage: View {
    let error: PlexError
    let words: String
    let button: String?
    /// Reel is at what the button asks for.
    let isBusy: Bool
    let act: () -> Void

    init(error: PlexError, act: @escaping () -> Void) { self.init(error: error, words: error.sentence, button: error.button, act: act) }

    /// Where the page knows more than the error: a name, another way on.
    init(error: PlexError, words: String, button: String?, isBusy: Bool = false, act: @escaping () -> Void) {
        self.error = error
        self.words = words
        self.button = button
        self.isBusy = isBusy
        self.act = act
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).hdrSymbol().font(.system(size: 40, weight: .light)).foregroundStyle(.hdrSecondary)
            Text(words).foregroundStyle(.hdrPrimary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let button { PlexButton(button, width: 220, action: act).disabled(isBusy) }
        }
        .frame(width: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) { PlexDetailLine().padding(.bottom, 24) }
    }

    private var symbol: String {
        switch error {
        case .noNetwork: "wifi.slash"
        case .notSignedIn, .signInExpired: "person.crop.circle.badge.questionmark"
        case .certificateRefused, .certificateIncomplete, .encryptionUnavailable: "lock.trianglebadge.exclamationmark"
        case .localNetworkDenied: "network.slash"
        case .starting: "hourglass"
        default: "server.rack"
        }
    }
}

/// The one notice over a page that stays: a capsule near the lower edge, with at most one button.
struct PlexNotice: View {
    let words: String
    let button: String?
    /// Reel is at what the button asks for: it cannot be clicked again meanwhile, and one sees that the click was heard.
    var isBusy = false
    let act: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text(words).font(.callout).foregroundStyle(.hdrWhite).lineLimit(2)
            // No glass on glass: the capsule is the notice's glass, its button an ordinary one.
            if let button {
                Button(action: act) { Text(button).frame(width: 96) }.hdrControl().disabled(isBusy)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, button == nil ? 18 : 8)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .fixedSize(horizontal: false, vertical: true)
        // Dark under the glass, as Reel's other pills: it lies on posters, and many of those are light. A little darker than those, for the words on the button (4.5 to 1, also while
        // another window is in front and the system makes the glass lighter).
        .background(Color.black.opacity(0.15), in: .rect(cornerRadius: 20))
        .reelGlass(cornerRadius: 20, tint: Color.black.opacity(SolidSurface.scrim))
        .frame(maxWidth: 640)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }
}
