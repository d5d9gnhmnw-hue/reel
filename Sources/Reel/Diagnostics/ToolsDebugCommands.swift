import AppKit
import CFFmpeg
import Foundation

/// Headless entry points of the command line, log and library features. Hooked from `DebugCommands.runIfRequested`.
///   Reel --launch-plan [options] FILE…   → what the command line would do (or the exact error), one line per setting
///   Reel --info-report FILE [--json]     → the text of Media Info (or its JSON export) without a window
///   Reel --diagnostic-report             → the text of Help ▸ Copy Diagnostic Report
///   Reel --log-test [FILE] [LEVEL]       → opens FILE with FFmpeg's log captured at LEVEL (error, warning, info, debug) and prints the lines
///   Reel --log-bench                     → what the log costs per line with the window closed and open, and the ring's fixed size
@MainActor
enum ToolsDebugCommands {
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--launch-plan") {
            launchPlan(Array(args[(i + 1)...]))
            exit(0)
        }
        if args.contains("--diagnostic-report") {
            print(DiagnosticReport.text(), terminator: "")
            exit(0)
        }
        if let i = args.firstIndex(of: "--log-test") {
            logTest(Array(args[(i + 1)...]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--metadata-test") {
            metadataTest(Array(args[(i + 1)...]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--info-report"), i + 1 < args.count {
            infoReport(URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--library-bench") {
            LibraryDebug.bench(count: i + 1 < args.count ? Int(args[i + 1]) ?? 10_000 : 10_000)
            return true
        }
        if let i = args.firstIndex(of: "--library-snapshot"), i + 2 < args.count {
            LibraryDebug.snapshot(into: URL(fileURLWithPath: args[i + 1], isDirectory: true), folder: URL(fileURLWithPath: args[i + 2], isDirectory: true))
            return true
        }
        if args.contains("--log-bench") {
            logBench()
            exit(0)
        }
        return false
    }

    static func launchPlan(_ args: [String]) {
        switch Result(catching: { try LaunchParser.parse(args) }) {
        case .failure(let error):
            print("error: \((error as? LaunchOptionError)?.message ?? error.localizedDescription)")
            exit(2)
        case .success(.help): print("help")
        case .success(.version): print("version")
        case .success(.launch(let o)):
            func line(_ name: String, _ value: String?) { if let value { print("\(name)=\(value)") } }
            line("start-time", o.startTime.map { LaunchParser.timeText($0) })
            line("stop-time", o.stopTime.map { LaunchParser.timeText($0) })
            line("volume", o.volume.map { String(format: "%g%%", $0) })
            line("rate", o.rate.map { String(format: "%g", $0) })
            line("audio-track", o.audioTrack.map(LaunchSession.describe))
            line("subtitle-track", o.subtitleTrack.map(LaunchSession.describe))
            line("subtitle-delay", o.subtitleDelay.map { String(format: "%g s", $0) })
            line("audio-delay", o.audioDelay.map { String(format: "%g s", $0) })
            line("aspect", o.aspect)
            line("crop", o.crop)
            line("rotate", o.rotate.map(String.init))
            line("deinterlace", o.deinterlace)
            line("window-size", o.windowSize.map { "\(Int($0.width))x\(Int($0.height))" })
            for (name, on) in [("fullscreen", o.fullscreen), ("loop", o.loop), ("repeat", o.repeatAll), ("shuffle", o.shuffle), ("play-and-exit", o.playAndExit),
                               ("paused", o.paused), ("no-resume", o.noResume), ("always-on-top", o.alwaysOnTop), ("enqueue", o.enqueue), ("new-window", o.newWindow), ("mute", o.muted), ("no-video", o.noVideo), ("no-audio", o.noAudio)] where on {
                print("\(name)=yes")
            }
            for file in o.subtitleFiles { print("subtitle-file=\((file as NSString).lastPathComponent)") }
            for input in o.inputs { print("input=\(input.contains("://") ? input : (input as NSString).lastPathComponent)") }
        }
    }

    /// `Reel --metadata-test FILE [title=X] [artist=X] [album=X] [year=X] [track=X] [comment=X] [cover=PICTURE|remove]`: edits a COPY of FILE
    /// (never FILE itself) the way Edit Details does, verifies it and prints what changed.
    static func metadataTest(_ args: [String]) {
        guard let path = args.first, FileManager.default.fileExists(atPath: path) else { print("usage: --metadata-test FILE [title=…] [cover=PICTURE|remove]"); return }
        let source = URL(fileURLWithPath: path)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-metadata-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(source.lastPathComponent)
        try? FileManager.default.copyItem(at: source, to: copy)
        var edits = MetadataEdits(from: MediaDetails.load(copy))
        let original = edits
        for argument in args.dropFirst() {
            guard let equals = argument.firstIndex(of: "=") else { continue }
            let name = String(argument[..<equals]), value = String(argument[argument.index(after: equals)...])
            switch name {
            case "title": edits.title = value
            case "artist": edits.artist = value
            case "album": edits.album = value
            case "year": edits.year = value
            case "track": edits.track = value
            case "comment": edits.comment = value
            case "cover": edits.cover = value == "remove" ? .remove : (FileManager.default.contents(atPath: value).map { .replace($0) } ?? .keep)
            default: break
            }
        }
        let started = Date()
        do {
            let prepared = try MetadataWriter.prepare(url: copy, changes: edits.changes(from: original), cover: edits.cover)
            print("verified: \(prepared.checks.joined(separator: ", ")) in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
            if !prepared.droppedTags.isEmpty { print("tags this format cannot hold: \(prepared.droppedTags.joined(separator: ", "))") }
            try MetadataWriter.commit(prepared)
            let after = MediaDetails.load(copy)
            print("tags now:")
            for row in after?.containerTags ?? [] { print("  \(row.label) = \(row.value)") }
            print("cover: \(after?.coverDescription ?? "none")")
        } catch {
            print("failed: \(error.localizedDescription)")
        }
    }

    /// `Reel --info-report FILE`: the text Copy All in Media Info puts on the pasteboard.
    static func infoReport(_ url: URL) {
        guard let info = try? MediaProbe.probe(url) else { print("could not open the file"); return }
        // `--info-report FILE --json` prints what Media Info ▸ Export as JSON writes (tools/smoke.sh checks it).
        if CommandLine.arguments.contains("--json") {
            if let data = try? MediaInfoReport.json(info: info, details: MediaDetails.load(url, captions: true), engine: nil, decoding: nil, hardware: nil, speed: nil) {
                print(String(decoding: data, as: UTF8.self))
            } else { print("could not make the JSON") }
            return
        }
        print(MediaInfoText.make(info: info, details: MediaDetails.load(url, captions: true), engine: nil, decoding: nil, hardware: nil, speed: nil), terminator: "")
    }

    static func logTest(_ args: [String]) {
        let names: [String: LogLevel] = ["error": .error, "errors": .error, "warning": .warning, "warnings": .warning, "info": .info, "debug": .debug]
        let level = args.compactMap { names[$0.lowercased()] }.first ?? .warning
        let file = args.first { names[$0.lowercased()] == nil && FileManager.default.fileExists(atPath: $0) }
        LogStore.installFFmpegCapture()
        LogStore.setViewerLevel(level)
        LogStore.shared.clear()
        if let file {
            _ = try? MediaProbe.probe(URL(fileURLWithPath: file))
        } else {
            reel_log_emit(AV_LOG_ERROR, "sample error from FFmpeg while reading '/Users/someone/Movies/A Film.mkv'")
            reel_log_emit(AV_LOG_WARNING, "sample warning")
            reel_log_emit(AV_LOG_INFO, "sample info")
            reel_log_emit(AV_LOG_DEBUG, "sample debug")
        }
        ReelLog.info("App", "log test finished")
        let lines = LogFormat.filter(LogStore.shared.snapshot(), level: level, query: "")
        print("level=\(level.label) lines=\(lines.count) in ring=\(LogStore.shared.count)")
        print(LogFormat.text(lines, level: level))
    }

    static func logBench() {
        LogStore.installFFmpegCapture()
        // FFmpeg also writes each line to stderr (as it always did); the measurement sends that to /dev/null so a terminal does not set the pace.
        _ = freopen("/dev/null", "w", stderr)
        let n = 200_000
        func nanos(_ body: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(n)
        }
        LogStore.setViewerLevel(nil)
        LogStore.shared.clear()
        // Closed window: FFmpeg stays at Warnings, so an info line is dropped by FFmpeg's own level check.
        let closedInfo = nanos { for _ in 0..<n { reel_log_emit(AV_LOG_INFO, "decoder state changed") } }
        let closedCount = LogStore.shared.count
        // The app's own notices go straight to the ring.
        let appNotice = nanos { for i in 0..<n { ReelLog.warning("Video", "renderer needs a flush \(i)") } }
        // Open window at Debug: FFmpeg formats and records every line.
        LogStore.setViewerLevel(.debug)
        let openDebug = nanos { for _ in 0..<n { reel_log_emit(AV_LOG_INFO, "decoder state changed") } }
        LogStore.setViewerLevel(nil)
        print("ring capacity \(LogStore.shared.capacity) lines, holds \(LogStore.shared.count) after \(3 * n) lines written (never grows)")
        print(String(format: "window closed, FFmpeg info line (dropped by level): %.0f ns per line, recorded %d", closedInfo, closedCount))
        print(String(format: "window closed, the app's own warning line: %.0f ns per line", appNotice))
        print(String(format: "window open at Debug, FFmpeg info line recorded: %.0f ns per line (includes FFmpeg's own write of the line to stderr)", openDebug))
    }
}
