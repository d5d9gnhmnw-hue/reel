import Foundation
import Observation

/// Settings ▸ Convert and Record: where recordings go, and whether a finished conversion shows a notification. Kept apart from `Preferences` so the
/// export feature stays in its own files. Tests and debug runs use the in-memory defaults like everything else.
@MainActor
@Observable
final class ExportPreferences {
    static let shared = ExportPreferences(defaults: StateIsolation.defaults)

    private let defaults: UserDefaults

    /// The folder recordings are written to, chosen once. Stored as a bookmark (the folder keeps its identity when it is renamed or moved)
    /// with the path as a fallback.
    private(set) var recordingFolderBookmark: Data?
    private(set) var recordingFolderPath: String?
    var notifyWhenDone: Bool { didSet { defaults.set(notifyWhenDone, forKey: "export.notifyWhenDone") } }
    /// Where Convert and Export Clip start their save panel ("" = next to the original).
    private(set) var exportFolderPath: String
    /// Quality slider start for new conversions, 0...1.
    var defaultQuality: Double { didSet { defaults.set(defaultQuality, forKey: "export.defaultQuality") } }
    /// Recordings of live streams are copied untouched; this is the file type ("ts" or "mkv"). "auto" follows the stream.
    var liveContainer: String { didSet { defaults.set(liveContainer, forKey: "export.liveContainer") } }

