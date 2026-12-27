import AppKit
import Foundation
import Observation

/// File ▸ Open URL… ▸ Record in Background: a network stream is copied into the recording folder without opening a window or playing a sound.
/// The same packet-copy recorder the player's Record uses (so the same protection check, reconnects and the owner's time, size and part limits).
/// Stopped from Playback ▸ Stop Background Recordings, whose help tag says since when it runs. One that fails or loses its stream is told in an alert.
@MainActor
@Observable
final class BackgroundRecordings {
    static let shared = BackgroundRecordings()

    struct Entry: Identifiable {
        let id = UUID()
        /// The address without a login or secret: all the owner ever sees.
        let shown: String
        let recorder: LiveRecorder
        /// When it began to write: for one that kept the last seconds first, when it was told to record.
        fileprivate(set) var started = Date()
    }

    private(set) var entries: [Entry] = []
    /// The last thing worth telling: "Saved …", the reason a recording stopped by itself, or why one could not start.
    private(set) var message: String?
    /// Opened for tests and the debug flag: where recorders are made and what the sources are.
    @ObservationIgnored var preferences: ExportPreferences = .shared
    /// Tells the person that a recording failed (title, sentence). Replaced in tests.
    @ObservationIgnored var tell: (String, String) -> Void = BackgroundRecordings.alert

    var isActive: Bool { !entries.isEmpty }
    /// How far back "Record from 30 Seconds Ago" reaches, and the most memory the kept stretch may use (the oldest packets go first).
    static let preRollSeconds = 30.0
    var isListening: Bool { entries.contains { $0.recorder.isListening } }
    /// "Keeping the last 30 seconds of address in memory (at most 268.4 MB)", or nil. Like `statusText` nothing that changes by itself: a menu item's
    /// help is made when the list changes, not when the menu opens.
    var listeningText: String? {
        guard let e = entries.first(where: { $0.recorder.isListening }) else { return nil }
        return String(format: "Keeping the last %.0f seconds of %@ in memory (at most %@)", e.recorder.preRollSeconds, e.shown,
                      ConvertEstimate.describe(bytes: e.recorder.preRollMaxBytes))
    }

    /// "Recording in the background since 8:05 PM: address", or nil.
    var statusText: String? {
        if let listening = listeningText, entries.count == 1 { return listening }
        guard let first = entries.first else { return nil }
        var text = "Recording in the background since \(first.started.formatted(date: .omitted, time: .shortened)): \(first.shown)"
        if entries.count > 1 { text += " +\(entries.count - 1) more" }
        return text
    }

    /// Starts recording `requested`. Returns the reason it could not start (plain words), or nil when it is running.
    @discardableResult
    func start(_ requested: URL, preRoll: Double = 0, program: ShownProgram? = nil) async -> String? {
        if requested.isSourceItem { return fail(MenuReasons.fromPlex + ".") }
        let url = NetworkLogin.adopt(requested)
        StreamHistory.shared.note(url)
        guard !url.isFileURL else { return fail("Only a network address can be recorded in the background. Use Playback ▸ Recording ▸ Start Recording for what is playing.") }
        switch NetworkSource.decision(for: url) {
        case .refused(let why): return fail(why.prefix(1).uppercased() + why.dropFirst() + ".")
        case .unavailable(let why): return fail(why.prefix(1).uppercased() + why.dropFirst() + ".")
        case .allowed: break
        }
        var source = url
        if StreamResolver.needsResolving(url) {
            do { source = try await StreamResolver.resolve(url) } catch { return fail(error.localizedDescription) }
        }
        if await ProtectionCheck.remotePlaylistIsProtected(source) { return fail(ProtectionCheck.message) }
        let folder: URL
        do { folder = try await preferences.preparedRecordingFolder() } catch { return fail(error.localizedDescription) }
        let recorder = LiveRecorder(source: source, folder: folder, baseName: ConvertNaming.recordingBase(NetworkSource.displayName(url)), container: preferences.liveContainer)
        preferences.applyRecordingLimits(to: recorder)
        recorder.preRollSeconds = preRoll
        recorder.shownProgram = program
        let entry = Entry(shown: NetworkSource.redacted(url), recorder: recorder)
        recorder.onFinished = { [weak self] result in
            Task { @MainActor in self?.finished(entry.id, result) }
        }
        entries.append(entry)
        message = nil
        recorder.start()
        return nil
    }

