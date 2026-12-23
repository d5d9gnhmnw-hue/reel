import Darwin
import XCTest
@testable import Reel

/// Hunt X5, part 4: scale. Every measurement prints a line starting "X5-SCALE" (the numbers go into the backlog file).
@MainActor
final class BugHuntX5LibraryScaleTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("libscale") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// Longest stall of the main run loop while `body` runs elsewhere (a 2 ms timer's worst lateness).
    private func mainGaps(while body: () -> Void) -> (worstMs: Double, over16: Int, samples: Int) {
        var last = DispatchTime.now().uptimeNanoseconds
        var worst = 0.0, over = 0, n = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.002, repeats: true) { _ in
            let now = DispatchTime.now().uptimeNanoseconds
            let gap = Double(now - last) / 1e6
            last = now
            n += 1; worst = max(worst, gap); if gap > 16 { over += 1 }
        }
        body()
        timer.invalidate()
        return (worst, over, n)
    }

    private func milliseconds(_ body: () -> Void) -> Double {
        let t = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
    }

    func testFiftyThousandEmptyFilesScanSortSearchAndCancel() async throws {
        // 50,000 empty files in 500 folders of 100.
        let root = scratch.appendingPathComponent("Library", isDirectory: true)
        let made = milliseconds {
            for d in 0..<500 {
                let dir = root.appendingPathComponent(String(format: "Show %03d/Season %d", d, d % 5 + 1), isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for f in 0..<100 { FileManager.default.createFile(atPath: dir.appendingPathComponent(String(format: "Episode %03d.mkv", f)).path, contents: nil) }
            }
        }
        print(String(format: "X5-SCALE made 50,000 empty files in %.1f s", made / 1000))
        let folder = LibraryFolder(id: UUID(), path: root.standardizedFileURL.path, bookmark: nil, added: Date())

        // Scan: time, memory, main-thread gaps while it runs in the background.
        let memoryBefore = BugHuntX5CaptionEngineTests.residentMegabytes()
        var files: [LibraryFile] = []
        let started = Date()
        let gaps = await withCheckedContinuation { (continuation: CheckedContinuation<(Double, Int, Int), Never>) in
            var last = DispatchTime.now().uptimeNanoseconds
            var worst = 0.0, over = 0, n = 0
            let timer = Timer.scheduledTimer(withTimeInterval: 0.002, repeats: true) { _ in
                let now = DispatchTime.now().uptimeNanoseconds
                let gap = Double(now - last) / 1e6
                last = now; n += 1; worst = max(worst, gap); if gap > 16 { over += 1 }
            }
            Task {
                files = await LibraryScanner.scanCancellable(folder)
                timer.invalidate()
                continuation.resume(returning: (worst, over, n))
            }
        }
        let scanSeconds = Date().timeIntervalSince(started)
        let memoryAfter = BugHuntX5CaptionEngineTests.residentMegabytes()
        print(String(format: "X5-SCALE scan: %d files in %.2f s, resident %.0f → %.0f MB, main-thread worst gap %.1f ms, %d gaps over 16 ms in %d ticks", files.count, scanSeconds, memoryBefore, memoryAfter, gaps.0, gaps.1, gaps.2))
        XCTAssertEqual(files.count, 50_000)
        XCTAssertLessThan(memoryAfter - memoryBefore, 300)

        // Cancel latency: cancel a second scan a short time after it starts.
        var cancelLatency = 0.0
        var partial = 0
        let task = Task.detached(priority: .utility) { await LibraryScanner.scanCancellable(folder) }
        try await Task.sleep(for: .milliseconds(150))
        let cancelAt = Date()
        task.cancel()
        partial = await task.value.count
        cancelLatency = Date().timeIntervalSince(cancelAt)
        print(String(format: "X5-SCALE cancel: returned %d of 50,000 files %.0f ms after the cancel", partial, cancelLatency * 1000))
        XCTAssertLessThan(cancelLatency, 1.0, "cancel took \(cancelLatency) s")

        // Pause: a paused scan makes no progress; resume finishes it.
        let control = LibraryScanControl()
        let paused = Task.detached(priority: .utility) { await LibraryScanner.scanCancellable(folder, control: control) }
        try await Task.sleep(for: .milliseconds(100))
        control.pause()
        try await Task.sleep(for: .milliseconds(200))
        let foundAtPause = control.found
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(control.found, foundAtPause, "a paused scan went on")
        control.resume()
        let resumed = await paused.value
        XCTAssertEqual(resumed.count, 50_000)

        // Sort and search: the pure ordering over 50,000 entries.
        let entries = files.map { LibraryEntry(file: $0, duration: nil, progress: .unwatched, lastPlayed: nil) }
        var lines: [String] = []
        for sort in [LibrarySort.name, .dateAdded, .size, .duration] {
            var groupCount = 0
            let ms = milliseconds { groupCount = LibraryOrdering.groups(items: entries, folders: [folder], query: "", sort: sort).count }
            lines.append(String(format: "%@ %.0f ms (%d groups)", sort.rawValue, ms, groupCount))
        }
        for query in ["episode 050", "show 123", "zzz", "é"] {
            var hits = 0
            let ms = milliseconds { hits = LibraryOrdering.groups(items: entries, folders: [folder], query: query, sort: .name).flatMap(\.items).count }
            lines.append(String(format: "search \"%@\" %.0f ms (%d hits)", query, ms, hits))
        }
        print("X5-SCALE ordering over 50,000 entries: " + lines.joined(separator: "; "))
        // The same call on the main thread (what a view update would pay if it ran there).
        let main = mainGaps { _ = LibraryOrdering.groups(items: entries, folders: [folder], query: "episode 05", sort: .name) }
        print(String(format: "X5-SCALE search on the main thread: worst main-thread gap %.0f ms", main.worstMs))
    }
}

