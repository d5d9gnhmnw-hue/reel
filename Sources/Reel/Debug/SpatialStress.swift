import AppKit
import CoreVideo
import Darwin
import Foundation

/// `Reel --spatial-stress FILE [--extended] [--cycles N] [--seeks N]`: the second view of a spatial video (MV-HEVC) started and stopped N times, a seek storm,
/// and frame identity, on a file made by `tools/make-spatial-numbered.swift` (every picture spells its own number in binary along the top, the same number in both
/// eyes, and a corner block says which eye it is). The left and right numbers must always be equal, equal to the picture's own time, and the corner blocks must
/// never swap. Prints counts, threads and footprint before and after; a line starting `FAIL` is a finding and the exit code is 1.
@MainActor
enum SpatialStress {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--spatial-stress"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        func number(_ flag: String, _ fallback: Int) -> Int { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? fallback }
        if args.contains("--extended") { Preferences.shared.engineMode = .extended }
        let cycles = number("--cycles", 200), seeks = number("--seeks", 200)
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            var run = Run(cycles: cycles, seeks: seeks)
            await run.go(url)
            exit(run.findings.isEmpty ? 0 : 1)
        }
        return true
    }

    struct Reading { var left: Int; var right: Int; var leftIsRed: Bool; var rightIsBlue: Bool }

    /// The number and eye marker spelled in a picture of the numbered fixture.
    static func read(_ buffer: CVPixelBuffer) -> (number: Int, red: Bool, blue: Bool)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) == 2, let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let wide = type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let block = width / 12
        func lumaAt(_ x: Int, _ y: Int) -> Int {
            if wide { return Int(luma.load(fromByteOffset: y * lumaStride + x * 2, as: UInt16.self)) >> 8 }
            return Int(luma.load(fromByteOffset: y * lumaStride + x, as: UInt8.self))
        }
        func chromaAt(_ x: Int, _ y: Int) -> (cb: Int, cr: Int) {
            if wide {
                return (Int(chroma.load(fromByteOffset: (y / 2) * chromaStride + (x / 2) * 4, as: UInt16.self)) >> 8, Int(chroma.load(fromByteOffset: (y / 2) * chromaStride + (x / 2) * 4 + 2, as: UInt16.self)) >> 8)
            }
            return (Int(chroma.load(fromByteOffset: (y / 2) * chromaStride + (x / 2) * 2, as: UInt8.self)), Int(chroma.load(fromByteOffset: (y / 2) * chromaStride + (x / 2) * 2 + 1, as: UInt8.self)))
        }
        var n = 0
        for bit in 0..<10 where lumaAt((bit + 1) * block + block / 2, block / 2) > 125 { n |= 1 << bit }
        let c = chromaAt(block / 2, block / 2)
        return (n, c.cr > c.cb + 40, c.cb > c.cr + 40)
    }

    static func threads() -> Int {
        var list: thread_act_array_t?
        var count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_t>.size))
        return Int(count)
    }

    @MainActor struct Run {
        let cycles: Int, seeks: Int
        var findings: [String] = []
        var rng = ProjectionStress.Rng(state: 11)
        var checked = 0, mismatched = 0, swapped = 0, unreadable = 0, off = 0
        init(cycles: Int, seeks: Int) { self.cycles = cycles; self.seeks = seeks }

        mutating func fail(_ text: String) { findings.append(text); print("FAIL \(text)") }

        /// Checks one pair from the source. Returns false when there is no pair yet.
        mutating func check(_ frame: ProjectionFrame?, label: String) -> Bool {
            guard let frame, let second = frame.second else { return false }
            guard let l = SpatialStress.read(frame.buffer), let r = SpatialStress.read(second) else { unreadable += 1; return true }
            checked += 1
            if l.number != r.number {
                mismatched += 1
                if mismatched <= 8 { fail("\(label): the left view shows picture \(l.number), the right view \(r.number) (time \(String(format: "%.3f", frame.time)))") }
            }
            if !l.red || !r.blue {
                swapped += 1
                if swapped <= 8 { fail("\(label): eye markers wrong (left red \(l.red), right blue \(r.blue)) at picture \(l.number)") }
            }
            let expected = Int((frame.time * 30).rounded())
            if abs(l.number - expected) > 2 {
                off += 1
                if off <= 8 { fail("\(label): picture \(l.number) arrived with time \(String(format: "%.3f", frame.time)) (expected about \(expected))") }
            }
            return true
        }

        mutating func go(_ url: URL) async {
            let controller = WindowManager.shared.newWindow()
            controller.window?.makeKeyAndOrderFront(nil)
            let model = controller.model
            model.volume = 0
            model.preferences.queueNextEpisodes = false
            model.loopEnabled = true
            model.open(url, autoplay: true)
            _ = await ProjectionStress.Run.wait(15) { model.status == .ready && model.projection.hasTwoViews }
            guard model.status == .ready, model.projection.hasTwoViews else { print("spatial-stress: not a spatial file or it did not open"); exit(2) }
            let projection = model.projection
            print("file: \(url.lastPathComponent) · engine \(model.engineKind.map { "\($0)" } ?? "-") · decoder \(model.engine?.decoderDescription ?? "-")")
            _ = await ProjectionStress.Run.wait(1.0)
            guard let source = model.engine?.projectionSource else { print("spatial-stress: no projection source"); exit(2) }
            let threads0 = Self.threadsNow(), footprint0 = ProjectionStress.Run.footprintMB()

            // A. second view on and off.
            var latencies: [Double] = []
            var failedToStart = 0
            var footprintAtQuarter = footprint0
            for n in 0..<cycles {
                if n == cycles / 4 { footprintAtQuarter = ProjectionStress.Run.footprintMB() }
                let t0 = Date()
                projection.choose(view: .rightEye)
                var got = false
                _ = await ProjectionStress.Run.wait(4) {
                    got = check(source.projectionFrame(), label: "cycle \(n)") ; return got
                }
                if got { latencies.append(Date().timeIntervalSince(t0)) } else { failedToStart += 1; if failedToStart <= 5 { fail("cycle \(n): no pair of pictures within 4 s of choosing the right eye") } }
                _ = await ProjectionStress.Run.wait(0.03)
                projection.choose(view: .leftEye)
                _ = await ProjectionStress.Run.wait(0.05)
                if source.projectionFrame()?.second != nil && !projection.isActive { }
            }
            _ = await ProjectionStress.Run.wait(1.5)
            let threads1 = Self.threadsNow(), footprint1 = ProjectionStress.Run.footprintMB()
            latencies.sort()
            let median = latencies.isEmpty ? 0 : latencies[latencies.count / 2], worst = latencies.last ?? 0
            print("phase A: \(cycles) start/stop cycles; first pair after \(String(format: "%.0f", median * 1000)) ms (median), \(String(format: "%.0f", worst * 1000)) ms (worst); \(failedToStart) never started; threads \(threads0) -> \(threads1); footprint \(String(format: "%.0f", footprint0)) -> \(String(format: "%.0f", footprintAtQuarter)) (after a quarter of the cycles) -> \(String(format: "%.0f", footprint1)) MB; \(checked) pairs checked")
            if threads1 > threads0 + 6 { fail("threads grew from \(threads0) to \(threads1) over \(cycles) cycles") }
            // The second view's decoder keeps buffer pools: a one-time rise is expected, steady growth after the first quarter of the cycles is a leak.
            if footprint1 - footprintAtQuarter > 30 { fail("footprint kept growing: \(Int(footprintAtQuarter)) MB after a quarter of the cycles, \(Int(footprint1)) MB at the end") }
            if model.engine?.decoderDescription.contains("software") == true && !projection.isActive { fail("back on the left eye the decoder is still \(model.engine?.decoderDescription ?? "")") }

            // B. playing in two views: every new pair is checked for a while.
            projection.choose(view: .rightEye)
            model.play()
            var last = -1.0, seen = 0
            let end = Date().addingTimeInterval(8)
            while Date() < end {
                if let f = source.projectionFrame(), f.time != last, f.second != nil { last = f.time; seen += 1; _ = check(f, label: "playing") }
                try? await Task.sleep(for: .milliseconds(8))
            }
            print("phase B: playing in two views for 8 s: \(seen) pairs seen, \(checked) checked in all, mismatched \(mismatched), swapped \(swapped), off-time \(off), unreadable \(unreadable)")
            if seen < 20 { fail("only \(seen) pairs in 8 s of playing") }

            // C. seek storm
            let duration = max(model.duration, 1)
            var landed = 0, notLanded = 0
            for n in 0..<seeks {
                let target = Double(rng.next() % 1000) / 1000 * duration * 0.9
                model.seek(to: target)
                var ok = false
                _ = await ProjectionStress.Run.wait(2.5) {
                    guard let f = source.projectionFrame(), f.second != nil, abs(f.time - target) < 0.4 else { return false }
                    ok = check(f, label: "seek \(n) to \(String(format: "%.2f", target))")
                    return ok
                }
                if ok { landed += 1 } else { notLanded += 1; if notLanded <= 5 { fail("seek \(n) to \(String(format: "%.2f", target)): no pair near that time within 2.5 s") } }
                if n % 3 == 0 { _ = await ProjectionStress.Run.wait(0.02) }
            }
            // A burst of seeks without waiting, then the last one must win.
            model.pause()
            for _ in 0..<60 { model.seek(to: Double(rng.next() % 1000) / 1000 * duration * 0.9) }
            model.seek(to: 1.0)
            _ = await ProjectionStress.Run.wait(2.0)
            let paused = source.projectionFrame()
            _ = check(paused, label: "after the burst")
            print("phase C: \(seeks) seeks, \(landed) landed on a checked pair, \(notLanded) did not; after a burst of 60 the paused picture is at \(paused.map { String(format: "%.2f", $0.time) } ?? "none") (last seek was to 1.00); totals checked \(checked), mismatched \(mismatched), swapped \(swapped), off-time \(off)")
            if let paused, abs(paused.time - 1.0) > 0.2 { fail("after a burst of seeks the last one did not win: paused at \(paused.time)") }
            print(findings.isEmpty ? "spatial-stress: no findings" : "spatial-stress: \(findings.count) finding(s)")
            model.shutdown()
        }

        static func threadsNow() -> Int { SpatialStress.threads() }
    }
}
