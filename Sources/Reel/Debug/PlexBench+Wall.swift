import AppKit
import SwiftUI

/// The wall's own numbers: B1 to B4, C1, C2 and D1 to D3.
extension PlexBench {
    /// A window with a wall in it, and the scroll program every technique gets.
    @MainActor final class Stage {
        let window: NSWindow
        let scroll: NSScrollView
        let meter = PlexFrameMeter()

        init?(_ content: some View) async {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            let hosting = NSHostingController(rootView: content.background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark).reelA11yEnvironment().reelHDREnvironment())
            hosting.sizingOptions = []
            window.contentViewController = hosting
            window.setContentSize(NSSize(width: 1240, height: 800))
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            try? await Task.sleep(for: .seconds(1))
            func find(_ view: NSView?) -> NSScrollView? {
                guard let view else { return nil }
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            guard let found = find(window.contentView) else { return nil }
            self.window = window
            self.scroll = found
        }

        var offset: CGFloat { scroll.contentView.bounds.origin.y }
        var viewport: CGFloat { scroll.contentView.bounds.height }
        var end: CGFloat { max(0, (scroll.documentView?.frame.height ?? 0) - viewport) }

        func jump(to y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), end)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// One step a frame of the display until `next` says nil. A wall that stops being drawn ends it after two minutes.
        func drive(_ next: @escaping (CGFloat) -> CGFloat?) async {
            var done = false
            meter.onFrame = { [unowned self] in
                guard !done else { return }
                if let y = next(offset) { jump(to: y) } else { done = true }
            }
            let limit = Date().addingTimeInterval(120)
            while !done, Date() < limit { try? await Task.sleep(for: .milliseconds(100)) }
            meter.onFrame = nil
        }

        /// 10 s at a steady 720 points a second, then a fling down and one up.
        func scrollProgram() async {
            jump(to: 0)
            var frames = 0
            await drive { y in frames += 1; return frames <= 600 ? y + 12 : nil }
            for direction in [1.0, -1.0] {
                var speed = 320.0
                await drive { y in speed *= 0.965; return speed > 2 ? y + CGFloat(speed * direction) : nil }
            }
        }

        /// From the top to the bottom, a little less than half a screen a frame: every title once. No picture is asked for at this speed.
        func traverse() async {
            jump(to: 0)
            await drive { [unowned self] y in y < end - 1 ? y + (viewport * 0.4).rounded() : nil }
            try? await Task.sleep(for: .seconds(1))
        }

        /// 20 s at 1,920 points a second, slow enough that every picture is loaded and shown.
        func look() async {
            jump(to: 0)
            var frames = 0
            await drive { y in frames += 1; return frames <= 1200 ? y + 32 : nil }
            try? await Task.sleep(for: .seconds(1))
        }

        /// As wide as this display lets a window be; when that shows fewer than 14 columns (a display 2,560 points wide has them), the smallest posters. The columns it got.
        func widen(_ grid: PlexWallGrid) async -> Int {
            if let screen = window.screen ?? NSScreen.main { window.setFrame(screen.visibleFrame, display: true) }
            try? await Task.sleep(for: .milliseconds(500))
            if grid.geometry.columns < 14 { grid.relayout(size: .small, holding: nil) }
            try? await Task.sleep(for: .seconds(1))
            return grid.geometry.columns
        }

