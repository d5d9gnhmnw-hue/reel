import Foundation
import Observation

/// Music options, kept in the same defaults as every other setting (and in memory under test) but in their own object, so
/// the shared Preferences file stays untouched. Zero cost when off: nothing here runs unless a music file is playing.
@MainActor
@Observable
final class MusicPreferences {
    static let shared = MusicPreferences(defaults: StateIsolation.defaults)

    /// Longest crossfade offered, in seconds.
    static let maxCrossfade = 12.0
    /// The steps the Playback menu lists (0 = off).
    static let crossfadeSteps: [Double] = [0, 2, 4, 6, 8, 12]

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        gapless = defaults.object(forKey: "music.gapless") as? Bool ?? true
        crossfade = Preferences.number(defaults.object(forKey: "music.crossfade"), default: 0, in: 0...Self.maxCrossfade)
        showsLyrics = defaults.object(forKey: "music.showsLyrics") as? Bool ?? true
        shuffleByAlbum = defaults.bool(forKey: "music.shuffleByAlbum")
        remembersBookSpeed = defaults.object(forKey: "music.bookSpeed") as? Bool ?? true
        replayGainMode = (defaults.string(forKey: "music.replayGainMode")).flatMap(ReplayGainInfo.Mode.init(rawValue:)) ?? .track
    }

    /// Next track starts the instant the last one ends (sample-accurate when both are decoded by Reel's own player).
    var gapless: Bool { didSet { defaults.set(gapless, forKey: "music.gapless") } }
    /// Seconds of overlap between tracks; 0 = off. Crossfading replaces gapless joins while it is on.
    var crossfade: Double { didSet { defaults.set(crossfade, forKey: "music.crossfade") } }
    /// The lyrics column of the Now Playing view.
    var showsLyrics: Bool { didSet { defaults.set(showsLyrics, forKey: "music.showsLyrics") } }
    /// Shuffle plays whole albums in track order, in random album order.
    var shuffleByAlbum: Bool { didSet { defaults.set(shuffleByAlbum, forKey: "music.shuffleByAlbum") } }
    /// Which ReplayGain tags a normalizing feature takes: each song's own (track) or the album's, which keeps the loudness differences inside an album.
    var replayGainMode: ReplayGainInfo.Mode {
        didSet {
            defaults.set(replayGainMode.rawValue, forKey: "music.replayGainMode")
            // The song that plays takes the other tag now, not only the next one.
            if replayGainMode != oldValue { NotificationCenter.default.post(name: AudioSettings.didChange, object: nil) }
        }
    }
    /// Audiobooks (M4B) and long spoken files remember their own playback speed.
    var remembersBookSpeed: Bool { didSet { defaults.set(remembersBookSpeed, forKey: "music.bookSpeed") } }
}
