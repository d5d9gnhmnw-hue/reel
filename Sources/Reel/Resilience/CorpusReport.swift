import AppKit
import Darwin
import Foundation

/// `Reel --corpus-report DIR` runs every file in DIR (a broken-file corpus from tools/make-broken-corpus.py) in its own
/// child process and prints one line per file: did it open, how long did it play, did every seek land, what did the
/// failure say, and did the child crash, hang, spin a core or balloon. The child is `Reel --corpus-one FILE`.
///
/// A file passes when it either plays (what is playable, with seeks that land) or fails with one plain sentence.
/// Never a crash, a hang, a busy core while nothing plays, or a window with nothing to say.
@MainActor
enum CorpusReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--corpus-one"), i + 1 < args.count {
            let play = args.firstIndex(of: "--play").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 3
            // `--airplay-watch` keeps the AirPlay route detector running, as the player's menus do, so wakeups are measured with it attached.
            if args.contains("--airplay-watch") { AirPlayRoutes.shared.startWatching() }
            CorpusProbe(url: URL(fileURLWithPath: args[i + 1]), playSeconds: play).start()
            return true
        }
        if let i = args.firstIndex(of: "--corpus-report"), i + 1 < args.count {
            let directory = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let limit = args.firstIndex(of: "--timeout").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 60
            Task.detached { runAll(directory: directory, only: only, timeout: limit) }
            return true
        }
        return false
    }

    /// One line's facts, parsed from the child's `CORPUS` line.
    struct Outcome {
        var name: String
        var verdict: String
        var detail: String
        var passed: Bool
    }

    nonisolated static func runAll(directory: URL, only: String?, timeout: Double) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        let selected = names.filter { only == nil || $0.contains(only!) }
        var failures = 0
        var tally: [String: Int] = [:]
        for name in selected {
            let outcome = runChild(file: directory.appendingPathComponent(name), timeout: timeout)
            tally[outcome.verdict, default: 0] += 1
            if !outcome.passed { failures += 1 }
            print("\(outcome.passed ? "ok  " : "BAD ") \(name) · \(outcome.verdict) · \(outcome.detail)")
            fflush(stdout)
        }
        print("corpus: \(selected.count) files, \(failures) not acceptable · " + tally.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        exit(failures == 0 ? 0 : 1)
    }

    /// Runs the child, kills it after `timeout` seconds (a hang), and turns its end into a verdict.
    nonisolated static func runChild(file: URL, timeout: Double) -> Outcome {
        let name = file.lastPathComponent
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0] : (Bundle.main.executablePath ?? CommandLine.arguments[0]))
        process.arguments = ["--corpus-one", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        var collected = Data()
        let reader = DispatchQueue(label: "corpus.read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async { collected = pipe.fileHandleForReading.readDataToEndOfFile(); readDone.signal() }
        do { try process.run() } catch { return Outcome(name: name, verdict: "no-child", detail: "could not start: \(error.localizedDescription)", passed: false) }
        let started = Date()
        var hung = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            hung = true
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
        }
        _ = readDone.wait(timeout: .now() + 5)
        let seconds = Date().timeIntervalSince(started)
        let text = String(decoding: collected, as: UTF8.self)
        let line = text.split(separator: "\n").last { $0.hasPrefix("CORPUS ") }.map(String.init)
        if hung { return Outcome(name: name, verdict: "HANG", detail: String(format: "no end after %.0f s; last output: %@", seconds, String(text.split(separator: "\n").last ?? "none")), passed: false) }
        if process.terminationReason == .uncaughtSignal {
            return Outcome(name: name, verdict: "CRASH", detail: "signal \(process.terminationStatus) after \(String(format: "%.1f", seconds)) s", passed: false)
        }
        guard let line else { return Outcome(name: name, verdict: "NO-RESULT", detail: "exit \(process.terminationStatus), no result line", passed: false) }
        return judge(name: name, line: line)
    }

    /// `CORPUS key=value key=value … msg="…"`.
    nonisolated static func fields(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        var rest = Substring(line.dropFirst("CORPUS ".count))
        if let r = rest.range(of: " msg=\"") {
            let message = rest[r.upperBound...].dropLast()
            result["msg"] = String(message)
            rest = rest[..<r.lowerBound]
        }
        for part in rest.split(separator: " ") {
            if let eq = part.firstIndex(of: "=") { result[String(part[..<eq])] = String(part[part.index(after: eq)...]) }
        }
        return result
    }

    /// The acceptance rule, kept separate so tests can drive it with lines.
    nonisolated static func judge(name: String, line: String) -> Outcome {
        let f = fields(line)
        let open = f["open"] ?? "?"
        let message = f["msg"] ?? ""
        let engine = f["engine"] ?? "-"
        let summary = "wake=\(f["wakeups"] ?? "-")/s engine=\(engine) dur=\(f["dur"] ?? "-") played=\(f["played"] ?? "-") s seeks=\(f["seeks"] ?? "-") frames=\(f["frames"] ?? "-") cpu=\(f["cpu"] ?? "-")% mem=\(f["mem"] ?? "-") MB open=\(f["openms"] ?? "-") ms"
        if open == "failed" {
            let sentence = FailureWording.plain(for: message, fileExists: true)
            let plain = isPlainSentence(sentence)
            return Outcome(name: name, verdict: plain ? "refused" : "refused-badly-worded", detail: "\"\(sentence)\" (engine said: \(message))", passed: plain)
        }
        if open != "ready" {
            return Outcome(name: name, verdict: "STUCK-LOADING", detail: "still loading after the wait · \(summary)", passed: false)
        }
        var problems: [String] = []
        let played = Double(f["played"] ?? "") ?? 0
        let wanted = Double(f["wanted"] ?? "") ?? 0
        if wanted > 0.5, played < wanted * 0.5 { problems.append("clock moved \(String(format: "%.1f", played)) of \(String(format: "%.1f", wanted)) s") }
        if let seeks = f["seeks"], let slash = seeks.firstIndex(of: "/"), seeks[..<slash] != seeks[seeks.index(after: slash)...] {
            problems.append("seeks landed \(seeks)")
        }
        if let cpu = Double(f["idlecpu"] ?? ""), cpu > 60, f["ended"] == "yes" { problems.append("busy core (\(Int(cpu))%) after the end") }
        if let wake = Double(f["wakeups"] ?? ""), wake > 120 { problems.append("\(Int(wake)) wakeups a second while paused") }
        if let cpu = Double(f["pausedcpu"] ?? ""), cpu > 25 { problems.append("busy while paused (\(Int(cpu))%)") }
        if let mem = Double(f["mem"] ?? ""), mem > 2500 { problems.append("memory \(Int(mem)) MB") }
        if f["blank"] == "yes", engine == "extended" { problems.append("playing but no picture and no sound delivered") }
        let verdict = problems.isEmpty ? (played >= wanted * 0.5 || wanted <= 0.5 ? "plays" : "plays-short") : "PROBLEM"
        return Outcome(name: name, verdict: verdict, detail: summary + (problems.isEmpty ? "" : " · " + problems.joined(separator: "; ")), passed: problems.isEmpty)
    }

    /// One sentence a person can read: not empty, not a raw code dump, one sentence, under 160 characters.
    nonisolated static func isPlainSentence(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 160 else { return false }
        let lowered = t.lowercased()
        for bad in ["error -", "averror", "nsurlerror", "osstatus", "error domain", "code=", "(-", "libav", "invalid argument", "ffmpeg", "\n"] where lowered.contains(bad) { return false }
        return true
    }
}