        func narrow(_ grid: PlexWallGrid) async {
            window.setContentSize(NSSize(width: 1240, height: 800))
            window.center()
            grid.relayout(size: .standard, holding: nil)
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// One run of the scroll program, in milliseconds.
    struct Scrolled {
        var columns = 0, percentile99 = 0.0, worst = 0.0, repeated = 0.0, longest = 0.0, hertz = 0.0, clock = 0.0

        /// The gate: 99 of 100 frames under 4 ms, none over 8. The one that is nearer to its limit speaks for the run.
        var strain: Double { max(percentile99 / 4, worst / 8) }
        var passes: Bool { percentile99 < 4 && worst <= 8 }
        static func worse(_ one: Scrolled, _ other: Scrolled) -> Scrolled { other.strain > one.strain ? other : one }
        var words: String { String(format: "%d columns: 99 of 100 %.2f ms, longest %.2f ms, repeated %.2f %%, processor at %.1f GHz", columns, percentile99, worst, repeated, clock) }
    }

    @MainActor static func scrolled(_ stage: Stage, _ grid: PlexWallGrid) async -> Scrolled {
        let before = clock()
        stage.meter.start(on: stage.window.contentView!)
        await stage.scrollProgram()
        let read = stage.meter.stop(), after = clock()
        return Scrolled(columns: grid.geometry.columns, percentile99: read.percentile99 * 1000, worst: read.worst * 1000,
                        repeated: read.frames.isEmpty ? 100 : Double(read.repeated) / Double(read.frames.count + read.repeated) * 100, longest: read.longest * 1000, hertz: read.hertz,
                        clock: (after.cycles - before.cycles) / max(after.seconds - before.seconds, 1e-9) / 1e9)
    }

    /// The wall in its window, with the stand-in's films and pictures.
    @MainActor static func stage(_ stand: PlexBenchStand) async throws -> (stage: Stage, grid: PlexWallGrid, catalog: PlexCatalog, pictures: PlexBenchPictures, titles: Int, loaded: Double) {
        // Words raised as on an HDR display: the costlier way to draw them.
        HDRInterface.simulatedHeadroom = 2
        let started = CACurrentMediaTime()
        let films = try await stand.films()
        let loaded = CACurrentMediaTime() - started
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-plex-bench-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        ScratchFiles.removeAtExit(folder)
        let pictures = PlexBenchPictures(stand, folder: folder)
        let nothing = PlexBenchNothing()
        let server = PlexServerInfo(id: PlexServerKey(machineIdentifier: "stand-in"), name: "Stand-in", isOwned: true, connections: [])
        let desk = PlexDesk(server: server, queries: nothing, pictures: pictures, reports: nothing) { _ in PlexBenchStore(films) }
        let catalog = desk.catalog(PlexLibrary(id: "1", title: "Movies", kind: .movie, changedAt: 0))
        catalog.arrange(.title, show: .everything)
        guard let stage = await Stage(PlexWall(desk: desk, catalog: catalog) { _ in }), let grid = stage.scroll.documentView as? PlexWallGrid else {
            throw PlexBenchStand.Failure(description: "no wall in the window")
        }
        return (stage, grid, catalog, pictures, films.count, loaded)
    }

    /// The gate alone: true when every run stays under both limits.
    @MainActor static func gate(_ stand: PlexBenchStand, times: Int) async throws -> Bool {
        let made = try await stage(stand)
        print("\(made.titles) titles, \(conditions)")
        var passes = true
        for run in 1...max(1, times) {
            for wide in [false, true] {
                if wide { _ = await made.stage.widen(made.grid) } else { await made.stage.narrow(made.grid) }
                let one = await scrolled(made.stage, made.grid)
                passes = passes && one.passes
                print("GATE run \(run), \(one.words): \(one.passes ? "ok" : "MISSED")")
            }
        }
        await made.stage.narrow(made.grid)
        made.stage.window.close()
        return passes
    }

    /// Megabytes of these pictures, unpacked; one that is held twice counts once.
    static func held(_ images: [CGImage]) -> Double {
        var seen: Set<ObjectIdentifier> = [], bytes = 0
        for image in images where seen.insert(ObjectIdentifier(image)).inserted { bytes += image.bytesPerRow * image.height }
        return Double(bytes) / 1_048_576
    }

    /// The app with its unpacked pictures, in megabytes, every picture once: macOS's own number, after every page of a picture was read. A page is charged to the app only while the app itself
    /// has it at hand, and what the screen shows is taken from it: of the same 190 MB of pictures the footprint has between a seventh and all, changing within seconds.
    /// (Pictures the wall's memory does not know of are read and counted as well: a leak has to show. A page that cannot be read is added.)
    @MainActor static func memory(_ pictures: PlexBenchPictures, _ grid: PlexWallGrid) -> (whole: Double, pictures: Double, words: String) {
        let shown = grid.cells.values.flatMap { [$0.picture.contents, $0.words.contents] }.compactMap { $0.map { $0 as! CGImage } }
        let unpacked = held(pictures.held() + shown), before = LibraryDebug.footprintMegabytes()
        let pixels = takePixels(), after = LibraryDebug.footprintMegabytes()
        return (after + pixels.unread, unpacked, String(format: "%.0f MB of it unpacked pictures; pixels mapped %.0f, footprint %.0f before they were read, %.0f after", unpacked, pixels.mapped, before, after))
    }

    /// Reads one byte of every page CoreGraphics keeps pixels in. Megabytes: all that is mapped, and what could not be read. (Through a pipe: what another thread lets go meanwhile is an error, not a crash.)
    static func takePixels() -> (mapped: Double, unread: Double) {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { let all = pixelRegions().reduce(0) { $0 + Double($1.size) } / 1_048_576; return (all, all) }
        defer { close(ends[0]); close(ends[1]) }
        let page = UInt64(vm_kernel_page_size)
        var mapped: UInt64 = 0, unread: UInt64 = 0, waiting = 0
        var sink = [UInt8](repeating: 0, count: 4_096)
        for region in pixelRegions() {
            mapped += region.size
            for address in stride(from: region.address, to: region.address + region.size, by: Int(page)) {
                if write(ends[1], UnsafeRawPointer(bitPattern: UInt(address)), 1) == 1 { waiting += 1 } else { unread += page }
                if waiting == sink.count { waiting -= max(0, read(ends[0], &sink, waiting)) }
            }
        }
        return (Double(mapped) / 1_048_576, Double(unread) / 1_048_576)
    }

    private static func pixelRegions() -> [(address: UInt64, size: UInt64)] {
        var found: [(address: UInt64, size: UInt64)] = [], address: mach_vm_address_t = 0, depth: natural_t = 0
        while true {
            var size: mach_vm_size_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count) }
            }
            guard result == KERN_SUCCESS else { return found }
            if info.is_submap != 0 { depth += 1; continue }
            if info.user_tag == UInt32(VM_MEMORY_COREGRAPHICS_DATA), info.protection & VM_PROT_READ != 0 { found.append((address, size)) }
            address += size
        }
    }

    /// How often the main thread wakes up in that time.
    @MainActor static func wakes(in seconds: Double) async -> Int {
        var wakes = 0
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in wakes += 1 }!
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        try? await Task.sleep(for: .seconds(seconds))
        return wakes
    }

    @MainActor static func wakesOfAnEmptyWindow(_ seconds: Double) async throws -> Int {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        try await Task.sleep(for: .seconds(4))
        return await wakes(in: seconds)
    }

    @MainActor static func measureWall(_ stand: PlexBenchStand, idle: Double, into results: inout [String: Result]) async throws -> String {
        // Before there is a wall: what wakes any app with a window in front (macOS itself, and this measurement). Only the rest is the wall's.
        let anyway = try await wakesOfAnEmptyWindow(idle)
        let (stage, grid, catalog, pictures, titles, loaded) = try await stage(stand)

        // B1, B2: the standard window, and the widest wall. A row is what costs, so the wider one is judged as well: the worse of the two is the number.
        let standard = await scrolled(stage, grid)
        _ = await stage.widen(grid)
        let wide = await scrolled(stage, grid)
        await stage.narrow(grid)
        let worse = Scrolled.worse(standard, wide)

        // B4: a place that was seen (its pictures are on disk), left, forgotten by the memory, and come back to.
        let place = stage.end * 0.37
        stage.jump(to: place)
        try? await Task.sleep(for: .seconds(2))
        stage.jump(to: 0)
        try? await Task.sleep(for: .milliseconds(500))
        pictures.forgetMemory()
        stage.jump(to: place)
        try? await Task.sleep(for: .milliseconds(300))
        let missing = grid.missingPictures

        // C1, C2: every title once, then twice the same way with every picture loaded. (The meter rests while the memory is read: that goes through all of it and takes its time, and is not the wall's.)
        stage.meter.start(on: stage.window.contentView!)
        await stage.traverse()
        await stage.look()
        let firstPass = stage.meter.stop().longest * 1000
        let clock = ContinuousClock(), began = clock.now
        let first = memory(pictures, grid)
        let reading = began.duration(to: clock.now) / .milliseconds(1)
        stage.meter.start(on: stage.window.contentView!)
        await stage.look()
        let passing = max(standard.longest, wide.longest, firstPass, stage.meter.stop().longest * 1000)
        let second = memory(pictures, grid)
        // (Once more, for the note only: does it go on growing, or was the first pass not warm yet?)
        await stage.look()
        let third = memory(pictures, grid)

        // Sorting, filtering and pinching count for the longest standstill too.
        stage.meter.start(on: stage.window.contentView!)
        for (sort, show) in [(PlexSort.year, PlexShow.everything), (.added, .everything), (.duration, .unwatched), (.title, .everything)] {
            stage.jump(to: stage.end / 3)
            catalog.arrange(sort, show: show)
            try? await Task.sleep(for: .seconds(1))
        }
        for amount in [0.3, 0.3, 0.3, -0.3, -0.3, -0.3, -0.3] {
            grid.pinch(by: amount, at: CGPoint(x: 400, y: grid.offset + 300))
            try? await Task.sleep(for: .milliseconds(600))
        }
        grid.pinch(by: 0.3, at: CGPoint(x: 400, y: grid.offset + 300))
        try? await Task.sleep(for: .milliseconds(600))
        let changing = stage.meter.stop().longest * 1000

        // B1 is missed by either of its two limits: the line shows the one that says more.
        let both = "\(standard.words); \(wide.words)"
        results["B1"] = worse.worst > 8 ? Result(value: worse.worst, note: "the longest frame (limit 8). \(both)") : Result(value: worse.percentile99, note: both)
        results["B2"] = Result(value: max(standard.repeated, wide.repeated))
        results["B3"] = Result(value: max(passing, changing), note: String(format: "scrolling %.1f ms, sorting, filtering, sizes %.1f ms", passing, changing))
        results["B4"] = Result(value: Double(missing))
        results["C1"] = Result(value: first.whole, note: first.words + String(format: "; read in %.0f ms", reading))
        results["C2"] = Result(value: max(0, second.whole - first.whole), note: String(format: "%.0f MB, after a third pass %.0f; ", second.whole, third.whole) + second.words)

        // Idle: the window stands in front and nothing happens.
        stage.jump(to: 0)
        try? await Task.sleep(for: .seconds(3))
        let asked = try await stand.requests(), used = processorSeconds()
        let woke = await wakes(in: idle)
        let spent = processorSeconds() - used
        let more = try await stand.requests() - asked
        let scale = idle == 60 ? "" : "over \(Int(idle)) s, not 60"
        results["D1"] = Result(value: Double(more), note: scale)
        results["D2"] = Result(value: spent, note: scale)
        results["D3"] = Result(value: Double(max(0, woke - anyway)), note: "\(woke) of the main thread, \(anyway) of them also with an empty window; the brightness reader is one a second" + (scale.isEmpty ? "" : ", " + scale))
        stage.window.close()
        return String(format: "display %.0f Hz (120 Hz is not proven here) · %d titles (from the stand-in in %.1f s) · %@ · screen unlocked · brightness raised as on an HDR display",
                      standard.hertz, titles, loaded, conditions)
    }

    /// What a number depends on besides the wall. At a low priority macOS keeps the app on its slow processor cores, and every frame takes up to four times as long.
    static var conditions: String {
        let nice = getpriority(PRIO_PROCESS, 0)
        return (isRelease ? "release" : "DEBUG BUILD, numbers do not count") + (nice == 0 ? " · normal priority" : " · LOW PRIORITY (nice \(nice)): slower than the app a person starts")
    }

    static var isRelease: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    /// Processor cycles and seconds of the whole app so far: their quotient says on which kind of core it ran.
    private static func clock() -> (cycles: Double, seconds: Double) {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return (Double(info.ri_cycles), processorSeconds())
    }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}
