import Foundation

/// The subtitle files that lie beside a film on the server: fetched once the picture is there, and handed to Reel like files beside a film on disk.
enum PlexSubtitles {
    struct Outside: Sendable, Equatable {
        let id: Int
        let key: String
        let title: String?
        let language: String?
        /// The server has this one selected.
        let isSelected: Bool
        var isForced = false
    }

    static let most = 12
    private static let kinds: Set<String> = ["srt", "ass", "ssa", "vtt", "smi", "sub"]

    static func outside(of version: PlexVersion) -> [Outside] {
        version.streams.compactMap { stream in
            guard stream.kind == .subtitle, let key = stream.key else { return nil }
            return Outside(id: stream.id, key: key, title: stream.title, language: stream.language, isSelected: stream.isSelected, isForced: stream.isForced)
        }.prefix(most).map { $0 }
    }

    private static let scratch = "XelpSubtitles-"
    static func newFolder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(scratch + UUID().uuidString) }

    /// The file's name is made here, never taken from the server. It begins as the title's address ends, as a file beside a film is named after it: then Reel reads
    /// language and "forced" from it, and carries them to the next episode.
    static func fileName(_ one: Outside, of item: URL) -> String {
        let ending = (one.key as NSString).pathExtension.lowercased()
        let language = (LanguageCodes.normalize(one.language) ?? "").filter { $0.isASCII && $0.isLetter }.prefix(8)
        return item.lastPathComponent + "." + stem(one) + (language.isEmpty ? "" : ".\(language)") + (one.isForced ? ".forced" : "") + "." + (kinds.contains(ending) ? ending : "srt")
    }

    private static func stem(_ one: Outside) -> String { "subtitle-\(one.id)" }

    /// Which one is shown by itself: the one chosen for this film, else one like that of the last episode, else the one the server has selected.
    static func shown(of outside: [Outside], beside item: URL, own: TrackChoice?, show: SeriesSubtitleChoice?) -> Int? {
        if let own {
            guard own.kind == .external, let file = own.id.flatMap(URL.init(string:)), file.isFileURL, file.path.contains("/" + scratch) else { return nil }   // (Others Reel brings back itself.)
            // What is remembered is a scratch copy of another time. The number of its stream is the same, unless it is not beside the film any more.
            if let same = outside.first(where: { file.lastPathComponent.contains(stem($0) + ".") }) { return same.id }
        }
        if let show {
            guard show.kind == .external else { return nil }
            return outside.first {
                let name = SubtitleSidecars.nameInfo(of: URL(fileURLWithPath: "/" + fileName($0, of: item)), video: item)
                return name.language == LanguageCodes.normalize(show.language) && name.forced == show.isForced
            }?.id
        }
        return outside.first(where: \.isSelected)?.id
    }

    /// Downloads (10 MB and 15 s at most) into `folder`; nil when the server does not give it.
    static func fetch(_ one: Outside, of item: URL, from client: any PlexServing, into folder: URL) async -> URL? {
        guard let data = try? await client.data(path: one.key, query: [], maxBytes: 10 << 20, seconds: 15), !data.isEmpty else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(fileName(one, of: item))
        return (try? data.write(to: file, options: .atomic)) == nil ? nil : file
    }
}
