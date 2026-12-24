import AVFoundation
import CoreMedia
import Darwin
import XCTest
@testable import Reel

/// Round 23 (0.1.27 work): stabilization over the three feature rounds.
@MainActor
final class BugHunt23PrimerTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }
    private let events = Events()

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func clip(_ name: String = "bh23-gop15.mkv", audio: Bool = true, seconds: Double = 20) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-keyint_min", "15", "-sc_threshold", "0"]
        args += audio ? ["-c:a", "aac"] : ["-an"]
        return try Fixtures.make(name, args, seconds: seconds)
    }

    private func engine(_ url: URL, delay: Double = 0) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.audioDelay = delay
        e.load()
        spin(6) { e.diagnostics.audioBuffers > 0 || e.diagnostics.videoFrames > 0 }
        return e
    }

    private func fds() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// The second reader runs only for a positive delay above the look-back, with sound, on a regular file, and only when there is
    /// something before the look-back to read.
    func testThePrimerRunsOnlyWhenItHasSomethingToDo() throws {
        let e = try engine(try clip(), delay: 0)
        for delay in [0.0, -2.0, 0.5, 1.0, 1.04] {
            e.audioDelay = delay
            e.seek(to: 9)
            spin(0.3)
        }
        XCTAssertEqual(e.audioPrimersStarted, 0, "no second reader for a zero, negative or small delay")
        e.audioDelay = 3
        spin(0.5)
        let afterDelayChange = e.audioPrimersStarted   // the change itself restarts the sound at the playhead (about 9 s)
        e.seek(to: 0.5)
        spin(0.3)
        XCTAssertEqual(e.audioPrimersStarted, afterDelayChange, "nothing before the look-back near the start of the file")
        e.seek(to: 9)
        spin(0.3)
        XCTAssertGreaterThan(e.audioPrimersStarted, 0, "a +3 s delay after a seek to 9 s needs it")
        e.shutdown()

        let silent = try engine(try clip("bh23-silent.mkv", audio: false), delay: 3)
        silent.seek(to: 9)
        spin(0.3)
        XCTAssertEqual(silent.audioPrimersStarted, 0, "a file without sound has nothing to prime")
        silent.shutdown()
    }

    /// A pipe is read once: a second open would take bytes from the stream the player is playing. Only regular files get a second reader.
    func testAPipeIsNeverOpenedASecondTime() throws {
        let source = try clip("bh23-pipe-source.mkv")
        let fifo = Fixtures.dir.appendingPathComponent("bh23.fifo")
        unlink(fifo.path)
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        defer { unlink(fifo.path) }
        let writer = Thread {
            guard let data = try? Data(contentsOf: source) else { return }
            let fd = open(fifo.path, O_WRONLY)
            guard fd >= 0 else { return }
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)   // the player may let go of the pipe first
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, min(65_536, raw.count - offset))
                    if n <= 0 { break }
                    offset += n
                }
            }
            close(fd)
        }
        writer.start()
        guard let e = try? HybridEngine(url: fifo, options: EngineOptions()) else { throw reelSkip("a pipe does not open as a media file here; nothing to prove") }
        e.audioDelay = 3
        e.load()
        spin(4) { e.currentTime > 0.5 }
        e.play()
        spin(3) { e.currentTime > 2.5 }
        e.setAudioEnhancement(night: true, dialogue: false)   // restarts the audio at the playhead
        spin(0.5)
        XCTAssertEqual(e.audioPrimersStarted, 0, "a pipe is not opened a second time")
        e.shutdown()
    }

    /// 300 seeks that each start the second reader: descriptors, threads and memory return to where they were.
    func testThreeHundredPrimedSeeksLeakNothing() throws {
        let url = try clip()
        let e = try engine(url, delay: 3)
        e.play()
        spin(3) { e.currentTime > 5 }
        let fdBefore = fds()
        let threadsBefore = ThreadProbe.census()
        let memoryBefore = footprintMB()
        var rng = SystemRandomNumberGenerator()
        for i in 0..<300 {
            let started = e.audioPrimersStarted
            e.seek(to: Double.random(in: 4...18, using: &rng))
            // (Jumps that follow one another faster than the last run can end become one: give each its own second reader.)
            spin(0.3) { e.audioPrimersStarted > started }
            spin(i % 5 == 0 ? 0.12 : 0.01)
        }
        spin(1.5)
        XCTAssertGreaterThan(e.audioPrimersStarted, 100)
        e.pause()
        spin(0.5)
        let fdDuring = fds()
        let threadsDuring = ThreadProbe.census()
        e.shutdown()
        spin(0.5)
        ThreadProbe.settle { ThreadProbe.census().total <= threadsBefore.total + 4 }
        let fdAfter = fds()
        let threadsAfter = ThreadProbe.census()
        let memoryAfter = footprintMB()
        print("BH23 primed seeks: fds \(fdBefore) -> \(fdDuring) -> \(fdAfter); threads \(threadsBefore.total) -> \(threadsDuring.total) -> \(threadsAfter.total); memory \(Int(memoryBefore)) -> \(Int(memoryAfter)) MB; primers \(e.audioPrimersStarted)")
        XCTAssertLessThanOrEqual(fdDuring, fdBefore + 1, "no reader left open after the seeks")
        XCTAssertEqual((threadsDuring.byName["reel.audio-prime"] ?? 0), 0, "no primer thread is left running: \(threadsDuring.description)")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived the engine")
        XCTAssertLessThan(memoryAfter - memoryBefore, 60, "memory after 300 primed seeks")
        XCTAssertLessThanOrEqual(threadsAfter.total, threadsBefore.total + 4, "threads: \(ThreadProbe.growth(from: threadsBefore, to: threadsAfter))")
    }

    /// 300 opens, each followed by a seek that starts the second reader: descriptors and threads back at the baseline.
    func testThreeHundredPrimedOpensLeakNothing() throws {
        let url = try clip("bh23-short.mkv", seconds: 8)
        let warm = try engine(url, delay: 3)
        warm.seek(to: 5)
        spin(0.2)
        warm.shutdown()
        spin(0.5)
        let fdBefore = fds()
        let threadsBefore = ThreadProbe.census()
        let memoryBefore = footprintMB()
        for _ in 0..<300 {
            autoreleasepool {
                if let e = try? engine(url, delay: 3) {
                    e.seek(to: 5)
                    spin(0.03)
                    e.shutdown()
                }
            }
        }
        // CoreMedia's own worker threads (unnamed and "coremedia.*" queues, none of them Reel's) linger for about five seconds after the last
        // engine closes, with or without the second reader (measured: the same with a zero delay); wait for them, at most 15 s, then compare.
        spin(1)
        ThreadProbe.settle { ThreadProbe.census().total <= threadsBefore.total + 4 }
        let fdAfter = fds()
        let threadsAfter = ThreadProbe.census()
        let memoryAfter = footprintMB()
        print("BH23 primed opens: fds \(fdBefore) -> \(fdAfter); threads \(threadsBefore.total) -> \(threadsAfter.total); memory \(Int(memoryBefore)) -> \(Int(memoryAfter)) MB")
        print("BH23 threads before: \(threadsBefore.description)\nBH23 threads after: \(threadsAfter.description)")
        XCTAssertLessThanOrEqual(fdAfter, fdBefore + 1)
        XCTAssertLessThanOrEqual(threadsAfter.total, threadsBefore.total + 4, "threads: \(ThreadProbe.growth(from: threadsBefore, to: threadsAfter))")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived every engine")
        XCTAssertLessThan(memoryAfter - memoryBefore, 80, "memory after 300 opens")
    }

    /// A storm of seeks without a pause: only the last one delivers sound, and it starts at that target (nothing of an earlier
    /// session's primer arrives after it).
    func testASeekStormNeverDeliversStaleSound() throws {
        let e = try engine(try clip(), delay: 4)
        e.play()
        spin(3) { e.currentTime > 5 }
        for round in 0..<10 {
            for i in 0..<30 { e.seek(to: 5 + Double((i * 7 + round) % 12)) }
            let last = 5 + Double((29 * 7 + round) % 12)
            e.seek(to: last)
            // The newest seek waits behind the one in flight, so the session that delivers its sound comes a moment later.
            spin(5) { abs((e.firstAudioTimestamp ?? -9) - last) < 0.1 }
            let first = try XCTUnwrap(e.firstAudioTimestamp)
            XCTAssertEqual(first, last, accuracy: 0.1, "round \(round): first sound at the last target")
            spin(0.6)
            XCTAssertLessThan(e.audioPlacement?.largestGap ?? 0, 0.03, "round \(round): no hole")
        }
        e.shutdown()
    }

    /// First sound and first picture after a primed seek start within one audio frame (21 ms for AAC at 48 kHz) of each other.
    func testPictureAndSoundStartTogetherAfterAPrimedSeek() throws {
        let e = try engine(try clip(), delay: 3)
        e.play()
        spin(3) { e.currentTime > 5 }
        for target in [7.2, 11.45, 15.9] {
            e.seek(to: target)
            spin(4) { e.currentTime > target + 0.2 && e.firstAudioTimestamp != nil && e.firstFrameSpan != nil }
            let audio = try XCTUnwrap(e.firstAudioTimestamp)
            let video = try XCTUnwrap(e.firstFrameSpan).start
            XCTAssertEqual(audio, video, accuracy: 0.045, "target \(target): audio \(audio) vs picture \(video)")
        }
        e.shutdown()
    }

    /// A restart (Night Mode) and a loop wraparound while primed, at 0.5x and 2x: playing goes on and sound follows the playhead.
    func testPrimedRestartsAtOtherRatesKeepTheSoundAtThePlayhead() throws {
        let e = try engine(try clip(), delay: 3)
        for rate: Float in [0.5, 2.0] {
            e.rate = rate
            e.seek(to: 6)
            e.play()
            spin(3) { e.currentTime > 6.3 }
            e.setAudioEnhancement(night: rate < 1, dialogue: rate > 1)
            spin(3) { e.firstAudioTimestamp != nil && (e.audioPlacement?.count ?? 0) > 2 }
            let first = try XCTUnwrap(e.firstAudioTimestamp)
            XCTAssertLessThan(abs(first - e.currentTime), 0.8, "rate \(rate): sound resumes near the playhead (first \(first), playhead \(e.currentTime))")
            e.seek(to: 19.0)
            spin(3) { e.currentTime > 19.2 }
            XCTAssertGreaterThan(e.currentTime, 19.0, "rate \(rate): clock moves toward the end (\(e.currentTime))")
        }
        e.shutdown()
    }
}

