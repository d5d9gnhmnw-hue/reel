import AppKit
import Foundation

/// `--scale-bench ... REEL_BENCH_STEPS=scroll,idle`: scrolls a long playlist far, stops, and watches the idle restart of the list
/// (Views/PlaylistIdleRestart.swift): that it happens, what it costs the main thread, and that the place, the selection and the pixels are the same
/// after it. A run-loop observer ahead of Core Animation's commit notes the state at the end of every turn, so a turn that would have been drawn
/// with the new list at the wrong place shows up as a line starting `FAIL`.
extension ScaleBenchList {
    @MainActor
    static func idleRestart(model: PlayerModel, controller: PlayerWindowController, label: String, count: Int) async {
        guard let content = controller.window?.contentView, let scroll = ScaleBenchList.scroll(in: content) else { print("FAIL \(label) \(count): no scroll view for the idle restart check"); return }
        let rows = model.panelRows
        let height = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
        // Scroll through a long stretch in steps (every row on the way is drawn), then stop at an offset that is not a whole row.
        let target = (height * 0.37).rounded() + 13
        var y: CGFloat = 0
        while y < target { scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView); y += 90; try? await Task.sleep(for: .milliseconds(3)) }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target)); scroll.reflectScrolledClipView(scroll.contentView)
        let rowHeight = ScaleBenchList.table(in: content).map { $0.rect(ofRow: 1).minY - $0.rect(ofRow: 0).minY } ?? 1
        let middleRow = Int((target + scroll.contentView.bounds.height / 2) / max(rowHeight, 1))
        let selected = model.playlist.items.indices.contains(middleRow) ? model.playlist.items[middleRow] : nil
        if let selected { model.listPanel.selection = [selected] }
        let drawnBefore = rows.drawnCount
        let restartsBefore = rows.idleRestarts
        let identityBefore = ObjectIdentifier(scroll)
        let t0 = CFAbsoluteTimeGetCurrent()
        var states: [(t: Double, same: Bool, y: CGFloat, rows: Int, shown: Int)] = []
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, PlaylistIdleRestartView.observerOrder + 500) { _, _ in
            MainActor.assumeIsolated {
                guard let current = ScaleBenchList.scroll(in: controller.window?.contentView) else { return }
                let table = ScaleBenchList.table(in: current)
                var shown = 0
                if let table {
                    let visible = table.rows(in: current.contentView.bounds)
                    for row in visible.location..<(visible.location + visible.length) where table.rowView(atRow: row, makeIfNecessary: false) != nil { shown += 1 }
                }
                states.append(((CFAbsoluteTimeGetCurrent() - t0) * 1000, ObjectIdentifier(current) == identityBefore, current.contentView.bounds.origin.y, table?.numberOfRows ?? -1, shown))
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let meter = MainLoopGapMeter()
        meter.start()
        func capture(_ view: NSView) -> NSBitmapImageRep? {
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap
        }
        func save(_ bitmap: NSBitmapImageRep?, _ name: String) {
            guard let dir = ProcessInfo.processInfo.environment["REEL_BENCH_PNG"], let data = bitmap?.representation(using: .png, properties: [:]) else { return }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        /// What a viewer sees of the list: for every visible row, its place from the top of the view, whether it is selected, and its words.
        func signature(_ scroll: NSScrollView) -> String {
            guard let table = scroll.documentView as? NSTableView else { return "" }
            let visible = table.rows(in: scroll.contentView.bounds)
            var lines: [String] = []
            for row in visible.location..<(visible.location + visible.length) {
                guard let view = table.rowView(atRow: row, makeIfNecessary: false) else { lines.append("\(row) missing"); continue }
                var words: [String] = []
                func walk(_ v: NSView) {
                    if let label = v.accessibilityLabel(), !label.isEmpty, !words.contains(label) { words.append(label) }
                    for sub in v.subviews { walk(sub) }
                }
                walk(view)
                lines.append(String(format: "%d @%.1f %@ %@", row, table.rect(ofRow: row).minY - scroll.contentView.bounds.origin.y, view.isSelected ? "selected" : "-", words.joined(separator: "|")))
            }
            return lines.joined(separator: "\n")
        }
        try? await Task.sleep(for: .milliseconds(300))
        let signatureBefore = signature(scroll)
        var restartedAt = -1.0
        for _ in 0..<3000 {
            if rows.idleRestarts > restartsBefore { restartedAt = (CFAbsoluteTimeGetCurrent() - t0) * 1000; break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        try? await Task.sleep(for: .milliseconds(600))
        let result = meter.stop()
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        guard let after = ScaleBenchList.scroll(in: controller.window?.contentView) else { print("FAIL \(label) \(count): no scroll view after the idle restart"); return }
        let offsetAfter = after.contentView.bounds.origin.y
        let selectedRows = ScaleBenchList.table(in: after)?.selectedRowIndexes.map { $0 } ?? []
        save(capture(after), "idle-after.png")
        let signatureAfter = signature(after)
        print(String(format: "%@ %d idle restart: drawn rows before %d, after %d; restarts %d; restart began %.0f ms after the scroll stopped; new list: %@",
                     label, count, drawnBefore, rows.drawnCount, rows.idleRestarts - restartsBefore, restartedAt, ObjectIdentifier(after) != identityBefore ? "yes" : "no (same list)"))
        print(String(format: "%@ %d idle restart: scroll offset before %.1f, after %.1f (%@); selected row %d before, %@ after (%@)",
                     label, count, target, offsetAfter, abs(offsetAfter - target) < 0.5 ? "same" : "FAIL moved", middleRow, selectedRows.map(String.init).joined(separator: ","),
                     selectedRows == [middleRow] ? "same" : "FAIL changed"))
        BenchLine.print("\(label) \(count) idle restart main thread", result, over50: meter.over50)
        let visibleRows = signatureBefore.split(separator: "\n").count
        print("\(label) \(count) idle restart: \(visibleRows) visible rows before, \(signatureAfter.split(separator: "\n").count) after; row places, selection and words \(signatureBefore == signatureAfter ? "identical" : "FAIL different")")
        if signatureBefore != signatureAfter { print("--- before\n\(signatureBefore)\n--- after\n\(signatureAfter)") }
        if let first = signatureAfter.split(separator: "\n").first(where: { $0.contains("selected") }) { print("  e.g. \(first)") }
        let wrongTurns = states.filter { !$0.same && abs($0.y - target) > 0.5 && $0.rows > 0 }
        print("\(label) \(count) idle restart: \(states.count) run-loop turns noted before the commit; turns with the new list at another place: \(wrongTurns.count)")
        let blank = states.filter { !$0.same && $0.shown == 0 }
        print("\(label) \(count) idle restart: turns with the new list present but no row drawn in it yet: \(blank.count) (\(blank.isEmpty ? 0 : Int(blank.last!.t - blank.first!.t)) ms from the first to the last)")
        for turn in states.filter({ !$0.same }).prefix(8) { print(String(format: "  turn at %.1f ms: new list, offset %.1f, rows %d, visible rows drawn %d", turn.t, turn.y, turn.rows, turn.shown)) }
        if !wrongTurns.isEmpty { print("FAIL \(label) \(count): a frame would have shown the new list at another place") }
    }

    /// `REEL_BENCH_STEPS=playing`: the video plays (repeating) while the list is scrolled far and restarts itself ten times; prints the dropped and late
    /// frames of the Playback Statistics before and after, the engine, and the main-thread gaps across all restarts. Audio underruns (extended engine) are printed too.
    @MainActor
    static func restartsWhilePlaying(model: PlayerModel, controller: PlayerWindowController, label: String, count: Int) async {
        guard let content = controller.window?.contentView else { return }
        model.playlist.repeatMode = .one
        model.showsStatistics = true
        model.play()
        try? await Task.sleep(for: .seconds(2))
        let start = model.statistics
        var worst = 0.0, restarts = 0
        var gapsOver50 = 0
        for round in 1...10 {
            guard let scroll = ScaleBenchList.scroll(in: content) else { print("FAIL \(label) \(count): no scroll view"); return }
            let height = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
            let before = model.panelRows.idleRestarts
            let meter = MainLoopGapMeter()
            meter.start()
            var y: CGFloat = 0
            let target = min(height, CGFloat(Double(ProcessInfo.processInfo.environment["REEL_BENCH_DEPTH"] ?? "") ?? 380_000))
            while y < target { scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView); y += 500; try? await Task.sleep(for: .milliseconds(3)) }
            let rows0 = model.panelRows.drawnCount
            for _ in 0..<4000 where model.panelRows.idleRestarts == before { try? await Task.sleep(for: .milliseconds(1)) }
            try? await Task.sleep(for: .milliseconds(700))
            let drawnBefore = rows0
            let r = meter.stop()
            if model.panelRows.idleRestarts > before { restarts += 1 }
            print(String(format: "%@ %d playing round %d (%d rows drawn before): restarted %@; gaps over 50 ms %d; longest %.1f ms; dropped %@ late %@ underruns %@", label, count, round, drawnBefore,
                         model.panelRows.idleRestarts > before ? "yes" : "NO", meter.over50, r.longest * 1000,
                         model.statistics?.droppedFrames.map(String.init) ?? "-", model.statistics?.lateFrames.map(String.init) ?? "-", model.statistics?.audioUnderruns.map(String.init) ?? "-"))
            worst = max(worst, r.longest * 1000); gapsOver50 += meter.over50
            // Back to the top without drawing every row again, then a pause.
            if let top = ScaleBenchList.scroll(in: content) { top.contentView.scroll(to: .zero); top.reflectScrolledClipView(top.contentView) }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let end = model.statistics
        print(String(format: "%@ %d playing: engine %@, decoder %@; %d of 10 restarts; dropped frames %@ -> %@; late frames %@ -> %@; audio underruns %@ -> %@; frames delivered %@ -> %@; longest main-thread gap %.1f ms",
                     label, count, end?.engine.rawValue ?? "-", end?.decoder ?? "-", restarts,
                     start?.droppedFrames.map(String.init) ?? "-", end?.droppedFrames.map(String.init) ?? "-",
                     start?.lateFrames.map(String.init) ?? "-", end?.lateFrames.map(String.init) ?? "-",
                     start?.audioUnderruns.map(String.init) ?? "-", end?.audioUnderruns.map(String.init) ?? "-",
                     start?.framesDelivered.map(String.init) ?? "-", end?.framesDelivered.map(String.init) ?? "-", worst))
    }
}
