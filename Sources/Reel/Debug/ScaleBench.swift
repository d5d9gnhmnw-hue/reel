import AppKit
import Foundation

/// `Reel --scale-bench FILE [--tracks N] [--chapter-file FILE500] [--phases plm]`: the scale checks that need a real window and real scrolling.
/// p: the playlist panel over N synthetic entries (default 5,000 and then 20,000), scrolled end to end in steps and in one jump;
/// m: the Media Info sheet over a file with 500 chapter rows, scrolled the same way;
/// l: the log window while 100,000 lines arrive from a background thread, then scrolled.
/// Each prints the main thread's gaps over 16 ms (from `MainLoopGapMeter`, a 2 ms timer) and the longest one. A line starting `FAIL` is a finding.
@MainActor
enum ScaleBench {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--scale-bench"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        let chapters = args.firstIndex(of: "--chapter-file").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        let phases = args.firstIndex(of: "--phases").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "plm"
        let counts = args.firstIndex(of: "--tracks").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }.map { [$0] } ?? [5_000, 20_000]
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            var findings = 0
            func report(_ label: String, _ r: (ticks: Int, over16: Int, longest: Double, p99: Double, mean: Double), limit: Double) {
                print(String(format: "%@: %d gaps over 16 ms of %d ticks, longest %.1f ms, p99 %.1f ms", label, r.over16, r.ticks, r.longest * 1000, r.p99 * 1000))
                if r.longest > limit { findings += 1; print(String(format: "FAIL %@: the main thread stood still for %.0f ms (limit %.0f ms)", label, r.longest * 1000, limit * 1000)) }
            }
            @MainActor func scrollView(in view: NSView?) -> NSScrollView? {
                guard let view else { return nil }
                var best: NSScrollView?
                @MainActor func walk(_ v: NSView) {
                    if let s = v as? NSScrollView, let doc = s.documentView, doc.frame.height > s.contentView.bounds.height * 2 {
                        if best == nil || doc.frame.height > best!.documentView!.frame.height { best = s }
                    }
                    for sub in v.subviews { walk(sub) }
                }
                walk(view)
                return best
            }
            @MainActor func scrollThrough(_ scroll: NSScrollView, step: CGFloat = 90, pause: Int = 8) async -> (ticks: Int, over16: Int, longest: Double, p99: Double, mean: Double) {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                try? await Task.sleep(for: .milliseconds(300))
                let meter = MainLoopGapMeter()
                meter.start()
                let height = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
                var y: CGFloat = 0
                while y < height {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    y += step
                    try? await Task.sleep(for: .milliseconds(pause))
                }
                // Jumps: end, start, middle.
                for target in [height, 0, height / 2, height * 0.9, height * 0.1] {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try? await Task.sleep(for: .milliseconds(120))
                }
                return meter.stop()
            }

            let controller = WindowManager.shared.newWindow()
            controller.window?.setContentSize(NSSize(width: 1100, height: 700))
            controller.window?.makeKeyAndOrderFront(nil)
            let model = controller.model
            model.volume = 0
            model.preferences.queueNextEpisodes = false
            model.open(url, autoplay: false)
            for _ in 0..<150 where model.status != .ready { try? await Task.sleep(for: .milliseconds(100)) }
            guard model.status == .ready else { print("scale-bench: the file did not open"); exit(2) }
            try? await Task.sleep(for: .seconds(1))

            if phases.contains("p") {
                for count in counts {
                    var urls = [url]
                    for n in 1..<count { urls.append(URL(fileURLWithPath: "/private/tmp/reel-scale-bench/Album \(n / 100)/Track \(String(format: "%05d", n)).mp4")) }
                    let t0 = CFAbsoluteTimeGetCurrent()
                    model.playlist = Playlist.explicit(urls)
                    model.showsPlaylist = true
                    try? await Task.sleep(for: .seconds(1.5))
                    print(String(format: "playlist %d: panel shown %.0f ms after the list was set", count, (CFAbsoluteTimeGetCurrent() - t0) * 1000 - 1500))
                    if let scroll = scrollView(in: controller.window?.contentView) {
                        report("playlist \(count) scrolled end to end and in jumps", await scrollThrough(scroll), limit: 0.25)
                    } else { findings += 1; print("FAIL playlist \(count): no scroll view found in the window") }
                    // A filter typed over the whole list.
                    let meter = MainLoopGapMeter()
                    meter.start()
                    model.listPanel.filter = "Track 0012"
                    try? await Task.sleep(for: .seconds(1))
                    model.listPanel.filter = ""
                    try? await Task.sleep(for: .seconds(1))
                    report("playlist \(count) filtered and cleared", meter.stop(), limit: 0.25)
                    model.showsPlaylist = false
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }

            if phases.contains("k") { await ListProbe.run() }
            if phases.contains("n") {
                let real = args.firstIndex(of: "--files").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } == "real"
                let label = args.firstIndex(of: "--label").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "playlist"
                for count in counts {
                    model.open(url, autoplay: false)
                    for _ in 0..<150 where model.status != .ready { try? await Task.sleep(for: .milliseconds(100)) }
                    await ScaleBenchList.run(model: model, controller: controller, url: url, count: count, real: real, label: label)
                }
            }

            if phases.contains("m"), let chapters {
                model.open(chapters, autoplay: false)
                for _ in 0..<150 where model.status != .ready || model.chapters.count < 400 { try? await Task.sleep(for: .milliseconds(100)) }
                print("media info: \(model.chapters.count) chapters loaded")
                let t0 = CFAbsoluteTimeGetCurrent()
                let meter = MainLoopGapMeter()
                meter.start()
                model.showsMediaInfo = true
                try? await Task.sleep(for: .seconds(2))
                report(String(format: "media info opened with %d chapters (%.0f ms in all)", model.chapters.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000 - 2000), meter.stop(), limit: 0.25)
                var found: NSScrollView?
                for window in NSApp.windows { if let s = scrollView(in: window.contentView), s.documentView!.frame.height > 3000 { found = s } }
                if let found { report("media info scrolled", await scrollThrough(found, step: 60), limit: 0.25) } else { print("media info: no scrollable area taller than 3000 points (the sheet may be laid out lazily or not scroll)") }
                model.showsMediaInfo = false
                try? await Task.sleep(for: .milliseconds(500))
            }

            if phases.contains("l") {
                LogWindow.show()
                LogWindow.current?.setFrameAutosaveName("")
                LogWindow.viewModel?.level = .debug
                try? await Task.sleep(for: .seconds(1))
                let meter = MainLoopGapMeter()
                meter.start()
                let producers = 4, each = 25_000
                let running = FlightCounter()
                running.add(producers)
                let t0 = CFAbsoluteTimeGetCurrent()
                for p in 0..<producers {
                    DispatchQueue.global().async {
                        for n in 0..<each { LogStore.shared.record(n % 7 == 0 ? .warning : .info, "Bench\(p)", "line \(n) from producer \(p): the quick brown fox jumps over the lazy dog") }
                        running.add(-1)
                    }
                }
                while running.count > 0 { try? await Task.sleep(for: .milliseconds(20)) }
                try? await Task.sleep(for: .seconds(1.5))
                let wall = CFAbsoluteTimeGetCurrent() - t0
                report(String(format: "log window during a %d-line flood from %d threads (%.1f s)", producers * each, producers, wall), meter.stop(), limit: 0.25)
                print("log window now holds \(LogWindow.viewModel?.lines.count ?? 0) lines of \(LogWindow.viewModel?.totalInRing ?? 0) in the ring")
                if let scroll = scrollView(in: LogWindow.current?.contentView) { report("log window scrolled", await scrollThrough(scroll, step: 60), limit: 0.25) } else { print("log: no scroll view found") }
                LogWindow.current?.close()
            }
            print(findings == 0 ? "scale-bench: no findings" : "scale-bench: \(findings) finding(s)")
            model.shutdown()
            exit(findings == 0 ? 0 : 1)
        }
        return true
    }
}