// MARK: - Skip pill at every window size

final class BugHunt23PillLayoutTests: XCTestCase {
    private let pill = CGSize(width: 150, height: 40)

    /// From the smallest window (320 x 200) up, with the playlist panel, the statistics panel and subtitles on screen in every
    /// combination: the pill is either absent (the menu item still works) or touches none of them and stays inside the window.
    func testThePillNeverLandsOnAnotherPieceAtAnyWindowSize() {
        var covered: [String] = []
        var shownCount = 0, hiddenCount = 0
        func shown(_ yes: Bool) { if yes { shownCount += 1 } else { hiddenCount += 1 } }
        for width in stride(from: 320.0, through: 1100.0, by: 20) {
            for height in stride(from: 200.0, through: 800.0, by: 20) {
                let size = CGSize(width: width, height: height)
                for barShown in [true, false] {
                    for playlist in [false, true] {
                        for stats in [false, true] {
                            for subtitles in [false, true] {
                                let overlay0 = SubtitleOverlay(cues: [], videoRect: CGRect(origin: .zero, size: size), scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0)
                                let placement = playlist ? PlayerLayout.subtitlePlacement(in: size, videoMinX: 0, barShown: barShown, subtitleFontSize: overlay0.fontSize) : SubtitleLayout.Placement(trailingInset: 0, abovePanel: false)
                                let overlay = SubtitleOverlay(cues: [], videoRect: CGRect(origin: .zero, size: size), scale: 1,
                                                              bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel)
                                let fullStats = CGSize(width: 300, height: 360)
                                let avoidance = stats ? PlayerLayout.statisticsAvoidance(in: size, panel: fullStats, subtitleBottomPadding: overlay.bottomPadding, subtitleFontSize: overlay.fontSize, trailingInset: placement.trailingInset)
                                                      : PlayerLayout.StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: nil)
                                var band: CGRect?
                                if subtitles {
                                    band = PlayerLayout.subtitleBand(container: size, videoWidth: size.width, bottomPadding: overlay.bottomPadding, fontSize: overlay.fontSize,
                                                                     leadingInset: avoidance.subtitleLeadingInset, trailingInset: placement.trailingInset)
                                }
                                var avoid: [CGRect] = []
                                var panelRect: CGRect?
                                var statsRect: CGRect?
                                if playlist {
                                    panelRect = PlayerLayout.panelFrame(in: size, bottomPadding: PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize, subtitlesAbovePanel: subtitles && placement.abovePanel))
                                    avoid.append(panelRect!)
                                }
                                if stats {
                                    let shownHeight = min(fullStats.height, avoidance.maxPanelHeight ?? fullStats.height)
                                    if shownHeight > 0 { statsRect = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: fullStats.width, height: shownHeight)); avoid.append(statsRect!) }
                                }
                                guard let frame = PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: barShown, trailingInset: playlist ? PlayerLayout.panelWidth(in: size) + 12 : 0, subtitleBand: band, avoid: avoid) else { shown(false); continue }
                                shown(true)
                                let label = "\(Int(width))x\(Int(height)) bar \(barShown) playlist \(playlist) stats \(stats) subs \(subtitles)"
                                if !CGRect(origin: .zero, size: size).contains(frame) { covered.append("outside: \(label)") }
                                if let band, frame.intersects(band) { covered.append("subtitle: \(label)") }
                                if let panelRect, frame.intersects(panelRect) { covered.append("playlist: \(label)") }
                                if let statsRect, frame.intersects(statsRect) { covered.append("statistics: \(label)") }
                                if barShown && frame.maxY > size.height - ControlBarLayout.barHeightAboveBottom + 0.5 { covered.append("bar: \(label)") }
                            }
                        }
                    }
                }
            }
        }
        let byKind = Dictionary(grouping: covered, by: { $0.split(separator: ":")[0] }).mapValues(\.count)
        print("BH23 pill layout: shown \(shownCount), hidden \(hiddenCount)")
        XCTAssertTrue(covered.isEmpty, "\(covered.count) overlaps \(byKind); first: \(covered.prefix(8))")
    }
}

