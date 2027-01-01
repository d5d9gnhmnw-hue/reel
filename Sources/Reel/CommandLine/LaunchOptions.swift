import Foundation

/// What `Reel [options] FILE|URL|FOLDER…` asks for. Everything is plain values so a request can travel to the running copy of Reel
/// as JSON (see `LaunchHandoff`) and so the parser can be tested without a window.
struct LaunchOptions: Equatable, Codable {
    /// A track picked by number (1 is the first one in the Audio or Subtitles menu), by language, or no track at all.
    enum TrackPick: Equatable, Codable {
        case number(Int)
        case language(String)
        case off
    }

    var startTime: Double?
    var stopTime: Double?
    var fullscreen = false
    /// 0 to 200 (percent).
    var volume: Double?
    var rate: Double?
    var audioTrack: TrackPick?
    var subtitleTrack: TrackPick?
    var subtitleFiles: [String] = []
    var loop = false
    var repeatAll = false
    var shuffle = false
    var playAndExit = false
    var paused = false
    var noResume = false
    var alwaysOnTop = false
    var windowWidth: Int?
    var windowHeight: Int?
    /// Starts muted (for this launch only).
    var muted = false
    /// Seconds, negative = earlier. Needs the extended engine for sound; subtitle files and the extended engine for subtitles.
    var subtitleDelay: Double?
    var audioDelay: Double?
    /// A `Framing.Aspect` raw value ("r16x9", "r4x3", "r239", "r185", "original").
    var aspect: String?
    /// "W:H" crop, "0" turn off; "0", "90", "180", "270" degrees; "auto" or "off". Carried to the Video menu's settings.
    var crop: String?
    var rotate: Int?
    var deinterlace: String?
    var noVideo = false
    var noAudio = false
    var enqueue = false
    var newWindow = false
    /// Absolute paths and web addresses, in the order given.
    var inputs: [String] = []
    /// Where the command ran, so a request forwarded to the running Reel names the same files.
    var workingDirectory: String?

    var windowSize: CGSize? {
        guard let windowWidth, let windowHeight else { return nil }
        return CGSize(width: windowWidth, height: windowHeight)
    }

    /// Any option that changes how playback behaves (as opposed to only naming files).
    var hasPlaybackOptions: Bool {
        var plain = LaunchOptions()
        plain.inputs = inputs
        plain.workingDirectory = workingDirectory
        plain.enqueue = enqueue
        plain.newWindow = newWindow
        return self != plain
    }
}

enum LaunchCommand: Equatable {
    case help
    case version
    case launch(LaunchOptions)
}

struct LaunchOptionError: Error, Equatable, CustomStringConvertible, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
    var errorDescription: String? { message }
}

/// Reads the arguments after the program name. Exact errors, one per mistake, naming the option and the value.
enum LaunchParser {
    static let helpHint = "Run Reel --help to see the options."

    /// Options that take a value, and the ones that do not. Anything else starting with two dashes is an error.
    private static let valueOptions: Set<String> = [
        "--start-time", "--stop-time", "--volume", "--rate", "--audio-track", "--subtitle-track", "--subtitle-file", "--window-size",
        "--subtitle-delay", "--audio-delay", "--aspect", "--crop", "--rotate", "--deinterlace",
    ]
    private static let flagOptions: Set<String> = [
        "--fullscreen", "--loop", "--repeat", "--shuffle", "--play-and-exit", "--paused", "--no-resume", "--always-on-top",
        "--enqueue", "--new-window", "--help", "--version", "--mute", "--random", "--no-video", "--no-audio",
    ]

    /// Every option this parser knows (a test keeps them apart from the debug flags).
    static var knownOptions: Set<String> { valueOptions.union(flagOptions) }

