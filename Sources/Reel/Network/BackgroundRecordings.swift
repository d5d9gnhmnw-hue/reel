import Foundation
import Observation

/// File ▸ Open URL… ▸ Record in Background: a network stream is copied into the recording folder without opening a window or playing a sound.
/// The same packet-copy recorder the player's Record uses (so the same protection check, reconnects and the owner's time, size and part limits).
/// Shown in the Conversions list while it runs and stopped from there or from Playback ▸ Stop Background Recordings.
@MainActor
@Observable
final class BackgroundRecordings {
    static let shared = BackgroundRecordings()

    struct Entry: Identifiable {
        let id = UUID()
        /// The address without a login or secret: all the owner ever sees.
        let shown: String
        let recorder: LiveRecorder
        let started = Date()
    }

    private(set) var entries: [Entry] = []
    /// The last thing worth telling: "Saved …", the reason a recording stopped by itself, or why one could not start.
    private(set) var message: String?
    /// Opened for tests and the debug flag: where recorders are made and what the sources are.
    @ObservationIgnored var preferences: ExportPreferences = .shared

    var isActive: Bool { !entries.isEmpty }
    /// How far back "Record from 30 Seconds Ago" reaches, and the most memory the kept stretch may use (the oldest packets go first).
    static let preRollSeconds = 30.0
    var isListening: Bool { entries.contains { $0.recorder.isListening } }
    /// What the listening holds right now: "Keeping the last 30 s of station (4.2 MB in memory)", or nil.
    var listeningText: String? {
        guard let e = entries.first(where: { $0.recorder.isListening }) else { return nil }
        return String(format: "Keeping the last %.0f s of %@ (%@ in memory, at most %@)", e.recorder.bufferedSeconds, e.shown,
                      ConvertEstimate.describe(bytes: e.recorder.bufferedBytes), ConvertEstimate.describe(bytes: e.recorder.preRollMaxBytes))
    }

    /// "Recording in the background: station (host) · 2 min", or nil.
    var statusText: String? {
        if let listening = listeningText, entries.count == 1 { return listening }
        guard let first = entries.first else { return nil }
        let seconds = Int(Date().timeIntervalSince(first.started))
        var text = "Recording in the background: \(first.shown) · \(seconds / 60) min \(seconds % 60) s"
        if entries.count > 1 { text += " +\(entries.count - 1) more" }
        return text
    }

    /// Starts recording `requested`. Returns the reason it could not start (plain words), or nil when it is running.
    @discardableResult
    func start(_ requested: URL, preRoll: Double = 0) async -> String? {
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
        do { folder = try preferences.preparedRecordingFolder() } catch { return fail(error.localizedDescription) }
        let recorder = LiveRecorder(source: source, folder: folder, baseName: ConvertNaming.recordingBase(NetworkSource.displayName(url)), container: preferences.liveContainer)
        preferences.applyRecordingLimits(to: recorder)
        recorder.preRollSeconds = preRoll
        let entry = Entry(shown: NetworkSource.redacted(url), recorder: recorder)
        recorder.onStarted = { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.remove(entry.id); _ = self?.fail(NetworkSource.redactLogLine(error.localizedDescription)) }
        }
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
    func keepLastSeconds(_ url: URL) async -> String? { await start(url, preRoll: Self.preRollSeconds) }

    /// "Record from 30 Seconds Ago": the kept stretch is written, then the recording goes on until stopped. False when nothing was listening.
    @discardableResult
    func recordKept() -> Bool {
        let listening = entries.filter { $0.recorder.isListening }
        for e in listening { e.recorder.beginRecording() }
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

    private func remove(_ id: UUID) { entries.removeAll { $0.id == id } }

    private func finished(_ id: UUID, _ result: Result<LiveRecorder.Summary, Error>) {
        remove(id)
        switch result {
        case .success(let summary):
            var text = "Saved \(summary.url.lastPathComponent)"
            if summary.parts.count > 1 { text += " and \(summary.parts.count - 1) more part\(summary.parts.count == 2 ? "" : "s")" }
            if let why = summary.stoppedBecause { text += ". " + why }
            message = text
        case .failure(let error):
            if let e = error as? ConvertError, e == .cancelled { message = "The background recording was stopped. Nothing had been saved yet."; return }
            message = NetworkSource.redactLogLine(error.localizedDescription)
        }
    }
}
