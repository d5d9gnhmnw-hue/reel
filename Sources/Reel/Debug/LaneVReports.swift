import AppKit
import Foundation

/// Command-line reports of the lane V features, so each can be checked without a window:
///   Reel --forced-subtitle-report FILE [LANG]   → the file's audio and subtitle tracks, which subtitle tracks count as forced, and what the
///                                                  forced-subtitle rule would show for the viewer's language LANG (default: the Mac's language)
///   Reel --program-report FILE                  → the programs of a transport stream (names from the service table where present), and which
///                                                  video, audio and subtitle streams belong to each
///   Reel --video-track-report FILE              → the video tracks of a file that can be chosen between and why the rest are left out
/// Every flag is in `StateIsolation.debugFlags` (they never touch the owner's settings).
enum LaneVReports {
    static func runIfRequested(_ args: [String]) -> Bool {
        func operands(_ flag: String) -> [String]? {
            guard let i = args.firstIndex(of: flag) else { return nil }
            return Array(args[(i + 1)...].prefix { !$0.hasPrefix("--") })
        }
        if let ops = operands("--forced-subtitle-report") {
            print(forcedText(path: ops.first, language: ops.count > 1 ? ops[1] : nil), terminator: "")
            exit(0)
        }
        if let ops = operands("--program-report") {
            print(programText(path: ops.first), terminator: "")
            exit(0)
        }
        if let ops = operands("--video-track-report") {
            print(videoTrackText(path: ops.first), terminator: "")
            exit(0)
        }
        if let ops = operands("--clipboard-report") {
            print(clipboardText(ops.first), terminator: "")
            exit(0)
        }
        return false
    }

    /// What File ▸ Open Other ▸ From Clipboard would do with the given text (or the real clipboard when none is given), without opening anything.
    static func clipboardText(_ text: String?) -> String {
        let source = text ?? NSPasteboard.general.string(forType: .string)
        let what: String
        switch ClipboardOpen.classify(source) {
        case .file(let url): what = "would open the file \(url.lastPathComponent)"
        case .stream(let url): what = "would open the network stream \(NetworkSource.redacted(url))"
        case .refused(let why): what = "would not open it: \(why)"
        }
        return "Open from Clipboard: \(what)\nAt End of Playlist choices: \(EndOfPlaylistAction.Action.allCases.map(\.title).joined(separator: ", ")); notice \(Int(EndOfPlaylistAction.noticeSeconds)) s, sleep through IOPMSleepSystem only\n"
    }

    static func forcedText(path: String?, language: String?) -> String {
        guard let path else { return "usage: Reel --forced-subtitle-report FILE [LANG]\n" }
        guard let info = try? MediaProbe.probe(URL(fileURLWithPath: path)) else { return "could not read \(path)\n" }
        var lines = ["Forced-subtitle report for \(URL(fileURLWithPath: path).lastPathComponent)"]
        for a in info.audioStreams { lines.append("  audio #\(a.index): \(a.language ?? "no language") \(a.displayName)\(a.isDefault ? " (default)" : "")") }
        var candidates: [TrackCandidate] = []
        for s in info.subtitleStreams {
            let c = TrackCandidate(id: "s:\(s.index)", title: s.displayName, language: TrackMatching.normalizeLanguage(s.language), isForced: s.isForced, isHearingImpaired: s.isHearingImpaired)
            candidates.append(c)
            lines.append("  subtitle #\(s.index): \(s.language ?? "no language") \(s.displayName) → \(ForcedSubtitleRule.looksForced(c) ? "forced" : "full")")
        }
        let viewer = language ?? ForcedSubtitleRule.systemLanguage
        let audio = info.audioStreams.first(where: \.isDefault) ?? info.audioStreams.first
        lines.append("  viewer's language: \(viewer ?? "unknown"), sound language: \(audio?.language ?? "unknown")")
        if let pick = ForcedSubtitleRule.pick(switchOn: true, audioLanguage: audio?.language, preferredSubtitle: viewer ?? "", preferredAudio: "", candidates: candidates) {
            lines.append("  the rule shows \(pick.trackID): \(pick.why)")
        } else {
            lines.append("  the rule shows nothing (sound is not in that language, or there is no forced track in it)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func programText(path: String?) -> String {
        guard let path else { return "usage: Reel --program-report FILE\n" }
        guard let info = try? MediaProbe.probe(URL(fileURLWithPath: path)) else { return "could not read \(path)\n" }
        var lines = ["Program report for \(URL(fileURLWithPath: path).lastPathComponent) (\(info.container))"]
        if info.programs.isEmpty { lines.append("  no programs listed: this file is not a transport stream, or its program table has no streams") }
        for p in info.programs {
            lines.append("  program \(p.number): \(p.title)\(p.provider.map { " (\($0))" } ?? "") · streams \(p.streamIndexes.map(String.init).joined(separator: ", "))")
            for index in p.streamIndexes { if let s = info.streams.first(where: { $0.index == index }) { lines.append("    #\(index) \(s.kind.rawValue): \(s.displayName)") } }
        }
        if let start = info.startingProgram { lines.append("  plays first: program \(start.number) (\(start.title))") } else if info.programs.count == 1 { lines.append("  one program: nothing to choose") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func videoTrackText(path: String?) -> String {
        guard let path else { return "usage: Reel --video-track-report FILE\n" }
        guard let info = try? MediaProbe.probe(URL(fileURLWithPath: path)) else { return "could not read \(path)\n" }
        var lines = ["Video track report for \(URL(fileURLWithPath: path).lastPathComponent)"]
        for s in info.streams where s.kind == .video {
            let why = s.isAttachedPicture ? "left out: cover art" : s.isDependent ? "left out: enhancement layer, still image or thumbnail track" : "a picture to choose"
            lines.append("  #\(s.index) \(s.videoTrackTitle(ordinal: 1)) → \(why)")
        }
        lines.append(info.videoStreams.count > 1 ? "  Video ▸ Video Track lists \(info.videoStreams.count) tracks (extended engine; automatic engine choice picks it for this file)" : "  one picture: no Video Track menu")
        return lines.joined(separator: "\n") + "\n"
    }
}
