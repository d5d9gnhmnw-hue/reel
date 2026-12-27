import AppKit
import Foundation

/// `Reel --quit-test SOURCE OUTDIR`: stands in for an owner who is converting a file and recording a camera when Reel is asked to quit.
/// It queues a conversion of SOURCE into OUTDIR, records a synthetic camera into OUTDIR/rec, prints `ready` once both are running and then
/// waits for the quit request (SIGTERM). Nothing real is touched: defaults are in memory (listed in StateIsolation).
enum QuitReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--quit-test"), i + 2 < args.count else { return false }
        let source = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2], isDirectory: true)
        let rec = out.appendingPathComponent("rec", isDirectory: true)
        try? FileManager.default.createDirectory(at: rec, withIntermediateDirectories: true)
        Task { @MainActor in
            ExportPreferences.shared.chooseRecordingFolder(rec)
            var request = ConvertRequest(source: source, destination: out.appendingPathComponent("converted.mp4"), preset: .appleHEVC)
            request.container = .mp4
            let job = ConversionQueue.shared.enqueue(request)
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.startLive(backend: FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: true, title: "Test Camera"), request: LiveRequest(kind: .camera, title: "Test Camera"))
            let deadline = Date().addingTimeInterval(15)
            while !(model.status == .ready && model.isPlaying), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            RecordingRegistry.shared.start(model)
            while job.progress.seconds < 0.5, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .seconds(1.5))
            print("ready conversion=\(job.state == .running ? "running" : "\(job.state)") recording=\(RecordingRegistry.shared.isRecording(model) ? "yes" : "no")")
            fflush(stdout)
            _ = model   // kept alive until the process ends
            try? await Task.sleep(for: .seconds(120))
            exit(3)
        }
        return true
    }
}

/// Everything a quit must end, in one place so the menu quit and the SIGTERM quit cannot differ: recordings are closed properly, background
/// recordings stop, conversions are cancelled (their partial files go), streams to the network, a TV (DLNA) or a Chromecast end (the receiver is told to
/// stop instead of being left with an address nobody answers), and the rewind-buffer folders are removed.
@MainActor
enum QuitCleanup {
    /// Ends every stream the windows have on: the web server closes, a TV or Chromecast is told to stop. Returns how many windows had one.
    /// The stop messages go out on background tasks, so when a receiver was involved the quit waits a moment (at most `settle` seconds) for them to leave.
    @discardableResult
    static func stopStreams(in models: [PlayerModel]? = nil, settle: Double = 0.4) -> Int {
        let all = models ?? WindowManager.shared.controllers.map(\.model)
        var receivers = 0, stopped = 0
        for model in all {
            let state = model.streamState
            guard state.isActive || state.cast.isActive || state.dlna.isActive else { continue }
            if state.cast.isActive || state.dlna.isActive { receivers += 1 }
            model.stopStreaming()
            stopped += 1
        }
        if receivers > 0, settle > 0 { Thread.sleep(forTimeInterval: settle) }
        return stopped
    }

    static func run() {
        stopStreams()
        // The SIGTERM path leaves through `exit`, which posts no "will terminate": the places are written here.
        WindowManager.shared.controllers.forEach { $0.model.saveResumePoint() }
        // The last places of titles go to their server, or to disk where it does not answer: a second at most.
        SourceItems.flush(within: 1)
        PlexHouse.finishLeaving()
        // "Watched" is written a moment after the video ends; quitting within that moment must not lose it.
        LibraryHistory.shared.saveNow()
        BatchWork.endAllAndWait()
        // Every recorder is told to end before any is waited for: they close side by side, within one limit.
        RecordingRegistry.shared.askRecordersToStop()
        BackgroundRecordings.shared.stopAllForQuit()
        RecordingRegistry.shared.stopAllForQuit()
        ConversionQueue.shared.cancelAllAndWait()
        EditWork.endAllAndWait()
        TimeShiftFolders.removeAllMine()
        // Last, so that recordings are closed first: streams still ending are given their time.
        StreamTeardown.wait(limit: 5)
    }
}

/// Asked to quit by the system (SIGTERM, which is what logging out or `kill` sends): the same clean-up as Quit in the menu.
@MainActor
enum QuitSignals {
    private static var source: DispatchSourceSignal?
    static func install() {
        guard source == nil else { return }
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        s.setEventHandler { MainActor.assumeIsolated { QuitCleanup.run(); exit(0) } }
        s.resume()
        source = s
    }
}
