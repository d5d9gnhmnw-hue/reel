import Foundation

/// Turns closed-caption cues into SubRip or WebVTT text, and reads a whole caption channel (or an SCC/MCC file) for it.
enum CaptionExport {
    enum Format: String, CaseIterable {
        case srt, vtt
        static func forFile(_ url: URL) -> Format { url.pathExtension.lowercased() == "srt" ? .srt : .vtt }
    }

    /// What was asked to export.
    enum Source: Equatable {
        case channel(CaptionChannel)
        case file(URL)
    }

    struct Entry: Equatable {
        var start: Double
        var end: Double
        var text: String
        var runs: [CaptionRun]?
    }

    /// Typing-growth fragments (roll-up, paint-on and text modes show a line a word at a time) become one entry: a cue that only adds words to the end of the
    /// last line within about half a second of the one before it is folded into it. Clear cues and bitmaps are dropped, cues without an end get `lastDuration`.
    static func entries(from cues: [SubtitleCue], lastDuration: Double = CaptionFile.finalCaptionDuration) -> [Entry] {
        var out: [Entry] = []
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            guard let text = cue.text, !text.isEmpty, !cue.isBitmap, cue.start.isFinite else { continue }
            let end = cue.end.isFinite ? cue.end : cue.start + lastDuration
            guard end > cue.start else { continue }
            if var last = out.last, text.hasPrefix(last.text), text.count > last.text.count, cue.start - last.start <= 0.45, last.end >= cue.start - 0.011,
               !text.dropFirst(last.text.count).contains("\n") {
                last.end = end; last.text = text; last.runs = cue.runs
                out[out.count - 1] = last
                continue
            }
            out.append(Entry(start: cue.start, end: end, text: text, runs: cue.runs))
        }
        return out
    }

    static func render(_ cues: [SubtitleCue], as format: Format, styled: Bool = false) -> String {
        render(entries(from: cues), as: format, styled: styled)
    }

    static func render(_ entries: [Entry], as format: Format, styled: Bool = false) -> String {
        var out = format == .vtt ? "WEBVTT\n\n" : ""
        for (i, entry) in entries.enumerated() {
            let time = format == .vtt ? "\(SubtitleExport.vttTime(entry.start)) --> \(SubtitleExport.vttTime(entry.end))" : "\(SubtitleExport.srtTime(entry.start)) --> \(SubtitleExport.srtTime(entry.end))"
            out += "\(i + 1)\n\(time)\n\(body(of: entry, format: format, styled: styled))\n\n"
        }
        return out
    }

    private static func body(of entry: Entry, format: Format, styled: Bool) -> String {
        guard styled, let runs = entry.runs, runs.contains(where: { !$0.isPlain }) else { return format == .vtt ? escapedVTT(entry.text) : entry.text }
        return runs.map { run -> String in
            if run.text == "\n" { return "\n" }
            var piece = format == .vtt ? escapedVTT(run.text) : run.text
            if run.underline { piece = "<u>\(piece)</u>" }
            if run.italic { piece = "<i>\(piece)</i>" }
            if let color = run.color, color != .white {
                if format == .srt { piece = "<font color=\"#\(hex(color))\">\(piece)</font>" }
                else if let name = vttColorName(color) { piece = "<c.\(name)>\(piece)</c>" }
            }
            return piece
        }.joined()
    }

    private static func hex(_ c: CaptionColor) -> String { String(format: "%02X%02X%02X", c.red, c.green, c.blue) }

    /// WebVTT only knows eight named colors.
    private static func vttColorName(_ c: CaptionColor) -> String? {
        switch c {
        case .green: "lime"
        case .cyan: "cyan"
        case .red: "red"
        case .yellow: "yellow"
        case .magenta: "magenta"
        case .blue: "blue"
        default: nil
        }
    }

    private static func escapedVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Blocking: reads every cue of `source`. For a video, `progress` gets the share of its duration read; `isCancelled` ends the read early (the cues so far come back).
    static func collect(url: URL, source: Source, to end: Double = .infinity, stream: Int? = nil, interrupt: IOInterruptToken? = nil, progress: ((Double) -> Void)? = nil, isCancelled: () -> Bool = { false }) throws -> [SubtitleCue] {
        switch source {
        case .file(let file): return try CaptionFile.load(file, interrupt: interrupt, isCancelled: isCancelled)
        case .channel(let channel):
            return try CaptionReader.read(url: url, channel: channel, to: end, interrupt: interrupt, wholeOnly: true, stream: stream, progress: progress, isCancelled: isCancelled).cues
        }
    }

    /// The part of `cues` inside a clip (`from` to `to` on the source's clock), on the clip's own clock: a cue that straddles an edge is cut to it, the others are dropped.
    static func clipped(_ cues: [SubtitleCue], from: Double, to: Double?) -> [SubtitleCue] {
        let limit = to ?? .infinity
        return cues.compactMap { cue -> SubtitleCue? in
            guard cue.start.isFinite, cue.start < limit, cue.end > from else { return nil }
            var copy = cue
            copy.start = max(cue.start, from) - from
            if cue.end.isFinite { copy.end = min(cue.end, limit) - from }
            return copy
        }
    }

    /// Reads and writes the result to `target` (the name's ending picks SubRip or WebVTT unless `format` is given). Returns the number of entries written.
    @discardableResult
    static func export(url: URL, source: Source, to target: URL, format: Format? = nil, styled: Bool = false, clip: (from: Double, to: Double?)? = nil, stream: Int? = nil,
                       interrupt: IOInterruptToken? = nil, progress: ((Double) -> Void)? = nil, isCancelled: () -> Bool = { false }) throws -> Int {
        try ExportTarget.refuseFolder(target)
        var cues = try collect(url: url, source: source, to: clip?.to ?? .infinity, stream: stream, interrupt: interrupt, progress: progress, isCancelled: isCancelled)
        if let clip { cues = clipped(cues, from: clip.from, to: clip.to) }
        if isCancelled() { throw CancellationError() }
        let list = entries(from: cues)
        guard !list.isEmpty else { throw FFmpegError(-1, "These captions have no text to export") }
        try Data(render(list, as: format ?? Format.forFile(target), styled: styled).utf8).write(to: target, options: .atomic)
        return list.count
    }
}
