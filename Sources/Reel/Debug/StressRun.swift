import AppKit
import Darwin
import Foundation

/// `Reel --stress FILE... [--seconds N] [--seed S] [--subtitle FILE] [--quiet-every N] [--only ACTION,...]`
///
/// A seeded "monkey": drives one real `PlayerModel` (and so a real engine, display layer and thumbnail provider) with
/// random user actions 20 to 400 ms apart for N seconds (default 600), while a watchdog on its own thread looks for
///   - the main thread not answering for 3 s (prints `sample <pid> 2`, i.e. every thread's backtrace),
///   - the playback clock standing still for 5 s while the player says it is playing,
///   - a file stuck loading for 10 s, a file that fails to play,
///   - memory, thread count or open file descriptors trending up (last quarter against the second quarter of the run),
///   - a crash (the last actions are written from the signal handler).
/// Every 30 s of actions the monkey goes quiet for 6 s and the clock must advance: that is the check that catches an
/// engine which stopped producing frames while actions kept resetting the clock. All FILEs form one explicit playlist, so
/// next/previous and "open another file mid-load" move between them. Settings are in memory (StateIsolation), nothing is
/// written to ~/Library; audio is muted. On any failure the seed and the last 30 actions are printed; the same seed
/// replays the same action choices (timing jitter between the engine's threads is not replayed).
/// Exit status: 0 clean, 1 failures, 2 usage. A crash dies with its signal.
@MainActor
enum StressRun {
    // MARK: Entry

    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--stress") else { return false }
        var files: [URL] = []
        var j = i + 1
        while j < args.count, !args[j].hasPrefix("--") { files.append(URL(fileURLWithPath: args[j])); j += 1 }
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        guard !files.isEmpty else {
            print("usage: Reel --stress FILE... [--seconds N] [--seed S] [--subtitle FILE]")
            exit(2)
        }
        let config = Config(files: files,
                            seconds: value("--seconds").flatMap(Double.init) ?? 600,
                            seed: value("--seed").flatMap(UInt64.init) ?? UInt64.random(in: 1...999_999),
                            subtitle: value("--subtitle").map { URL(fileURLWithPath: $0) },
                            quietEvery: value("--quiet-every").flatMap(Double.init) ?? 30,
                            only: value("--only").map { Set($0.split(separator: ",").map(String.init)) })
        running = Stress(config)
        running?.start()
        return true
    }

    /// The run lives as long as the process.
    private static var running: Stress?

    struct Config {
        var files: [URL]
        var seconds: Double
        var seed: UInt64
        var subtitle: URL?
        var quietEvery: Double
        /// `--only openAnother,seekMiddle`: restrict the monkey to these actions (to isolate a failure).
        var only: Set<String>?
    }
}

// MARK: - Seeded randomness

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Shared with the watchdog thread

/// What the watchdog may read: copied from the main thread on a 100 ms heartbeat, so the watchdog never touches the
/// main actor's objects.
final class StressVitals: @unchecked Sendable {
    struct Snapshot {
        var beat = Date()
        var playing = false
        var ready = false
        var loading = false
        var failed: String?
        var time = 0.0
        var generation = 0
        var url = ""
    }

    private let lock = NSLock()
    private var snapshot = Snapshot()
    private var clockStillSince = Date()
    private var loadingSince = Date()
    private var lastTime = -1.0
    private var lastGeneration = -1

    func heartbeat(_ s: Snapshot) {
        lock.lock(); defer { lock.unlock() }
        if !(s.playing && s.ready) || abs(s.time - lastTime) > 0.001 || s.generation != lastGeneration { clockStillSince = s.beat }
        if !s.loading || s.generation != lastGeneration { loadingSince = s.beat }
        lastTime = s.time
        lastGeneration = s.generation
        snapshot = s
    }

    func read() -> (Snapshot, clockStill: TimeInterval, loadingFor: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return (snapshot, now.timeIntervalSince(clockStillSince), snapshot.loading ? now.timeIntervalSince(loadingSince) : 0)
    }
}

/// The last actions as one C string, rewritten after every action so the crash handler can print it with write(2).
nonisolated(unsafe) private var crashText = UnsafeMutablePointer<CChar>.allocate(capacity: 8192)
nonisolated(unsafe) private var crashLength = 0

private func installCrashHandler() {
    crashText.initialize(repeating: 0, count: 8192)
    let handler: @convention(c) (Int32) -> Void = { sig in
        let head = "\nSTRESS CRASH: signal \(sig). Last actions (replay with the seed printed at the start):\n"
        head.withCString { _ = write(STDOUT_FILENO, $0, strlen($0)) }
        _ = write(STDOUT_FILENO, crashText, crashLength)
        signal(sig, SIG_DFL)
        raise(sig)
    }
    for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE] { signal(sig, handler) }
}

// MARK: - Process vitals

enum ProcessVitals {
    static func footprintMB() -> Double {
        var usage = rusage_info_current()
        let ok = withUnsafeMutablePointer(to: &usage) { pointer -> Int32 in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, $0) }
        }
        return ok == 0 ? Double(usage.ri_phys_footprint) / 1_048_576 : 0
    }

    static func threads() -> Int {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        return proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size ? Int(info.pti_threadnum) : 0
    }

    static func descriptors() -> Int {
        // With no buffer the call answers with the size of the process's descriptor TABLE, which grows after any burst of opens and never
        // shrinks (a disc soak read 45 then 84 with eight descriptors really open). Asking with a buffer returns the entries in use.
        let size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return 0 }
        let capacity = Int(size) / MemoryLayout<proc_fdinfo>.size + 16
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let bytes = entries.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return bytes > 0 ? Int(bytes) / MemoryLayout<proc_fdinfo>.size : 0
    }
}

// MARK: - The monkey

@MainActor
final class Stress {
    private let config: StressRun.Config
    private var rng: SplitMix64
    private let model = PlayerModel()
    private let vitals = StressVitals()
    private let started = Date()
    private var window: NSWindow?
    private var exportFolder: URL?
    private var conversionCount = 0
    private var host: LayerHostView?

    private var recent: [String] = []
    private var actionCount = 0
    private var counts: [String: Int] = [:]
    private var failures: [String] = []
    private var hangs = 0, stuckClocks = 0, stuckLoads = 0, failedFiles = 0, quietFailures = 0
    private var quiet = false
    private var nextQuiet: Date
    private var pendingWake = false
    private var framesInFlight = 0
    private var samples: [(rss: Double, threads: Int, workers: Int, contexts: Int, fds: Int, disc: Bool, discSeen: Bool, mix: String)] = []
    private var quietChecks = 0
    private var lastTotalFDs = 0
    /// The first disc ever opened adds a one-time step of descriptors and threads (the disc reader's tables and helpers, which stay for the run).
    private var discSeen = false
    private var seenFailedGenerations = Set<Int>()

    init(_ config: StressRun.Config) {
        self.config = config
        rng = SplitMix64(seed: config.seed)
        nextQuiet = Date().addingTimeInterval(config.quietEvery)
    }