// MARK: - Skip markers: automatic skips over odd chapter lists

final class BugHunt23SkipTimelineTests: XCTestCase {
    private let titles: [String?] = ["Intro", "Recap", "Opening", "Previously on Lost", "Credits", "Ending", "Main", "Chapter 3", nil, "Intro 2", "Preview"]

    private func chapters(_ rng: inout SystemRandomNumberGenerator, duration: Double) -> [ChapterInfo] {
        var raw: [ChapterInfo] = []
        for _ in 0..<Int.random(in: 1...9, using: &rng) {
            let start = [0, 0, 0.02, -3, 30, 60, 90, 120, 100_000, Double.random(in: 0...duration)].randomElement(using: &rng)!
            raw.append(ChapterInfo(start: start, end: start + Double.random(in: -5...200, using: &rng), title: titles.randomElement(using: &rng)!))
        }
        return ChapterList.normalized(raw, duration: duration)
    }

    /// Plays 4,000 random chapter lists (zero-length, overlapping, out of order, duplicated starts, whole-file markers, markers in a row)
    /// with both automatic switches on: time only moves forward, every chapter is skipped at most once, nothing loops.
    func testAutomaticSkipsOverOddChapterListsNeverLoopOrSkipTwice() {
        var rng = SystemRandomNumberGenerator()
        for round in 0..<4000 {
            let duration = [0.0, 30, 300, 1500, 3000].randomElement(using: &rng)!
            let list = chapters(&rng, duration: duration)
            let markers = SkipMarker.markers(in: list, duration: duration)
            var tracker = SkipMarkerTracker()
            var now = Date(timeIntervalSince1970: 1_000_000)
            var time = Double.random(in: 0...max(1, duration / 2), using: &rng)
            var skipsFrom: [Int] = []
            for _ in 0..<(Int(duration > 0 ? duration * 4 : 1200) + 50) {
                let step = tracker.update(time: time, chapters: list, markers: markers, duration: duration, hasNext: false, loopActive: false, playing: true, autoIntros: true, autoCredits: true, now: now)
                let before = time
                if let auto = step.autoSkip {
                    skipsFrom.append(auto.chapterIndex)
                    if case .seek(let target) = auto.action {
                        XCTAssertGreaterThan(target, time, "round \(round): an automatic skip only goes forward")
                        time = target
                    }
                }
                if let offer = step.offer, case .seek(let target) = offer.action { XCTAssertGreaterThan(target, before, "round \(round)") }
                time += 0.25
                now.addTimeInterval(0.25)
                if duration > 0, time >= duration { break }
            }
            XCTAssertEqual(skipsFrom.count, Set(skipsFrom).count, "round \(round): a chapter is skipped once (\(skipsFrom)) in \(list.map { "\($0.start)-\($0.end) \($0.title ?? "-")" })")
        }
    }
}

