import AppKit
import Foundation
import Observation

/// One recording in progress.
@MainActor
@Observable
final class RecordingSession: Identifiable {
    enum Kind: Equatable {
        /// A live source: the incoming packets are written as they arrive.
        case live
        /// A file or a stream with a length: the part between the start mark and the stop mark is copied out.
        case clip(from: Double)
    }

    let id = UUID()
    let kind: Kind
    let sourceURL: URL
    let title: String
    let started = Date()
    /// The folder looked up when the recording started (a recording of a file names its copy from it without asking the drive again).
    fileprivate var folder: URL?
    /// The time limit of the settings for a camera or screen recording, in seconds (0: none).
    fileprivate var stopAfter = 0.0
    fileprivate(set) var failure: String?
    fileprivate var recorder: LiveRecorder?
    /// A camera, screen or microphone window: the pictures and sound go to the system's hardware encoders (LiveFileRecorder).
    fileprivate var liveFile: LiveFileRecorder?
    fileprivate weak var liveEngine: LiveEngine?
    fileprivate(set) var outputName: String?
    /// The closed-caption channels the window knew of when the recording started (a recording is a packet copy, so they stay; checked at the end).
    fileprivate var expectedCaptions: [CaptionChannel] = []
    /// A recording of a file: where the player last was in that file, the furthest it got, and the end of the video when it got there. The player
    /// cannot be asked once it shows something else or its window is gone.
    fileprivate var position = 0.0
    fileprivate var furthest = 0.0
    fileprivate var reachedEnd: Double?

    init(kind: Kind, sourceURL: URL, title: String) {
        self.kind = kind
        self.sourceURL = sourceURL
        self.title = title
        if case .clip(let from) = kind { position = from; furthest = from }
    }
}

/// Playback ▸ Record. One recording per player window; the red indicator and the menu read this.
@MainActor
@Observable
final class RecordingRegistry {
    static let shared = RecordingRegistry()

    private(set) var sessions: [ObjectIdentifier: RecordingSession] = [:]
    @ObservationIgnored private var models: [ObjectIdentifier: WeakModel] = [:]
    @ObservationIgnored private var watchdog: Timer?
    /// The last place a recording was saved (for "Show Recording in Finder"); background recordings set it too.
    var lastRecording: URL?
    @ObservationIgnored var queue: ConversionQueue { ConversionQueue.shared }
    /// Replaced in tests.
    @ObservationIgnored var preferences = ExportPreferences.shared
    /// Replaced in tests: the clock of the time limit.
    @ObservationIgnored var now: () -> Date = Date.init

    /// Recordings of files handed to the conversion queue (Quit makes the ones still unfinished itself).
    @ObservationIgnored private var saving: [ConversionJob] = []
    /// How long Quit waits for one of those copies (no re-encoding, so usually a few seconds).
    static let quitCopyTimeout: TimeInterval = 60

    func isSavingRecording(_ job: ConversionJob) -> Bool { saving.contains { $0.id == job.id } }

    private final class WeakModel { weak var model: PlayerModel?; init(_ m: PlayerModel) { model = m } }

    func session(for model: PlayerModel) -> RecordingSession? { sessions[ObjectIdentifier(model)] }
    func isRecording(_ model: PlayerModel) -> Bool { session(for: model) != nil }

    /// Why Record is off for this model, or nil when it can start.
    func unavailableReason(for model: PlayerModel) -> String? {
        if model.isLive {
            guard let engine = model.liveEngine, engine.startInfo != nil, model.status == .ready else { return "Wait for the source to start" }
            return nil
        }
        guard model.hasMedia, model.url != nil else { return MenuReasons.noVideo }
        return nil
    }

    func toggle(_ model: PlayerModel) {
        if isRecording(model) { stop(model) } else { start(model) }
    }

    // MARK: Start