@MainActor
final class BugHuntX5PlaylistScaleTests: XCTestCase {
    private func ms(_ body: () -> Void) -> Double {
        let t = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
    }

    private func urls(_ n: Int) -> [URL] {
        (0..<n).map { URL(fileURLWithPath: "/Volumes/Music/Artist \($0 / 100)/Album \($0 / 10)/Track \(String(format: "%05d", $0)).mp3") }
    }

    func testPlaylistsOf5000And20000TracksStayQuickPerAction() throws {
        for count in [5_000, 20_000] {
            let list = urls(count)
            var lines: [String] = []
            let before = BugHuntX5CaptionEngineTests.residentMegabytes()
            let prefs = Preferences(defaults: MemoryDefaults())
            prefs.resumePlayback = false
            let model = PlayerModel(preferences: prefs)
            defer { model.shutdown() }
            // Open: the model takes the whole list (the first entry is a real file so a session exists).
            let first = X5.fixture("bands-sdr.mp4")
            var playlist = Playlist.explicit([first] + list)
            lines.append(String(format: "explicit list %.0f ms", ms { playlist = Playlist.explicit([first] + list) }))
            lines.append(String(format: "open %.0f ms", ms { model.open(first, playlist: playlist, autoplay: false) }))
            lines.append(String(format: "visible items (no filter) %.0f ms", ms { _ = model.visiblePlaylistItems }))
            model.listPanel.filter = "album 17"
            var hits = 0
            lines.append(String(format: "filter \"album 17\" %.0f ms (%d hits)", ms { hits = model.visiblePlaylistItems.count }, hits))
            model.listPanel.filter = "zzzz"
            lines.append(String(format: "filter with no hit %.0f ms", ms { _ = model.visiblePlaylistItems }))
            model.listPanel.filter = ""
            lines.append(String(format: "shuffle on %.0f ms", ms { model.playlist.setShuffle(true) }))
            var steps = 0
            lines.append(String(format: "500 Next steps shuffled %.0f ms", ms { for _ in 0..<500 { if model.playlist.advance() != nil { steps += 1 } } }))
            model.playlist.setShuffle(false)
            lines.append(String(format: "500 Next steps in order %.0f ms", ms { for _ in 0..<500 { _ = model.playlist.advance() } }))
            lines.append(String(format: "move 1,000 items %.0f ms", ms { model.movePlaylistItems(from: IndexSet(integersIn: 100..<1100), to: count / 2) }))
            let doomed = Set(list[2_000..<3_000])
            lines.append(String(format: "remove 1,000 items %.0f ms", ms { model.removeFromPlaylist(doomed) }))
            lines.append(String(format: "insert 1,000 items %.0f ms", ms { model.insertIntoPlaylist(Array(urls(count + 1_000).suffix(1_000)), at: 50) }))
            var generator = SystemRandomNumberGenerator()
            lines.append(String(format: "sort by name %.0f ms", ms { _ = PlaylistSort.sorted(model.playlist.items, by: .name, facts: PlaylistSort.Facts(), using: &generator) }))
            let after = BugHuntX5CaptionEngineTests.residentMegabytes()
            print("X5-SCALE playlist \(count): " + lines.joined(separator: "; ") + String(format: "; resident %.0f → %.0f MB", before, after))
        }
    }
}