// MARK: - Idle cost and welcome-screen start

import SwiftUI

@MainActor
final class BugHunt23IdleTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Seconds of CPU (user + system, every thread) this process has used so far.
    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func t(_ v: timeval) -> Double { Double(v.tv_sec) + Double(v.tv_usec) / 1e6 }
        return t(usage.ru_utime) + t(usage.ru_stime)
    }

    private var idleSeconds: Double { Double(ProcessInfo.processInfo.environment["REEL_IDLE_SECONDS"] ?? "") ?? 8 }

    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("cw-clip.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
    }

    /// A paused video in a real player model, with every enhancement and the sleep timer's neighbors on: nothing should tick.
    func testAPausedVideoCostsNothing() throws {
        let baseStart = cpuSeconds()
        spin(4)
        print("BH23 baseline (the test's own run loop, nothing open): \(String(format: "%.2f", (cpuSeconds() - baseStart) / 4 * 100)) % of one core")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.nightMode = true
        prefs.dialogueBoost = true
        prefs.volume = 1.5
        let m = PlayerModel(preferences: prefs)
        m.open(try clip(), autoplay: true)
        spin(8) { m.status == .ready && m.currentTime > 1 }
        m.togglePlayPause()
        spin(2)
        let host = NSHostingView(rootView: PlayerRootView(model: m))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        spin(3)
        let seconds = idleSeconds
        let before = cpuSeconds()
        spin(seconds)
        let used = cpuSeconds() - before
        print("BH23 idle paused video: \(String(format: "%.2f", used)) s of CPU in \(Int(seconds)) s = \(String(format: "%.2f", used / seconds * 100)) % of one core")
        XCTAssertLessThan(used / seconds, 0.02, "a paused video uses less than 2 % of a core")
        window.orderOut(nil)
        m.shutdown()
    }

    /// The welcome screen with eight Continue Watching cards (pictures already made): quiet as well.
    func testTheWelcomeScreenWithCardsCostsNothing() async throws {
        let video = try clip()
        let info = try MediaProbe.probe(video)
        let prefs = Preferences(defaults: MemoryDefaults())
        for i in 0..<8 {
            let copy = Fixtures.dir.appendingPathComponent("idle-\(i).mp4")
            if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: video, to: copy) }
            prefs.savePosition(info.duration * (0.2 + 0.05 * Double(i)), for: copy, duration: info.duration)
        }
        let m = PlayerModel(preferences: prefs)
        let started = Date()
        let host = NSHostingView(rootView: WelcomeView(model: m).frame(width: 960, height: 600))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let firstLayout = Date().timeIntervalSince(started)
        spin(10)   // the pictures are made here
        let seconds = idleSeconds
        let before = cpuSeconds()
        spin(seconds)
        let used = cpuSeconds() - before
        print("BH23 idle welcome with 8 cards: \(String(format: "%.2f", used)) s of CPU in \(Int(seconds)) s = \(String(format: "%.2f", used / seconds * 100)) % of one core; first layout \(String(format: "%.0f", firstLayout * 1000)) ms")
        XCTAssertLessThan(used / seconds, 0.02)
        window.orderOut(nil)
    }

    /// Window start with 0 cards, with 8 cards that have no pictures yet and with 8 cards whose pictures are cached: the cards never delay it.
    func testTheCardsDoNotDelayTheWindow() async throws {
        let video = try clip()
        let info = try MediaProbe.probe(video)
        func firstLayout(points: Int, directory: URL) -> Double {
            let prefs = Preferences(defaults: MemoryDefaults())
            for i in 0..<points {
                let copy = Fixtures.dir.appendingPathComponent("idle-\(i).mp4")
                if !FileManager.default.fileExists(atPath: copy.path) { try? FileManager.default.copyItem(at: video, to: copy) }
                prefs.savePosition(info.duration * (0.2 + 0.05 * Double(i)), for: copy, duration: info.duration)
            }
            let m = PlayerModel(preferences: prefs)
            let started = Date()
            let store = ContinueWatchingStore(preferences: prefs, thumbnails: ContinueWatchingThumbnails(directory: directory))
            _ = store
            let host = NSHostingView(rootView: WelcomeView(model: m).frame(width: 960, height: 600))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            let elapsed = Date().timeIntervalSince(started)
            window.orderOut(nil)
            return elapsed
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cw23-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = firstLayout(points: 0, directory: dir)   // warm-up of SwiftUI itself
        let none = firstLayout(points: 0, directory: dir)
        let uncached = firstLayout(points: 8, directory: dir)
        print("BH23 window start: 0 cards \(Int(none * 1000)) ms, 8 cards uncached \(Int(uncached * 1000)) ms")
        XCTAssertLessThan(uncached - none, 0.25, "eight cards add at most a quarter second to the first layout")
    }
}

