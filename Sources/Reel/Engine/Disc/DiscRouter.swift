import CDisc
import CFFmpeg
import Foundation

/// What to play when a disc URL is opened: set by the Disc menu and the Titles list before the player reopens the disc.
/// Without a choice the main title plays ("Play Main Title" is the default for every disc).
enum DiscSelection {
    struct Choice: Equatable {
        /// DVD title number or Blu-ray list position (1-based); nil = the main title.
        var title: Int?
        /// DVD only: show a menu instead of a title.
        var menu: DVDStream.StartMode.Menu?
        /// DVD only: the chapter ("part") of the title to start at (1 = the beginning).
        var part = 1
    }

    private static let lock = NSLock()
    private static var choices: [String: Choice] = [:]

    static func set(_ choice: Choice?, for source: DiscSource) {
        lock.lock(); defer { lock.unlock() }
        choices[source.identity] = choice
    }

    static func choice(for source: DiscSource) -> Choice {
        lock.lock(); defer { lock.unlock() }
        return choices[source.identity] ?? Choice()
    }

    /// The choice a window's URL carries in its fragment: "title=3" or "menu=root" / "menu=title". No fragment means the main title.
    /// A fragment keeps every title's resume position and bookmarks apart, because both are keyed by the whole URL.
    static func choice(from url: URL) -> Choice? {
        guard let fragment = url.fragment else { return nil }
        let pieces = fragment.split(separator: "&").map(String.init)
        let parts = (pieces.first ?? "").split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let part = pieces.dropFirst().compactMap { $0.hasPrefix("part=") ? Int($0.dropFirst(5)) : nil }.first ?? 1
        switch parts[0] {
        case "title": return parts[1] == "main" ? Choice() : Int(parts[1]).map { Choice(title: $0, part: max(1, part)) }
        case "menu": return parts[1] == "title" ? Choice(menu: .title) : Choice(menu: .root)
        default: return nil
        }
    }

    static func url(_ url: URL, choosing title: Int?, explicitMain: Bool = false, part: Int = 1) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.fragment = title.map { "title=\($0)" + (part > 1 ? "&part=\(part)" : "") } ?? (explicitMain ? "title=main" : nil)
        return parts.url ?? url
    }

    /// The URL of a disc menu ("menu=title" / "menu=root").
    static func menuURL(_ url: URL, _ menu: DVDStream.StartMode.Menu) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.fragment = menu == .title ? "menu=title" : "menu=root"
        return parts.url ?? url
    }

    /// The Settings choice "Open a DVD at Disc Menu" (read off the main thread, so straight from the defaults the setting writes).
    nonisolated static var startsAtMenu: Bool { UserDefaults.standard.bool(forKey: "discStartsAtMenu") }

    static func clearAll() { lock.lock(); choices.removeAll(); lock.unlock() }
}

/// The disc streams that are open, so the player's menus can reach the one belonging to the window's file.
final class DiscSessions: @unchecked Sendable {
    static let shared = DiscSessions()
    private let lock = NSLock()
    private var streams: [ObjectIdentifier: (order: Int, ref: Weak)] = [:]
    private var counter = 0

    private final class Weak { weak var stream: AnyObject?; init(_ s: AnyObject) { stream = s } }

    func register(_ stream: DiscStream) {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        streams[ObjectIdentifier(stream)] = (counter, Weak(stream))
        streams = streams.filter { $0.value.ref.stream != nil }
    }

    /// The most recently opened stream for a disc root, when still alive.
    func stream(for source: DiscSource) -> DiscStream? {
        lock.lock(); defer { lock.unlock() }
        return streams.values.sorted { $0.order < $1.order }.compactMap { $0.ref.stream as? DiscStream }.last(where: { $0.source.identity == source.identity })
    }

    var openCount: Int { lock.lock(); defer { lock.unlock() }; return streams.values.filter { $0.ref.stream != nil }.count }
}

enum DiscRouter {
    /// A stream for the title the URL stands for, or nil when the URL is not a disc.
    static func openStream(for url: URL, interrupt: IOInterruptToken) throws -> DiscStream? {
        guard var source = DiscDetector.detect(url) else { return nil }
        source = try DiscGuard.resolve(source)
        guard let kind = source.kind else { throw DiscError.notADisc(url.lastPathComponent) }
        if interrupt.isCancelled { throw FFmpegError(REEL_AVERROR_EXIT_CODE, "Opening was canceled") }
        var choice = DiscSelection.choice(from: url) ?? DiscSelection.choice(for: source)
        let stream: DiscStream
        switch kind {
        case .dvd:
            // Title 0 stands for "the main title" (Play Main Title).
            // A whole DVD opens at its menu when the setting says so and the disc has one.
            if url.fragment == nil, choice.title == nil, choice.menu == nil, DiscSelection.startsAtMenu,
               let structure = try? DVDStructure(path: source.root.path) {
                let menus = structure.menuAvailability()
                if menus.title { choice.menu = .title } else if menus.root { choice.menu = .root }
            }
            stream = try DVDStream(source: source, mode: choice.menu.map { .menu($0) } ?? .title(choice.title ?? 0, part: choice.part))
        case .bluray:
            stream = try BlurayStream(source: source, playlist: choice.title)
        }
        DiscSessions.shared.register(stream)
        DiscTitleKeys.noteMainTitle(stream.titles.first(where: \.isMain)?.id, of: source)
        return stream
    }