/// The numbers of one measured stretch, as one line of the bench output (`before-*.txt` / `after-*.txt` in the round folder).
@MainActor
struct BenchLine {
    static func print(_ label: String, _ r: (ticks: Int, over16: Int, longest: Double, p99: Double, mean: Double), over50: Int, extra: String = "") {
        Swift.print(String(format: "%@: %d of %d ticks over 16 ms (%.2f%%), %d over 50 ms, longest %.1f ms, p99 %.1f ms%@", label, r.over16, r.ticks,
                           r.ticks > 0 ? Double(r.over16) * 100 / Double(r.ticks) : 0, over50, r.longest * 1000, r.p99 * 1000, extra.isEmpty ? "" : " | " + extra))
    }
}

@MainActor
enum ScaleBenchList {
    static func table(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let t = view as? NSTableView { return t }
        for sub in view.subviews { if let t = table(in: sub) { return t } }
        return nil
    }

    static func megabytes() -> Double { LibraryDebug.footprintMegabytes() }

    /// Measures `body` with the gap meter running, then lets the main thread settle for `settle` ms.
    static func measure(_ label: String, settle: Int = 400, extra: @MainActor () -> String = { "" }, _ body: @MainActor () async -> Void) async {
        let meter = MainLoopGapMeter()
        ListDiagnostics.reset()
        meter.start()
        await body()
        try? await Task.sleep(for: .milliseconds(settle))
        let r = meter.stop()
        let e = extra()
        BenchLine.print(label, r, over50: meter.over50, extra: (e.isEmpty ? "" : e + "; ") + "builds " + ListDiagnostics.summary)
    }