    func start() {
        installCrashHandler()
        setvbuf(stdout, nil, _IOLBF, 0)
        let prefs = Preferences.shared
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = config.files.count > 1
        if let forced = ProcessInfo.processInfo.environment["REEL_ENGINE"], let mode = EngineSelector.Mode(rawValue: forced) {
            prefs.engineMode = mode
        }
        model.isMuted = true
        // A small window on this Mac's main screen hosts the picture the way a player window does.
        let frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let hostView = LayerHostView(frame: frame)
        w.contentView = hostView
        w.orderBack(nil)
        window = w
        host = hostView
        print("stress: seed=\(config.seed) seconds=\(Int(config.seconds)) files=\(config.files.count) pid=\(getpid()) engineMode=\(prefs.engineMode)")
        for f in config.files { print("stress: file kind \(f.pathExtension.lowercased())") }

        // Recordings and conversions of a soak go to a scratch folder that is removed at exit (the export settings are in memory like every other).
        let exportScratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-stress-export-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportScratch, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(exportScratch)
        ExportPreferences.shared.chooseRecordingFolder(exportScratch)
        exportFolder = exportScratch

        openFile(config.files[0], via: "initial open")
        model.play()
        startHeartbeat()
        startWatchdog()
        scheduleNext(after: 0.3)
    }

    // MARK: Heartbeat and watchdog

