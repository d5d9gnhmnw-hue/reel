import AVFoundation
import AppKit
import CoreImage
import ScreenCaptureKit
import XCTest
@testable import Reel

/// Lane U206: the real player window (PlayerWindowController with everything SwiftUI draws in it), on the screen. The films are made by V206/media-u206/make.sh:
/// 1080p, 25 a second, 20 s, each picture carries its number; b and c count from 512.
@MainActor
enum U206 {
    nonisolated static let folder = X5.root.deletingLastPathComponent().appendingPathComponent("media-u206")
    nonisolated static func film(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run V206/media-u206/make.sh first")
        return url
    }
    static func say(_ text: String) { print("U206 " + text) }
    static func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }

    /// What the window server shows of one window (the system has to have allowed it already: nothing is asked).
    static func capture(_ window: NSWindow) -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let id = CGWindowID(window.windowNumber), scale = window.backingScaleFactor
        var result: CGImage?, done = false
        Task { @MainActor in
            defer { done = true }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return U206.say("the eye got no list of windows") }
            guard let sc = content.windows.first(where: { $0.windowID == id }) else { return U206.say("the eye: the window is not in the list of \(content.windows.count)") }
            let config = SCStreamConfiguration()
            config.width = Int(sc.frame.width * scale); config.height = Int(sc.frame.height * scale); config.showsCursor = false
            result = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
        }
        K6.spin(5) { done }
        return result
    }
    static func write(_ image: CGImage?, _ name: String) {
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { say("no picture for \(name)"); return }
        let out = folder.appendingPathComponent("shots")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? data.write(to: out.appendingPathComponent(name + ".png"))
    }
    /// The film's number read out of a captured window whose picture fills it: a line below the title bar.
    static func number(_ image: CGImage?, line: Double = 0.17) -> Int? {
        guard let image else { return nil }
        let w = 320, h = 180
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let row = Int(line * Double(h))
        let lights = (0..<10).map { Int(px[(row * w + $0 * 32 + 16) * 4]) }
        // Black everywhere is no picture: the dark blocks are at 16 and more.
        if lights.allSatisfy({ $0 < 8 }) { return nil }
        return lights.enumerated().reduce(0) { $0 | ($1.element > 110 ? 1 << $1.offset : 0) }
    }

    /// The engine's clock, looked at every millisecond from a thread of its own.
    final class Clock: @unchecked Sendable {
        struct Look { let at: Double, clock: Double, rate: Float }
        private let lock = NSLock()
        private var _looks: [Look] = []
        private var over = false
        let began = ProcessInfo.processInfo.systemUptime
        var looks: [Look] { lock.withLock { _looks } }
        @MainActor init(_ e: any PlaybackEngine) {
            let time: @Sendable () -> Double, rate: @Sendable () -> Float
            if let h = e as? HybridEngine {
                let s = UncheckedSendable(Mirror(reflecting: h).children.first { $0.label == "synchronizer" }!.value as! AVSampleBufferRenderSynchronizer)
                time = { s.value.currentTime().seconds }; rate = { s.value.rate }
            } else {
                let b = UncheckedSendable((e as! NativeEngine).item!.timebase!)
                time = { CMTimebaseGetTime(b.value).seconds }; rate = { Float(CMTimebaseGetRate(b.value)) }
            }
            Thread.detachNewThread { [weak self] in
                while true {
                    guard let self, !self.lock.withLock({ self.over }) else { return }
                    let r = rate(), c = time(), at = ProcessInfo.processInfo.systemUptime - self.began
                    self.lock.withLock { self._looks.append(Look(at: at, clock: c, rate: r)) }
                    usleep(800)
                }
            }
        }
        func stop() { lock.withLock { over = true } }
        /// Where the clock stood for more than 8 ms or did not go on as its rate says.
        func seams() -> [(at: Double, stood: Double, from: Double, to: Double)] {
            let l = looks
            var all: [(at: Double, stood: Double, from: Double, to: Double)] = [], i = 1
            while i < l.count {
                let d = l[i].clock - l[i - 1].clock, t = l[i].at - l[i - 1].at
                if d == 0 {
                    var j = i
                    while j < l.count, l[j].clock == l[i - 1].clock || l[j].rate == 0 { j += 1 }
                    let end = min(j, l.count - 1)
                    if l[end].at - l[i - 1].at > 0.008 { all.append((l[i - 1].at, l[end].at - l[i - 1].at, l[i - 1].clock, l[end].clock)) }
                    i = j + 1
                    continue
                }
                if l[i].rate > 0, l[i - 1].rate == l[i].rate, abs(d - t * Double(l[i].rate)) > 0.005 + t * 0.2 { all.append((l[i - 1].at, 0, l[i - 1].clock, l[i].clock)) }
                i += 1
            }
            return all
        }
        static func text(_ s: [(at: Double, stood: Double, from: Double, to: Double)]) -> String {
            s.isEmpty ? "no stop" : s.map { String(format: "at %.3f stood %.0f ms, %.3f -> %.3f", $0.at, $0.stood * 1000, $0.from, $0.to) }.joined(separator: "; ")
        }
    }

    /// Memory, threads and layers of this process.
    struct Load: CustomStringConvertible {
        var footprint = 0.0, threads = 0, layers = 0
        @MainActor static func now() -> Load {
            var l = Load()
            var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            l.footprint = Double(info.phys_footprint) / 1_048_576
            var list: thread_act_array_t?, n = mach_msg_type_number_t(0)
            if task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list {
                l.threads = Int(n)
                for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
                vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride))
            }
            l.layers = DisplayLayerPool.shared.created
            return l
        }
        var description: String { String(format: "%.0f MB, %d threads, %d display layers made", footprint, threads, layers) }
    }

    static func count(_ layer: CALayer?) -> Int { layer.map { 1 + ($0.sublayers ?? []).reduce(0) { $0 + count($1) } } ?? 0 }
}