    /// A recording of a live stream stops by itself after this many minutes / megabytes (0: no limit), and starts a new file every so many minutes (0: one file).
    var recordStopMinutes: Int { didSet { defaults.set(recordStopMinutes, forKey: "export.recordStopMinutes") } }
    var recordStopMegabytes: Int { didSet { defaults.set(recordStopMegabytes, forKey: "export.recordStopMegabytes") } }
    var recordPartMinutes: Int { didSet { defaults.set(recordPartMinutes, forKey: "export.recordPartMinutes") } }
    /// A damaged or hand-edited setting stays inside what the recorder can turn into microseconds and bytes (a year; ten terabytes).
    static let maximumMinutes = 525_600
    static let maximumMegabytes = 10_000_000
    static let stopMinuteChoices = [0, 15, 30, 60, 120, 240]
    static let stopMegabyteChoices = [0, 500, 1000, 5000, 20000]
    static let partMinuteChoices = [0, 5, 10, 30, 60]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        recordStopMinutes = min(Self.maximumMinutes, max(0, defaults.integer(forKey: "export.recordStopMinutes")))
        recordStopMegabytes = min(Self.maximumMegabytes, max(0, defaults.integer(forKey: "export.recordStopMegabytes")))
        recordPartMinutes = min(Self.maximumMinutes, max(0, defaults.integer(forKey: "export.recordPartMinutes")))
        recordingFolderBookmark = defaults.data(forKey: "export.recordingFolderBookmark")
        recordingFolderPath = defaults.string(forKey: "export.recordingFolderPath")
        notifyWhenDone = defaults.object(forKey: "export.notifyWhenDone") as? Bool ?? true
        exportFolderPath = defaults.string(forKey: "export.exportFolderPath") ?? ""
        let q = defaults.object(forKey: "export.defaultQuality") as? Double ?? 0.6
        defaultQuality = min(max(q, 0), 1)
        liveContainer = defaults.string(forKey: "export.liveContainer") ?? "auto"
    }

    /// The scheduled stop and the part length of this Mac's settings, set on a recorder before it starts.
    func applyRecordingLimits(to recorder: LiveRecorder) {
        recorder.stopAfterSeconds = recordStopMinutes > 0 ? Double(min(recordStopMinutes, Self.maximumMinutes)) * 60 : nil
        recorder.stopAfterBytes = recordStopMegabytes > 0 ? Int64(min(recordStopMegabytes, Self.maximumMegabytes)) * 1_000_000 : nil
        recorder.segmentSeconds = recordPartMinutes > 0 ? Double(min(recordPartMinutes, Self.maximumMinutes)) * 60 : nil
    }

    /// ~/Movies/Reel unless the owner chose another folder.
    nonisolated static var defaultRecordingFolder: URL {
        (FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent(TrialCopy.name("Reel"), isDirectory: true)
    }

    /// The folder as Settings names it: the stored path. The bookmark is not resolved here, because that asks the drive and can take long.
    var shownRecordingFolder: URL { Self.folder(atPath: recordingFolderPath) }

    /// The folder to record into (resolved from the bookmark, else the path, else the default). Asks the drive: recording goes through
    /// `preparedRecordingFolder`, which does so in the background.
    var recordingFolder: URL { Self.resolve(bookmark: recordingFolderBookmark, path: recordingFolderPath) }

    private nonisolated static func folder(atPath path: String?) -> URL {
        if let path, !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return defaultRecordingFolder
    }

    private nonisolated static func resolve(bookmark: Data?, path: String?) -> URL {
        if let bookmark {
            var stale = false
            // A bookmark follows a folder into the Trash, where recordings would be lost with it: the folder is then made again at its old place.
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
               !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) { return url }
        }
        return folder(atPath: path)
    }

    var isDefaultRecordingFolder: Bool { recordingFolderBookmark == nil && (recordingFolderPath ?? "").isEmpty }

    func chooseRecordingFolder(_ url: URL) {
        recordingFolderPath = url.path
        recordingFolderBookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(recordingFolderPath, forKey: "export.recordingFolderPath")
        defaults.set(recordingFolderBookmark, forKey: "export.recordingFolderBookmark")
    }

    func resetRecordingFolder() {
        recordingFolderPath = nil
        recordingFolderBookmark = nil
        defaults.removeObject(forKey: "export.recordingFolderPath")
        defaults.removeObject(forKey: "export.recordingFolderBookmark")
    }

    func rememberExportFolder(_ url: URL) {
        exportFolderPath = url.path
        defaults.set(url.path, forKey: "export.exportFolderPath")
    }

    /// A question to the drive of the recording folder, on its way.
    struct FolderQuestion {
        fileprivate let bookmark: Data?
        let name: String
        let answer: DriveAnswer<Result<URL, ConvertError>>
    }

    /// Resolves, creates and checks the recording folder in the background (a share that is silent or a disk that is asleep can take long).
    func askForRecordingFolder() -> FolderQuestion {
        let bookmark = recordingFolderBookmark, path = recordingFolderPath
        let stored = Self.folder(atPath: path)
        let answer = DriveQuestions.ask(about: stored.path) { () -> Result<URL, ConvertError> in
            DriveQuestions.looking(at: stored)
            return Self.prepare(bookmark: bookmark, path: path)
        }
        return FolderQuestion(bookmark: bookmark, name: stored.lastPathComponent, answer: answer)
    }

    /// The folder of an answered question (nil: the drive did not answer), or a plain sentence.
    func folder(from result: Result<URL, ConvertError>?, of question: FolderQuestion) throws -> URL {
        guard let result else {
            throw ConvertError.failed("The recording folder \(question.name) does not answer. Choose another folder in Settings ▸ Convert and Record.")
        }
        let folder = try result.get()
        // A folder that was renamed or moved: Settings goes on naming the place where the recordings really go.
        if question.bookmark != nil, question.bookmark == recordingFolderBookmark, folder.path != recordingFolderPath {
            recordingFolderPath = folder.path
            defaults.set(folder.path, forKey: "export.recordingFolderPath")
        }
        return folder
    }

    /// Creates the recording folder if needed and returns it, or throws a plain sentence.
    func preparedRecordingFolder() async throws -> URL {
        let question = askForRecordingFolder()
        if let now = question.answer.now() { return try folder(from: now, of: question) }
        return try folder(from: await question.answer.later(within: DriveQuestions.limit), of: question)
    }

    private nonisolated static func prepare(bookmark: Data?, path: String?) -> Result<URL, ConvertError> {
        let folder = resolve(bookmark: bookmark, path: path)
        _ = folder.startAccessingSecurityScopedResource()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(.failed("Reel cannot create the recording folder \(folder.lastPathComponent). Choose another one in Settings ▸ Convert and Record."))
        }
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            return .failure(.failed("Reel cannot save into \(folder.lastPathComponent). Choose another folder in Settings ▸ Convert and Record."))
        }
        return .success(folder)
    }
}