    private func startHeartbeat() {
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let layer = self.model.engine?.layer { self.host?.hostedLayer = layer }
                var s = StressVitals.Snapshot()
                if case .failed(let message) = self.model.status { s.failed = message }
                s.playing = self.model.isPlaying
                s.ready = self.model.status == .ready
                s.loading = self.model.status == .loading
                s.time = self.model.currentTime
                s.generation = self.model.loadGeneration
                s.url = self.model.url?.lastPathComponent ?? ""
                self.vitals.heartbeat(s)
                if let message = s.failed, self.seenFailedGenerations.insert(s.generation).inserted {
                    self.failedFiles += 1
                    self.note("FILE FAILED: \(message) [\(self.model.url?.lastPathComponent ?? "-"), engine \(self.model.engineKind?.rawValue ?? "-")]")
                    for line in self.recent.suffix(12) { print("    " + line) }
                }
            }
        }
    }

    private func startWatchdog() {
        let vitals = vitals
        let pid = getpid()
        let thread = Thread { [weak self] in
            var tick = 0
            var reportedClock = false, reportedLoad = false
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                tick += 1
                let (snap, clockStill, loadingFor) = vitals.read()
                let silence = Date().timeIntervalSince(snap.beat)
                if silence > 3 {
                    StressRun.hangReport(pid: pid, seconds: silence)
                }
                if clockStill > 5, !reportedClock {
                    reportedClock = true
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteStuckClock(still: clockStill, time: snap.time, name: snap.url) } }
                }
                if clockStill < 1 { reportedClock = false }
                if loadingFor > 10, !reportedLoad {
                    reportedLoad = true
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteStuckLoad(for: loadingFor, name: snap.url) } }
                }
                if loadingFor == 0 { reportedLoad = false }
                if tick % 20 == 0 {   // every 5 s
                    let rss = ProcessVitals.footprintMB(), threads = ProcessVitals.threads(), table = DescriptorAccounting.snapshot(), fds = DescriptorAccounting.leakRelevantCount(table), total = table.count
                    let workers = ThreadOwners.decoderWorkers(in: StressRun.threadNames())
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.record(rss: rss, threads: threads, workers: workers, fds: fds, totalFDs: total) } }
                }
            }
        }
        thread.name = "stress-watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: Descriptor accounting (REEL_FD_TRACE=PATH)

    private let fdTracePath = ProcessInfo.processInfo.environment["REEL_FD_TRACE"]
    private var fdTable: [Int32: String] = [:]
    private var fdPeak = 0
    private var fdLastFull = Date()

    private func fdTrace(_ text: String) {
        guard let path = fdTracePath else { return }
        if let handle = FileHandle(forWritingAtPath: path) { handle.seekToEndOfFile(); handle.write(Data((text + "\n").utf8)); try? handle.close() }
        else { try? text.appending("\n").write(toFile: path, atomically: false, encoding: .utf8) }
    }

    /// After every action: the count is read at once and again 0.5 s later (a descriptor made on a queue shows up late); a new high-water
    /// mark logs what appeared and the last actions. Every 10 s the full table is logged grouped by kind and target.
    private func traceDescriptors(after action: String) {
        guard fdTracePath != nil else { return }
        let now = Date()
        let t = String(format: "%.1f", now.timeIntervalSince(started))
        func check(_ label: String) {
            let table = DescriptorAccounting.snapshot()
            if table.count > fdPeak {
                let d = DescriptorAccounting.diff(fdTable, table)
                fdTrace("t+\(t)s \(label) count \(fdTable.count)->\(table.count) (peak was \(fdPeak)) threads=\(ProcessVitals.threads()) file=\(model.url?.lastPathComponent ?? "-") engine=\(model.engineKind?.rawValue ?? "-")")
                for line in d.added { fdTrace("    " + line) }
                for line in d.removed { fdTrace("    " + line) }
                for line in recent.suffix(4) { fdTrace("      recent: " + line) }
                fdPeak = table.count
            }
            fdTable = table
        }
        check("after \(action)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { check("late (0.5 s after \(action))") } }
        if now.timeIntervalSince(fdLastFull) >= 10 {
            fdLastFull = now
            fdTrace("t+\(t)s FULL count=\(fdTable.count) threads=\(ProcessVitals.threads()) :: " + DescriptorAccounting.grouped(fdTable).joined(separator: " | "))
            if let names = StressRun.threadNames() { fdTrace("    threads: " + names.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")) }
        }
    }

    private func record(rss: Double, threads: Int, workers: Int, fds: Int, totalFDs: Int) {
        // The hover-preview decoder (two workers) lives as long as the file is open; it is not the playing file's context.
        lastTotalFDs = totalFDs
        if model.discStream != nil { discSeen = true }
        samples.append((rss, threads, max(0, workers - (model.thumbnailProvider?.decoderWorkers ?? 0)), expectedDecoderContexts(), fds, model.discStream != nil, discSeen, engineMix()))
        if samples.count % 12 == 0 {
            let elapsed = Int(Date().timeIntervalSince(started))
            print(String(format: "stress: t+%ds actions=%d rss=%.0f MB threads=%d fds=%d (all %d) file=%@ time=%.1f/%.1f playing=%@ rate=%.2f",
                         elapsed, actionCount, rss, threads, fds, totalFDs, model.url?.lastPathComponent ?? "-", model.currentTime, model.duration,
                         model.isPlaying ? "yes" : "no", model.rate))
        }
    }

    fileprivate func noteStuckClock(still: TimeInterval, time: Double, name: String) {
        stuckClocks += 1
        note(String(format: "STUCK CLOCK: playing but the clock stayed at %.2f s for %.1f s (%@, engine %@)", time, still, name, model.engineKind?.rawValue ?? "-"))
        failures.append("stuck clock")
        printTrace(engineState: true)
    }

    fileprivate func noteStuckLoad(for seconds: TimeInterval, name: String) {
        stuckLoads += 1
        note(String(format: "STUCK LOAD: still loading after %.1f s (%@)", seconds, name))
        failures.append("stuck load")
        printTrace(engineState: false)
    }

    private func note(_ text: String) {
        print("stress: t+\(String(format: "%.1f", Date().timeIntervalSince(started)))s \(text)")
    }

    private func printTrace(engineState: Bool) {
        print("stress: seed=\(config.seed); last \(recent.count) actions:")
        for line in recent { print("  " + line) }
        if engineState, let hybrid = model.engine as? HybridEngine { print("  engine: \(hybrid.traceLine) | \(hybrid.clockStateLine)") }
    }

    // MARK: Scheduling

    private func scheduleNext(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if Date().timeIntervalSince(started) >= config.seconds { return finish() }
        if quiet { return }
        if Date() >= nextQuiet { return beginQuietWindow() }
        if model.status == .empty {
            // A closed player: the next thing a user does is open a file again.
            openFile(config.files.randomElement(using: &rng)!, via: "reopen after close")
        } else {
            perform(pickAction())
        }
        scheduleNext(after: Double.random(in: 0.02...0.4, using: &rng))
    }

    // MARK: Quiet windows: the clock must run when nobody touches anything

    private func beginQuietWindow(then completion: (() -> Void)? = nil) {
        quiet = true
        // A pending wake from a simulated sleep, a loading file or an ended one must settle first.
        waitUntilSettled(deadline: Date().addingTimeInterval(12)) { [weak self] ok in
            guard let self else { return }
            if !ok {
                self.quietFailures += 1
                self.failures.append("did not settle before a quiet check")
                self.note("QUIET CHECK: the player never became ready (status \(self.model.status))")
                self.printTrace(engineState: true)
                self.endQuietWindow(completion)
                return
            }
            if self.model.status == .empty { self.openFile(self.config.files[0], via: "quiet check open") }
            self.waitUntilSettled(deadline: Date().addingTimeInterval(12)) { _ in
                if !self.model.playIsWanted { self.model.togglePlayPause() }
                if self.model.rate < 0.5 { self.model.rate = 1 }
                let generation = self.model.loadGeneration
                let t0 = self.model.currentTime
                var window = QuietWindow(startTime: t0, now: ProcessInfo.processInfo.systemUptime)
                self.note("quiet check begins at \(String(format: "%.2f", t0)) s in \(self.model.url?.lastPathComponent ?? "-") (rate \(self.model.rate))")
                Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        let now = ProcessInfo.processInfo.systemUptime
                        window.sample(time: self.model.currentTime, now: now)
                        let changedFile = self.model.loadGeneration != generation
                        let atEnd = self.model.duration > 0 && self.model.currentTime >= self.model.duration - 1.0
                        if window.isOver(now: now, changedFile: changedFile) {
                            timer.invalidate()
                            self.quietChecks += 1
                            if window.failed(now: now, changedFile: changedFile, atEnd: atEnd, loopActive: self.model.abLoop.isActive, ready: self.model.status == .ready) {
                                self.quietFailures += 1
                                self.failures.append("clock did not advance in a quiet window")
                                self.note(String(format: "QUIET CHECK FAILED: the clock moved %.2f s in %.1f s while nothing touched the player (playing=%@, still for %.1f s)",
                                                 window.best, window.elapsed(now: now), self.model.isPlaying ? "yes" : "no", window.stillFor(now: now)))
                                self.printTrace(engineState: true)
                            }
                            self.endQuietWindow(completion)
                        }
                    }
                }
            }
        }
    }

    private func endQuietWindow(_ completion: (() -> Void)?) {
        quiet = false
        nextQuiet = Date().addingTimeInterval(config.quietEvery)
        if let completion { completion() } else { scheduleNext(after: 0.2) }
    }

    private func waitUntilSettled(deadline: Date, then done: @escaping (Bool) -> Void) {
        func poll() {
            if !pendingWake, model.status != .loading { return done(true) }
            if case .failed = model.status { return done(true) }
            if Date() > deadline { return done(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { poll() } }
        }
        poll()
    }

    // MARK: Actions

    private enum Action: CaseIterable {
        case togglePlay, seekStart, seekMiddle, seekLastSecond, seekPastEnd, seekNegative, scrub
        case skipForward, skipBackward, speed
        case audioTrack, subtitleTrack, subtitlesOff, subtitleDelay, audioDelay, subtitleFile, nightMode, dialogueBoost, volume, generateSubtitles, translateSubtitles, syncSubtitles, bookmark
        case transcriptToggle, transcriptSearch, transcriptClick
        case loopStart, loopEnd, loopClear, repeatOne, loopToggle
        case next, previous, openAnother, openAnotherMidLoad, closeFile
        case statistics, saveFrame, hover, endHover
        case sleepWake, flushRequired, audioRoute, screenChange, step
        case nextChapter, previousChapter
        case equalizerPreset, equalizerBand, equalizerSwitch, normalizeSwitch, stereoModeChange, outputDeviceChange
        case secondSubtitle, textEncoding, sortPlaylist
        case toggleRecording, tinyConversion
        case openDisc, discTitleStep
        case openFakeCapture, toggleStream
        case framingFit, framingFill, framingZoomIn, framingZoomOut, framingAspect, framingReset
        case projection, music

        var weight: Int {
            switch self {
            case .togglePlay: 8
            case .seekStart, .seekMiddle: 7
            case .seekLastSecond, .seekPastEnd, .seekNegative: 3
            case .scrub: 4
            case .skipForward, .skipBackward: 5
            case .speed: 4
            case .audioTrack, .subtitleTrack: 4
            case .subtitlesOff, .subtitleDelay, .audioDelay, .subtitleFile: 3
            case .nightMode, .dialogueBoost, .volume: 2
            case .generateSubtitles, .translateSubtitles, .syncSubtitles: 1
            case .bookmark: 3
            case .transcriptToggle, .transcriptSearch, .transcriptClick: 2
            case .loopStart, .loopEnd, .loopClear: 3
            case .repeatOne, .loopToggle: 2
            case .next, .previous: 4
            case .openAnother: 2
            case .openAnotherMidLoad: 2
            case .closeFile: 1
            case .statistics: 2
            case .saveFrame: 1
            case .hover, .endHover: 4
            case .sleepWake, .flushRequired, .audioRoute: 2
            case .screenChange, .step: 1
            case .nextChapter, .previousChapter: 3
            case .equalizerPreset, .equalizerBand, .equalizerSwitch, .normalizeSwitch, .stereoModeChange, .outputDeviceChange: 2
            case .secondSubtitle, .textEncoding, .sortPlaylist: 2
            case .toggleRecording, .tinyConversion: 1
            case .openDisc, .discTitleStep: 1
            case .openFakeCapture, .toggleStream: 1
            case .framingFit, .framingFill, .framingZoomIn, .framingZoomOut, .framingAspect, .framingReset: 2
            case .projection: 3
            case .music: 3
            }
        }
    }

    private func pickAction() -> Action {
        let all = config.only.map { names in Action.allCases.filter { names.contains("\($0)") } } ?? Action.allCases
        guard !all.isEmpty else { fatalError("--only names no known action") }
        let total = all.reduce(0) { $0 + $1.weight }
        var roll = Int.random(in: 0..<total, using: &rng)
        for a in all { roll -= a.weight; if roll < 0 { return a } }
        return .togglePlay
    }

    private func record(_ text: String) {
        let line = String(format: "t+%.1fs #%d %@", Date().timeIntervalSince(started), actionCount, text)
        recent.append(line)
        if recent.count > 30 { recent.removeFirst(recent.count - 30) }
        var joined = recent.joined(separator: "\n") + "\n"
        joined = String(joined.suffix(8000))
        joined.withCString { src in
            let n = min(strlen(src), 8000)
            memcpy(crashText, src, n)
            crashLength = n
        }
    }

    private func perform(_ action: Action) {
        defer { traceDescriptors(after: "\(action)") }
        actionCount += 1
        let key = "\(action)"
        counts[key, default: 0] += 1
        let duration = max(model.duration, 0)
        func seekTarget(_ label: String, _ t: Double) { record("seek \(label) \(String(format: "%.2f", t))"); model.seek(to: t) }
        switch action {
        case .togglePlay:
            record("togglePlayPause (playing=\(model.isPlaying))"); model.togglePlayPause()
        case .seekStart:
            seekTarget("near start", Double.random(in: 0...0.5, using: &rng))
        case .seekMiddle:
            seekTarget("middle", Double.random(in: 0...max(0.1, duration), using: &rng))
        case .seekLastSecond:
            seekTarget("last second", max(0, duration - Double.random(in: 0...1, using: &rng)))
        case .seekPastEnd:
            seekTarget("past the end", duration + Double.random(in: 0.1...30, using: &rng))
        case .seekNegative:
            seekTarget("negative", -Double.random(in: 0.1...30, using: &rng))
        case .scrub:
            record("scrub drag")
            model.beginScrub()
            for _ in 0..<Int.random(in: 1...4, using: &rng) { model.scrub(to: Double.random(in: 0...max(0.1, duration), using: &rng)) }
            model.endScrub()
        case .skipForward: record("skip +\(Int(Preferences.shared.skipInterval)) s"); model.skipForward()
        case .skipBackward: record("skip -\(Int(Preferences.shared.skipInterval)) s"); model.skipBackward()
        case .speed:
            let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]
            let r = rates.randomElement(using: &rng)!
            record("speed \(r)x"); model.rate = r
        case .audioTrack:
            let ids = model.audioTracks.map(\.id)
            guard let id = ids.randomElement(using: &rng) else { return record("audio track (none to pick)") }
            record("audio track \(id)"); model.selectAudioTrack(id)
        case .subtitleTrack:
            let ids = model.subtitleTracks.map(\.id)
            guard let id = ids.randomElement(using: &rng) else { return record("subtitle track (none to pick)") }
            record("subtitle track \(id)"); model.selectSubtitleTrack(id)
        case .subtitlesOff:
            record("subtitles off"); model.selectSubtitleTrack(nil)
        case .subtitleDelay:
            let choices: [Double] = [-60, 60, -30, 30, 0, Double.random(in: -5...5, using: &rng), Double.random(in: -60...60, using: &rng)]
            let d = choices.randomElement(using: &rng)!
            record("subtitle delay \(String(format: "%.1f", d))"); model.setSubtitleDelay(d)
        case .audioDelay:
            let choices: [Double] = [-2, 2, 0, Double.random(in: -1...1, using: &rng), Double.random(in: -5...5, using: &rng)]
            let d = choices.randomElement(using: &rng)!
            record("audio delay \(String(format: "%.2f", d))"); model.setAudioDelay(d)
        case .nightMode:
            let on = !model.nightMode
            record("night mode \(on ? "on" : "off")"); model.setNightMode(on)
        case .dialogueBoost:
            let on = !model.dialogueBoost
            record("dialogue boost \(on ? "on" : "off")"); model.setDialogueBoost(on)
        case .volume:
            let choices: [Double] = [0.5, 1, 1.5, 2, 1.01, Double.random(in: 0...2, using: &rng)]
            let v = choices.randomElement(using: &rng)!
            record("volume \(PlayerModel.volumeText(v))"); model.volume = v
            model.isMuted = true   // setting a volume unmutes; the soak stays silent
        case .generateSubtitles:
            // Starts a real on-device run (a stress run uses the in-memory store), or stops the one that is going.
            if model.generated.isRunning { record("generate subtitles: cancel"); model.cancelGeneratingSubtitles() }
            else { record("generate subtitles: start"); model.generateSubtitles(locale: Locale(identifier: "en-US")) }
        case .translateSubtitles:
            // Starts a real on-device translation of the subtitle track in use (English to German, when that pair is installed), or stops the
            // one that is going. With no pair installed, or no text subtitle selected, the start is refused by the model and nothing happens.
            if model.translated.isRunning { record("translate subtitles: cancel"); model.cancelTranslatingSubtitles() }
            else if model.translationSourceResult.source != nil { record("translate subtitles: start"); model.translateSubtitles(from: "en", to: "de") }
            else { record("translate subtitles: no source (\(model.translationSourceResult.reason ?? "-"))") }
        case .syncSubtitles:
            // Listens for real (on device) to line the subtitle in use up with the sound, or stops the run that is going. Refused by the model with
            // no text subtitle selected or no speech model for the language; a finding that is applied is undone half the time.
            if model.subtitleSync.isRunning { record("sync subtitles: cancel"); model.cancelSubtitleSync() }
            else if model.subtitleSync.applied != nil, Bool.random(using: &rng) { record("sync subtitles: undo"); model.undoSubtitleSync() }
            else if model.syncSubtitlesUnavailableReason == nil { record("sync subtitles: start"); model.syncSubtitles(locale: Locale(identifier: "en-US")) }
            else { record("sync subtitles: unavailable (\(model.syncSubtitlesUnavailableReason ?? "-"))") }
        case .bookmark:
            // Bookmarks and Go to Time through the same entry points the menu uses (the in-memory store, so nothing of the owner's is touched).
            let names: [String?] = [nil, "Chase", "  spaced   out ", "😀🏳️‍🌈 emoji", "مرحبا بالعالم", "line\nbreak", String(repeating: "é", count: 90), ""]
            let times = ["+30", "-30", "0", "1:23", "90:00", "1h", "+1h", "-1h", "::5", "1e3", "١٢٣", "1,5m", "+", String(model.duration.rounded(.down))]
            switch Int.random(in: 0..<8, using: &rng) {
            case 0, 1: record("bookmark add"); model.addBookmark(named: names.randomElement(using: &rng)!)
            case 2: record("bookmark remove"); model.removeBookmarkAtPlayhead()
            case 3: record("bookmark next"); model.nextBookmark()
            case 4: record("bookmark previous"); model.previousBookmark()
            case 5: if let item = model.bookmarks.randomElement(using: &rng) { record("bookmark jump"); model.jumpToBookmark(item) } else { record("bookmark jump (none)") }
            case 6: let t = times.randomElement(using: &rng)!; record("go to time \"\(t)\""); model.goToTime(t)
            default: if Int.random(in: 0..<6, using: &rng) == 0 { record("bookmark remove all"); model.removeAllBookmarks() } else { record("bookmark add"); model.addBookmark() }
            }
        case .transcriptToggle:
            // The panel itself is not hosted in a soak; the model side is driven the way the panel's clock would (a read of the selected track).
            record("transcript \(model.showsTranscript ? "hide" : "show")"); model.toggleTranscript(); model.tickTranscript()
        case .transcriptSearch:
            let queries = ["", " ", "the", "a", "e", "line", "ß", "😀", "(", String(repeating: "x", count: 600), "مرحبا"]
            let q = queries.randomElement(using: &rng)!
            record("transcript search \"\(q.prefix(12))\""); model.tickTranscript(); model.transcript.query = q
            if Bool.random(using: &rng) { model.seekToNextTranscriptMatch(forward: Bool.random(using: &rng)) }
        case .transcriptClick:
            model.tickTranscript()
            let count = model.transcript.transcript.count
            if count > 0 { let i = Int.random(in: 0..<count, using: &rng); record("transcript click line \(i)"); model.seekToTranscriptLine(i) } else { record("transcript click (no lines)") }
        case .subtitleFile:
            guard let sub = config.subtitle else { return record("subtitle file (none given)") }
            record("load subtitle file"); model.loadSubtitleFile(sub)
        case .loopStart: record("A-B set A"); model.setLoopStart()
        case .loopEnd: record("A-B set B"); model.setLoopEnd()
        case .loopClear: record("A-B clear"); model.clearLoop()
        case .repeatOne:
            record("repeat mode cycle (now \(model.playlist.repeatMode))"); model.cycleRepeat()
        case .loopToggle: record("loop toggle"); model.toggleLoop()
        case .next: record("next in playlist"); model.openNext()
        case .previous: record("previous in playlist"); model.openPrevious()
        case .nextChapter: record("next chapter (\(model.chapters.count) chapters)"); model.nextChapter()
        case .previousChapter: record("previous chapter (\(model.chapters.count) chapters)"); model.previousChapter()
        case .openAnother:
            let f = config.files.randomElement(using: &rng)!
            openFile(f, via: "open another file")
        case .openAnotherMidLoad:
            let f = config.files.randomElement(using: &rng)!
            openFile(f, via: "open another file")
            // The second open lands while the first is still loading.
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 0.005...0.08, using: &rng)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.quiet else { return }
                    let g = self.config.files.randomElement(using: &self.rng)!
                    self.openFile(g, via: "open again mid-load")
                }
            }
        case .closeFile: record("close"); model.close()
        case .statistics: record("statistics overlay \(model.showsStatistics ? "off" : "on")"); model.toggleStatistics()
        case .saveFrame: saveFrame()
        case .hover: let t = Double.random(in: 0...max(0.1, duration), using: &rng); record("hover thumbnail \(String(format: "%.2f", t))"); model.hoverTimeline(at: t)
        case .endHover: record("hover ends"); model.endHoverTimeline()
        case .framingFit: record("framing fit"); model.setFramingMode(.fit)
        case .framingFill: record("framing fill"); model.setFramingMode(.fill)
        case .framingZoomIn: record("framing zoom in"); model.zoomFramingIn()
        case .framingZoomOut: record("framing zoom out"); model.zoomFramingOut()
        case .framingAspect:
            let aspect = Framing.Aspect.allCases.randomElement(using: &rng)!
            record("framing aspect \(aspect.title)"); model.setAspectOverride(aspect)
        case .framingReset: record("framing reset"); model.resetFraming()
        case .projection: stressProjection()
        case .music: stressMusic()
        case .step: let fwd = Bool.random(using: &rng); record("frame step \(fwd ? "forward" : "back")"); model.stepFrame(forward: fwd)
        case .sleepWake:
            guard let hybrid = model.engine as? HybridEngine else { return record("sleep/wake (native engine: nothing to do)") }
            guard !pendingWake else { return }
            record("system will sleep")
            hybrid.handleSystemWillSleep()
            pendingWake = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 0.1...1.5, using: &rng)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingWake = false
                    self.record("system did wake")
                    (self.model.engine as? HybridEngine)?.handleSystemDidWake()
                }
            }
        case .flushRequired:
            guard let hybrid = model.engine as? HybridEngine else { return record("flush required (native engine: nothing to do)") }
            record("video renderer requires flush"); hybrid.handleVideoRendererRequiresFlush()
        case .audioRoute:
            guard let hybrid = model.engine as? HybridEngine else { return record("audio route change (native engine: nothing to do)") }
            record("audio output configuration changed"); hybrid.handleAudioOutputConfigurationChanged()
        case .equalizerPreset:
            let preset = EqualizerPreset.allCases.randomElement(using: &rng)!
            record("equalizer preset \(preset.title)"); model.preferences.audio.choose(preset)
        case .equalizerBand:
            var curve = model.preferences.audio.equalizer
            let band = Int.random(in: 0..<EqualizerCurve.bandCount, using: &rng)
            let gain = Double(Int.random(in: -24...24, using: &rng)) / 2
            curve.gains[band] = gain; curve.enabled = true
            record("equalizer band \(band) \(gain) dB"); model.preferences.audio.equalizer = curve
        case .equalizerSwitch:
            let on = !model.preferences.audio.equalizer.enabled
            record("equalizer \(on ? "on" : "off")"); model.preferences.audio.equalizer = model.preferences.audio.equalizer.switched(on)
        case .normalizeSwitch:
            let on = !model.preferences.audio.normalizeVolume
            record("normalize volume \(on ? "on" : "off")"); model.preferences.audio.normalizeVolume = on
        case .stereoModeChange:
            let mode = StereoMode.allCases.randomElement(using: &rng)!
            record("stereo mode \(mode.title)"); model.preferences.audio.stereoMode = mode
        case .outputDeviceChange:
            let uids = AudioOutputDevices.shared.devices.map(\.uid) + [nil, "no-such-device"]
            let uid = uids.randomElement(using: &rng)!
            record("output device \(uid ?? "System Default")"); model.preferences.audio.outputDeviceUID = uid
        case .secondSubtitle:
            let ids = model.subtitleTracks.map(\.id) + [nil, "no-such-track"]
            let id = ids.randomElement(using: &rng)!
            record("second subtitle \(id ?? "off")"); model.selectSecondSubtitleTrack(id)
        case .textEncoding:
            let choice = (SubtitleTextEncoding.all.map(Optional.some) + [nil]).randomElement(using: &rng)!
            record("text encoding \(choice?.title ?? "Automatic")"); model.setTextEncoding(choice)
        case .sortPlaylist:
            if Int.random(in: 0..<4, using: &rng) == 0 { record("undo playlist sort"); model.undoPlaylistSort() } else {
                let sort = PlaylistSort.allCases.randomElement(using: &rng)!
                record("sort playlist by \(sort.rawValue)"); model.sortPlaylist(sort)
            }
        case .openDisc:
            // A generated disc fixture (Fixtures/disc, made by tools/make-disc-fixtures.py) opens like any other file, from the folder or the image.
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Fixtures/disc")
            let names = ["dvd-basic", "dvd-basic.iso", "bluray-basic", "dvd-menu", "dvd-menu.iso"].map { root.appendingPathComponent($0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard let disc = names.randomElement(using: &rng) else { return record("open disc (no fixture here)") }
            discSeen = true   // the open finishes a moment later; samples count from the request on
            openFile(disc, via: "open disc")
        case .openFakeCapture:
            // A camera that does not exist (synthetic pictures and sound) takes this window over like a real one would.
            let kind: LiveSourceKind = Int.random(in: 0..<5, using: &rng) == 0 ? .microphone : .camera
            record("open fake \(kind == .microphone ? "microphone" : "camera")")
            counts["open", default: 0] += 1
            model.startLive(backend: FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: true, title: "Stress Camera", kind: kind), request: LiveRequest(kind: kind, title: "Stress Camera"))
        case .toggleStream:
            // Stream to Network on this Mac's loopback address only: a file, a disc or a live source, whatever the window shows, started and stopped.
            let state = model.streamState
            if state.isActive || state.phase == .starting { record("stop stream"); model.stopStreaming(); return }
            guard model.hasMedia else { return record("start stream (nothing open)") }
            // A stream may have to encode, and so does the recording of a live source: one of them at a time.
            if model.liveEngine != nil, RecordingRegistry.shared.isRecording(model) { return record("start stream (a live recording has the encoder)") }
            guard EncoderTurn.take() else { return record("start stream (another run has the video encoder)") }
            record("start stream on 127.0.0.1")
            state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
            state.selectedAddress = "127.0.0.1"
            let target = model
            Task { @MainActor in await target.streamState.start(model: target) }
        case .discTitleStep:
            guard model.discStream != nil else { return record("disc title (not a disc)") }
            let delta = Bool.random(using: &rng) ? 1 : -1
            record("disc title \(delta > 0 ? "next" : "previous")"); model.stepDiscTitle(by: delta)
        case .toggleRecording:
            let on = RecordingRegistry.shared.isRecording(model)
            if !on, model.liveEngine != nil {   // a file is copied, a live source is encoded
                if model.streamState.isActive || model.streamState.phase == .starting { return record("start recording (a stream has the encoder)") }
                guard EncoderTurn.take() else { return record("start recording (another run has the video encoder)") }
            }
            record(on ? "stop recording" : "start recording"); RecordingRegistry.shared.toggle(model)
        case .tinyConversion:
            // Audio only, one at a time and never more than two waiting, so a soak cannot pile up work; files are removed as they finish.
            guard let source = model.url, source.isFileURL, ConversionQueue.shared.jobs.filter({ $0.state.isActive }).count < 2, let folder = exportFolder else { return record("conversion (none started)") }
            for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent.hasPrefix("job-") { try? FileManager.default.removeItem(at: old) }
            conversionCount += 1
            record("conversion \(conversionCount) (audio only)")
            _ = ConversionQueue.shared.enqueue(ConvertRequest(source: source, destination: folder.appendingPathComponent("job-\(conversionCount).m4a"), preset: .audioAAC), title: "Stress \(conversionCount)")
        case .screenChange:
            guard let hybrid = model.engine as? HybridEngine else { return record("screen parameters (native engine: nothing to do)") }
            record("screen parameters changed"); hybrid.handleScreenParametersChanged()
        }
    }

    private func openFile(_ url: URL, via why: String) {
        record("\(why): \(url.lastPathComponent)")
        counts["open", default: 0] += 1
        model.open(url, playlist: config.files.count > 1 ? Playlist.explicit(config.files).jumped(to: url) : nil)
        if Bool.random(using: &rng) { model.play() }
    }

    private func saveFrame() {
        guard model.canExportFrame, let url = model.url, framesInFlight < 2 else { return record("save frame (skipped)") }
        // An HDR still (HEIC) is made by the hardware video encoder too.
        let heic = Bool.random(using: &rng) && EncoderTurn.take()
        let time = model.displayTime
        record("save frame at \(String(format: "%.2f", time)) as \(heic ? "HEIC" : "PNG")")
        framesInFlight += 1
        let info = model.info, kind = model.engineKind
        Task { @MainActor [weak self] in
            defer { self?.framesInFlight -= 1 }
            do {
                let frame = try await FrameExporter.render(url: url, info: info, engine: kind, seconds: time, wantsHDRData: heic)
                if heic, let data = frame.hdrHEIC { _ = data.count } else { _ = FrameExporter.pngData(frame.image) }
            } catch {
                // A frame that cannot be produced (end of file, a file closed meanwhile) is an answer, not a failure here.
            }
        }
    }

    // MARK: End

    private func finish() {
        // One last quiet window: whatever the monkey did, a file left alone must play.
        beginQuietWindow { [weak self] in
            Task { @MainActor in
                await self?.model.engine?.settleStatistics()   // the native engine reads its numbers asynchronously: the report wants the last ones
                self?.report()
            }
        }
    }

    /// Decoder contexts the playing file should hold right now: one for a video on the extended engine (libavcodec decodes, or
    /// hands the frames to VideoToolbox, through one context), none otherwise.
    /// What is playing at this sample: the native engine keeps about 15 more system threads than the extended one, a song fewer than a video.
    private func engineMix() -> String {
        // Nothing open (a failed disc open or a closed file leaves the player empty; the engine kind of the last file lingers): the process
        // holds only its baseline of about 17 threads, so that state is only compared with itself.
        if model.url == nil { return "nothing open" }
        return (model.engineKind?.rawValue ?? "-") + (model.isAudioOnly ? "/sound" : "/picture")
    }

    private func expectedDecoderContexts() -> Int {
        model.engineKind == .extended && model.engine?.statistics().videoCodec != nil ? 1 : 0
    }

    private func trend<T: BinaryFloatingPoint>(_ values: [T]) -> T {
        // Mean of the last quarter minus the mean of the second quarter (the first quarter is warm-up).
        T(DescriptorAccounting.quarterTrend(values.map { Double($0) }))
    }

    private func report() {
        let rss = samples.map(\.rss)
        // Threads by owner: the system's and Reel's own are trended like before; libavcodec's frame-decode workers belong to the file
        // that is open at that moment (16 for one H.264 or HEVC context), so they are judged against the file that is open
        // at that moment (ThreadOwners.persistentExcess), never as a mean that depends on how long a decoding file was open.
        // An open disc holds its own descriptors and threads (reader, helper, libbluray's), so a run that happens to end on a disc would read
        // as a climb. Descriptors and threads are trended inside each kind of state (disc open, no disc) and the worse one counts.
        // The first disc of a run also adds a one-time step that stays (reader tables, a helper), which is not a climb: runs that opened one are
        // judged from that moment on (the discs this soak opens afterwards must add nothing more). Threads are also trended inside each engine
        // mix (picture or sound, which engine), since a sound-only run holds fewer threads than a picture run.
        typealias Sample = (rss: Double, threads: Int, workers: Int, contexts: Int, fds: Int, disc: Bool, discSeen: Bool, mix: String)
        func lateSamples() -> [Sample] { samples.contains { $0.discSeen } ? samples.filter { $0.discSeen } : samples }
        func stateTrend(_ pick: (Sample) -> Double) -> Double {
            let late = lateSamples()
            return max(trend(late.filter { $0.disc }.map(pick)), trend(late.filter { !$0.disc }.map(pick)))
        }
        func threadTrend() -> Double {
            let late = lateSamples()
            return max(ThreadOwners.trendByMix(late.filter { $0.disc }.map { (Double($0.threads - $0.workers), $0.mix) }),
                       ThreadOwners.trendByMix(late.filter { !$0.disc }.map { (Double($0.threads - $0.workers), $0.mix) }))
        }
        let rssTrend = trend(rss), thrTrend = threadTrend(), fdTrend = stateTrend { Double($0.fds) }
        let workerExcess = ThreadOwners.persistentExcess(samples.map { ($0.workers, $0.contexts) })
        var leakNotes: [String] = []
        if rssTrend > 150 { leakNotes.append(String(format: "memory trending up %+.0f MB", rssTrend)) }
        if (rss.max() ?? 0) > 3000 { leakNotes.append("memory above 3 GB") }
        if thrTrend > 8 { leakNotes.append(String(format: "threads trending up %+.0f", thrTrend)) }
        if workerExcess > 0 { leakNotes.append("decoder worker threads trending up (+\(workerExcess) in every late sample: a decoder context outlived its file)") }
        if fdTrend > DescriptorAccounting.trendLimit { leakNotes.append(String(format: "descriptors trending up %+.0f", fdTrend)) }
        let elapsed = Date().timeIntervalSince(started)
        let st = model.engine?.statistics()
        print("stress: ---- result (seed \(config.seed)) ----")
        print(String(format: "stress: minutes=%.1f actions=%d opens=%d quiet-checks=%d", elapsed / 60, actionCount, counts["open"] ?? 0, quietChecks))
        print("stress: action mix: " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        print("stress: hangs=\(hangs) stuck-clocks=\(stuckClocks) stuck-loads=\(stuckLoads) quiet-failures=\(quietFailures) failed-files=\(failedFiles) crashes=0")
        print(String(format: "stress: rss first=%.0f last=%.0f peak=%.0f MB (trend %+.0f) · threads first=%d last=%d peak=%d (trend without decoder workers %+.0f, persistent decoder-worker excess %+d) · fds first=%d last=%d (trend %+.0f; system caches that frameworks open once are not counted, all descriptors at the end: %d)",
                     samples.first?.rss ?? 0, samples.last?.rss ?? 0, rss.max() ?? 0, rssTrend,
                     samples.first?.threads ?? 0, samples.last?.threads ?? 0, samples.map(\.threads).max() ?? 0, thrTrend, workerExcess,
                     samples.first?.fds ?? 0, samples.last?.fds ?? 0, fdTrend, lastTotalFDs))
        if let st { print("stress: end state: dropped=\(st.droppedFrames.map(String.init) ?? "-") late=\(st.lateFrames.map(String.init) ?? "-") video path=\(st.hdr.dynamic.pathSummary) · engine=\(model.engineKind?.rawValue ?? "-")") }
        print("stress: threads per sample (all / without decoder workers / file kind): " + samples.map { "\($0.threads)/\($0.threads - $0.workers)/\($0.mix)" }.joined(separator: " "))
        print("stress: decoder workers per sample (workers/contexts expected): " + samples.map { "\($0.workers)/\($0.contexts)" }.joined(separator: " "))
        print("stress: descriptors per sample (without system caches): " + samples.map { "\($0.fds)" }.joined(separator: " "))
        if fdTrend > DescriptorAccounting.trendLimit { print("stress: descriptors now: " + DescriptorAccounting.grouped(DescriptorAccounting.snapshot()).joined(separator: " | ")) }
        if thrTrend > 8 || workerExcess > 0 { print("stress: threads now, by owner and name: " + StressRun.threadCensus()) }
        failures.append(contentsOf: leakNotes)
        // A request to start a run on a closed engine is refused and counted (HybridEngine.lateStartTotal); a soak that opens and closes
        // thousands of files must never see one.
        print("stress: late starts on closed engines=\(HybridEngine.lateStartTotal)" + (HybridEngine.lateStartTotal > 0 ? " last=\(HybridEngine.lastLateStartEver ?? "-")" : ""))
        if HybridEngine.lateStartTotal > 0 { failures.append("\(HybridEngine.lateStartTotal) late start(s) on a closed engine, last from \(HybridEngine.lastLateStartEver ?? "-")") }
        let ok = failures.isEmpty && failedFiles == 0
        if !ok {
            print("stress: FAIL — " + (failures + (failedFiles > 0 ? ["\(failedFiles) file(s) failed to play"] : [])).joined(separator: "; "))
            printTrace(engineState: false)
        } else {
            print("stress: PASS")
        }
        // A camera recording or a stream still going is ended first: a run must not leave in the middle of an encode.
        RecordingRegistry.shared.stopAllForQuit()
        model.shutdown()
        StreamTeardown.wait(limit: 5)
        exit(ok ? 0 : 1)
    }
}

