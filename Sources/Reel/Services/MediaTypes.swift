import Foundation
import UniformTypeIdentifiers

/// The extensions Reel opens, grouped for the open panel and drag and drop.
enum MediaTypes {
    static let video: [String] = [
        "mp4", "m4v", "mov", "qt", "mkv", "mk3d", "webm", "avi", "wmv", "asf", "flv", "f4v", "mpg", "mpeg", "mpe",
        "m1v", "m2v", "vob", "ts", "m2ts", "mts", "m2t", "tp", "trp", "3gp", "3g2", "ogv", "ogm", "rm", "rmvb", "divx", "xvid",
        "dv", "mxf", "nut", "y4m", "hevc", "h264", "264", "265", "av1", "ivf", "yuv", "dat", "mod", "tod", "gxf", "nsv",
        "vro", "evo", "rec", "vp9", "amv", "bik", "smk", "sdp",
    ]
    static let audio: [String] = [
        "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "aifc", "caf", "ogg", "oga", "opus", "wma", "ape", "mka",
        "ac3", "eac3", "dts", "dtshd", "thd", "mlp", "mpc", "tta", "wv", "alac", "m4b", "amr", "au", "snd", "voc", "spx",
        "tak", "ra", "shn", "w64",
    ]
    static let subtitles: [String] = Array(SubtitleFile.extensions)

    static let all: Set<String> = Set(video + audio)

    static func isMedia(_ url: URL) -> Bool { all.contains(url.pathExtension.lowercased()) }
    static func isSubtitle(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        // (A ".txt" only when it holds subtitles.)
        return SubtitleFile.extensions.contains(ext) || isUnreadableSubtitle(url) || (ext == "txt" && SubtitleFile.isMPL2Text(url))
    }
    static func isUnreadableSubtitle(_ url: URL) -> Bool { SubtitleFile.unreadableExtensions.contains(url.pathExtension.lowercased()) }

    static let discImages = ["iso", "udf", "toast", "cdr"]

    /// Content types for the open panel; unknown extensions get dynamic types so they stay selectable.
    static var openPanelTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .audio, .mpeg4Movie, .quickTimeMovie, .avi, .mpeg, .mpeg2TransportStream, .mp3, .wav, .aiff]
        // Playlists, CUE sheets and disc images are opened too. Not "img": the system gives it the type of an installer's .dmg.
        for ext in video + audio + subtitles + PlaylistFormat.extensions.sorted() + ["cue"] + discImages {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    /// The file a Finder alias points at; any other URL comes back unchanged (symbolic links open fine as they are).
    static func resolvingAlias(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        DriveQuestions.looking(at: url)
        guard (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true else { return url }
        return (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
    }

    /// Media files in a folder, sorted the way Finder does.
    static func siblings(of url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [url] }
        // A folder named like a video ("Extras.mov") is not a next episode.
        let media = entries.filter { isMedia($0) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true }
        // They go into the list and are looked at on the main thread from then on.
        return media.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.map(\.ownAddress)
    }
}
