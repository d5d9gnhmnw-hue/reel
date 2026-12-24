import Foundation

/// Album order for a folder of music, album-wise shuffle, and per-book playback speed.
enum MusicOrder {
    /// Most files whose tags are read for ordering, and the longest the reading may take (the rest keep file-name order).
    static let maxFiles = 400
    static let timeLimit: TimeInterval = 3

    struct Key: Comparable {
        var album: String
        var disc: Int
        var track: Int
        var name: String
        static func < (a: Key, b: Key) -> Bool {
            (a.album, a.disc, a.track, a.name) < (b.album, b.disc, b.track, b.name)
        }
    }

    /// Tags needed for ordering, read with a short-lived demuxer (no decoding).
    static func tags(of url: URL) -> MusicTags? {
        guard let demuxer = try? Demuxer(url: url) else { return nil }
        return MusicTags(demuxer.info.tags)
    }

    static func key(for url: URL, tags: MusicTags?) -> Key {
        Key(album: (tags?.album ?? "").lowercased(), disc: tags?.disc ?? 1, track: tags?.track ?? Int.max, name: url.lastPathComponent.lowercased())
    }

    /// Whether every file is sound only (by extension): folders with video keep their file-name order.
    static func isAllAudio(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { MediaTypes.audio.contains($0.pathExtension.lowercased()) }
    }

    /// A folder of music in the order of the album: by album, disc and track number from the tags, file name for ties and for
    /// files with no track number (those come last in each album).
    static func albumOrder(_ urls: [URL], deadline: Date = Date().addingTimeInterval(timeLimit)) -> [URL] {
        guard isAllAudio(urls), urls.count > 1, urls.count <= maxFiles else { return urls }
        var keys: [URL: Key] = [:]
        for url in urls {
            keys[url] = Date() < deadline ? key(for: url, tags: tags(of: url)) : key(for: url, tags: nil)
        }
        // A folder that is one album and has no track tags at all keeps its name order (the sort above is stable on the name).
        return urls.sorted { keys[$0]! < keys[$1]! }
    }

    /// Splits `urls` (in playlist order) into albums and returns them as one list: albums in a random order, tracks inside in track order.
    static func albumShuffled<G: RandomNumberGenerator>(_ urls: [URL], tags: (URL) -> MusicTags?, using generator: inout G) -> [URL] {
        var albums: [String: [(URL, Key)]] = [:]
        for url in urls {
            let t = tags(url)
            let key = key(for: url, tags: t)
            let id = key.album.isEmpty ? "folder:" + url.deletingLastPathComponent().path : key.album
            albums[id, default: []].append((url, key))
        }
        var ids = Array(albums.keys)
        ids.shuffle(using: &generator)
        return ids.flatMap { id in albums[id]!.sorted { $0.1 < $1.1 }.map(\.0) }
    }
}

/// Per-book playback speed: audiobooks and long spoken files remember the speed they were last listened at.
@MainActor
enum BookSpeed {
    static let maxBooks = 200
    private static let key = "music.bookSpeeds"

    static func isBook(url: URL, info: MediaInfo, tags: MusicTags) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m4b" || ext == "aax" || ext == "aa" { return true }
        if isBook(genre: tags.genre ?? "") { return true }
        return info.duration > 2 * 3600
    }

    static func isBook(genre: String) -> Bool {
        let genre = genre.lowercased()
        return genre.contains("audiobook") || genre.contains("spoken") || genre.contains("podcast")
    }

    /// A song keeps no place to go on from: a file on a drive with sound only, shorter than this, and no book or podcast. Its album would otherwise
    /// start it in the middle, and songs would push the places of films out of the list.
    nonisolated static let longEnoughForAPlace = 20.0 * 60

    /// `length`: what the player knows of it by now (a joined recording, and one still being written, are longer than the file says).
    static func isSong(url: URL, info: MediaInfo, length: Double = 0) -> Bool {
        url.isFileURL && info.isAudioOnly && info.duration > 0 && max(length, info.duration) < longEnoughForAPlace && !isBook(url: url, info: info, tags: MusicTags(info.tags))
    }

    static func speed(for url: URL, defaults: UserDefaults = StateIsolation.defaults) -> Float? {
        let book = defaults.dictionary(forKey: key)?[url.path] as? Double
        return book.map { Float(min(8, max(0.1, $0))) }
    }

    static func remember(_ speed: Float, for url: URL, defaults: UserDefaults = StateIsolation.defaults) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        var order = defaults.stringArray(forKey: key + ".order") ?? []
        all[url.path] = Double(speed)
        order.removeAll { $0 == url.path }
        order.append(url.path)
        while order.count > maxBooks { all[order.removeFirst()] = nil }
        defaults.set(all, forKey: key)
        defaults.set(order, forKey: key + ".order")
    }
}