extension StressRun {
    /// The process's threads by name, with the owner marked: "reel.*" are Reel's own, "av:*" are libavcodec's workers (our decoder
    /// contexts), the rest are the system's. For a failing thread trend.
    nonisolated static func threadCensus() -> String {
        guard let byName = threadNames() else { return "unavailable" }
        let sorted = byName.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        return sorted.map { "\(ThreadOwners.owner(of: $0.key).rawValue):\($0.key)×\($0.value)" }.joined(separator: ", ")
    }

    /// Thread name (empty shown as "(unnamed)") to count, nil when the kernel would not say.
    nonisolated static func threadNames() -> [String: Int]? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        var byName: [String: Int] = [:]
        for i in 0..<Int(count) {
            var name = [CChar](repeating: 0, count: 64)
            if let pt = pthread_from_mach_thread_np(list[i]) { pthread_getname_np(pt, &name, 64) }
            let text = String(cString: name)
            byName[text.isEmpty ? "(unnamed)" : text, default: 0] += 1
            mach_port_deallocate(mach_task_self_, list[i])
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return byName
    }

    /// Watchdog thread, main thread silent: backtraces of every thread, the last actions, then exit 3.
    nonisolated static func hangReport(pid: Int32, seconds: TimeInterval) -> Never {
        print(String(format: "\nSTRESS HANG: the main thread has not answered for %.1f s. Sampling process %d for 2 s:", seconds, pid))
        fflush(stdout)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(pid), "2", "-mayDie"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        if (try? process.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("(could not run /usr/bin/sample)")
        }
        print("STRESS HANG: last actions (seed in the first line of this log):")
        crashText.withMemoryRebound(to: UInt8.self, capacity: crashLength) { p in
            print(String(decoding: UnsafeBufferPointer(start: p, count: crashLength), as: UTF8.self))
        }
        fflush(stdout)
        exit(3)
    }
}

