import AppKit
import AVFoundation
import CoreVideo
import Foundation
import Metal

/// `--projection-test FILE` and `--projection-bench FILE [SECONDS]`: what the projection renderer does with a real file, without a window.
///
/// The test reports the container's tags and what detection decided, decodes one picture with the system decoder (VideoToolbox), draws it from six
/// directions offscreen on the GPU and prints the middle pixel of each view. The benchmark plays the file in real time through the same decoder and
/// the same renderer (drawing 1920×1080 views while the view turns slowly) and reports GPU time per picture, process CPU, and pictures that missed
/// their time, next to the same file decoded without drawing, so the cost of projecting is the difference.
enum ProjectionDebug {
    /// Decoded pictures straight from the system decoder as IOSurface-backed pixel buffers (what the engines hand the renderer).
    final class Reader {
        let reader: AVAssetReader
        let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        let width: Int, height: Int, fps: Double

        init(url: URL, wide: Bool?) async throws {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ProjectionRenderer.Failure.shader("no video track") }
            let size = try await track.load(.naturalSize)
            width = Int(size.width); height = Int(size.height)
            let rate = try await track.load(.nominalFrameRate)
            fps = Double(rate > 0 ? rate : 30)
            var is10 = wide ?? false
            if wide == nil, let d = try await track.load(.formatDescriptions).first {
                let depth = (CMFormatDescriptionGetExtension(d, extensionKey: kCMFormatDescriptionExtension_Depth) as? Int) ?? 24
                is10 = depth > 24 || HDRMetadata.from(formatDescription: d).format.isHDR
            }
            reader = try AVAssetReader(asset: asset)
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: is10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: attributes)
            provider = reader.outputProvider(for: output)
            try reader.start()
        }

        func next() async -> (buffer: CVPixelBuffer, time: Double)? {
            guard let ready = try? await provider.next() else { return nil }
            let buffer: CVPixelBuffer? = ready.withUnsafeSampleBuffer { CMSampleBufferGetImageBuffer($0) }
            guard let buffer else { return nil }
            return (buffer, ready.presentationTimeStamp.seconds)
        }
    }

    static func attachmentSummary(_ buffer: CVPixelBuffer) -> String {
        func a(_ key: CFString) -> String { (CVBufferCopyAttachment(buffer, key, nil) as? String) ?? "none" }
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let code = String(format: "%c%c%c%c", Int(type >> 24) & 0xff, Int(type >> 16) & 0xff, Int(type >> 8) & 0xff, Int(type) & 0xff)
        return "\(code) \(CVPixelBufferGetWidth(buffer))×\(CVPixelBufferGetHeight(buffer)) primaries=\(a(kCVImageBufferColorPrimariesKey)) transfer=\(a(kCVImageBufferTransferFunctionKey)) matrix=\(a(kCVImageBufferYCbCrMatrixKey))"
    }

    // MARK: --projection-test

    static func test(_ url: URL) {
        Task { @MainActor in
            do { try await runTest(url) } catch { print("projection-test failed: \(error)") }
            exit(0)
        }
    }

    private static func runTest(_ url: URL) async throws {
        let reader = try await Reader(url: url, wide: nil)
        let detection = ProjectionDetector.detect(url: url, width: reader.width, height: reader.height)
        print("file: \(url.lastPathComponent) · \(reader.width)×\(reader.height) · \(String(format: "%.2f", reader.fps)) fps")
        print("detected: \(detection.setup.kind.title) · layout \(detection.setup.layout.title) · eyes swapped \(detection.setup.swapEyes) · from \(detection.source ?? "nothing (flat)")")
        guard let picture = await reader.next() else { print("no picture decoded"); return }
        print("decoded: \(attachmentSummary(picture.buffer))")
        let renderer = try ProjectionRenderer()
        guard let format = ProjectionFrameFormat.describe(picture.buffer) else { print("this picture format cannot be projected"); return }
        print("format: \(format.fourCC) \(format.bits)-bit \(format.fullRange ? "full" : "video") range · matrix \(format.matrixName) · transfer \(format.transferName) · wide primaries \(format.widePrimaries) · layer color space \(format.layerColorSpace.name as String? ?? "?") · output \(format.outputPixelFormat == .rgba16Float ? "16-bit float (extended range)" : "8-bit")")
        var setup = detection.setup
        if !setup.rendersThroughProjection { setup.kind = .equirect360 }
        print("drawing as: \(setup.kind.title)")
        let views: [(String, Double, Double)] = [("front", 0, 0), ("right", 90, 0), ("back", 180, 0), ("left", -90, 0), ("up", 0, 75), ("down", 0, -75)]
        for (name, yaw, pitch) in views {
            var look = ProjectionLook.home
            look.turn(yaw: yaw * .pi / 180, pitch: pitch * .pi / 180)
            guard let image = renderer.renderImage(of: picture.buffer, setup: setup, look: look, width: 320, height: 180) else { print("  \(name): could not draw"); continue }
            let p = image.pixel(x: 160, y: 90)
            print(String(format: "  looking %-5@ → middle pixel r %.3f g %.3f b %.3f · GPU %.2f ms", name as NSString, p.r, p.g, p.b, image.gpuMilliseconds ?? -1))
        }
    }

    // MARK: --projection-bench

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    struct BenchResult {
        var pictures = 0
        var late = 0
        var wall = 0.0
        var cpu = 0.0
        var gpu: [Double] = []
    }

    static func bench(_ url: URL, seconds: Double) {
        Task { @MainActor in
            do {
                let reader0 = try await Reader(url: url, wide: nil)
                print("bench: \(url.lastPathComponent) · \(reader0.width)×\(reader0.height) @ \(String(format: "%.0f", reader0.fps)) fps · \(String(format: "%.0f", seconds)) s each")
                let base = try await run(url: url, seconds: seconds, draw: false)
                let drawn = try await run(url: url, seconds: seconds, draw: true)
                func line(_ name: String, _ r: BenchResult) -> String {
                    let g = r.gpu.sorted()
                    let gpu = g.isEmpty ? "" : String(format: " · GPU avg %.2f ms, p95 %.2f, max %.2f", g.reduce(0, +) / Double(g.count), g[min(g.count - 1, Int(Double(g.count) * 0.95))], g.last!)
                    return String(format: "  %@: %d pictures · %d late (missed their time) · process CPU %.0f%% of one core%@", name, r.pictures, r.late, r.cpu / max(r.wall, 0.001) * 100, gpu)
                }
                print(line("decode only  ", base))
                print(line("decode + draw", drawn))
                let budget = 1000 / reader0.fps
                if let worst = drawn.gpu.max() { print(String(format: "  picture budget %.1f ms; worst GPU %.2f ms (%.0f%% of the budget)", budget, worst, worst / budget * 100)) }
                print(String(format: "  added CPU by projecting: %+.0f points of one core", (drawn.cpu - base.cpu) / max(drawn.wall, 0.001) * 100))
            } catch { print("projection-bench failed: \(error)") }
            exit(0)
        }
    }

    /// Plays `seconds` of the file in real time (each picture waits for its time), optionally drawing a 1920×1080 view of it.
    private static func run(url: URL, seconds: Double, draw: Bool) async throws -> BenchResult {
        let reader = try await Reader(url: url, wide: nil)
        let renderer = try ProjectionRenderer()
        var result = BenchResult()
        var target: MTLTexture?
        var look = ProjectionLook.home
        let setup = ProjectionSetup(kind: .equirect360)
        let start = ProcessInfo.processInfo.systemUptime
        let cpuStart = cpuSeconds()
        var firstPTS: Double?
        var lastGPU = Date()
        _ = lastGPU
        let sink = GPUSink()
        while let picture = await reader.next() {
            let pts = picture.time
            if firstPTS == nil { firstPTS = pts }
            let t = pts - (firstPTS ?? 0)
            if t > seconds { break }
            let due = start + t
            let now = ProcessInfo.processInfo.systemUptime
            if now < due { try? await Task.sleep(for: .seconds(due - now)) }
            if draw, let format = ProjectionFrameFormat.describe(picture.buffer), let textures = renderer.textures(for: picture.buffer, format: format) {
                if target == nil || target?.pixelFormat != format.outputPixelFormat {
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.outputPixelFormat, width: 1920, height: 1080, mipmapped: false)
                    d.usage = [.renderTarget, .shaderRead]
                    d.storageMode = .private
                    target = renderer.device.makeTexture(descriptor: d)
                }
                look.turn(yaw: 0.01, pitch: sin(t) * 0.002)
                if let target { renderer.draw(textures: textures, format: format, setup: setup, look: look, into: target) { ms in if let ms { sink.add(ms) } } }
            }
            result.pictures += 1
            // A picture is late when it is handed over (decoded and drawn) after the next one was due.
            if ProcessInfo.processInfo.systemUptime > due + 1 / reader.fps { result.late += 1 }
        }
        if draw { try? await Task.sleep(for: .milliseconds(300)) }
        result.wall = ProcessInfo.processInfo.systemUptime - start
        result.cpu = cpuSeconds() - cpuStart
        result.gpu = sink.values
        lastGPU = Date()
        return result
    }

    final class GPUSink: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Double] = []
        func add(_ v: Double) { lock.lock(); list.append(v); lock.unlock() }
        var values: [Double] { lock.lock(); defer { lock.unlock() }; return list }
    }
}

