import Foundation

/// Whether anything of Plex can be seen: a line in Info.plist, off in every Reel before 2.0. Off, no menu, button, pane or window of it exists.
enum PlexFeature {
    /// What a person reads. The feature never carries the name of the service it speaks to; no view types any of these words itself.
    static let name = "Xelp Streaming"
    static let shortName = "Xelp"
    /// Somebody else's service: only on the sign-in page, in the line that says what is needed, in the privacy text and in "Reel is independent".
    static let service = "Plex"

    static let infoKey = "ReelShowsPlex"
    private static let shipped = Bundle.main.object(forInfoDictionaryKey: infoKey) as? Bool ?? false

    #if DEBUG
    /// Tests and the debug commands.
    nonisolated(unsafe) static var forced: Bool? = ProcessInfo.processInfo.environment["REEL_SHOWS_XELP"] == "1" ? true : nil
    static var isShown: Bool { forced ?? shipped }
    #else
    static var isShown: Bool { shipped }
    #endif
}

/// A trial copy stands beside the installed Reel and must not touch anything of it: Keychain, folders, activities, the hand-over between two launches.
/// Those names depend on the identifier in a trial, and only there: the real app keeps the ones it has always had.
enum TrialCopy {
    static let identifier = "local.reel.app.trial"
    static let isRunning = Bundle.main.bundleIdentifier == identifier

    /// `usual` in Reel; in a trial copy a name of its own.
    static func name(_ usual: String, trial: Bool = isRunning) -> String { trial ? usual + "-Trial" : usual }
    /// The same for names written with dots ("local.reel.app.playing").
    static func identifier(_ usual: String, trial: Bool = isRunning) -> String { trial ? usual + ".trial" : usual }
}