/// A player in its real window, and what the person sees of it.
@MainActor
final class U206Room {
    let prefs = Preferences(defaults: MemoryDefaults())
    let model: PlayerModel
    let controller: PlayerWindowController
    var window: NSWindow { controller.window! }
    private let began = ProcessInfo.processInfo.systemUptime
    var now: Double { ProcessInfo.processInfo.systemUptime - began }

    struct Look {
        var at = 0.0, status = "", playing = false, rate: Float = 0, clock = 0.0
        var picture: Int?, ready = false, inWindow = false, hidden = false, frame = CGRect.zero, window = CGRect.zero, hud: String?, cues = ""
        func same(_ o: Look) -> Bool {
            status == o.status && playing == o.playing && rate == o.rate && picture == o.picture && ready == o.ready && inWindow == o.inWindow && hidden == o.hidden && frame == o.frame && window == o.window && hud == o.hud
        }
        var text: String {
            String(format: "%8.3f ", at) + "\(status)\(playing ? " plays" : "") rate \(rate) clock \(String(format: "%.3f", clock)) "
                + (inWindow ? (hidden ? "HIDDEN " : "") + (ready ? "ready " : "not-ready ") + "picture \(picture.map(String.init) ?? "?")" : "NO LAYER")
                + String(format: " layer %.0fx%.0f window %.0fx%.0f", frame.width, frame.height, window.width, window.height) + (hud.map { " [\($0)]" } ?? "") + (cues.isEmpty ? "" : " \"\(cues)\"")
        }
    }
    private(set) var looks: [Look] = []
    /// The main thread was away from its run loop: when, and for how long (more than 60 ms).
    private(set) var away: [(at: Double, long: Double)] = []

    /// `frame`: where the window stands (nil: as a new window of the app, 960 by 540 in the middle).
    init(_ mode: EngineSelector.Mode, frame: NSRect? = NSRect(x: 40, y: 140, width: 640, height: 360), remember: Bool = false, _ change: (Preferences) -> Void = { _ in }) {
        Preferences.shared.rememberWindow = remember
        prefs.engineMode = mode
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        change(prefs)
        model = PlayerModel(preferences: prefs)
        model.isMuted = true
        controller = PlayerWindowController(model: model)
        if let frame { window.setFrame(frame, display: false) }
        window.orderBack(nil)   // behind the owner's windows: the capture sees it there too
        K6.spin(0.3)
    }
    func end() {
        window.orderOut(nil)
        window.close()
        K6.spin(0.3)
    }