private extension Playlist {
    func jumped(to url: URL) -> Playlist {
        var copy = self
        copy.jump(to: url)
        return copy
    }
}


/// One quiet window of the stress run (nobody touches the player for up to 6 s and the clock must move). The arithmetic is here, with the time passed
/// in, so a test can feed it a stuck clock.
struct QuietWindow: Equatable {
    let startTime: Double
    let startedAt: TimeInterval
    private(set) var best = 0.0
    private var last: Double
    private var lastChange: TimeInterval

    init(startTime: Double, now: TimeInterval) {
        self.startTime = startTime
        startedAt = now
        last = startTime
        lastChange = now
    }

    mutating func sample(time: Double, now: TimeInterval) {
        if abs(time - last) > 0.01 { lastChange = now; last = time }
        best = max(best, abs(time - startTime))
    }

    func elapsed(now: TimeInterval) -> TimeInterval { now - startedAt }
    func stillFor(now: TimeInterval) -> TimeInterval { now - lastChange }
    func progressed(changedFile: Bool) -> Bool { best > 0.3 || changedFile }
    func isOver(now: TimeInterval, changedFile: Bool) -> Bool { progressed(changedFile: changedFile) || elapsed(now: now) >= 6 }

    /// A short A-B loop keeps the clock inside its range by design (moving, but never far from where it began), so a clock that moved within the last
    /// second passes while a loop is active. A clock that has not moved at all for a second does not: a loop never excuses a stuck clock.
    func failed(now: TimeInterval, changedFile: Bool, atEnd: Bool, loopActive: Bool, ready: Bool) -> Bool {
        let looping = loopActive && stillFor(now: now) < 1
        return !progressed(changedFile: changedFile) && !atEnd && !looping && ready
    }
}