    /// Top to bottom and back in `ticks` steps each (8 ms apart), then five flings, then jump to the end and back.
    static func scrollAll(_ label: String, scroll: NSScrollView, ticks: Int = 400, deadline: Double = 120) async {
        let height = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
        func go(_ y: CGFloat) { scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(height, y)))); scroll.reflectScrolledClipView(scroll.contentView) }
        go(0)
        try? await Task.sleep(for: .milliseconds(300))
        let t0 = CFAbsoluteTimeGetCurrent()
        await measure("\(label) scrolled top to bottom (\(ticks) ticks)", settle: 200) {
            for i in 0...ticks {
                if CFAbsoluteTimeGetCurrent() - t0 > deadline { Swift.print("  (stopped after \(i) of \(ticks) ticks: \(Int(deadline)) s budget)"); break }
                go(height * CGFloat(i) / CGFloat(ticks))
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        await measure("\(label) scrolled bottom to top (\(ticks) ticks)", settle: 200) {
            for i in 0...ticks {
                if CFAbsoluteTimeGetCurrent() - t1 > deadline { Swift.print("  (stopped after \(i) of \(ticks) ticks: \(Int(deadline)) s budget)"); break }
                go(height * CGFloat(ticks - i) / CGFloat(ticks))
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        await measure("\(label) five fast flings (60 ticks of 4 ms, a fifth of the list each)", settle: 300) {
            for f in 0..<5 {
                if CFAbsoluteTimeGetCurrent() - t2 > deadline { break }
                let from = height * CGFloat([0.05, 0.6, 0.2, 0.9, 0.35][f]), span = height * 0.2 * (f % 2 == 0 ? 1 : -1)
                for i in 0...60 { go(from + span * CGFloat(i) / 60); try? await Task.sleep(for: .milliseconds(4)) }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        await measure("\(label) jump to end, to start, to end", settle: 300) {
            for y in [height, 0, height] { go(y); try? await Task.sleep(for: .milliseconds(250)) }
        }
    }

    /// REEL_BENCH_STEPS=scroll,idle,playing (only when named),typing,clear,sort,select,remove,shuffle,next picks the steps (all when unset).
    static func wants(_ step: String) -> Bool {
        guard let list = ProcessInfo.processInfo.environment["REEL_BENCH_STEPS"] else { return true }
        return list.split(separator: ",").contains { $0 == step }
    }

    static func run(model: PlayerModel, controller: PlayerWindowController, url: URL, count: Int, real: Bool, label: String) async {
        var urls = [url]
        let dir = URL(fileURLWithPath: "/private/tmp/reel-scale-bench")
        if real {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for n in 1..<count {
                let sub = dir.appendingPathComponent("Album \(n / 100)", isDirectory: true)
                if n % 100 == 0 { try? fm.createDirectory(at: sub, withIntermediateDirectories: true) }
                let link = sub.appendingPathComponent("Track \(String(format: "%05d", n)).mp4")
                if !fm.fileExists(atPath: link.path) { try? fm.createSymbolicLink(at: link, withDestinationURL: url.standardizedFileURL) }
                urls.append(link)
            }
        } else {
            for n in 1..<count { urls.append(dir.appendingPathComponent("Album \(n / 100)/Track \(String(format: "%05d", n)).mp4")) }
        }
        print("--- \(label) \(count) tracks (\(real ? "real files" : "files that do not exist")) ---")
        model.showsPlaylist = false
        try? await Task.sleep(for: .milliseconds(400))
        let before = megabytes()
        ListDiagnostics.reset()
        let t0 = CFAbsoluteTimeGetCurrent()
        model.playlist = Playlist.explicit(urls)
        model.showsPlaylist = true
        var first = -1.0
        for _ in 0..<5000 {
            if let t = table(in: controller.window?.contentView), t.numberOfRows > 0, t.rowView(atRow: 0, makeIfNecessary: false) != nil { first = (CFAbsoluteTimeGetCurrent() - t0) * 1000; break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        print(String(format: "%@ %d: time to first row %.0f ms; builds %@; memory %.0f MB (+%.0f MB for the list)", label, count, first, ListDiagnostics.summary, megabytes(), megabytes() - before))
        try? await Task.sleep(for: .seconds(1))
        guard let content = controller.window?.contentView else { return }
        if wants("scroll"), let scroll = ScaleBenchList.scroll(in: content) {
            await scrollAll("\(label) \(count)", scroll: scroll)
        } else if wants("scroll") { print("FAIL \(label) \(count): no scroll view") }
        print(String(format: "%@ %d: memory after scrolling %.0f MB", label, count, megabytes()))

        if ProcessInfo.processInfo.environment["REEL_BENCH_STEPS"]?.split(separator: ",").contains("playing") == true { await ScaleBenchList.restartsWhilePlaying(model: model, controller: controller, label: label, count: count) }
        if wants("idle") { await ScaleBenchList.idleRestart(model: model, controller: controller, label: label, count: count) }
        // A viewer pauses between scrolling and typing; REEL_BENCH_PAUSE seconds (default 1.2) stand for that pause.
        if wants("typing") { try? await Task.sleep(for: .seconds(Double(ProcessInfo.processInfo.environment["REEL_BENCH_PAUSE"] ?? "") ?? 1.2)) }
        // Search typed one character at a time, then cleared.
        let typed = Array("Track 0012")
        if wants("typing") { await measure("\(label) \(count) search typed (\(typed.count) characters, 150 ms apart)", settle: 700) {
            var text = ""
            for ch in typed { text.append(ch); model.listPanel.filter = text; if ProcessInfo.processInfo.environment["REEL_BENCH_VERBOSE"] == "1" { print(String(format: "  typed '%@' at %.3f; rows %d", text, CFAbsoluteTimeGetCurrent().truncatingRemainder(dividingBy: 1000), model.panelRows.rows.count)) }; try? await Task.sleep(for: .milliseconds(150)) }
        } } else { model.listPanel.filter = "Track 0012"; try? await Task.sleep(for: .seconds(1)) }
        let tClear = CFAbsoluteTimeGetCurrent()
        var rowsAfter = -1.0
        if wants("clear") { await measure("\(label) \(count) search cleared", settle: 600, extra: { String(format: "table shows all %d rows after %.0f ms", count, rowsAfter) }) {
            model.listPanel.filter = ""
            for _ in 0..<3000 {
                if let t = table(in: controller.window?.contentView), t.numberOfRows == count { rowsAfter = (CFAbsoluteTimeGetCurrent() - tClear) * 1000; break }
                try? await Task.sleep(for: .milliseconds(1))
            }
        } } else { model.listPanel.filter = ""; try? await Task.sleep(for: .seconds(1)) }
        // Sorting, select all, removing 1,000, shuffle, next track.
        if wants("sort") {
            // Start from a shuffled list so every sort really moves rows; the total time is until the list shows the new order.
            // The files are named like episodes (Show S03E0412 ...) so the episode sort has real work: with names that hold no episode number the
            // sort changes nothing and the bench would wait for an order change that never comes (the old 9.3 s "episode sort" was that wait).
            var named = Array(model.playlist.items.prefix(1))
            for n in 1..<count { named.append(URL(fileURLWithPath: "/private/tmp/reel-scale-bench/Show \(n % 7)/Show S\(String(format: "%02d", n % 12 + 1))E\(String(format: "%04d", (n * 7919) % count)) part \(n).mp4")) }
            model.playlist = Playlist.explicit(named)
            try? await Task.sleep(for: .seconds(1))
            model.applyOrder(named.shuffled(), undoTo: nil, isPermutation: true)
            try? await Task.sleep(for: .seconds(1))
            for sort in [PlaylistSort.name, .episode] {
                let shuffled = model.playlist.items
                let t = CFAbsoluteTimeGetCurrent()
                let old = await Task.detached { LegacySortBench.sorted(shuffled, by: sort, title: { PlaylistText.title(for: $0) }) }.value
                let oldMs = (CFAbsoluteTimeGetCurrent() - t) * 1000
                let t2 = CFAbsoluteTimeGetCurrent()
                var g = SystemRandomNumberGenerator()
                let new = await Task.detached { { var f = PlaylistSort.Facts(); f.title = { PlaylistText.title(for: $0) }; return PlaylistSort.sorted(shuffled, by: sort, facts: f, using: &g) }() }.value
                let newMs = (CFAbsoluteTimeGetCurrent() - t2) * 1000
                print(String(format: "%@ %d sort by %@ in the background, same machine: old code %.0f ms, new code %.0f ms, same order: %@", label, count, sort.rawValue, oldMs, newMs, old == new ? "yes" : "NO"))
            }
            for sort in [PlaylistSort.name, .episode, .duration, .dateAdded] {
                let before = model.playlist.items
                var wall = 0.0, total = 0.0
                await measure("\(label) \(count) sort by \(sort.rawValue) (from a shuffled list)", settle: 600, extra: { String(format: "call returned after %.0f ms, new order shown after %.0f ms", wall, total) }) {
                    let t = CFAbsoluteTimeGetCurrent()
                    model.sortPlaylist(sort)
                    wall = (CFAbsoluteTimeGetCurrent() - t) * 1000
                    for _ in 0..<3000 where model.playlist.items == before { try? await Task.sleep(for: .milliseconds(2)) }
                    total = (CFAbsoluteTimeGetCurrent() - t) * 1000
                }
                model.undoPlaylistSort()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        if wants("select") {
            await measure("\(label) \(count) select all", settle: 600) { model.listPanel.selection = Set(model.playlist.items) }
            await measure("\(label) \(count) deselect", settle: 400) { model.listPanel.selection = [] }
        }
        if wants("remove") {
            let doomed = Set(model.playlist.items.dropFirst().prefix(min(1000, count / 2)))
            await measure("\(label) \(count) remove \(doomed.count) selected rows", settle: 800) { model.listPanel.selection = doomed; model.removeFromPlaylist(doomed) }
        }
        if wants("shuffle") {
            await measure("\(label) \(count) shuffle on", settle: 600) { model.toggleShuffle() }
            await measure("\(label) \(count) shuffle off", settle: 600) { model.toggleShuffle() }
        }
        if wants("next") {
            await measure("\(label) \(count) next track x5 (list visible)", settle: 300) {
                for _ in 0..<5 { model.openNext(); try? await Task.sleep(for: .milliseconds(500)) }
            }
        }
        print(String(format: "%@ %d: memory at the end %.0f MB", label, count, megabytes()))
        model.showsPlaylist = false
        try? await Task.sleep(for: .milliseconds(500))
    }

    static func scroll(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, let doc = s.documentView, doc.frame.height > s.contentView.bounds.height * 2 {
                if best == nil || doc.frame.height > best!.documentView!.frame.height { best = s }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(view)
        return best
    }
}