    var hybrid: HybridEngine? { model.engine as? HybridEngine }
    var native: NativeEngine? { model.engine as? NativeEngine }
    var rate: Float { hybrid?.clockRate ?? native?.item?.timebase.map { Float(CMTimebaseGetRate($0)) } ?? 0 }
    /// The number of the picture on the engine's layer (it says so only while the clock stands).
    var shown: Int? {
        if let h = hybrid { return h.displayLayer.sampleBufferRenderer.displayedPixelBuffer().flatMap(W205.number) }
        return native?.playerLayer.displayedPixelBuffer().flatMap(W205.number)
    }
    /// The number that belongs to the clock.
    var wanted: Int { Int(((model.engine?.currentTime ?? 0) * 25 + 0.001).rounded(.down)) }

    func look() -> Look {
        var l = Look()
        l.at = now
        switch model.status {
        case .empty: l.status = "empty"
        case .loading: l.status = "loading"
        case .ready: l.status = "ready"
        case .failed(let m): l.status = "FAILED \(m)"
        }
        l.playing = model.isPlaying
        l.hud = model.hud.map { $0.text ?? "\($0.symbol)" }
        l.cues = model.activeCues.compactMap(\.text).joined(separator: "|")
        l.window = window.frame
        if let layer = model.engine?.layer {
            l.rate = rate; l.clock = model.engine!.currentTime
            l.ready = hybrid?.displayLayer.isReadyForDisplay ?? native?.playerLayer.isReadyForDisplay ?? false
            var up: CALayer? = layer
            while let u = up, u !== window.contentView?.layer { if u.isHidden { l.hidden = true }; up = u.superlayer }
            l.inWindow = up != nil
            l.frame = layer.frame
            if l.rate == 0 { l.picture = shown }
        }
        return l
    }
    @discardableResult
    func watch(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let start = now
        while now - start < limit {
            if until() { return true }
            let l = look()
            if looks.isEmpty || !looks[looks.count - 1].same(l) { looks.append(l) }
            let before = now
            RunLoop.current.run(until: Date().addingTimeInterval(0.003))
            if now - before > 0.06 { away.append((before, now - before)) }
        }
        return until()
    }
    func text(since at: Double = 0) -> String { looks.filter { $0.at >= at }.map(\.text).joined(separator: "\n") }
    func awayText(since at: Double = 0) -> String { let a = away.filter { $0.at >= at }; return a.isEmpty ? "never" : a.map { String(format: "%.3f for %.0f ms", $0.at, $0.long * 1000) }.joined(separator: ", ") }

    var plays: Bool { model.status == .ready && rate > 0 }
    /// Opens a film as File > Open does in this window, and waits until it plays (or stands ready).
    @discardableResult
    func open(_ url: URL, autoplay: Bool = true, settle: Double = 0.5) -> Double {
        let t = now
        model.open(url, playlist: .explicit([url]), autoplay: autoplay)
        watch(15) { autoplay ? plays : model.status == .ready && !(hybrid?.isSeekWaitingForItsPicture ?? false) && shown != nil }
        let took = now - t
        watch(settle)
        return took
    }
}

/// Every picture the window server makes of one window, with the number of the film's picture in it: what the person sees, also while the main thread is away.
final class U206Eye: NSObject, SCStreamOutput, @unchecked Sendable {
    struct Sight { let at: Double, number: Int?, size: CGSize, light: Double }
    private let lock = NSLock()
    private var _seen: [Sight] = []
    private var stream: SCStream?
    /// The film's shape, and how much of the window's top the picture leaves free (the title bar).
    private let shape: Double, top: Double
    private let queue = DispatchQueue(label: "u206.eye")
    private let keep: String?
    private var kept = Set<String>()
    var seen: [Sight] { lock.withLock { _seen } }