// MARK: - Captures

extension ProjectionDebug {
    /// `--snapshot DIR FILE --projection-only`: the fixtures in `Fixtures/` shown through the projection path, one PNG each named `0.1.51-projection-*.png`
    /// (generated files only). FILE is any one file in the Fixtures folder; the others are found beside it.
    @MainActor
    static func capture(into dir: URL, file: URL?) async {
        guard let file else { print("projection: needs FILE (any file in Fixtures/)"); return }
        let folder = file.deletingLastPathComponent()
        let controller = WindowManager.shared.newWindow()
        controller.window?.makeKeyAndOrderFront(nil)
        let model = controller.model
        func shape() {
            controller.window?.contentAspectRatio = .zero
            controller.window?.setContentSize(NSSize(width: 960, height: 540))
            controller.window?.center()
        }
        func shot(_ name: String) async {
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.9))
            let p = model.projection
            print("projection \(name): \(p.statisticsRows.map { "\($0.label)=\($0.value)" }.joined(separator: " | "))")
            await DebugCommands.capture(controller.window, to: dir.appendingPathComponent("0.1.51-projection-\(name).png"))
        }
        func open(_ name: String) async -> Bool {
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { print("projection: \(name) missing"); return false }
            model.open(url, autoplay: false)
            try? await Task.sleep(for: .seconds(2.2))
            model.pause()
            model.seek(to: 0.3)
            shape()
            try? await Task.sleep(for: .seconds(0.8))
            return true
        }
        if await open("proj-equirect360-sv3d.mp4") {
            model.showsStatistics = false
            await shot("360-front")
            // The real event path: a press, a drag and a release as the window's event monitor sees them; then an arrow key.
            if let window = controller.window {
                func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                let before = model.projection.look.yaw
                model.projection.eventsNeedKeyWindow = false
                var consumed = false
                if let e = mouse(.leftMouseDown, 600, 300) { consumed = consumed || controller.handleProjectionEvent(e) }
                for step in 1...6 { if let e = mouse(.leftMouseDragged, 600 - CGFloat(step) * 40, 300) { consumed = consumed || controller.handleProjectionEvent(e) } }
                if let e = mouse(.leftMouseUp, 360, 300) { consumed = consumed || controller.handleProjectionEvent(e) }
                print(String(format: "projection event path: drag 240 px left turned the view from yaw %.1f° to %.1f° (mouse events consumed: %@; the window follows no drag: movable=%@)",
                             before * 180 / .pi, model.projection.look.yaw * 180 / .pi, consumed ? "yes" : "no", window.isMovableByWindowBackground ? "yes" : "no"))
                model.projection.resetView()
                if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                              characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124) {
                    let used = controller.handleProjectionEvent(key)
                    print(String(format: "projection event path: Right Arrow used=%@ yaw now %.1f°", used ? "yes" : "no", model.projection.look.yaw * 180 / .pi))
                }
                model.projection.resetView()
            }
            model.projection.drag(dx: -300, dy: 80, viewHeight: 540)
            await shot("360-turned")
            // Save Frame while projected writes what the window shows.
            if let url = model.url, let frame = try? await model.frameForExport(url: url, info: model.info, engine: model.engineKind, seconds: 0.3, wantsHDRData: false) {
                let out = dir.appendingPathComponent("0.1.51-projection-saved-frame.png")
                try? FrameExporter.pngData(frame.image)?.write(to: out)
                print("projection saved frame: \(frame.image.width)×\(frame.image.height) (the window's own view, not the flat picture)")
            } else { print("projection saved frame: none") }
            for _ in 0..<5 { model.projection.magnify(0.25) }
            await shot("360-zoomed")
            model.projection.resetView()
            model.showsStatistics = true
            await shot("360-statistics")
            model.showsStatistics = false
            model.projection.choose(kind: .equirect180)
            await shot("as-180")
        }
        if await open("proj-cubemap-sv3d.mp4") {
            model.projection.drag(dx: 150, dy: 0, viewHeight: 540)
            await shot("cubemap")
        }
        if await open("proj-equirect360-pq.mp4") {
            await shot("360-pq")
        }
        if await open("stereo-sbs-full-st3d.mp4") {
            await shot("3d-left-eye")
            model.projection.choose(view: .anaglyphRedCyan)
            await shot("3d-anaglyph")
            model.projection.choose(view: .sideBySide)
            await shot("3d-side-by-side")
        }
        controller.window?.close()
    }
}