    /// Titles of a disc without starting playback (the Titles menu and the info panel).
    static func titles(of source: DiscSource) -> [DiscTitle] {
        guard let resolved = try? DiscGuard.resolve(source), let kind = resolved.kind else { return [] }
        switch kind {
        case .dvd: return (try? DVDStructure(path: resolved.root.path))?.titles() ?? []
        case .bluray:
            guard let bd = try? BlurayDisc.open(resolved.root.path) else { return [] }
            defer { bd_close(bd) }
            return BlurayStream.listTitles(bd)
        }
    }
}

let REEL_AVERROR_EXIT_CODE: Int32 = -1_414_092_869

/// Turns what the disc layer knows into what the player shows: container, duration, chapters, the disc's title, the languages.
enum DiscInfoBuilder {
    static func apply(_ stream: DiscStream, to info: MediaInfo, context: UnsafeMutablePointer<AVFormatContext>) -> MediaInfo {
        var result = info
        let layout = stream.layout
        result.container = stream.kind.containerName
        result.containerLongName = stream.kind == .dvd ? "DVD-Video (MPEG program stream)" : "Blu-ray (BDAV transport stream)"
        result.duration = layout.duration
        var title = layout.discName
        if stream.titles.count > 1 { title += " · " + layout.title.label }
        result.title = title
        let chapters = layout.chapters.map { ChapterInfo(start: $0.start, end: $0.end, title: $0.title) }
        result.chapters = ChapterList.normalized(chapters, duration: layout.duration)
        let known = Set(layout.streams.map(\.streamID))
        result.streams.removeAll { info in
            guard let st = context.pointee.streams[info.index] else { return false }
            return !known.isEmpty && !known.contains(Int(st.pointee.id))
        }
        // Languages, forced flags and HDR signaling come from the disc's own tables; FFmpeg's streams are matched by id (PID).
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let st = context.pointee.streams[i], let at = result.streams.firstIndex(where: { $0.index == i }) else { continue }
            guard let spec = layout.streams.first(where: { $0.streamID == Int(st.pointee.id) && $0.kind == kindOf(result.streams[at].kind) }) else { continue }
            if let language = spec.language, result.streams[at].language == nil { result.streams[at].language = DiscStreamBuilder.threeLetter(language) }
            if spec.isForced { result.streams[at].isForced = true }
            if let title = spec.title, result.streams[at].title == nil { result.streams[at].title = title }
            if spec.kind == .video, result.streams[at].frameRate == 0, spec.frameRate > 0 { result.streams[at].frameRate = spec.frameRate }
        }
        return result
    }

    private static func kindOf(_ kind: StreamInfo.Kind) -> DiscStreamSpec.Kind? {
        switch kind {
        case .video: .video
        case .audio: .audio
        case .subtitle: .subtitle
        default: nil
        }
    }
}

/// Protects the app from what a hostile or damaged image can do to the C libraries: the disc is looked at by a short-lived
/// helper process first (the app's own executable with `--disc-probe`). If the helper crashes, hangs or says no, the disc is not
/// opened in the app. Tests and tools that have no app executable to run use the same check in process.
enum DiscGuard {
    /// The executable to run as the helper; nil in test hosts and tools (the check then runs in process).
    nonisolated(unsafe) static var helperExecutable: URL? = {
        guard let url = Bundle.main.executableURL, Bundle.main.bundleIdentifier?.hasPrefix("local.reel") == true || url.lastPathComponent == "Reel" else { return nil }
        return url
    }()
    static let helperTimeout: TimeInterval = 12

    /// Fills in what an image's content says (DVD or Blu-ray) and verifies that the structure parses.
    static func resolve(_ source: DiscSource) throws -> DiscSource {
        var result = source
        if let helper = helperExecutable {   // folders and mounted discs too: a damaged IFO or playlist crashes the C libraries, and that must not take the app with it
            return try resolveWithHelper(source, helper: helper)
        }
        if source.origin == .image && source.kind == nil {
            guard let found = DiscDetector.classify(image: source.root) else { throw DiscError.notADisc(source.opened.lastPathComponent) }
            result.kind = found.kind
            if !found.label.isEmpty { result.name = DVDStream.prettify(found.label) }
        }
        return result
    }

    private static func resolveWithHelper(_ source: DiscSource, helper: URL) throws -> DiscSource {
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--disc-probe", source.root.path]
        let out = Pipe()
        defer { try? out.fileHandleForReading.close() }   // (Left alone it stays open until the asking thread is done: one more per disc looked at.)
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw DiscError.helperFailed(error.localizedDescription) }
        let deadline = Date().addingTimeInterval(helperTimeout)
        while process.isRunning {
            if Date() > deadline { process.terminate(); throw DiscError.damaged("checking it took too long") }
            usleep(10_000)
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw DiscError.damaged("it could not be read safely")
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard let report = try? JSONDecoder().decode(DiscProbeReport.self, from: data), let kind = report.kind else {
            throw DiscError.notADisc(source.opened.lastPathComponent)
        }
        var result = source
        result.kind = kind
        if let label = report.label, !label.isEmpty { result.name = DVDStream.prettify(label) }
        return result
    }
}

/// What `--disc-probe` prints.
struct DiscProbeReport: Codable {
    var kind: DiscKind?
    var label: String?
    var titles: Int
}