/// Who owns a thread, by its name, and the rule that keeps the soak's thread check honest across files that decode in different ways.
enum ThreadOwners {
    enum Owner: String { case reel, decoder, system }

    static func owner(of name: String) -> Owner {
        if name.hasPrefix("reel.") { return .reel }
        // libavcodec names its frame-decode workers "av:<codec>:df<n>" and its slice workers "av:<codec>:sl<n>".
        if name.hasPrefix("av:") { return .decoder }
        return .system
    }

    static func decoderWorkers(in byName: [String: Int]?) -> Int {
        (byName ?? [:]).filter { owner(of: $0.key) == .decoder }.values.reduce(0, +)
    }

    /// Decoder workers beyond what the open file explains, in every sample of the last quarter of the run (the first quarter is warm-up).
    ///
    /// One sample is the number of libavcodec workers at that moment and how many decoder contexts the playing file should have
    /// (1 for a video on the extended engine, 0 for a native-engine file or audio only). One context's pool (16 on this Mac) is the
    /// smallest non-zero count seen with one context. The excess of a sample is its workers minus that pool times its contexts; the
    /// answer is the smallest excess over the last quarter, so a second decoder that only overlaps a file switch for a moment does
    /// not count, but a context that is never freed shows in every later sample. Like with like: the same playback state at the
    /// same moment, never a mean that depends on how long a decoding file happened to be open.
    /// The thread-count trend (last quarter minus second quarter; the first quarter is warm-up), judged like with like: a run that moves between
    /// the native engine (about 15 more system threads) and the extended one, or between songs and videos, would otherwise read a change in
    /// which of them each quarter happened to use as growth. Each kind of playing state is compared only with itself (needing three samples
    /// in both quarters); the answer is the largest of those, or 0 when no state has enough samples. A run with a single state is the plain trend.
    static func trendByMix(_ samples: [(value: Double, mix: String)]) -> Double {
        guard samples.count >= 8 else { return 0 }
        let q = samples.count / 4
        let second = samples[q..<(2 * q)], last = samples[(samples.count - q)...]
        var best: Double?
        for mix in Set(samples.map(\.mix)) {
            let a = second.filter { $0.mix == mix }.map(\.value), b = last.filter { $0.mix == mix }.map(\.value)
            guard a.count >= 3, b.count >= 3 else { continue }
            let change = b.reduce(0, +) / Double(b.count) - a.reduce(0, +) / Double(a.count)
            best = max(best ?? -.infinity, change)
        }
        // No kind of state with enough samples in both quarters: nothing can be compared like with like.
        return best ?? 0
    }