    func start(_ model: PlayerModel) {
        if model.isLive { return startLive(model) }
        guard !isRecording(model), let url = model.url else { return }
        let key = ObjectIdentifier(model)
        let live = (model.info?.duration ?? model.duration) <= 0 || !(model.duration.isFinite)
        let session = RecordingSession(kind: live ? .live : .clip(from: model.currentTime), sourceURL: url, title: model.title)
        session.expectedCaptions = model.embeddedCaptionChannels
        let captionNote = Self.captionPlan(for: model)?.note
        Task { @MainActor in
            // Copy protection first: nothing is opened for writing until it is clear.
            if let why = await Self.protectionReason(for: model, url: url) { Self.tell(why, window: model.windowController?.window); return }
            let folder: URL
            do { folder = try await preferences.preparedRecordingFolder() } catch {
                Self.tell(error.localizedDescription, window: model.windowController?.window)
                return
            }
            // The drive may have taken its time: the window may show something else by now.
            guard sessions[key] == nil, model.url == url else { return }
            session.folder = folder
            if live {
                let base = ConvertNaming.recordingBase(model.title)
                let recorder = LiveRecorder(source: url, folder: folder, baseName: base, container: preferences.liveContainer)
                preferences.applyRecordingLimits(to: recorder)
                session.recorder = recorder
                recorder.onStarted = { error in
                    guard let error else { return }
                    Task { @MainActor in self.abort(key, message: error.localizedDescription, window: model.windowController?.window) }
                }
                recorder.onFinished = { result in
                    Task { @MainActor in self.liveFinished(key, result: result, recorder: recorder) }
                }
                sessions[key] = session
                models[key] = WeakModel(model)
                recorder.start()
            } else {
                sessions[key] = session
                models[key] = WeakModel(model)
            }
            // A rewound live stream: what is recorded is what arrives, not the earlier picture on screen.
            let rewound = live && model.liveTimeline?.kind == .timeShift && !model.isAtLiveEdge
            let words = rewound ? "Recording the live broadcast, not the rewound picture" : "Recording"
            let note = captionNote.map { "\(words). \($0)" }
            model.flash(symbol: "record.circle", text: note ?? words, duration: note == nil && !rewound ? 1.4 : 2.4)
            startWatchdog()
        }
    }

    /// What a recording does to the closed captions of what is playing: a packet-for-packet copy (a live source) or a stream copy into Matroska (a clip),
    /// so they stay (nil when the video has none). The files are checked after the recording ends.
    static func captionPlan(for model: PlayerModel) -> CaptionCarrying.Plan? {
        guard model.hasEmbeddedClosedCaptions, let codec = model.info?.primaryVideo?.codecName else { return nil }
        let plan = CaptionCarrying.plan(sourceCarriesCaptions: true, videoCodec: codec, outputContainer: "mkv", path: .streamCopy)
        return plan.outcome == .nothingToKeep ? nil : plan
    }

    /// After a recording: the saved file is read again and must hold every channel the window knew of. Off the main actor (it reads the file).
    private static func captionOutcome(of output: URL, expected: [CaptionChannel]) async -> String? {
        guard !expected.isEmpty else { return nil }
        let ok = await Task.detached(priority: .utility) { CaptionCarrying.verify(output: output, expected: expected) }.value
        return ok ? "Closed captions kept" : "Closed captions missing from the file"
    }

    private static func protectionReason(for model: PlayerModel, url: URL) async -> String? {
        if let native = model.engine as? NativeEngine {
            if let protected = try? await native.asset.load(.hasProtectedContent), protected { return ProtectionCheck.message }
        }
        if await ProtectionCheck.remotePlaylistIsProtected(url) { return ProtectionCheck.message }
        return nil
    }

    /// Replaced in tests: shows the alert that has no window and waits for OK.
    static var waitForOK: (@MainActor (NSAlert) -> Void)?