    /// Whether `arguments` hold anything for this parser: a double-dash option of ours, or a file. The system hands every app a few
    /// arguments of its own on launch (`-NSDocumentRevisionsDebugMode YES`, `-psn_0_12345`, `-AppleLanguages (de)`); those are skipped.
    static func meaningfulArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var i = 0
        while i < arguments.count {
            let a = arguments[i]
            if a.hasPrefix("-psn_") { i += 1; continue }
            if a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1, a != "-h" {
                // "-NSxxx value", "-AppleXxx value", "-com.apple.xxx value": a system flag with its value.
                if a.hasPrefix("-NS") || a.hasPrefix("-Apple") || a.hasPrefix("-com.apple.") || a.hasPrefix("-ApplePersistence") { i += 2; continue }
            }
            result.append(a)
            i += 1
        }
        return result
    }

    /// `workingDirectory` resolves relative paths; `exists` and `isSubtitle` are replaced in tests.
    /// `stdin` supplies the lines of standard input when an argument is `-` (replaced in tests).
    static func parse(_ rawArguments: [String], workingDirectory: String = FileManager.default.currentDirectoryPath,
                      exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                      stdin: () -> String = { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }) throws -> LaunchCommand {
        let arguments = meaningfulArguments(rawArguments)
        var options = LaunchOptions()
        options.workingDirectory = workingDirectory
        var wantsHelp = false, wantsVersion = false
        var onlyInputsLeft = false
        var i = 0

        func resolved(_ path: String) -> String {
            let expanded = (path as NSString).expandingTildeInPath
            let full = expanded.hasPrefix("/") ? expanded : (workingDirectory as NSString).appendingPathComponent(expanded)
            return URL(fileURLWithPath: full).standardizedFileURL.path
        }

        while i < arguments.count {
            var argument = arguments[i]
            i += 1
            if argument == "-", !onlyInputsLeft {
                // A list of paths and addresses, one per line, on standard input. Every line is a file name, never an option:
                // a line "--fullscreen" is looked up as a file called that, and refused when there is none.
                for line in try stdinLines(stdin()) { try addInput(line, to: &options, resolved: resolved, exists: exists) }
                continue
            }
            if onlyInputsLeft || !argument.hasPrefix("-") {
                try addInput(argument, to: &options, resolved: resolved, exists: exists)
                continue
            }
            if argument == "--" { onlyInputsLeft = true; continue }
            if argument == "-h" { wantsHelp = true; continue }
            guard argument.hasPrefix("--") else {
                throw LaunchOptionError("Unknown option \"\(argument)\". \(helpHint)")
            }
            var inlineValue: String?
            if let equals = argument.firstIndex(of: "=") {
                inlineValue = String(argument[argument.index(after: equals)...])
                argument = String(argument[..<equals])
            }
            if flagOptions.contains(argument) {
                if inlineValue != nil { throw LaunchOptionError("\(argument) does not take a value.") }
                switch argument {
                case "--help": wantsHelp = true
                case "--version": wantsVersion = true
                case "--fullscreen": options.fullscreen = true
                case "--loop": options.loop = true
                case "--repeat": options.repeatAll = true
                case "--shuffle", "--random": options.shuffle = true
                case "--mute": options.muted = true
                case "--no-video": options.noVideo = true
                case "--no-audio": options.noAudio = true
                case "--play-and-exit": options.playAndExit = true
                case "--paused": options.paused = true
                case "--no-resume": options.noResume = true
                case "--always-on-top": options.alwaysOnTop = true
                case "--enqueue": options.enqueue = true
                case "--new-window": options.newWindow = true
                default: break
                }
                continue
            }
            guard valueOptions.contains(argument) else {
                throw LaunchOptionError("Unknown option \"\(argument)\". \(helpHint)")
            }
            let value: String
            if let inlineValue {
                value = inlineValue
            } else {
                guard i < arguments.count, !(arguments[i].hasPrefix("--") && arguments[i].count > 2) else {
                    throw LaunchOptionError("\(argument) needs a value.")
                }
                value = arguments[i]
                i += 1
            }
            switch argument {
            case "--start-time": options.startTime = try time(value, option: argument)
            case "--stop-time": options.stopTime = try time(value, option: argument)
            case "--volume": options.volume = try volume(value)
            case "--rate": options.rate = try rate(value)
            case "--audio-track": options.audioTrack = try track(value, option: argument, allowsOff: false)
            case "--subtitle-track": options.subtitleTrack = try track(value, option: argument, allowsOff: true)
            case "--subtitle-file":
                let path = resolved(value)
                guard exists(path) else { throw LaunchOptionError("--subtitle-file: no file at \"\(value)\".") }
                guard SubtitleFile.extensions.contains((path as NSString).pathExtension.lowercased()) || (path as NSString).pathExtension.lowercased() == "txt" else {
                    throw LaunchOptionError("--subtitle-file: \"\(value)\" is not a subtitle file (\(SubtitleFile.extensions.sorted().prefix(6).joined(separator: ", ")) and similar).")
                }
                options.subtitleFiles.append(path)
            case "--subtitle-delay": options.subtitleDelay = try delay(value, option: argument)
            case "--audio-delay": options.audioDelay = try delay(value, option: argument)
            case "--aspect": options.aspect = try aspect(value)
            case "--crop": options.crop = try crop(value)
            case "--rotate": options.rotate = try rotate(value)
            case "--deinterlace": options.deinterlace = try deinterlace(value)
            case "--window-size":
                let size = try windowSize(value)
                options.windowWidth = size.width
                options.windowHeight = size.height
            default: break
            }
        }

        if wantsHelp { return .help }
        if wantsVersion { return .version }
        if let start = options.startTime, let stop = options.stopTime, stop <= start {
            throw LaunchOptionError("--stop-time: \(timeText(stop)) is not after --start-time \(timeText(start)).")
        }
        if options.enqueue && options.newWindow {
            throw LaunchOptionError("--enqueue and --new-window cannot be used together: one adds to the open playlist, the other starts a window of its own.")
        }
        if options.noVideo && options.noAudio {
            throw LaunchOptionError("--no-video and --no-audio together would play nothing.")
        }
        if options.enqueue && options.inputs.isEmpty {
            throw LaunchOptionError("--enqueue needs a file, folder or address to add.")
        }
        return .launch(options)
    }

    // MARK: Values

    private static func addInput(_ argument: String, to options: inout LaunchOptions, resolved: (String) -> String, exists: (String) -> Bool) throws {
        if let url = URL(string: argument), let scheme = url.scheme, scheme.count > 1, argument.contains("://") {
            let allowed = ["http", "https", "rtsp", "rtmp", "mms", "mmsh", "udp", "rtp", "srt", "ftp", "sftp", "smb", "hls"]
            guard allowed.contains(scheme.lowercased()) || scheme.lowercased() == "file" else {
                throw LaunchOptionError("\"\(NetworkSource.redactLogLine(argument))\" is not an address Reel can open (\(allowed.prefix(5).joined(separator: ", ")) and similar).")
            }
            if scheme.lowercased() == "file" {
                let path = url.path
                guard exists(path) else { throw LaunchOptionError("No file or folder at \"\(argument)\".") }
                options.inputs.append(path)
            } else {
                options.inputs.append(argument)
            }
            return
        }
        let path = resolved(argument)
        guard exists(path) else { throw LaunchOptionError("No file or folder at \"\(argument)\".") }
        options.inputs.append(path)
    }

    /// Seconds ("90", "90.5"), minutes and seconds ("1:30") or hours ("1:02:03").
    static func parseTime(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.allSatisfy({ $0.isNumber || $0 == "." }), part.filter({ $0 == "." }).count <= 1,
                  let number = Double(part), number.isFinite else { return nil }
            // Only the last part may have a fraction, and minutes and seconds stay below 60 once a larger unit is given.
            if index < parts.count - 1, part.contains(".") { return nil }
            if index > 0, number >= 60 { return nil }
            total = total * 60 + number
        }
        return total
    }

    private static func time(_ text: String, option: String) throws -> Double {
        guard let seconds = parseTime(text.trimmingCharacters(in: .whitespaces)) else {
            throw LaunchOptionError("\(option): \"\(text)\" is not a time. Use seconds (90), minutes and seconds (1:30) or hours (1:02:03).")
        }
        return seconds
    }

    private static func volume(_ text: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            throw LaunchOptionError("--volume: \"\(text)\" is not a number. Use a percentage from 0 to 200.")
        }
        guard (0...200).contains(value) else {
            throw LaunchOptionError("--volume: \(numberText(value)) is outside 0 to 200 percent.")
        }
        return value
    }

    /// Seconds with a sign ("0.5", "-1.2"), up to ten minutes either way.
    private static func delay(_ text: String, option: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            throw LaunchOptionError("\(option): \"\(text)\" is not a number of seconds. Use 0.5 or -1.2.")
        }
        guard abs(value) <= 600 else { throw LaunchOptionError("\(option): \(numberText(value)) is outside -600 to 600 seconds.") }
        return value
    }

    private static func aspect(_ text: String) throws -> String {
        let cleaned = text.trimmingCharacters(in: .whitespaces).lowercased()
        let map: [String: String] = ["default": "original", "original": "original", "16:9": "r16x9", "4:3": "r4x3", "2.39:1": "r239", "2.39": "r239", "2.35:1": "r239",
                                     "1.85:1": "r185", "1.85": "r185"]
        guard let name = map[cleaned] else { throw LaunchOptionError("--aspect: \"\(text)\" is not a shape Reel knows. Use default, 16:9, 4:3, 2.39:1 or 1.85:1.") }
        return name
    }

    private static func crop(_ text: String) throws -> String {
        let cleaned = text.trimmingCharacters(in: .whitespaces).lowercased()
        if cleaned == "off" || cleaned == "0" { return "off" }
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0, w.isFinite, h.isFinite, w / h >= 0.2, w / h <= 5 { return "\(numberText(w)):\(numberText(h))" }
        throw LaunchOptionError("--crop: \"\(text)\" is not a shape. Use width:height like 16:9, or off.")
    }

    private static func rotate(_ text: String) throws -> Int {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), [0, 90, 180, 270].contains(value) else {
            throw LaunchOptionError("--rotate: \"\(text)\" is not a turn. Use 0, 90, 180 or 270 degrees.")
        }
        return value
    }

    private static func deinterlace(_ text: String) throws -> String {
        let cleaned = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard ["auto", "off"].contains(cleaned) else { throw LaunchOptionError("--deinterlace: \"\(text)\" is not a mode. Use auto or off.") }
        return cleaned
    }

    /// The most text a list on standard input may hold in all (20 megabytes), so every accepted list still fits in a hand-over.
    static let maximumListBytes = 20_000_000

    /// Lines of a list on standard input: blank lines and `#` lines (M3U comments) are skipped; a list longer than 100,000 lines or a
    /// line longer than 4,096 characters is refused.
    static func stdinLines(_ text: String) throws -> [String] {
        var lines: [String] = []
        var bytes = 0
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard line.count <= 4096 else { throw LaunchOptionError("A line of the list on standard input is longer than 4096 characters.") }
            bytes += line.utf8.count
            // The running Reel takes a request up to LaunchHandoff.maximumRequestBytes; a list this parser accepts must always fit in it (JSON writes a control character as six bytes).
            guard bytes <= maximumListBytes else { throw LaunchOptionError("The list on standard input is larger than 20 megabytes.") }
            lines.append(line)
            guard lines.count <= 100_000 else { throw LaunchOptionError("The list on standard input has more than 100000 lines.") }
        }
        guard !lines.isEmpty else { throw LaunchOptionError("The list on standard input is empty.") }
        return lines
    }

    private static func rate(_ text: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            throw LaunchOptionError("--rate: \"\(text)\" is not a number. Use a speed from 0.25 to 4.")
        }
        guard (0.25...4).contains(value) else {
            throw LaunchOptionError("--rate: \(numberText(value)) is outside 0.25 to 4.")
        }
        return value
    }

    private static func track(_ text: String, option: String, allowsOff: Bool) throws -> LaunchOptions.TrackPick {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "off" {
            if allowsOff { return .off }
            throw LaunchOptionError("\(option): audio cannot be turned off here. Use --volume 0 to play silently.")
        }
        if let number = Int(trimmed) {
            guard number >= 1 else { throw LaunchOptionError("\(option): track numbers start at 1, not \(number).") }
            return .number(number)
        }
        let letters = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" })
        if let first = letters.first, (2...3).contains(first.count), first.allSatisfy({ $0.isASCII && $0.isLetter }),
           letters.dropFirst().allSatisfy({ $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }) {
            return .language(trimmed.lowercased())
        }
        throw LaunchOptionError("\(option): \"\(text)\" is not a track number\(allowsOff ? ", a language code or off" : " or a language code"). Use 2, en or deu.")
    }

    private static func windowSize(_ text: String) throws -> (width: Int, height: Int) {
        let bad = LaunchOptionError("--window-size: \"\(text)\" is not a size. Use width and height in points, like 1280x720.")
        let parts = text.lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { throw bad }
        guard (160...16384).contains(width), (90...16384).contains(height) else {
            throw LaunchOptionError("--window-size: \(width)x\(height) is outside 160x90 to 16384x16384.")
        }
        return (width, height)
    }

    private static func numberText(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%g", value)
    }

    static func timeText(_ seconds: Double) -> String {
        (seconds == seconds.rounded() && abs(seconds) < 1e15) ? "\(Int(seconds)) s" : String(format: "%g s", seconds)
    }
}