    static func persistentExcess(_ samples: [(workers: Int, contexts: Int)]) -> Int {
        guard samples.count >= 8 else { return 0 }
        let pool = samples.filter { $0.contexts == 1 && $0.workers > 0 }.map(\.workers).min() ?? 0
        let q = samples.count / 4
        return samples[(samples.count - q)...].map { $0.workers - pool * $0.contexts }.min() ?? 0
    }
}

extension Stress {
    /// One random projection action (Video ▸ Projection and looking around) on whatever is open; flat files get the plain menu items too, so the
    /// engines are asked to start and stop handing pictures over at random moments.
    func stressProjection() {
        let p = model.projection
        switch Int.random(in: 0..<8, using: &rng) {
        case 0: let kind = ProjectionKind.allCases.randomElement(using: &rng)!; record("projection kind \(kind.title)"); p.choose(kind: kind)
        case 1: let layout = StereoLayout.allCases.randomElement(using: &rng)!; record("projection 3D layout \(layout.title)"); p.choose(layout: layout)
        case 2: let view = StereoView.allCases.randomElement(using: &rng)!; record("projection 3D view \(view.title)"); p.choose(view: view)
        case 3: record("projection use detected"); p.useDetected()
        case 4: record("projection reset view"); p.resetView()
        case 5: record("projection drag"); p.drag(dx: Double.random(in: -400...400, using: &rng), dy: Double.random(in: -200...200, using: &rng), viewHeight: 540)
        case 6: record("projection zoom"); p.magnify(Double.random(in: -0.5...1.5, using: &rng))
        default: saveFrame()
        }
    }
}