// MARK: - Live run

extension ProjectionDebug {
    /// `--projection-live FILE [SECONDS]`: plays the file in a real window through the real engine and the real layer view while the view turns,
    /// and prints the statistics rows once a second (decoder, drawn pictures per second, GPU ms, pictures skipped, process CPU).
    static func live(_ url: URL, seconds: Double) {
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            let controller = WindowManager.shared.newWindow()
            controller.window?.makeKeyAndOrderFront(nil)
            let model = controller.model
            model.open(url, autoplay: true)
            try? await Task.sleep(for: .seconds(2.5))
            if !model.projection.isActive { model.projection.choose(kind: .equirect360) }
            let started = Date()
            var last = cpuSeconds(), lastWall = Date()
            while Date().timeIntervalSince(started) < seconds {
                model.projection.drag(dx: 6, dy: 0, viewHeight: 540)
                try? await Task.sleep(for: .milliseconds(1000 / 60))
                if Date().timeIntervalSince(lastWall) >= 1 {
                    let now = cpuSeconds(), wall = Date()
                    let rows = model.projection.statisticsRows.map { "\($0.label)=\($0.value)" }.joined(separator: " | ")
                    print(String(format: "t=%.0f s · process CPU %.0f%% · engine %@ · %@", Date().timeIntervalSince(started), (now - last) / wall.timeIntervalSince(lastWall) * 100, model.engineKind.map { "\($0)" } ?? "-", rows))
                    last = now; lastWall = wall
                }
            }
            model.shutdown()
            exit(0)
        }
    }
}