/// The child: opens the file in a real `PlayerModel`, plays, seeks to several places, and prints one `CORPUS` line.
@MainActor
final class CorpusProbe {
    let url: URL
    let playSeconds: Double
    let model = PlayerModel()
    let monitor = SystemMonitor()
    let began = Date()
    var openMs: Double?
    var seeksTried = 0, seeksLanded = 0
    var wanted = 0.0

    init(url: URL, playSeconds: Double) {
        self.url = url
        self.playSeconds = playSeconds
    }

    func start() {
        if let forced = ProcessInfo.processInfo.environment["REEL_ENGINE"], let mode = EngineSelector.Mode(rawValue: forced) { Preferences.shared.engineMode = mode }
        Preferences.shared.queueNextEpisodes = false
        Preferences.shared.autoAdvance = false
        Preferences.shared.resumePlayback = false
        model.open(url, autoplay: true)
        Task { @MainActor in await self.run() }
    }

    private func sleep(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func frames() -> Int {
        if let hybrid = model.engine as? HybridEngine { let d = hybrid.diagnostics; return d.videoFrames + d.audioBuffers }
        return model.engine?.statistics().framesDelivered ?? 0
    }

    private func run() async {
        // Watchdog: whatever happens below, a result line leaves within 50 s.
        Task { @MainActor in
            await self.sleep(50)
            self.emit(open: "timeout", message: "")
        }
        // Wait for the file to open (at most 20 s).
        var waited = 0.0
        while model.status == .loading || model.status == .empty, waited < 20 { await sleep(0.05); waited += 0.05 }
        openMs = Date().timeIntervalSince(began) * 1000
        if case .failed(let message) = model.status { emit(open: "failed", message: message); return }
        guard model.status == .ready else { emit(open: "loading", message: ""); return }
        wanted = min(playSeconds, model.duration > 0 ? model.duration : playSeconds)
        var seekNotes: [String] = []
        // A caption fixture (file name with "cc-") gets its closed captions chosen as soon as detection has listed them, so the caption reader
        // runs over the damaged data too, not only the decoders.
        if url.lastPathComponent.contains("cc-") {
            var listed = 0.0
            while listed < 2.0, !model.subtitleTracks.contains(where: { $0.id.hasPrefix("cc:") }) { await sleep(0.05); listed += 0.05 }
            if let option = model.subtitleTracks.first(where: { $0.id.hasPrefix("cc:") }) {
                model.selectSubtitleTrack(option.id)
                seekNotes.append("captions-on")
            }
        }
        _ = monitor.sample()
        let t0 = model.currentTime
        var elapsed = 0.0
        while elapsed < playSeconds, model.status == .ready { await sleep(0.1); elapsed += 0.1 }
        if case .failed(let message) = model.status { emit(open: "failed", message: message); return }
        let played = model.currentTime - t0
        let sample = monitor.sample()
        let framesAfterPlay = frames()
        // The system player does not count pictures; a file that began there and moved to FFmpeg later is judged by what the clock did.
        let countedEngine = model.engine is HybridEngine
        // Seeks: middle, near the end, early, the very start, and past the end. Each must land (clock near the target and
        // moving) within 4 s, or the file has hung on a seek.
        let duration = model.duration
        if duration > 1 {
            for fraction in [0.5, 0.9, 0.1, 0.0] {
                let target = min(duration * fraction, max(0, duration - 1.5))
                seeksTried += 1
                model.seek(to: target)
                model.play()
                var landed = false
                var waitedSeek = 0.0
                while waitedSeek < 4 {
                    await sleep(0.1); waitedSeek += 0.1
                    let t = model.currentTime
                    if t >= target - 0.3, t <= target + 4, waitedSeek >= 0.8 { landed = true; break }
                }
                if landed { seeksLanded += 1 } else { seekNotes.append(String(format: "no landing at %.1f of %.1f", target, duration)) }
            }
            // Past the end must not hang or crash either.
            model.seek(to: duration + 100)
            await sleep(0.5)
        }
        // Pause: wakeups and CPU while nothing plays.
        model.seek(to: 0)
        model.pause()
        await sleep(1.0)
        _ = monitor.sample()
        let wakeStart = Self.wakeups()
        await sleep(3.0)
        let paused = monitor.sample()
        let wakePerSecond = Double(Self.wakeups() - wakeStart) / 3.0
        let memory = Double(paused.memoryFootprint) / 1_048_576
        emit(open: "ready", message: "", extra: [
            "played": String(format: "%.1f", played), "wanted": String(format: "%.1f", wanted),
            "seeks": "\(seeksLanded)/\(seeksTried)", "cpu": String(format: "%.0f", sample.processCPU),
            "pausedcpu": String(format: "%.1f", paused.processCPU), "wakeups": String(format: "%.0f", wakePerSecond), "mem": String(format: "%.0f", memory),
            "frames": "\(framesAfterPlay)", "ended": (model.duration > 0 && model.currentTime >= model.duration - 0.5) ? "yes" : "no",
            "blank": (countedEngine && wanted > 0.5 && played > 0.5 && framesAfterPlay == 0) ? "yes" : "no",
            "notes": seekNotes.joined(separator: ",").replacingOccurrences(of: " ", with: "_"),
        ])
    }

    /// Interrupt wakeups of this process so far (what Activity Monitor calls Idle Wake Ups, plus timer interrupts).
    static func wakeups() -> UInt64 {
        var usage = rusage_info_current()
        let ok = withUnsafeMutablePointer(to: &usage) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, $0) } }
        return ok == 0 ? usage.ri_interrupt_wkups : 0
    }

    private var emitted = false
    private func emit(open: String, message: String, extra: [String: String] = [:]) {
        guard !emitted else { return }
        emitted = true
        var line = "CORPUS open=\(open) engine=\(model.engineKind?.rawValue ?? "-") dur=\(String(format: "%.1f", model.duration))"
        line += " openms=\(String(format: "%.0f", openMs ?? (Date().timeIntervalSince(began) * 1000)))"
        for (k, v) in extra.sorted(by: { $0.key < $1.key }) { line += " \(k)=\(v)" }
        line += " msg=\"\(message.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " "))\""
        print(line)
        fflush(stdout)
        model.shutdown()
        exit(0)
    }
}
