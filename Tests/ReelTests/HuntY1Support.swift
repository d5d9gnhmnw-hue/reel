import XCTest
@testable import Reel

/// Lane Y1: what its tests share. Every wait is for an event, with a generous limit (other programs load this Mac).
@MainActor
enum Y1 {
    static func spin(_ limit: Double, _ until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(limit)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Settings of its own, and nothing queued from the fixture folder.
    static func preferences() -> Preferences {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.queueNextEpisodes = false
        preferences.resumePlayback = true
        return preferences
    }

    static func model(_ given: Preferences? = nil) -> PlayerModel {
        let model = PlayerModel(preferences: given ?? Y1.preferences())
        model.volume = 0
        return model
    }

    static func ready(_ model: PlayerModel, _ url: URL) -> Bool {
        spin(30) { model.url == url && model.status == .ready && model.duration > 0 }
        return model.url == url && model.status == .ready && model.duration > 0
    }

    /// A tone of `seconds`, as `name` says (mp3, flac, m4b), optionally with a genre.
    static func sound(_ name: String, seconds: Int, genre: String? = nil, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let ext = url.pathExtension
        let codec = ext == "flac" ? ["-c:a", "flac"] : ext == "mp3" ? ["-c:a", "libmp3lame", "-b:a", "32k"] : ["-c:a", "aac", "-b:a", "32k", "-f", "mp4"]
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=330:sample_rate=22050", "-t", "\(seconds)"] + (genre.map { ["-metadata", "genre=\($0)"] } ?? []) + codec + ["-y", url.path])
        return url
    }
}
