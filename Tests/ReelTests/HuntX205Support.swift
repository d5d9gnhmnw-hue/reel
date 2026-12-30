import Accelerate
import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// Lane W205: what the window shows and what is handed to the sound renderer, for the everyday controls in the extended engine.
@MainActor
enum W205 {
    nonisolated static let folder = X5.root.deletingLastPathComponent().appendingPathComponent("media")
    nonisolated static func film(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run tools-w205/media.sh first")
        return url
    }

    // MARK: the picture

    nonisolated(unsafe) private static let images = CIContext()
    nonisolated static func number(_ image: CGImage) -> Int? {
        let w = 320, h = 180
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (0..<10).reduce(0) { $0 | (px[(18 * w + $1 * 32 + 16) * 4] > 128 ? 1 << $1 : 0) }
    }
    nonisolated static func number(_ buffer: CVPixelBuffer) -> Int? {
        let image = CIImage(cvPixelBuffer: buffer)
        return images.createCGImage(image, from: image.extent).flatMap(number)
    }
    /// The number of the picture in the window (the layer says it only while it stands).
    static func shown(_ e: HybridEngine) -> Int? { e.displayLayer.sampleBufferRenderer.displayedPixelBuffer().flatMap(number) }

    static func window(for layer: CALayer) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        window.contentView?.layer?.addSublayer(layer)
        window.orderBack(nil)
        return window
    }

    /// The starts of all pictures of the file on the engine's clock, in order.
    static func times(_ url: URL) throws -> [CMTime] {
        let d = try Demuxer(url: url), v = try XCTUnwrap(d.info.primaryVideo?.index)
        let zero = CMTime(seconds: d.startOffsetSeconds, preferredTimescale: 90_000)
        var all: [CMTime] = []
        while true {
            guard case .packet(let p) = d.readPacket() else { break }
            if p.streamIndex == v { all.append(FFmpeg.cmTime(p.pts, d.timeBase(v)) - zero) }
        }
        return all.sorted()
    }
    /// The picture that belongs to `seconds` (a microsecond of rounding allowed).
    static func wanted(_ all: [CMTime], at seconds: Double, allow: Double = 0.000001) -> Int { all.lastIndex { $0.seconds <= seconds + allow } ?? 0 }

    // MARK: the sound

    /// The noise the films were made from, one channel.
    nonisolated static func noise(_ name: String) throws -> [Float] {
        let data = try Data(contentsOf: folder.appendingPathComponent(name))
        let head = data.range(of: Data("data".utf8))!.upperBound + 4
        return data.withUnsafeBytes { raw in
            let s = UnsafeRawBufferPointer(rebasing: raw[head...]).bindMemory(to: Int16.self)
            return stride(from: 0, to: s.count - 1, by: 2).map { Float(s[$0]) / 32768 }
        }
    }

    /// Where on the noise's own time `samples` lie, looked for within `reach` seconds of `place`; nil when nothing is alike.
    nonisolated static func place(of samples: ArraySlice<Float>, in noise: [Float], near place: Double, reach: Double = 0.3) -> Double? {
        if place < reach, samples.count > 2048 + 4800, let late = W205.place(of: samples.dropFirst(4800), in: noise, near: place + 0.1, reach: min(reach, 0.09)) { return late - 0.1 }
        let x = Array(samples.prefix(4096)), n = vDSP_Length(x.count)
        guard x.count >= 512 else { return nil }
        var ex: Float = 0
        vDSP_svesq(x, 1, &ex, n)
        guard ex > 0.0001 else { return nil }
        let first = max(0, Int((place - reach) * 48_000)), last = min(noise.count - x.count, Int((place + reach) * 48_000))
        guard first < last else { return nil }
        var best: (Float, Int) = (0, 0)
        noise.withUnsafeBufferPointer { r in
            for at in first...last {
                var d: Float = 0, e: Float = 0
                vDSP_dotpr(x, 1, r.baseAddress! + at, 1, &d, n)
                if d <= 0 { continue }
                vDSP_svesq(r.baseAddress! + at, 1, &e, n)
                let c = d / (ex * e).squareRoot()
                if c > best.0 { best = (c, at) }
            }
        }
        return best.0 > 0.6 ? Double(best.1) / 48_000 : nil
    }

    static func ready(_ url: URL, _ prepare: (HybridEngine) -> Void = { _ in }) throws -> (HybridEngine, NSWindow) {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.volume = 0
        prepare(e)
        let w = window(for: e.layer)
        e.load()
        settle(e)
        return (e, w)
    }
    /// Until the run asked for stands filled and the picture is in the window.
    static func settle(_ e: HybridEngine) {
        K6.spin(8) { e.canStartAtHostTime || (e.diagnostics.videoFrames > 0 && !e.isSeekWaitingForItsPicture) }
        K6.spin(0.35)
    }

    // MARK: the whole window

    /// A player with a window of its own, as the app has it.
    @MainActor final class Stage {
        let model: PlayerModel
        let window: NSWindow
        let host: LayerHostView
        init(resume: Bool = false, _ prepare: (PlayerModel, Preferences) -> Void = { _, _ in }) {
            let prefs = Preferences(defaults: MemoryDefaults())
            prefs.resumePlayback = resume
            prefs.queueNextEpisodes = false
            prefs.rememberTracks = false
            prefs.engineMode = .extended
            model = PlayerModel(preferences: prefs)
            model.volume = 1
            model.isMuted = true
            host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            prepare(model, prefs)
        }
        var engine: HybridEngine? { model.engine as? HybridEngine }
        var shown: Int? { engine.flatMap { W205.shown($0) } }
        /// Turns the run loop, keeps the engine's layer in the window, and writes down every change of the picture that stands there.
        @discardableResult
        func watch(_ seconds: Double, until: () -> Bool = { false }) -> [(at: Double, picture: Int?, clock: Double)] {
            let began = ProcessInfo.processInfo.systemUptime
            var seen: [(at: Double, picture: Int?, clock: Double)] = []
            while ProcessInfo.processInfo.systemUptime - began < seconds, !until() {
                if host.hostedLayer !== model.engine?.layer { host.hostedLayer = model.engine?.layer }
                let now = engine?.clockRate == 0 ? shown : nil
                if seen.isEmpty || seen.last!.picture != now { seen.append((ProcessInfo.processInfo.systemUptime - began, now, engine?.currentTime ?? -1)) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.003))
            }
            return seen
        }
        func close() { host.hostedLayer = nil; model.shutdown(); window.orderOut(nil); window.close() }
        static func text(_ seen: [(at: Double, picture: Int?, clock: Double)]) -> String {
            seen.map { String(format: "%.3f:%@(%.3f)", $0.at, $0.picture.map { "\($0)" } ?? "-", $0.clock) }.joined(separator: " ")
        }
        func open(_ url: URL, autoplay: Bool) {
            model.open(url, autoplay: autoplay)
            watch(10) { model.status == .ready && (autoplay ? model.isPlaying : (engine?.canStartAtHostTime ?? false)) }
            watch(0.3)
        }
    }
}