extension Stress {
    /// One random music action: the gapless and crossfade settings, album shuffle and the lyrics column, on whatever is open (a song or a video: the
    /// settings are global, the lyrics toggle only acts on a song that has lyrics).
    func stressMusic() {
        let music = MusicPreferences.shared
        switch Int.random(in: 0..<5, using: &rng) {
        case 0: music.gapless.toggle(); record("music gapless \(music.gapless ? "on" : "off")")
        case 1: let seconds = MusicPreferences.crossfadeSteps.randomElement(using: &rng)!; music.crossfade = seconds; record("music crossfade \(Int(seconds)) s")
        case 2: music.shuffleByAlbum.toggle(); record("music shuffle whole albums \(music.shuffleByAlbum ? "on" : "off")"); model.applyAlbumShuffle()
        case 3: record("music lyrics toggle"); if model.music.hasLyrics { model.toggleLyrics() }
        default: record("music tags and picture reload"); if model.isAudioOnly { model.loadMusicContext() }
        }
    }
}

/// One soak or test run at a time may use the Mac's hardware video encoder: several at once made it stop answering, and the Mac went down with it (Dec 22 2026).
/// The same lock file as in test.sh. A soak that has taken the turn keeps it until it ends; one that does not get it leaves streams, live recordings and HDR stills out.
@MainActor enum EncoderTurn {
    nonisolated static let path = "/private/tmp/reel-encoder-turn-\(getuid()).lock"
    private static var held: Int32 = -1

    static func take(_ file: String = path) -> Bool {
        if held >= 0 { return true }
        let descriptor = open(file, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); return false }
        held = descriptor
        return true
    }

    /// For tests; a soak gives its turn back by ending.
    static func giveBack() { if held >= 0 { close(held); held = -1 } }
}
