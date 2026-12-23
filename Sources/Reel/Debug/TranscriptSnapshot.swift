import AppKit
import Foundation

/// `--snapshot DIR FILE --transcript-only [--prefix NAME]` captures the transcript panel from generated fixtures only (made-up lines, no file of the
/// owner's is read), and `--transcript-bench FILE [SECONDS]` measures how long the main thread is held up while a 5,000-line transcript follows a
/// playing video.
extension DebugCommands {
    /// The made-up lines of the captures: a sentence a few seconds long every 3 s.
    private static func madeUpSRT(count: Int, offset: Double = 0) -> String {
        let subjects = ["The harbor", "A small boat", "The lighthouse keeper", "Nobody", "The old radio", "Maria", "The night train", "Every window"]
        let verbs = ["was waiting near", "slowly turned toward", "never mentioned", "remembered the quiet of", "carried a message across", "stopped suddenly at"]
        let objects = ["the end of the pier.", "a town that had gone to sleep.", "the storm that was coming in from the north, and what it would take with it.", "the last light of the evening.", "an empty platform."]
        return (0..<count).map { i in
            let text = "\(subjects[i % subjects.count]) \(verbs[(i / 2) % verbs.count]) \(objects[(i / 3) % objects.count])"
            let start = offset + Double(i) * 3 + 1
            return "\(i + 1)\n\(SubtitleExport.srtTime(start)) --> \(SubtitleExport.srtTime(start + 2.4))\n\(text)\n"
        }.joined(separator: "\n")
    }

    static func captureTranscript(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("transcript: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-transcript-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        let english = work.appendingPathComponent("story.en.srt")
        try? madeUpSRT(count: 60).write(to: english, atomically: true, encoding: .utf8)
        let mixed = work.appendingPathComponent("story.mixed.srt")
        let mixedLines = ["今日は天気がいいですね。散歩に行きましょう。", "明日は雨が降るそうです。", "مرحبا بالعالم، كيف حالك اليوم؟", "التعرف على الكلام يعمل على جهازك فقط.",
                          "שלום עולם, מה שלומך היום?", "Café au lait, s'il vous plaît.", "<i>Italic markup</i> is not shown.", "A line with a very long word: " + String(repeating: "supercalifragilistic", count: 3)]
        let mixedSRT = mixedLines.enumerated().map { i, text in "\(i + 1)\n\(SubtitleExport.srtTime(Double(i) * 3 + 1)) --> \(SubtitleExport.srtTime(Double(i) * 3 + 3))\n\(text)\n" }.joined(separator: "\n")
        try? mixedSRT.write(to: mixed, atomically: true, encoding: .utf8)

        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(2.5))
        let window = controller.window
        window?.setContentSize(NSSize(width: 960, height: 640))
        window?.center()
        model.noteActivity()

        // No subtitles at all: the reason and the button that opens Generate Subtitles.
        model.showsTranscript = true
        try? await Task.sleep(for: .seconds(1.0))
        print("transcript: no subtitles -> reason \(model.transcript.reason.map { "\($0)" } ?? "-")")
        await capture(window, to: out("empty-no-subtitles"))

        // The generated English track, following the playing line.
        model.loadSubtitleFile(english)
        try? await Task.sleep(for: .seconds(1.5))
        model.seek(to: min(model.duration * 0.5, 30))
        model.pinnedHoverFraction = nil
        try? await Task.sleep(for: .seconds(1.2))
        model.noteActivity()
        print("transcript: lines \(model.transcript.transcript.count) active \(model.transcript.activeIndex.map(String.init) ?? "-")")
        await capture(window, to: out("following-960x640"))

        // A search: matches tinted, the current one stronger, the count in the field.
        model.transcript.query = "lighthouse"
        model.seekToNextTranscriptMatch()
        model.seekToNextTranscriptMatch()
        try? await Task.sleep(for: .seconds(1.0))
        print("transcript: search \(model.transcript.matchSummary)")
        await capture(window, to: out("search-960x640"))

        // Scrolled away by hand: the Follow button shows (and takes no room when hidden).
        model.transcript.clearSearch()
        model.transcript.userScrolled()
        model.transcript.requestScroll(to: 3)
        try? await Task.sleep(for: .seconds(1.0))
        await capture(window, to: out("scrolled-away-follow-button"))

        // Mixed scripts, markup and one very long word.
        model.transcript.resumeFollowing()
        model.loadSubtitleFile(mixed)
        try? await Task.sleep(for: .seconds(1.5))
        model.seek(to: 6)
        try? await Task.sleep(for: .seconds(1.0))
        model.transcript.query = "مرحبا"
        model.transcript.select(2)
        await capture(window, to: out("mixed-scripts-960x640"))
        model.transcript.clearSearch()

        // Wide and narrow panel, and the smallest window.
        model.setTranscriptWidth(460)
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("wide-panel-960x640"))
        model.setTranscriptWidth(PlaylistPanel.width)
        for (w, h) in [(640.0, 400.0), (480.0, 320.0), (320.0, 200.0)] {
            window?.setContentSize(NSSize(width: w, height: h))
            try? await Task.sleep(for: .seconds(1.0))
            model.noteActivity()
            await capture(window, to: out("small-\(Int(w))x\(Int(h))"))
        }
        window?.setContentSize(NSSize(width: 960, height: 640))

