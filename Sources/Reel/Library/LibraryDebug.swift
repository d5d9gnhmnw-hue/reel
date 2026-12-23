import AppKit
import Foundation

/// `Reel --library-bench [COUNT]`: makes COUNT (default 10,000) empty files named like episodes in a throwaway folder, adds it to a Library window
/// and measures the scan, the search/sort passes and the main thread's longest gaps while the grid scrolls end to end (the cost the owner feels).
/// `Reel --library-snapshot DIR FOLDER`: adds FOLDER (generated fixtures), shows the window and saves `0.1.52-library.png` into DIR.
/// Both keep every setting and cache in throwaway folders (see StateIsolation).
@MainActor
enum LibraryDebug {
    static func bench(count: Int) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "library bench")
        Task { @MainActor in
            withExtendedLifetime(activity) {}
            let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-library-bench-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(work)
            let fm = FileManager.default
            let shows = max(1, count / 250)
            for show in 0..<shows {
                for season in 0..<5 {
                    let dir = work.appendingPathComponent("Show \(show + 1)/Season \(season + 1)", isDirectory: true)
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    for episode in 0..<(count / shows / 5 + 1) {
                        guard show * 5 * (count / shows / 5 + 1) + season * (count / shows / 5 + 1) + episode < count else { break }
                        fm.createFile(atPath: dir.appendingPathComponent("Episode \(episode + 1).mkv").path, contents: Data())
                    }
                }
            }
            let model = LibraryModel()
            LibraryWindow.show(with: model)
            let window = LibraryWindow.current
            window?.setContentSize(NSSize(width: 1100, height: 760))
            try? await Task.sleep(for: .milliseconds(500))
            var t0 = CFAbsoluteTimeGetCurrent()
            let outcome = model.addFolder(work)
            for _ in 0..<600 where model.isScanning || model.totalFiles == 0 { try? await Task.sleep(for: .milliseconds(20)) }
            await model.deriveNow()
            print(String(format: "bench: add + scan of %d files (%@): %.2f s -> %d files in %d groups", count, "\(outcome)", CFAbsoluteTimeGetCurrent() - t0, model.totalFiles, model.groups.count))

            for sort in LibrarySort.allCases {
                model.sort = sort
                t0 = CFAbsoluteTimeGetCurrent()
                await model.deriveNow()
                print(String(format: "bench: sort %@: %.0f ms total, %.0f ms off the main thread", sort.label, (CFAbsoluteTimeGetCurrent() - t0) * 1000, model.lastDeriveSeconds * 1000))
            }
            model.sort = .name
            t0 = CFAbsoluteTimeGetCurrent()
            model.query = "episode 12"
            await model.deriveNow()
            print(String(format: "bench: search \"episode 12\": %.0f ms, %d of %d files shown", (CFAbsoluteTimeGetCurrent() - t0) * 1000, model.shownFiles, model.totalFiles))
            model.query = ""
            await model.deriveNow()

            // Scroll the grid end to end in steps, measuring the main thread.
            @MainActor func scrollView(in view: NSView?) -> NSScrollView? {
                guard let view else { return nil }
                if let s = view as? NSScrollView, s.documentView != nil { return s }
                for sub in view.subviews { if let s = scrollView(in: sub) { return s } }
                return nil
            }
            try? await Task.sleep(for: .milliseconds(500))
            if let scroll = scrollView(in: window?.contentView) {
                let meter = MainLoopGapMeter()
                meter.start()
                let height = model.layout.contentHeight
                var y: CGFloat = 0
                var steps = 0
                while y < height {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    y += 140
                    steps += 1
                    try? await Task.sleep(for: .milliseconds(8))
                }
                let r = meter.stop()
                print(String(format: "bench: scrolling %d steps over %.0f points of grid: %d gaps over 16 ms (%d over 50 ms) of %d ticks, longest %.1f ms, p99 %.1f ms", steps, height, r.over16, meter.over50, r.ticks, r.longest * 1000, r.p99 * 1000))
            } else {
                print("bench: no scroll view found")
            }
            // The list view over the same files: the columns, a smart folder, the scroll, and what memory costs.
            model.viewMode = .list
            switch ProcessInfo.processInfo.environment["REEL_BENCH_COLUMNS"] {
            case "name": model.columns = [.name]
            case "default": model.columns = LibraryColumn.defaults
            default: model.columns = LibraryColumn.allCases
            }
            model.activeSmartFolderID = SmartFolder.unwatched.id
            t0 = CFAbsoluteTimeGetCurrent()
            await model.deriveNow()
            print(String(format: "bench: list view + smart folder \"Unwatched\": %.0f ms total, %.0f ms off the main thread, %d rows", (CFAbsoluteTimeGetCurrent() - t0) * 1000, model.lastDeriveSeconds * 1000, model.layout.rows.count))
            try? await Task.sleep(for: .milliseconds(600))
            @MainActor func listPass(_ label: String) async {
                guard let scroll = scrollView(in: window?.contentView) else { print("bench: no scroll view found"); return }
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                let meter = MainLoopGapMeter()
                meter.start()
                let height = model.layout.contentHeight
                var y: CGFloat = 0
                var steps = 0
                while y < height {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    y += 140
                    steps += 1
                    try? await Task.sleep(for: .milliseconds(8))
                }
                let r = meter.stop()
                print(String(format: "bench: list scrolling (%@) %d steps over %.0f points: %d gaps over 16 ms (%d over 50 ms) of %d ticks, longest %.1f ms, p99 %.1f ms", label, steps, height, r.over16, meter.over50, r.ticks, r.longest * 1000, r.p99 * 1000))
            }
            await listPass("while the header reader is still running")
            for _ in 0..<400 where model.factsKnown < model.factsWanted { try? await Task.sleep(for: .milliseconds(50)) }
            await listPass("after every header is known")
            print("bench: header facts read \(model.factsReader.filesRead + model.factsReader.filesFailed) of \(model.totalFiles) (empty files fail fast), at most \(model.factsReader.maximumInFlight) files open at once (limit \(LibraryFactsReader.concurrency))")
            print(String(format: "bench: memory footprint of the whole app with %d files listed: %.0f MB", model.totalFiles, LibraryDebug.footprintMegabytes()))
            print("bench: posters on disk \(model.posters.savedCount), durations known \(model.durations.count) (the files are empty on purpose)")
            exit(0)
        }
    }

    /// The process's physical footprint (what Activity Monitor calls memory), in megabytes.
    static func footprintMegabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func snapshot(into dir: URL, folder: URL) {
        DebugCommands.applyLook()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task { @MainActor in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let model = LibraryModel()
            LibraryWindow.show(with: model)
            let window = LibraryWindow.current
            window?.setContentSize(NSSize(width: 1000, height: 700))
            window?.center()
            window?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(600))
            let empty = dir.appendingPathComponent("0.1.52-library-empty.png")
            await DebugCommands.capture(window, to: empty)
            model.addFolder(folder)
            for _ in 0..<200 where model.isScanning || model.totalFiles == 0 { try? await Task.sleep(for: .milliseconds(50)) }
            await model.deriveNow()
            try? await Task.sleep(for: .seconds(6))
            await DebugCommands.capture(window, to: dir.appendingPathComponent("0.1.52-library.png"))
            print("library snapshot: \(model.totalFiles) files, posters saved \(model.posters.savedCount)")
            exit(0)
        }
    }
}