    /// A sheet on `window`. Without one, or when it is closed by now, an alert of its own, started from the run loop and not from inside the task that
    /// asks: the main queue (a film in another window, other recordings) goes on being served while it waits for OK.
    static func tell(_ text: String, window: NSWindow?, title: String = "Cannot record") {
        let host = window?.isVisible == true ? window : nil
        // A debug run or a test has no one to press OK: say it on stderr and go on (a modal alert there stops the whole run).
        if host == nil, waitForOK == nil, StateIsolation.isActive { FileHandle.standardError.write(Data("\(title): \(text)\n".utf8)); return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        if let host { alert.beginSheetModal(for: host); return }
        let wait: @MainActor (NSAlert) -> Void = waitForOK ?? { _ = $0.runModal() }
        RunLoop.main.perform { MainActor.assumeIsolated { wait(alert) } }
    }

    private func abort(_ key: ObjectIdentifier, message: String, window: NSWindow?) {
        sessions[key] = nil
        models[key] = nil
        Self.tell(message, window: window)
    }

    /// A camera, capture card, microphone or screen: the same buffers the window shows go to a movie file through the hardware encoders.
    private func startLive(_ model: PlayerModel) {
        guard !isRecording(model), unavailableReason(for: model) == nil, let engine = model.liveEngine, engine.startInfo != nil else { return }
        let question = preferences.askForRecordingFolder()
        if let now = question.answer.now() { return beginLive(model, engine: engine, result: now, of: question) }
        Task { @MainActor in
            let later = await question.answer.later(within: DriveQuestions.limit)
            beginLive(model, engine: engine, result: later, of: question)
        }
    }

    private func beginLive(_ model: PlayerModel, engine: LiveEngine, result: Result<URL, ConvertError>?, of question: ExportPreferences.FolderQuestion) {
        guard !isRecording(model), model.liveEngine === engine, !engine.isFinished, let info = engine.startInfo else { return }
        let key = ObjectIdentifier(model)
        let folder: URL
        do { folder = try preferences.folder(from: result, of: question) } catch {
            Self.tell(error.localizedDescription, window: model.windowController?.window)
            return
        }
        let title = model.title
        let recorder = LiveFileRecorder(folder: folder, baseName: ConvertNaming.recordingBase(title), audioOnly: !info.hasVideo)
        recorder.expectsSound = info.hasAudio && info.hasVideo
        let session = RecordingSession(kind: .live, sourceURL: URL(string: "reel-live://\(UUID().uuidString)")!, title: title)
        session.liveFile = recorder
        session.liveEngine = engine
        session.stopAfter = Double(min(preferences.recordStopMinutes, ExportPreferences.maximumMinutes)) * 60
        recorder.sourceStandsStill = info.kind == .screen
        engine.addSink(recorder)
        if info.kind == .screen, let picture = engine.currentPicture { recorder.handOver(picture) }
        sessions[key] = session
        models[key] = WeakModel(model)
        model.flash(symbol: "record.circle", text: "Recording", duration: 1.4)
        startWatchdog()
    }

    private func finishLiveFile(_ key: ObjectIdentifier, session: RecordingSession, because limit: String? = nil) {
        guard let recorder = session.liveFile else { return }
        let model = models[key]?.model
        session.liveEngine?.removeSink(recorder)
        sessions[key] = nil
        models[key] = nil
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
        recorder.stop { result in
            Task { @MainActor in
                switch result {
                case .success(let summary):
                    self.lastRecording = summary.url
                    let saved = "Saved \(summary.url.lastPathComponent)"
                    if let why = summary.stoppedBecause ?? limit { model?.flash(symbol: "record.circle", text: why + " " + saved, duration: 6) }
                    else { model?.flash(symbol: "record.circle", text: saved, duration: 2.4) }
                case .failure(let error):
                    Self.tell(error.localizedDescription, window: model?.windowController?.window)
                }
            }
        }
    }

    // MARK: What the player tells a recording of a file

    /// Called while the player still shows the recorded file.
    func notePosition(_ model: PlayerModel) {
        guard let session = session(for: model), case .clip = session.kind, model.url == session.sourceURL, model.status == .ready else { return }
        session.position = model.currentTime
        session.furthest = max(session.furthest, model.currentTime)
    }

    func noteReachedEnd(_ model: PlayerModel) {
        guard let session = session(for: model), case .clip = session.kind, model.url == session.sourceURL, model.duration > 0 else { return }
        session.reachedEnd = model.duration
    }

    /// The window moved to another video or to nothing, or is closing: the recording of the file ends with what was played of it.
    func playerLeft(_ model: PlayerModel, closing: Bool = false) {
        let key = ObjectIdentifier(model)
        guard let session = sessions[key], case .clip(let from) = session.kind, closing || model.url != session.sourceURL else { return }
        sessions[key] = nil
        models[key] = nil
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
        finishClip(session: session, from: from, to: Self.end(of: session, from: from), model: closing ? nil : model)
    }

    /// Where the recording of a file ends: the end of the video if it was reached, else where the player is, else (it went back before the start) the
    /// furthest it got.
    private static func end(of session: RecordingSession, from: Double) -> Double {
        clipEnd(from: from, position: session.position, furthest: session.furthest, reachedEnd: session.reachedEnd)
    }

    static func clipEnd(from: Double, position: Double, furthest: Double, reachedEnd: Double?) -> Double {
        if let reachedEnd { return max(reachedEnd, position) }
        return position >= from + 0.5 ? position : furthest
    }

    // MARK: Stop

    /// Quit from the menu or at log out: recordings of files still open end here and join the queue, and every copy not yet made is handed
    /// back to be waited for. Camera and stream recordings are closed by `stopAllForQuit`, afterwards.
    func queueForQuit() -> [ConversionJob] {
        for (key, session) in sessions {
            guard case .clip(let from) = session.kind else { continue }
            if let model = models[key]?.model { notePosition(model) }
            sessions[key] = nil
            models[key] = nil
            finishClip(session: session, from: from, to: Self.end(of: session, from: from), model: nil)
        }
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
        return saving.filter { $0.state.isActive }
    }

    /// Quit Now: the copies not yet made are given up (the queue removes their partial files).
    func abandonSaving() { saving = [] }

    /// The wait for each camera or stream recorder that has been told to end at quit, and when they were told.
    private var recorderWaits: [(TimeInterval) -> Void] = []
    private var closingSince: Date?

    /// Quit: camera and stream recordings are told to end, without waiting; `stopAllForQuit` waits for them.
    func askRecordersToStop() {
        for (key, session) in sessions {
            guard case .live = session.kind else { continue }
            if let recorder = session.liveFile {
                session.liveEngine?.removeSink(recorder)
                let done = DispatchSemaphore(value: 0)
                recorder.stop { _ in done.signal() }
                recorderWaits.append { _ = done.wait(timeout: .now() + $0) }
            } else if let recorder = session.recorder {
                recorder.requestStop()
                recorderWaits.append { _ = recorder.stop(timeout: $0) }
            }
            closingSince = closingSince ?? Date()
            sessions[key] = nil
            models[key] = nil
        }
    }

    /// Quit: every recording that writes a file is closed properly (a movie file cut off without its ending cannot be opened). The camera and
    /// stream recorders all close side by side and have one limit between them, counted from when they were told.
    func stopAllForQuit(timeout: TimeInterval = 8) {
        askRecordersToStop()
        // Recordings of files already waiting in the queue would be cancelled with it: they are taken out and made here.
        var copies = queue.withdraw(saving, timeout: timeout)
        saving = []
        for (key, session) in sessions {
            if case .clip(let from) = session.kind {
                if let model = models[key]?.model { notePosition(model) }
                let to = Self.end(of: session, from: from)
                if to - from >= 0.5 {
                    var request = clipRequest(session: session, from: from, to: to)
                    request.destination = Self.free(request.destination, besides: copies.map(\.destination))
                    copies.append(request)
                }
            }
            sessions[key] = nil
            models[key] = nil
        }
        watchdog?.invalidate(); watchdog = nil
        let end = (closingSince ?? Date()).addingTimeInterval(timeout)
        for wait in recorderWaits { wait(max(0, end.timeIntervalSinceNow)) }
        recorderWaits = []
        closingSince = nil
        for request in copies { Self.makeNow(request, timeout: Self.quitCopyTimeout) }
    }

    /// `url`, or the same name with a number, when another copy still to be made is going to take it (no file is there yet to show it).
    private static func free(_ url: URL, besides planned: [URL]) -> URL {
        let taken = Set(planned.map { $0.lastPathComponent.lowercased() })
        var candidate = url, number = 2
        while taken.contains(candidate.lastPathComponent.lowercased()) || FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) (\(number)).\(url.pathExtension)")
            number += 1
        }
        return candidate
    }

    /// The copy of a recording made before the process leaves. The caller waits.
    private static func makeNow(_ request: ConvertRequest, timeout: TimeInterval) {
        // The job may have written its file just now.
        if request.replaceable == .nothing, FileManager.default.fileExists(atPath: request.destination.path) { return }
        let interrupt = IOInterruptToken()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            defer { done.signal() }
            _ = FFmpeg.configure
            do {
                let info = try MediaProbe.forConverting(request.source, interrupt: interrupt)
                let size = (try? request.source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: size)
                _ = try MediaConverter(request: request, info: info, plan: plan, interrupt: interrupt).run()
            } catch {
                FileHandle.standardError.write(Data("Could not save the recording while quitting: \(error.localizedDescription)\n".utf8))
            }
        }
        thread.name = "reel.record.quit"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 << 20
        thread.start()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            interrupt.cancel()
            _ = done.wait(timeout: .now() + 5)
        }
    }

    func stop(_ model: PlayerModel) {
        let key = ObjectIdentifier(model)
        guard let session = sessions[key] else { return }
        switch session.kind {
        case .live:
            if session.liveFile != nil { finishLiveFile(key, session: session) } else { session.recorder?.requestStop() }   // liveFinished() reports
        case .clip(let from):
            notePosition(model)
            sessions[key] = nil
            models[key] = nil
            let to = Self.end(of: session, from: from)
            finishClip(session: session, from: from, to: to, model: model, showingWindow: true)
        }
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
    }

    private func finishClip(session: RecordingSession, from: Double, to: Double, model: PlayerModel?, showingWindow: Bool = false) {
        guard to - from >= 0.5 else {
            model?.flash(symbol: "record.circle", text: "Recording too short", duration: 1.6)
            return
        }
        let request = clipRequest(session: session, from: from, to: to)
        saving.removeAll { $0.state.isFinal }
        let job = queue.enqueue(request, title: "Recording of \(session.title)")
        saving.append(job)
        lastRecording = request.destination
        model?.flash(symbol: "record.circle", text: "Saving the recording", duration: 1.6)
        if showingWindow { ConversionsWindow.show() } else { showWindowIfItFails(job) }
    }

    /// Nobody pressed anything, so nothing comes up over what is playing; a copy that fails is shown.
    private func showWindowIfItFails(_ job: ConversionJob) {
        withObservationTracking { _ = job.state } onChange: {
            Task { @MainActor in
                if case .failed = job.state {
                    if !QuitSaving.shared.isWaiting { ConversionsWindow.show() }
                } else if !job.state.isFinal {
                    self.showWindowIfItFails(job)
                }
            }
        }
    }

    private func clipRequest(session: RecordingSession, from: Double, to: Double) -> ConvertRequest {
        // Nothing is asked of the drive here (the main thread, also at Quit): the name carries the time to the second, and the converter picks a
        // free one and makes the folder again if it is gone.
        let folder = session.folder ?? preferences.shownRecordingFolder
        let destination = folder.appendingPathComponent(ConvertNaming.sanitized(ConvertNaming.recordingBase(session.title))).appendingPathExtension("mkv")
        var request = ConvertRequest(source: session.sourceURL, destination: destination, preset: .keepQuality)
        request.container = .matroska
        request.from = from
        request.to = to
        request.isClip = true
        request.makesFolder = true
        request.title = "Recording of \(session.title)"
        request.replaceable = .nothing
        return request
    }

    /// `recorder` is the one that ended.
    func liveFinished(_ key: ObjectIdentifier, result: Result<LiveRecorder.Summary, Error>, recorder: LiveRecorder) {
        let model = models[key]?.model
        let expected = sessions[key]?.expectedCaptions ?? []
        sessions[key] = nil
        models[key] = nil
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
        switch result {
        case .success(let summary):
            lastRecording = summary.url
            var text = "Saved \(summary.url.lastPathComponent)"
            if summary.parts.count > 1 { text += " and \(summary.parts.count - 1) more part\(summary.parts.count == 2 ? "" : "s")" }
            if let why = summary.stoppedBecause { text = why + " " + text }
            model?.flash(symbol: "record.circle", text: text, duration: summary.stoppedBecause == nil ? 2.4 : 4)
            if !expected.isEmpty {
                Task { @MainActor in
                    if let line = await Self.captionOutcome(of: summary.url, expected: expected) { model?.flash(symbol: "captions.bubble", text: line, duration: 2.4) }
                }
            }
        case .failure(let error):
            if let e = error as? ConvertError, e == .cancelled { return }
            // Ended by an error after it had written: the file is kept, so it is not "cannot record" and it can be shown.
            let kept = recorder.packetsWritten > 0 ? recorder.parts.first : nil
            if let kept { lastRecording = kept }
            Self.tell(error.localizedDescription, window: model?.windowController?.window, title: kept == nil ? "Cannot record" : "The recording stopped early")
        }
    }

    // MARK: Watching the player

    /// A recording ends when its window goes away or the player moves to another video.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func check() {
        for (key, session) in sessions {
            let model = models[key]?.model
            // A live source recording ends when its window goes away or shows something else.
            if let model { notePosition(model) }
            // A recorder that can write no more ends the recording too.
            session.liveFile?.checkStalled()
            if session.liveFile != nil, session.stopAfter > 0, now().timeIntervalSince(session.started) >= session.stopAfter {
                finishLiveFile(key, session: session, because: String(format: "It reached the time limit you set (%@).", TimeFormatting.clock(session.stopAfter)))
                continue
            }
            let left = session.liveFile != nil ? (model == nil || model?.liveEngine !== session.liveEngine || session.liveEngine?.isFinished != false || session.liveFile?.failure != nil) : (model == nil || model?.url != session.sourceURL)
            if left {
                switch session.kind {
                case .live: if session.liveFile != nil { finishLiveFile(key, session: session) } else { session.recorder?.requestStop() }
                case .clip(let from):
                    sessions[key] = nil
                    models[key] = nil
                    // The player has left the video: the clip runs to the end of what was played of it.
                    finishClip(session: session, from: from, to: Self.end(of: session, from: from), model: model)
                }
            }
        }
        if sessions.isEmpty { watchdog?.invalidate(); watchdog = nil }
    }

    /// For `--snapshot --export-only`: shows the red mark without opening anything for writing.
    func beginForSnapshot(_ model: PlayerModel, kind: RecordingSession.Kind = .clip(from: 0)) {
        guard let url = model.url ?? (model.isLive ? URL(string: "reel-live://snapshot") : nil) else { return }
        sessions[ObjectIdentifier(model)] = RecordingSession(kind: kind, sourceURL: url, title: model.title)
    }

    func endForSnapshot(_ model: PlayerModel) { sessions[ObjectIdentifier(model)] = nil }

    func showLastRecordingInFinder() {
        guard let lastRecording else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastRecording])
    }
}