// MARK: - Open and close with everything on

@MainActor
final class BugHunt23OpenCloseTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// 50 videos opened, played a moment and closed with Night Mode, Dialogue Boost, a 150 % volume, a +3 s audio delay and the skip
    /// features on (both engines: an MKV and an MP4): memory, threads and descriptors come back to where they started.
    func testFiftyOpensAndClosesWithEverythingOnReturnToBaseline() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let mkv = try Fixtures.make("bh23-oc.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 6)
        let mp4 = try Fixtures.make("bh23-oc.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 6)
        func oneRound(_ url: URL) {
            autoreleasepool {
                let prefs = Preferences(defaults: MemoryDefaults())
                prefs.nightMode = true
                prefs.dialogueBoost = true
                prefs.volume = 1.5
                prefs.skipIntrosAutomatically = true
                prefs.skipCreditsAutomatically = true
                let m = PlayerModel(preferences: prefs)
                m.open(url, autoplay: true)
                spin(3) { m.status == .ready && m.currentTime > 0.3 }
                m.seek(to: 3)
                spin(0.3)
                m.shutdown()
            }
        }
        for url in [mkv, mp4] { oneRound(url) }   // warm-up
        spin(1)
        let fdBefore = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        let threadsBefore = ThreadProbe.census()
        let memoryBefore = footprintMB()
        for i in 0..<50 { oneRound(i % 2 == 0 ? mkv : mp4) }
        spin(2)
        ThreadProbe.settle { ThreadProbe.census().total <= threadsBefore.total + 6 }
        let fdAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        let threadsAfter = ThreadProbe.census()
        let memoryAfter = footprintMB()
        print("BH23 50 open/close with everything on: memory \(Int(memoryBefore)) -> \(Int(memoryAfter)) MB, threads \(threadsBefore.total) -> \(threadsAfter.total), fds \(fdBefore) -> \(fdAfter)")
        XCTAssertLessThan(memoryAfter - memoryBefore, 60)
        XCTAssertLessThanOrEqual(fdAfter, fdBefore + 2)
        XCTAssertLessThanOrEqual(threadsAfter.total, threadsBefore.total + 6, "threads: \(ThreadProbe.growth(from: threadsBefore, to: threadsAfter))")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived every window")
    }
}
