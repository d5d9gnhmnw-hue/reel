import Foundation

/// The card in the player's window, only where it says more than Reel's own: another heading, or another button.
enum PlexCard {
    static func card(for error: PlexError, name: String, back: @escaping @MainActor @Sendable () -> Void,
                     signIn: @escaping @MainActor @Sendable () -> Void) -> SourceCard? {
        switch error {
        case .ended: SourceCard(heading: "The server ended this playback", text: error.sentence, button: error.button, action: back)
        case .notSignedIn, .signInExpired: SourceCard(heading: "Sign in to go on", text: error.sentence, button: error.button, action: signIn)
        // Shown once Reel has tried for a while and given up; the error's own words are for the time before that.
        case .starting: SourceCard(heading: "“\(name)” cannot be played right now", text: "Your server is still starting up. Try again in a few minutes.", button: "Try Again")
        case .gone: SourceCard(heading: "“\(name)” is not available right now", text: error.sentence, button: error.button)
        default: nil
        }
    }
}