@MainActor
final class BugHuntX5MediaInfoScaleTests: XCTestCase {
    func testAFileWith40StreamsAnd500ChaptersProbesAndReportsQuickly() throws {
        let folder = try X5.scratch("mediainfo")
        defer { try? FileManager.default.removeItem(at: folder) }
        let srt = folder.appendingPathComponent("s.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nHello\n\n".write(to: srt, atomically: true, encoding: .utf8)
        var meta = ";FFMETADATA1\ntitle=Forty streams\n"
        for c in 0..<500 { meta += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(c * 200)\nEND=\(c * 200 + 199)\ntitle=Chapter \(c + 1) with a fairly long title to check wrapping\n" }
        let metaFile = folder.appendingPathComponent("meta.txt")
        try meta.write(to: metaFile, atomically: true, encoding: .utf8)
        var args = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=100"]
        for a in 0..<19 { args += ["-f", "lavfi", "-i", "sine=f=\(300 + a * 20):d=100:sample_rate=16000"] }
        for _ in 0..<20 { args += ["-i", srt.path] }
        args += ["-i", metaFile.path]
        for i in 0..<40 { args += ["-map", "\(i)"] }
        args += ["-map_metadata", "40", "-map_chapters", "40", "-c:v", "libx264", "-c:a", "aac", "-b:a", "16k", "-c:s", "srt"]
        for a in 0..<19 { args += ["-metadata:s:a:\(a)", "language=\(["eng", "deu", "fra", "spa", "ita"][a % 5])", "-metadata:s:a:\(a)", "title=Track \(a)"] }
        let url = folder.appendingPathComponent("forty.mkv")
        args += ["-y", url.path]
        try X5.ffmpeg(args)

        let before = BugHuntX5CaptionEngineTests.residentMegabytes()
        var info: MediaInfo!
        let t0 = DispatchTime.now().uptimeNanoseconds
        info = try MediaProbe.probe(url)
        let probeMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let t1 = DispatchTime.now().uptimeNanoseconds
        let details = MediaDetails.load(url)
        let detailsMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e6
        let t2 = DispatchTime.now().uptimeNanoseconds
        let json = try MediaInfoReport.json(info: info, details: details, engine: "Extended", decoding: "test", hardware: nil, speed: nil)
        let jsonMs = Double(DispatchTime.now().uptimeNanoseconds - t2) / 1e6
        let after = BugHuntX5CaptionEngineTests.residentMegabytes()
        print(String(format: "X5-SCALE media info: %d streams, %d chapters; probe %.0f ms, details %.0f ms, JSON %.0f ms (%d KB); resident %.0f → %.0f MB", info.streams.count, info.chapters.count, probeMs, detailsMs, jsonMs, json.count / 1024, before, after))
        XCTAssertEqual(info.streams.count, 40)
        XCTAssertEqual(info.chapters.count, 500)
        XCTAssertLessThan(probeMs, 3000)
        XCTAssertLessThan(jsonMs, 1000)
        // The model with it open: track lists and chapter lookups stay quick.
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.resumePlayback = false; prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs); model.isMuted = true
        defer { model.shutdown() }
        let t3 = DispatchTime.now().uptimeNanoseconds
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(15)
        while model.status != .ready, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        print(String(format: "X5-SCALE media info: open in the player to ready %.0f ms; %d audio tracks, %d subtitle choices, %d chapters", Double(DispatchTime.now().uptimeNanoseconds - t3) / 1e6, model.audioTracks.count, model.subtitleTracks.count, model.chapters.count))
        XCTAssertEqual(model.status, .ready)
        let t4 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<2000 { _ = ChapterList.index(at: Double(i) / 200, in: model.chapters) }
        print(String(format: "X5-SCALE 2,000 chapter lookups %.1f ms", Double(DispatchTime.now().uptimeNanoseconds - t4) / 1e6))
    }
}

@MainActor
final class BugHuntX5LogFloodTests: XCTestCase {
    func testAHundredThousandLineFloodKeepsTheRingFixedAndTheReadsQuick() throws {
        let store = LogStore()
        let before = BugHuntX5CaptionEngineTests.residentMegabytes()
        let t0 = DispatchTime.now().uptimeNanoseconds
        // Four writers at once, as FFmpeg threads and the app would.
        DispatchQueue.concurrentPerform(iterations: 4) { w in
            for i in 0..<25_000 { store.record(i % 7 == 0 ? .error : .info, "FFmpeg/flood\(w)", "Will reconnect at \(i) in 0 second(s), error=Input/output error http://user:secret@127.0.0.1:1/x?token=abc /Users/someone/Movies/file \(i)") }
        }
        let writeMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let t1 = DispatchTime.now().uptimeNanoseconds
        var lines: [LogLine] = []
        for _ in 0..<20 { lines = store.snapshot() }
        let snapMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e6 / 20
        let t2 = DispatchTime.now().uptimeNanoseconds
        let text = LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "reconnect", range: .all, includeFileNames: false, header: "h", now: Date())
        let exportMs = Double(DispatchTime.now().uptimeNanoseconds - t2) / 1e6
        let after = BugHuntX5CaptionEngineTests.residentMegabytes()
        print(String(format: "X5-SCALE log flood: 100,000 lines from 4 threads in %.0f ms (%.1f µs/line); ring %d, dropped %d; snapshot %.1f ms; export of the ring %.0f ms (%d KB); resident %.0f → %.0f MB", writeMs, writeMs * 1000 / 100_000, store.count, store.dropped, snapMs, exportMs, text.utf8.count / 1024, before, after))
        XCTAssertEqual(store.count, LogStore.capacity)
        XCTAssertEqual(store.dropped, 100_000 - LogStore.capacity)
        XCTAssertTrue(lines.allSatisfy { !$0.message.contains("secret") && !$0.message.contains("token=abc") }, "a login or secret reached the log")
        XCTAssertEqual(lines.map(\.id), lines.map(\.id).sorted(), "ring order")
        XCTAssertFalse(text.contains("someone"), "file names left out")
    }
}
