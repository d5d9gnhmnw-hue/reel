import AppKit
import CoreVideo
import Darwin
import Foundation
import Metal

/// `Reel --projection-stress FILE [--extended] [--switches N] [--seed N]`: a real window, a real display, the real layer view.
///
/// Phases (each prints one `phase:` line; a line starting `FAIL` is a finding, the exit code is 1 when there is any):
/// 1. paused cost of every projection and 3D mode: display link ticks, wakeups and drawings a second while paused (must sleep), and while playing the
///    link's rate against the display's;
/// 2. N mode switches while playing and N while paused: after every paused switch the picture must be drawn again from the right inputs, and the pixels
///    read back from the drawable must equal a reference render of the same frame (never stale, never black);
/// 3. events: seek storm with look-around, window resize, full screen in and out, Mini Video Player in and out, display sleep and wake through the
///    workspace hub: each followed by a paused-redraw check;
/// 4. leaks: views, display links and renderers alive after all of it, after the window closed, and after 200 open/close rounds of the layer view.
@MainActor
enum ProjectionStress {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--projection-stress"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        func number(_ flag: String, _ fallback: Int) -> Int { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? fallback }
        if args.contains("--extended") { Preferences.shared.engineMode = .extended }
        ProjectionDiagnostics.shared.readback = !args.contains("--no-readback")
        var run = Run(url: url, switches: number("--switches", 200), seed: UInt64(number("--seed", 7)))
        run.then = args.firstIndex(of: "--then").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        run.phases = args.firstIndex(of: "--phases").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "1234"
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            await run.go()
            exit(run.findings.isEmpty ? 0 : 1)
        }
        return true
    }

    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state >> 33 }
        mutating func pick<T>(_ list: [T]) -> T { list[Int(next() % UInt64(list.count))] }
    }

    @MainActor struct Run {
        let url: URL
        let switches: Int
        var rng: Rng
        var phases = "1234"
        var then: URL?
        var findings: [String] = []
        init(url: URL, switches: Int, seed: UInt64) { self.url = url; self.switches = switches; rng = Rng(state: seed) }

        var compared = 0, hdrSkipped = 0, noReadback = 0
        mutating func fail(_ text: String) { findings.append(text); print("FAIL \(text)") }

        static func footprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
        }

        static func usage() -> (cpu: Double, wakeups: UInt64) {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
            guard ok == 0 else { return (0, 0) }
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            return (Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9, info.ri_pkg_idle_wkups + info.ri_interrupt_wkups)
        }

        static func wait(_ seconds: Double, until condition: () -> Bool = { false }) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        /// The setups worth going through for this file: every projection, every 3D layout and view that makes sense, and what the file itself says.
        static func setups(twoViews: Bool) -> [ProjectionSetup] {
            var list: [ProjectionSetup] = []
            for kind in ProjectionKind.allCases {
                list.append(ProjectionSetup(kind: kind, layout: .mono, view: .leftEye))
                for layout in [StereoLayout.sideBySide, .topBottom] {
                    for view in [StereoView.leftEye, .rightEye, .anaglyphRedCyan, .anaglyphGreenMagenta, .sideBySide, .topBottom] {
                        list.append(ProjectionSetup(kind: kind, layout: layout, view: view))
                    }
                }
                if twoViews {
                    for view in [StereoView.leftEye, .rightEye, .anaglyphRedCyan, .anaglyphGreenMagenta, .sideBySide, .topBottom] {
                        list.append(ProjectionSetup(kind: kind, layout: .multiView, view: view))
                    }
                }
            }
            return list.filter { $0.rendersThroughProjection }
        }

        func apply(_ s: ProjectionSetup, to projection: ProjectionController) {
            projection.choose(kind: s.kind)
            projection.choose(layout: s.layout)
            projection.choose(view: s.view)
            if projection.setup.swapEyes != s.swapEyes { projection.toggleSwapEyes() }
        }

        // MARK: Pixel check

        final class Capture: @unchecked Sendable {
            var compared = 0, skippedHDR = 0, missing = 0, maxMean = 0.0
            let lock = NSLock()
            var last: (ProjectionDiagnostics.Drawing, [UInt8])?
            func set(_ d: ProjectionDiagnostics.Drawing, _ b: [UInt8]) { lock.lock(); last = (d, b); lock.unlock() }
            func take() -> (ProjectionDiagnostics.Drawing, [UInt8])? { lock.lock(); defer { lock.unlock() }; return last }
        }

        /// After a change while paused: waits for a drawing, then compares the drawable's pixels with a fresh reference render of the engine's current frame.
        /// Returns a problem text or nil.
        func redrawProblem(model: PlayerModel, capture: Capture, drawsBefore: Int, referenceRenderer: ProjectionRenderer, label: String) async -> String? {
            let diagnostics = ProjectionDiagnostics.shared
            let drew = await Self.wait(1.0) { diagnostics.snapshot.draws > drawsBefore }
            guard drew else { return "\(label): no new drawing within 1 s of a paused change" }
            // A change of two-view decoding restarts the decoder, so the engine may hand out no picture for a moment: the drawing that follows the
            // change settles within a couple of seconds, and what counts is where it ends up.
            var problem = "no check ran"
            let end = Date().addingTimeInterval(2.5)
            repeat {
                _ = await Self.wait(0.12)
                problem = settledProblem(model: model, capture: capture, referenceRenderer: referenceRenderer, label: label)
                if problem.isEmpty { return nil }
            } while Date() < end
            return problem
        }

        /// "" when the newest drawing was made from the engine's current picture, the current setup and look, and its pixels equal a reference render.
        func settledProblem(model: PlayerModel, capture: Capture, referenceRenderer: ProjectionRenderer, label: String) -> String {
            let diagnostics = ProjectionDiagnostics.shared
            let projection = model.projection
            let drawing = diagnostics.lastDrawing
            if drawing.setup != projection.setup { return "\(label): drawn with \(drawing.setup), now \(projection.setup)" }
            if drawing.look != projection.look { return "\(label): drawn with another look" }
            guard let frame = projection.engine?.projectionSource?.projectionFrame() else { return "\(label): the engine has no frame" }
            if drawing.serial != frame.serial { return "\(label): drawn from picture \(drawing.serial), the engine shows \(frame.serial)" }
            guard diagnostics.readback, let (shown, bytes) = capture.take(), shown == drawing else { capture.missing += 1; return "" }
            guard let reference = referenceRenderer.renderImage(of: frame.buffer, second: frame.second, setup: projection.setup, look: projection.look, width: drawing.width,
                                                                 height: drawing.height, hdr: drawing.hdr) else { return "\(label): the reference render failed" }
            if bytes.count != reference.bytes.count { return "\(label): readback is \(bytes.count) bytes, reference \(reference.bytes.count)" }
            let n = bytes.count
            var diff = 0.0, lit = 0, refLit = 0
            for i in 0..<n {
                diff += abs(Double(bytes[i]) - Double(reference.bytes[i]))
                if bytes[i] > 8 { lit += 1 }
                if reference.bytes[i] > 8 { refLit += 1 }
            }
            let mean = diff / Double(n)
            capture.maxMean = max(capture.maxMean, mean)
            if drawing.hdr { capture.skippedHDR += 1; return "" }  // half floats: byte means mean nothing; the setup and picture checks above stand
            capture.compared += 1
            if refLit > n / 50, lit < refLit / 4 { return "\(label): the drawable is nearly black (\(lit) lit bytes, reference \(refLit))" }
            if mean > 3 { return "\(label): drawable differs from the reference render by \(String(format: "%.1f", mean)) of 255 on average" }
            return ""
        }

        // MARK: Go

        mutating func go() async {
            let controller = WindowManager.shared.newWindow()
            controller.window?.makeKeyAndOrderFront(nil)
            let model = controller.model
            model.volume = 0
            model.preferences.queueNextEpisodes = false
            model.loopEnabled = true
            model.open(url, autoplay: true)
            _ = await Self.wait(15) { model.status == .ready }
            guard model.status == .ready else { print("projection-stress: the file did not open"); exit(2) }
            _ = await Self.wait(1.5)
            let projection = model.projection
            _ = await Self.wait(3) { projection.detection.source != nil || projection.hasTwoViews }
            let diagnostics = ProjectionDiagnostics.shared
            let refresh = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
            print("file: \(url.lastPathComponent) · engine \(model.engineKind.map { "\($0)" } ?? "-") · decoder \(model.engine?.decoderDescription ?? "-") · detected \(projection.detection.setup.kind.title)/\(projection.detection.setup.layout.title) · display \(Int(refresh)) Hz · readback \(diagnostics.readback)")
            let capture = Capture()
            diagnostics.onPixels = { d, b in capture.set(d, b) }
            let reference = try? ProjectionRenderer()
            let all = Self.setups(twoViews: projection.hasTwoViews)
            let startFootprint = Self.footprintMB()
            let startCounts = diagnostics.snapshot

            if phases.contains("1") {
                var worst = 0.0, worstName = ""
                // Every kind alone, and the 3D layouts on the two kinds that matter most (a flat picture and a 360 one); the full list is for phase 2.
                let few = all.filter { $0.layout == .mono || $0.kind == .flat || $0.kind == .equirect360 }.filter { $0.layout == .mono || $0.view != .topBottom || $0.layout == .multiView }
                for s in few {
                    apply(s, to: projection)
                    model.play()
                    _ = await Self.wait(0.6)
                    let t0 = diagnostics.snapshot, u0 = Self.usage(), w0 = Date()
                    try? await Task.sleep(for: .seconds(1.0))
                    let t1 = diagnostics.snapshot, w1 = Date().timeIntervalSince(w0)
                    let playingRate = Double(t1.ticks - t0.ticks) / w1
                    if playingRate > refresh * 1.15 { fail("playing at \(s.kind)/\(s.layout)/\(s.view): the display link ticks \(Int(playingRate))/s on a \(Int(refresh)) Hz display") }
                    model.pause()
                    _ = await Self.wait(1.6)
                    let p0 = diagnostics.snapshot, pu0 = Self.usage(), pw0 = Date()
                    try? await Task.sleep(for: .seconds(1.5))  // one sleep: polling would add 100 wakeups a second of the harness's own
                    let p1 = diagnostics.snapshot, pu1 = Self.usage(), pdt = Date().timeIntervalSince(pw0)
                    let ticks = Double(p1.ticks - p0.ticks) / pdt, draws = p1.draws - p0.draws, wake = Double(pu1.wakeups - pu0.wakeups) / pdt
                    let cpu = (pu1.cpu - pu0.cpu) / pdt * 100
                    _ = u0
                    if ticks > 10 { fail("paused at \(s.kind)/\(s.layout)/\(s.view): the display link ticks \(Int(ticks))/s") }
                    if draws != 0 { fail("paused at \(s.kind)/\(s.layout)/\(s.view): \(draws) drawings while nothing changed") }
                    if wake > worst { worst = wake; worstName = "\(s.kind)/\(s.layout)/\(s.view)" }
                    print(String(format: "  %@/%@/%@ · playing link %.0f ticks/s · paused link %.1f ticks/s · %.0f wakeups/s · CPU %.2f%% · %d drawings", "\(s.kind)", "\(s.layout)", "\(s.view)", playingRate, ticks, wake, cpu, draws))
                }
                print("phase 1: \(few.count) setups; worst paused wakeups \(String(format: "%.1f", worst))/s at \(worstName)")
            }

            if phases.contains("2"), let reference {
                // Switching while playing: nothing may break; then a paused redraw check for every switch.
                model.play()
                for _ in 0..<switches {
                    apply(rng.pick(all), to: projection)
                    _ = await Self.wait(0.012)
                }
                _ = await Self.wait(0.5)
                if !projection.isActive { fail("after \(switches) switches while playing the projection is not active") }
                model.pause()
                _ = await Self.wait(1.2)
                var bad = 0
                for n in 0..<switches {
                    let s = rng.pick(all)
                    let before = diagnostics.snapshot.draws
                    apply(s, to: projection)
                    let label = "paused switch \(n) to \(s.kind)/\(s.layout)/\(s.view)"
                    if let problem = await redrawProblem(model: model, capture: capture, drawsBefore: before, referenceRenderer: reference, label: label) {
                        bad += 1
                        if bad <= 8 { fail(problem) }
                    }
                }
                print("phase 2: \(switches) switches playing, \(switches) paused, \(bad) paused switches with a stale, black or wrong picture; \(capture.compared) pixel comparisons (largest mean difference \(String(format: "%.2f", capture.maxMean)) of 255), \(capture.missing) without readback, \(capture.skippedHDR) HDR frames checked by inputs only")
                // Dynamic range and color tags end to end: what the decoded picture says, what the layer was set to, what the engine's own layer asks for.
                if let frame = projection.engine?.projectionSource?.projectionFrame(), let format = ProjectionFrameFormat.describe(frame.buffer), let layer = diagnostics.lastLayerFormat {
                    let name = (layer.colorSpace?.name as String?) ?? "none"
                    let layerPQ = name.contains("PQ"), layerHLG = name.contains("HLG")
                    print("  tags: source \(ProjectionDebug.attachmentSummary(frame.buffer)) \(format.fourCC) -> \(format.transferName); layer \(layer.pixelFormat == .rgba16Float ? "float16" : "8-bit") extended range \(layer.extendedRange) color space \(name); engine layer full range request \(EDR.requestsFullRange(model.engine?.layer ?? CALayer()))")
                    if format.isHDR != layer.extendedRange || format.isHDR != (layer.pixelFormat == .rgba16Float) { fail("the layer's range settings (extended \(layer.extendedRange), \(layer.pixelFormat)) do not match the source (\(format.transferName))") }
                    if (format.transfer == 1) != layerPQ || (format.transfer == 2) != layerHLG { fail("the layer's color space \(name) does not match the source transfer \(format.transferName)") }
                    if format.transfer == 0, name.contains("2100") { fail("an SDR source got an HDR color space: \(name)") }
                    if EDR.requestsFullRange(model.engine?.layer ?? CALayer()) == false { fail("the engine's own layer lost its full dynamic range request") }
                }
                // Negative control: the same drawable against a reference of another projection must be flagged, or the comparison proves nothing.
                if let (shown, bytes) = capture.take(), !shown.hdr, let frame = projection.engine?.projectionSource?.projectionFrame() {
                    var best = 0.0
                    for kind in [ProjectionKind.equirect360, .littlePlanet, .equirect180, .fisheye180, .cubemap] where kind != projection.setup.kind {
                        var other = projection.setup
                        other.kind = kind
                        if let ref = reference.renderImage(of: frame.buffer, second: frame.second, setup: other, look: projection.look, width: shown.width, height: shown.height), ref.bytes.count == bytes.count {
                            var diff = 0.0
                            for i in 0..<bytes.count { diff += abs(Double(bytes[i]) - Double(ref.bytes[i])) }
                            best = max(best, diff / Double(bytes.count))
                        }
                    }
                    print("  negative control: the best wrong reference differs by \(String(format: "%.1f", best)) (the check flags above 3)")
                    if best <= 3 { fail("the pixel comparison cannot tell different projections apart (\(best))") }
                }
            }

            if phases.contains("3"), let reference {
                model.pause()
                _ = await Self.wait(1.0)
                projection.choose(kind: .equirect360)
                var events = 0
                func check(_ label: String) async {
                    events += 1
                    // Force the paused state to be re-evaluated and look at what is on the drawable after the event settled.
                    _ = await Self.wait(0.6)
                    let t0 = diagnostics.snapshot
                    try? await Task.sleep(for: .seconds(1.2))
                    let t1 = diagnostics.snapshot
                    let ticks = Double(t1.ticks - t0.ticks) / 1.2
                    if ticks > 10 { fail("\(label): the display link still ticks \(Int(ticks))/s when paused afterwards") }
                    if t1.draws != t0.draws { fail("\(label): \(t1.draws - t0.draws) drawings while paused and nothing changed") }
                    let drawing = diagnostics.lastDrawing
                    if drawing.setup != projection.setup { fail("\(label): drawn with \(drawing.setup), now \(projection.setup)") }
                    if let frame = projection.engine?.projectionSource?.projectionFrame(), diagnostics.readback, let (shown, bytes) = capture.take(), shown == drawing, !drawing.hdr {
                        // The window may now be another size than the last drawing: only compare when the sizes agree.
                        if let ref = reference.renderImage(of: frame.buffer, second: frame.second, setup: projection.setup, look: projection.look, width: drawing.width, height: drawing.height),
                           ref.bytes.count == bytes.count {
                            var diff = 0.0
                            for i in 0..<bytes.count { diff += abs(Double(bytes[i]) - Double(ref.bytes[i])) }
                            let mean = diff / Double(bytes.count)
                            if mean > 3 { fail("\(label): drawable differs from the reference by \(String(format: "%.1f", mean))") }
                        }
                    }
                }
                // Look-around during a seek storm (playing), then paused.
                model.play()
                let duration = max(model.duration, 1)
                for n in 0..<200 {
                    model.seek(to: Double(rng.next() % 1000) / 1000 * duration * 0.9)
                    projection.drag(dx: Double(n % 17) - 8, dy: Double(n % 5) - 2, viewHeight: 540)
                    _ = await Self.wait(0.01)
                }
                model.pause()
                await check("after a seek storm with look-around")
                // Resize
                if let window = controller.window {
                    let base = window.frame
                    for size in [NSSize(width: 640, height: 400), NSSize(width: 1200, height: 700), NSSize(width: 900, height: 520), NSSize(width: 480, height: 300)] {
                        window.setFrame(NSRect(x: base.minX, y: base.minY, width: size.width, height: size.height), display: true)
                        await check("after resizing to \(Int(size.width))x\(Int(size.height))")
                    }
                    window.setFrame(base, display: true)
                    await check("after restoring the window size")
                    // Full screen
                    window.toggleFullScreen(nil)
                    _ = await Self.wait(3.0) { model.isFullScreen }
                    await check("in full screen")
                    window.toggleFullScreen(nil)
                    _ = await Self.wait(3.0) { !model.isFullScreen }
                    await check("after leaving full screen")
                    // Mini Video Player
                    controller.enterMiniPlayer()
                    await check("in the Mini Video Player")
                    controller.exitMiniPlayer()
                    await check("after leaving the Mini Video Player")
                    // Miniaturize
                    window.miniaturize(nil)
                    _ = await Self.wait(1.0)
                    let m0 = diagnostics.snapshot
                    try? await Task.sleep(for: .seconds(1.5))
                    let m1 = diagnostics.snapshot
                    print("  miniaturized and paused: link \(Double(m1.ticks - m0.ticks) / 1.5) ticks/s, \(m1.draws - m0.draws) drawings, \(m1.noDrawable - m0.noDrawable) ticks without a drawable")
                    window.deminiaturize(nil)
                    await check("after deminiaturizing")
                }
                // Display sleep and wake through the hub's own notification path
                WorkspaceEventHub.shared.postForTesting(sleep: true)
                _ = await Self.wait(0.4)
                WorkspaceEventHub.shared.postForTesting(sleep: false)
                await check("after a display sleep and wake")
                // The same paused-change check at the end of it all
                for s in [ProjectionSetup(kind: .equirect180), ProjectionSetup(kind: .cubemap), ProjectionSetup(kind: .littlePlanet)] {
                    let before = diagnostics.snapshot.draws
                    apply(s, to: projection)
                    if let problem = await redrawProblem(model: model, capture: capture, drawsBefore: before, referenceRenderer: reference, label: "after the events, \(s.kind)") { fail(problem) }
                }
                // Save Frame / Copy Frame while projected: what the window shows now, at the window's size, tagged like the source (HDR stays HDR, SDR stays SDR).
                projection.choose(kind: .equirect360)
                _ = await Self.wait(0.8)
                if let shot = try? await model.frameForExport(url: url, info: model.info, engine: model.engineKind, seconds: model.currentTime, wantsHDRData: true) {
                    let sourceHDR = projection.engine?.projectionSource?.projectionFrame().flatMap { ProjectionFrameFormat.describe($0.buffer) }?.isHDR ?? false
                    print("  Save Frame while projected: \(shot.image.width)x\(shot.image.height), HDR \(shot.isHDR) (source HDR \(sourceHDR)), color space \(shot.image.colorSpace?.name as String? ?? "none")")
                    if shot.isHDR != sourceHDR { fail("Save Frame while projected: HDR flag \(shot.isHDR) but the source is \(sourceHDR ? "HDR" : "SDR")") }
                    let wanted = min(3840, Int(((controller.window?.contentView?.bounds.width ?? 0) * (controller.window?.backingScaleFactor ?? 2)).rounded()))
                    if abs(shot.image.width - wanted) > 4 && wanted > 0 { fail("Save Frame while projected is \(shot.image.width) pixels wide, the window is \(wanted)") }
                } else { fail("Save Frame while projected gave no picture") }
                print("phase 3: \(events) event checks")
            }

            if phases.contains("4") {
                // 200 rounds of the layer view coming and going (projection on, projection off), then count what is left.
                projection.choose(kind: .flat)
                _ = await Self.wait(0.3)
                let c0 = diagnostics.snapshot, f0 = Self.footprintMB()
                for _ in 0..<200 {
                    projection.choose(kind: .equirect360)
                    _ = await Self.wait(0.03)
                    projection.choose(kind: .flat)
                    _ = await Self.wait(0.03)
                }
                _ = await Self.wait(1.0)
                let c1 = diagnostics.snapshot, f1 = Self.footprintMB()
                print("  200 on/off rounds: \(c1.viewsCreated - c0.viewsCreated) views made, \(c1.viewsFreed - c0.viewsFreed) freed; \(c1.linksStarted - c0.linksStarted) links started, \(c1.linksInvalidated - c0.linksInvalidated) invalidated; renderers \(c1.renderersCreated - c0.renderersCreated) made, \(c1.renderersFreed - c0.renderersFreed) freed; footprint \(String(format: "%.0f", f0)) -> \(String(format: "%.0f", f1)) MB")
                if c1.liveViews != c0.liveViews || c1.liveLinks != c0.liveLinks || c1.liveRenderers != c0.liveRenderers { fail("200 on/off rounds leaked views, links or renderers") }
                if f1 - f0 > 40 { fail("200 on/off rounds grew the footprint by \(Int(f1 - f0)) MB") }
                // Leaks: close the window with a projected picture on it, then count.
                projection.choose(kind: .equirect360)
                let mid = diagnostics.snapshot
                print("  before closing: views \(mid.liveViews), links \(mid.liveLinks), renderers \(mid.liveRenderers)")
                if mid.liveViews > 1 || mid.liveLinks > 1 { fail("one window with one picture holds \(mid.liveViews) layer views and \(mid.liveLinks) display links") }
                let ticksBefore = diagnostics.snapshot.ticks
                controller.window?.close()
                _ = await Self.wait(2.0)
                let after = diagnostics.snapshot
                let afterTicks = after.ticks - ticksBefore
                print("  after closing the window: views \(after.liveViews), links \(after.liveLinks), renderers \(after.liveRenderers), \(afterTicks) ticks in the next 2 s")
                if after.liveLinks > 0 { fail("closing the window left \(after.liveLinks) display link(s) running (\(afterTicks) ticks in 2 s)") }
                if after.liveViews > 0 { fail("closing the window left \(after.liveViews) projection layer view(s) alive") }
                if after.liveRenderers > 1 {  // the harness's own reference renderer is the one that stays
                    fail("closing the window left \(after.liveRenderers) projection renderer(s) alive") }
                let end = Self.footprintMB()
                print("phase 4: footprint \(String(format: "%.0f", startFootprint)) MB at start, \(String(format: "%.0f", end)) MB at end; counts since start: \(after.draws - startCounts.draws) drawings, \(after.ticks - startCounts.ticks) ticks")
            }
            if phases.contains("5"), let then {
                // One window, projection kept on, files changing underneath it: no drawing may use the previous file's picture, and the layer follows each file's dynamic range.
                let window = WindowManager.shared.newWindow()
                window.window?.makeKeyAndOrderFront(nil)
                let m = window.model
                m.volume = 0
                m.preferences.queueNextEpisodes = false
                m.loopEnabled = true
                let files = [url, then]
                for f in files {
                    m.open(f, autoplay: true)
                    _ = await Self.wait(15) { m.status == .ready }
                    m.projection.choose(kind: .equirect360)
                    _ = await Self.wait(1.0)
                }
                var stale = 0, wrongRange = 0, rounds = 0
                for round in 0..<12 {
                    let f = files[round % 2]
                    diagnostics.startHistory()
                    let viewsBefore = diagnostics.snapshot.viewsCreated
                    m.open(f, autoplay: true)
                    _ = await Self.wait(15) { m.status == .ready }
                    _ = await Self.wait(1.2)
                    let drawings = diagnostics.takeHistory()
                    let bad = drawings.filter { $0.textureEngine != $0.currentEngine }
                    stale += bad.count
                    rounds += 1
                    let layer = diagnostics.lastLayerFormat
                    let sourceIsHDR = m.engine?.projectionSource?.projectionFrame().map { $0.buffer }.flatMap { ProjectionFrameFormat.describe($0) }?.isHDR
                    if let layer, let sourceIsHDR, layer.extendedRange != sourceIsHDR || (layer.pixelFormat == .rgba16Float) != sourceIsHDR { wrongRange += 1; fail("round \(round) (\(f.lastPathComponent)): the layer is \(layer.pixelFormat == .rgba16Float ? "16-bit float" : "8-bit"), extended range \(layer.extendedRange), the source HDR is \(sourceIsHDR)") }
                    print("  round \(round) \(f.lastPathComponent): \(drawings.count) drawings, \(bad.count) from the previous file's picture, \(diagnostics.snapshot.viewsCreated - viewsBefore) new layer views, layer \(layer.map { "\($0.pixelFormat == .rgba16Float ? "float16" : "8-bit") EDR \($0.extendedRange)" } ?? "-")")
                }
                if stale > 0 { fail("\(stale) drawings across \(rounds) file changes showed the previous file's picture") }
                print("phase 5: \(rounds) file changes under a projected window: \(stale) stale drawings, \(wrongRange) wrong layer settings")
                window.window?.close()
            }
            print(findings.isEmpty ? "projection-stress: no findings" : "projection-stress: \(findings.count) finding(s)")
        }
    }
}