    /// Starts the quiet listening for a stream: nothing is written until `recordKept()`.
    @discardableResult
    func keepLastSeconds(_ url: URL, program: ShownProgram? = nil) async -> String? { await start(url, preRoll: Self.preRollSeconds, program: program) }

    /// The menu's way: the stream in the window, in the program or quality it shows at this moment.
    func keepLastSeconds(of model: PlayerModel) async -> String? {
        guard let url = model.url else { return nil }
        return await keepLastSeconds(url, program: model.shownProgram)
    }

    /// "Record from 30 Seconds Ago": the kept stretch is written, then the recording goes on until stopped. False when nothing was listening.
    @discardableResult
    func recordKept() -> Bool {
        let listening = entries.indices.filter { entries[$0].recorder.isListening }
        // The changed start time also has the menu made again, which would go on offering to stop the listening.
        for i in listening { entries[i].recorder.beginRecording(); entries[i].started = Date() }
        return !listening.isEmpty
    }

    func stop(_ id: UUID) { entries.first { $0.id == id }?.recorder.requestStop() }
    func stopAll() { for entry in entries { entry.recorder.requestStop() } }

    /// Quit: every recorder (writing or only listening) is stopped and waited for, so each file is closed and playable and a listening one leaves nothing.
    /// All are asked first and then waited for with one limit between them, not one each.
    func stopAllForQuit(timeout: TimeInterval = 8) {
        let all = entries
        stopAll()
        let end = Date().addingTimeInterval(timeout)
        for entry in all { _ = entry.recorder.stop(timeout: max(0, end.timeIntervalSinceNow)) }
        entries.removeAll()
    }

    private func fail(_ text: String) -> String {
        message = text
        return text
    }

    private func finished(_ id: UUID, _ result: Result<LiveRecorder.Summary, Error>) {
        // Not in the list: Quit took it out, and nothing is told any more.
        let recorder = entries.first { $0.id == id }?.recorder
        entries.removeAll { $0.id == id }
        switch result {
        case .success(let summary):
            var text = "Saved \(summary.url.lastPathComponent)"
            if summary.parts.count > 1 { text += " and \(summary.parts.count - 1) more part\(summary.parts.count == 2 ? "" : "s")" }
            if let why = summary.stoppedBecause { text += ". " + why }
            message = text
            guard recorder != nil else { return }
            RecordingRegistry.shared.lastRecording = summary.url
            // Nobody chose this end: it may have come in the first minutes of a long recording, with nobody looking.
            if [LiveRecorder.lostMessage, LiveRecorder.missingMessage].contains(where: { summary.stoppedBecause?.contains($0) == true }) { tell("The background recording ended", text); return }
            WindowManager.shared.current?.flash(symbol: "record.circle", text: text, duration: 4)
        case .failure(let error):
            if let e = error as? ConvertError, e == .cancelled { message = "The background recording was stopped. Nothing had been saved yet."; return }
            let why = NetworkSource.redactLogLine(error.localizedDescription)
            message = why
            guard let recorder else { return }
            let kept = recorder.packetsWritten > 0 ? recorder.parts.first : nil
            if let kept { RecordingRegistry.shared.lastRecording = kept }
            tell(kept == nil ? "Cannot record" : "The recording stopped early", why)
        }
    }

    /// A sheet on the front player window, or an alert of its own.
    private static func alert(_ title: String, _ text: String) {
        RecordingRegistry.tell(text, window: WindowManager.shared.current?.windowController?.window, title: title)
    }
}