    @MainActor init?(_ window: NSWindow, shape: Double = 16.0 / 9, top: Double = 32, keep: String? = nil) {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        self.shape = shape; self.top = top; self.keep = keep
        super.init()
        let id = CGWindowID(window.windowNumber)
        var done = false
        Task { @MainActor in
            defer { done = true }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return U206.say("the eye got no list of windows") }
            guard let sc = content.windows.first(where: { $0.windowID == id }) else { return U206.say("the eye: the window is not in the list of \(content.windows.count)") }
            let config = SCStreamConfiguration()
            config.width = 960; config.height = 540
            config.showsCursor = false
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 8
            config.pixelFormat = kCVPixelFormatType_32BGRA
            let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: sc), configuration: config, delegate: nil)
            try? s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            do { try await s.startCapture() } catch { U206.say("the eye could not start: \(error)") }
            self.stream = s
        }
        K6.spin(5) { done }
        if stream == nil { return nil }
        K6.spin(0.2)
    }
    @MainActor func stop() {
        var done = false
        Task { @MainActor in try? await stream?.stopCapture(); done = true }
        K6.spin(3) { done }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buffer.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete,
              let rect = (info[.contentRect] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
              let scale = info[.contentScale] as? Double, scale > 0, let ticks = info[.displayTime] as? UInt64 else { return }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let at = Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
        let window = CGSize(width: rect.width / scale, height: rect.height / scale)
        // The picture's rectangle in the window, from the top left.
        let w = min(window.width, (window.height - top) * shape), h = w / shape
        let x = (window.width - w) / 2, y = top + (window.height - top - h) / 2
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let raw = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(pixels)
        let W = CVPixelBufferGetWidth(pixels), H = CVPixelBufferGetHeight(pixels)
        func light(_ px: Double, _ py: Double) -> Int {
            let cx = min(W - 2, max(1, Int(rect.minX + px * scale))), cy = min(H - 2, max(1, Int(rect.minY + py * scale)))
            return Int(raw[cy * row + cx * 4 + 1])
        }
        let cells = (0..<10).map { light(x + w * (Double($0) + 0.5) / 10, y + h * 0.13) }
        let number = cells.allSatisfy { $0 < 9 } ? nil : cells.enumerated().reduce(0) { $0 | ($1.element > 110 ? 1 << $1.offset : 0) }
        var sum = 0
        for i in 0..<12 { for j in 0..<8 { sum += light(x + w * (Double(i) + 0.5) / 12, y + h * (Double(j) + 0.5) / 8) } }
        lock.withLock { _seen.append(Sight(at: at, number: number, size: window, light: Double(sum) / 96)) }
        if let keep {
            let name = "\(keep)-\(number.map(String.init) ?? "none")-\(Int(window.width))"
            if kept.count < 40, kept.insert(name).inserted {
                let ci = CIImage(cvPixelBuffer: pixels)
                if let image = CIContext().createCGImage(ci, from: ci.extent) { MainActor.assumeIsolatedOrHop { U206.write(image, name) } }
            }
        }
    }

    /// The longest time one picture of a 25-a-second film stood, and the largest step from one picture to the next.
    func pace(from start: Double) -> String {
        let s = seen.filter { $0.at >= start && $0.number != nil }
        guard s.count > 2 else { return "nothing seen" }
        var changes: [(at: Double, n: Int)] = []
        for x in s where changes.last?.n != x.number { changes.append((x.at, x.number!)) }
        var stood = 0.0, leap = 0, back = 0, where1 = 0.0, where2 = 0.0
        for (a, b) in zip(changes, changes.dropFirst()) {
            if b.at - a.at > stood { stood = b.at - a.at; where1 = a.at - start }
            if b.n - a.n > leap { leap = b.n - a.n; where2 = b.at - start }
            back = min(back, b.n - a.n)
        }
        return String(format: "longest stand %.0f ms (at %+.2f), largest leap %d pictures (at %+.2f), back %d", stood * 1000, where1, leap, where2, back)
    }

    /// Runs of the same kind: from when, how long, which pictures.
    func story(from start: Double, steps: Bool = false) -> String {
        let s = seen.filter { $0.at >= start }
        guard !s.isEmpty else { return "nothing seen" }
        var out: [String] = [], i = 0
        while i < s.count {
            var j = i
            // One picture after the other of the same film counts as one run.
            while j + 1 < s.count, (s[j + 1].number == nil) == (s[i].number == nil), s[j + 1].number == nil || abs(s[j + 1].number! - s[j].number!) <= (steps ? 0 : 3) { j += 1 }
            let end = j + 1 < s.count ? s[j + 1].at : s[j].at
            out.append(String(format: "%+.3f for %.0f ms %@", s[i].at - start, (end - s[i].at) * 1000, s[i].number == nil ? String(format: "no picture (light %.0f)", s[i].light) : s[i].number == s[j].number ? "picture \(s[i].number!)" : "pictures \(s[i].number!) to \(s[j].number!)")
                + String(format: " [%.0fx%.0f]", s[i].size.width, s[i].size.height))
            i = j + 1
        }
        return out.joined(separator: "\n      ")
    }
}

extension MainActor {
    static func assumeIsolatedOrHop(_ go: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(go) } else { DispatchQueue.main.async(execute: go) }
    }
}