/// `Reel --help`: one page.
enum LaunchHelp {
    static let text = """
    Reel: a native video player for macOS.

    Usage: Reel [options] FILE|URL|FOLDER…

      --start-time T       start at T (seconds, 1:30 or 1:02:03), in every file
      --stop-time T        stop at T; with a playlist, go on to the next file
      --fullscreen         open in full screen
      --volume N           volume in percent, 0 to 200 (not remembered)
      --rate R             speed from 0.25 to 4 (not remembered)
      --audio-track N|LANG     sound track by number (1 is the first) or language
      --subtitle-track N|LANG|off   subtitle track, or none
      --subtitle-file PATH     load a subtitle file (can be repeated)
      --mute               start muted (not remembered)
      --audio-delay S      sound later (or earlier with a minus) by S seconds
      --subtitle-delay S   subtitles later (or earlier) by S seconds
      --aspect SHAPE       picture shape: default, 16:9, 4:3, 2.39:1 or 1.85:1
      --crop W:H|off       crop the picture to 16:9, 4:3, 1.85:1, 2.39:1 or 1:1
      --rotate 0|90|180|270   turn the picture
      --deinterlace auto|off
      --no-video, --no-audio   play only the sound, or only the picture
      --loop               play the current file again and again
      --repeat             play the whole playlist again and again
      --shuffle, --random  play the playlist in random order
      --play-and-exit      quit when playback has finished
      --paused             open ready to play, but do not start
      --no-resume          ignore the saved position
      --always-on-top      keep the window above others
      --window-size WxH    largest window size in points, like 1280x720
      --enqueue            add to the open playlist of the running Reel
      --new-window         use a window of its own
      --help, --version

    Files in a folder play in natural order (Episode 2 before Episode 10).
    Playlist files (M3U, PLS, XSPF) open like any file. A lone "-" reads a list of
    paths and addresses, one per line, from standard input:
      find ~/Movies -name "*.mkv" | reel -
    A file whose name starts with a dash goes after "--" or as ./name.
    Options go to a running Reel too. Run "Install Command Line Tool…" in Reel's
    Help menu for the one command that sets up the reel shortcut.
    """
}