        // The same slot as the playlist: one replaces the other.
        model.loadSubtitleFile(english)
        model.playlist = Playlist.explicit([file, file.deletingLastPathComponent().appendingPathComponent("Episode 2.mkv")])
        model.showsPlaylist = true
        try? await Task.sleep(for: .seconds(1.0))
        print("transcript: playlist opened -> transcript shown \(model.showsTranscript)")
        await capture(window, to: out("playlist-in-the-same-slot"))
        controller.window?.close()
    }

    /// `--transcript-bench FILE [SECONDS] [LINES]`: the main thread's longest gaps over a 5,000-line (or LINES-line) transcript, with the picture's dropped and late frames. Phase A plays with the panel closed, B with the panel open
    /// and following (a line change every half second), C scrolls the list across all 5,000 lines (a jump every 300 ms) on top of that.
    static func transcriptBench(_ file: URL, seconds: Double, lineCount: Int = 5000) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // Without this the system delays this process's timers (App Nap) once its window is hidden or the screen is locked, and the numbers mean nothing.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "transcript bench")
        Task { @MainActor in
            withExtendedLifetime(activity) {}
            let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-transcript-bench-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            ScratchFiles.removeAtExit(work)
            // 20 lines half a second apart, then 4,980 lines 2 s apart: the playing line changes twice a second and the list is long.
            var srt = ""
            for i in 0..<lineCount {
                let start = i < 20 ? Double(i) * 0.5 : 10 + Double(i - 20) * 2
                srt += "\(i + 1)\n\(SubtitleExport.srtTime(start)) --> \(SubtitleExport.srtTime(start + (i < 20 ? 0.45 : 1.8)))\nLine \(i + 1): the quick brown fox jumps over the lazy dog, and then some more words follow so the line clamps.\n\n"
            }
            let subtitle = work.appendingPathComponent("bench.srt")
            try? srt.write(to: subtitle, atomically: true, encoding: .utf8)

            let controller = WindowManager.shared.newWindow()
            let model = controller.model
            controller.window?.setContentSize(NSSize(width: 1280, height: 720))
            controller.window?.center()
            controller.window?.makeKeyAndOrderFront(nil)
            model.open(file, autoplay: false)
            for _ in 0..<100 where model.status != .ready { try? await Task.sleep(for: .milliseconds(100)) }
            guard model.status == .ready else { print("bench: the file did not open"); exit(1) }
            model.loadSubtitleFile(subtitle)
            try? await Task.sleep(for: .seconds(1.5))
            model.seek(to: 0)
            model.play()
            _ = model.keepNativeStatisticsRead()
            try? await Task.sleep(for: .seconds(1.0))

            @MainActor func measure(_ label: String, _ run: () async -> Void) async {
                let before = model.engine?.statistics()
                let meter = MainLoopGapMeter()
                meter.start()
                await run()
                let r = meter.stop()
                let after = model.engine?.statistics()
                let dropped = (after?.droppedFrames ?? 0) - (before?.droppedFrames ?? 0)
                let late = (after?.lateFrames ?? 0) - (before?.lateFrames ?? 0)
                print(String(format: "bench %@: %d gaps over 16 ms of %d ticks, longest %.1f ms, p99 %.1f ms, mean %.2f ms, dropped frames %d, late frames %d", label, r.over16, r.ticks, r.longest * 1000, r.p99 * 1000, r.mean * 1000, dropped, late))
            }
            let phase = max(3, seconds / 3)
            // REEL_BENCH_ONLY_C=1 skips the first two phases (for sampling the jumps alone).
            let onlyC = ProcessInfo.processInfo.environment["REEL_BENCH_ONLY_C"] == "1"
            if !onlyC { await measure("A video playing, panel closed") { try? await Task.sleep(for: .seconds(phase)) } }
            model.seek(to: 0)
            model.showsTranscript = true
            try? await Task.sleep(for: .seconds(1.0))
            print("bench: transcript lines \(model.transcript.transcript.count), reason \(model.transcript.reason.map { "\($0)" } ?? "none")")
            if !onlyC { await measure("B panel open and following") { try? await Task.sleep(for: .seconds(phase)) } }
            await measure("C panel following and jumping across \(lineCount) lines") {
                let end = Date().addingTimeInterval(phase)
                var i = 0
                while Date() < end {
                    if ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "1" { print(String(format: "  bench jump at %.3f", CFAbsoluteTimeGetCurrent().truncatingRemainder(dividingBy: 1000))) }
                    model.transcript.requestScroll(to: (i * 997) % lineCount)
                    i += 1
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            // D: the cost of single far jumps with the video paused, so nothing else moves: the main thread's busy time (beyond the 4 ms it waits)
            // in the 250 ms after each jump.
            model.pause()
            try? await Task.sleep(for: .seconds(0.5))
            // The longest single stretch the main thread was held up (a sleep of 4 ms that took longer), per jump, and the total busy time.
            var worstGap = 0.0, sumGaps = 0.0, total = 0.0
            let jumps = Int(ProcessInfo.processInfo.environment["REEL_BENCH_JUMPS"] ?? "") ?? 40
            for j in 0..<jumps {
                model.transcript.requestScroll(to: (j * 1237 + 311) % lineCount)
                var longest = 0.0
                let jumpStart = CFAbsoluteTimeGetCurrent()
                for _ in 0..<40 {
                    let t = CFAbsoluteTimeGetCurrent()
                    try? await Task.sleep(for: .milliseconds(4))
                    let over = max(0, CFAbsoluteTimeGetCurrent() - t - 0.004)
                    longest = max(longest, over)
                    if over > 0.003, ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "1" { print(String(format: "   gap %.1f ms at +%.0f ms", over * 1000, (t - jumpStart) * 1000)) }
                    total += over
                }
                worstGap = max(worstGap, longest); sumGaps += longest
                if ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "1" { print(String(format: "bench D jump %d longest gap %.1f ms", j, longest * 1000)); fflush(stdout) }
            }
            print(String(format: "bench D isolated far jumps (video paused): per jump the longest stretch busy: mean %.1f ms, worst %.1f ms over %d jumps (total idle overshoot per jump %.1f ms)", sumGaps / Double(jumps) * 1000, worstGap * 1000, jumps, total / Double(jumps) * 1000))
            print("bench: panel read the track \(model.transcript.reads) times")
            exit(0)
        }
    }
}

/// Records the gaps between ticks of a 2 ms timer on the main run loop; a long gap is the main thread being busy.
@MainActor
final class MainLoopGapMeter {
    private var timer: Timer?
    private var last = CFAbsoluteTimeGetCurrent()
    private var gaps: [Double] = []
    /// How many gaps of the last run were over 50 ms (set by `stop`).
    private(set) var over50 = 0

    func start() {
        last = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.gaps.append(now - self.last)
                if now - self.last > 0.016, ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "1" { print(String(format: "  long gap %.1f ms ending at %.3f", (now - self.last) * 1000, now.truncatingRemainder(dividingBy: 1000))) }
                self.last = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() -> (ticks: Int, over16: Int, longest: Double, p99: Double, mean: Double) {
        timer?.invalidate()
        timer = nil
        let sorted = gaps.sorted()
        over50 = sorted.filter { $0 > 0.050 }.count
        guard !sorted.isEmpty else { return (0, 0, 0, 0, 0) }
        return (sorted.count, sorted.filter { $0 > 0.016 }.count, sorted.last ?? 0, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))], sorted.reduce(0, +) / Double(sorted.count))
    }
}
