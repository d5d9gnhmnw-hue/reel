import AppKit
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit

// MARK: - Pure math (unit tested)

/// Transfer-function and sampling math for `Reel --hdr-capture`. Everything here is a pure function.
enum HDRMath {
    /// SDR reference white in nits (ITU-R BT.2408 / what macOS uses as 1.0).
    static let referenceWhiteNits = 203.0

    private static let m1 = 2610.0 / 16384
    private static let m2 = 2523.0 / 4096 * 128
    private static let c1 = 3424.0 / 4096
    private static let c2 = 2413.0 / 4096 * 32
    private static let c3 = 2392.0 / 4096 * 32

    /// SMPTE ST 2084 EOTF: signal 0...1 -> absolute nits (0...10000).
    static func pqToNits(_ signal: Double) -> Double {
        let e = pow(max(signal, 0), 1 / m2)
        let y = pow(max(e - c1, 0) / (c2 - c3 * e), 1 / m1)
        return 10000 * y
    }

    /// Inverse: nits -> signal 0...1.
    static func nitsToPQ(_ nits: Double) -> Double {
        let y = pow(max(nits, 0) / 10000, m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }

    /// 10-bit limited-range luma code (64...940) -> normalized signal 0...1.
    static func limitedRange10(_ code: Double) -> Double { (code - 64) / 876 }
    static func code10(fromLimited signal: Double) -> Double { signal * 876 + 64 }

    /// Value relative to SDR reference white for a PQ-coded signal (1.0 = 203 nits).
    static func pqToRelative(_ signal: Double) -> Double { pqToNits(signal) / referenceWhiteNits }

    /// The three bands' expected values relative to SDR white for the 203/1000/4000-nit fixtures.
    static let expectedBandsRelative: [Double] = [203, 1000, 4000].map { $0 / referenceWhiteNits }

    /// sRGB-style EOTF extended to negative and >1 values (what extended sRGB encodings use).
    static func extendedSRGBToLinear(_ v: Double) -> Double {
        let a = abs(v)
        let lin = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4)
        return v < 0 ? -lin : lin
    }

    /// ITU-R BT.2100 HLG inverse OETF (signal -> scene light 0...1).
    static func hlgToScene(_ v: Double) -> Double {
        let a = 0.17883277, b = 0.28466892, c = 0.55991073
        return v <= 0.5 ? v * v / 3 : (exp((v - c) / a) + b) / 12
    }

    /// Centers of three equal vertical bands, as pixel positions, at `yFraction` of the height.
    static func bandCenters(width: Int, height: Int, yFraction: Double = 0.3) -> [(x: Int, y: Int)] {
        (0..<3).map { (x: Int((Double($0) + 0.5) * Double(width) / 3), y: Int(Double(height) * yFraction)) }
    }

    /// Mean over a (2r+1)² box clamped to the image; `value(x, y)` gives one pixel's number.
    static func boxMean(centerX: Int, centerY: Int, radius: Int, width: Int, height: Int, value: (Int, Int) -> Double) -> Double {
        var sum = 0.0, n = 0.0
        for y in max(0, centerY - radius)...min(height - 1, centerY + radius) {
            for x in max(0, centerX - radius)...min(width - 1, centerX + radius) {
                sum += value(x, y); n += 1
            }
        }
        return n > 0 ? sum / n : 0
    }
}

// MARK: - Reading captured pixels

/// RGB samples (as stored) of a captured frame plus how to turn them into linear light.
struct CapturedFrame {
    let width: Int
    let height: Int
    /// Stored RGB for pixel (x, y), 0...1 for integer formats, raw for half float.
    let rgb: (Int, Int) -> (Double, Double, Double)
    let formatName: String
    let colorSpaceName: String
    let encoding: Encoding
    let maxStoredValue: Double

    enum Encoding: String {
        case linear = "linear (1.0 = SDR white)"
        case pq = "PQ code values"
        case hlg = "HLG code values"
        case gamma = "sRGB-curve (extended) code values"
    }

    /// Linear light relative to SDR white for one pixel (mean of R, G, B; the bands are neutral gray).
    func relativeLight(x: Int, y: Int) -> Double {
        let (r, g, b) = rgb(x, y)
        let m = (r + g + b) / 3
        switch encoding {
        case .linear: return m
        case .pq: return HDRMath.pqToRelative(m)
        case .hlg: return HDRMath.hlgToScene(m)
        case .gamma: return HDRMath.extendedSRGBToLinear(m)
        }
    }

    /// Stored (undecoded) mean RGB at the three band centers, for diagnosing the interpretation.
    func rawBands() -> String {
        HDRMath.bandCenters(width: width, height: height).map { c in
            let (r, g, b) = rgb(c.x, c.y); return String(format: "(%.3f %.3f %.3f)", r, g, b)
        }.joined(separator: " ")
    }

    func bandValues(yFraction: Double = 0.3) -> [Double] {
        HDRMath.bandCenters(width: width, height: height, yFraction: yFraction).map { c in
            HDRMath.boxMean(centerX: c.x, centerY: c.y, radius: 6, width: width, height: height) { relativeLight(x: $0, y: $1) }
        }
    }
}

enum HDRCapture {
    /// ScreenCaptureKit pixel formats to try, with a readable name.
    static let formats: [(name: String, code: OSType)] = [
        ("RGBA half float", kCVPixelFormatType_64RGBAHalf),
        ("10-bit ARGB2101010", kCVPixelFormatType_ARGB2101010LEPacked),
    ]

    static func modeName(_ mode: SCCaptureDynamicRange) -> String {
        switch mode {
        case .SDR: return "sdr"
        case .hdrLocalDisplay: return "hdrLocalDisplay"
        case .hdrCanonicalDisplay: return "hdrCanonicalDisplay"
        @unknown default: return "unknown(\(mode.rawValue))"
        }
    }

    static func encoding(forColorSpaceName name: String, format: OSType) -> CapturedFrame.Encoding {
        let n = name.lowercased()
        if n.contains("pq") || n.contains("2084") { return .pq }
        if n.contains("hlg") { return .hlg }
        if n.contains("linear") { return .linear }
        return format == kCVPixelFormatType_64RGBAHalf ? .gamma : .gamma
    }

    /// Reads a captured pixel buffer without any clamping or conversion to SDR.
    static func frame(from buffer: CVPixelBuffer, formatName: String) -> CapturedFrame? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        // Copy to an owned array so the closure outlives the lock.
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { CVPixelBufferUnlockBaseAddress(buffer, .readOnly); return nil }
        let data = Data(bytes: base, count: rowBytes * height)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)

        let cs = CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil).map { $0 as! CGColorSpace }
        func attachment(_ key: CFString) -> String { (CVBufferCopyAttachment(buffer, key, nil) as? String).map { $0.replacingOccurrences(of: "kCVImageBuffer", with: "") } ?? "-" }
        let tags = "prim=\(attachment(kCVImageBufferColorPrimariesKey)) trc=\(attachment(kCVImageBufferTransferFunctionKey)) matrix=\(attachment(kCVImageBufferYCbCrMatrixKey))"
        let csName = "\((cs?.name as String?) ?? "no CGColorSpace attachment") [\(tags)]"
        let enc = encoding(forColorSpaceName: csName + " " + tags, format: format)
        var maxValue = 0.0
        let reader: (Int, Int) -> (Double, Double, Double)
        switch format {
        case kCVPixelFormatType_64RGBAHalf:
            reader = { x, y in
                data.withUnsafeBytes { raw in
                    let p = raw.baseAddress!.advanced(by: y * rowBytes + x * 8).assumingMemoryBound(to: Float16.self)
                    return (Double(p[0]), Double(p[1]), Double(p[2]))
                }
            }
        case kCVPixelFormatType_ARGB2101010LEPacked:
            reader = { x, y in
                data.withUnsafeBytes { raw in
                    let w = raw.loadUnaligned(fromByteOffset: y * rowBytes + x * 4, as: UInt32.self)
                    return (Double((w >> 20) & 0x3FF) / 1023, Double((w >> 10) & 0x3FF) / 1023, Double(w & 0x3FF) / 1023)
                }
            }
        case kCVPixelFormatType_32BGRA:
            reader = { x, y in
                data.withUnsafeBytes { raw in
                    let p = raw.baseAddress!.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                    return (Double(p[2]) / 255, Double(p[1]) / 255, Double(p[0]) / 255)
                }
            }
        default:
            return nil
        }
        // Brightest stored value over a sparse grid, to show whether anything exceeded 1.0.
        for y in stride(from: 0, to: height, by: max(1, height / 40)) {
            for x in stride(from: 0, to: width, by: max(1, width / 40)) {
                let c = reader(x, y); maxValue = max(maxValue, c.0, c.1, c.2)
            }
        }
        return CapturedFrame(width: width, height: height, rgb: reader, formatName: formatName,
                             colorSpaceName: csName, encoding: enc, maxStoredValue: maxValue)
    }

    // MARK: Capture

    @MainActor
    static func captureFrame(of window: NSWindow, mode: SCCaptureDynamicRange, format: (name: String, code: OSType)) async -> CapturedFrame? {
        let id = CGWindowID(window.windowNumber)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scWindow = content.windows.first(where: { $0.windowID == id }) else {
                print("  capture: window \(id) not in shareable content"); return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let scale = window.backingScaleFactor
            config.width = Int(scWindow.frame.width * scale)
            config.height = Int(scWindow.frame.height * scale)
            config.showsCursor = false
            config.captureResolution = .best
            config.ignoreShadowsSingleWindow = true
            config.pixelFormat = format.code
            config.captureDynamicRange = mode
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { print("  capture: no image buffer"); return nil }
            return frame(from: buffer, formatName: format.name)
        } catch {
            print("  capture failed (\(modeName(mode)), \(format.name)): \(error.localizedDescription)")
            return nil
        }
    }

    /// The newer screenshot API (macOS 26): returns an HDR CGImage in extended sRGB. It is redrawn into a
    /// half-float extended-LINEAR sRGB bitmap with no clamping, so 1.0 = SDR white and HDR highlights exceed 1.
    @MainActor
    static func captureScreenshotAPI(of window: NSWindow, intent: SCScreenshotConfiguration.DisplayIntent, wantHDR: Bool) async -> CapturedFrame? {
        let id = CGWindowID(window.windowNumber)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scWindow = content.windows.first(where: { $0.windowID == id }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCScreenshotConfiguration()
            let scale = window.backingScaleFactor
            config.width = Int(scWindow.frame.width * scale)
            config.height = Int(scWindow.frame.height * scale)
            config.showsCursor = false
            config.ignoreShadows = true
            config.displayIntent = intent
            config.dynamicRange = wantHDR ? .hdr : .sdr
            let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            guard let image = wantHDR ? output.hdrImage : output.sdrImage else { print("  screenshot API: no \(wantHDR ? "HDR" : "SDR") image"); return nil }
            let sourceSpace = (image.colorSpace?.name as String?) ?? "unnamed"
            let w = image.width, h = image.height
            guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: linear,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let data = Data(bytes: ctx.data!, count: w * 8 * h)
            let reader: (Int, Int) -> (Double, Double, Double) = { x, y in
                data.withUnsafeBytes { raw in
                    let p = raw.baseAddress!.advanced(by: y * w * 8 + x * 8).assumingMemoryBound(to: Float16.self)
                    return (Double(p[0]), Double(p[1]), Double(p[2]))
                }
            }
            var maxValue = 0.0
            for y in stride(from: 0, to: h, by: max(1, h / 40)) {
                for x in stride(from: 0, to: w, by: max(1, w / 40)) { let c = reader(x, y); maxValue = max(maxValue, c.0, c.1, c.2) }
            }
            return CapturedFrame(width: w, height: h, rgb: reader, formatName: "CGImage \(image.bitsPerComponent)-bit",
                                 colorSpaceName: "source \(sourceSpace) -> extendedLinearSRGB", encoding: .linear, maxStoredValue: maxValue)
        } catch {
            print("  screenshot API failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func fmt(_ values: [Double]) -> String { values.map { String(format: "%6.2f", $0) }.joined(separator: " ") }

    /// `Reel --hdr-capture FILE`
    static func run(file: URL) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task { @MainActor in
            await measure(file: file)
            exit(0)
        }
    }

    @MainActor
    static func measure(file: URL) async {
        print("platform: \(Platform.summary)")
        for screen in NSScreen.screens {
            print("display: \(screen.localizedName) potentialHeadroom=\(screen.maximumPotentialExtendedDynamicRangeColorComponentValue) currentHeadroom=\(screen.maximumExtendedDynamicRangeColorComponentValue)")
        }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let size = NSSize(width: 800, height: 450)

        // Reel, through the normal window path.
        let controller = WindowManager.shared.newWindow()
        controller.model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(1.0))
        // Optional A/B: `--range standard|constrainedHigh|high` overrides what Reel's video layer asks for.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--range"), i + 1 < args.count, let layer = controller.model.engine?.layer {
            let table: [String: CALayer.DynamicRange] = ["standard": .standard, "constrainedHigh": .constrainedHigh, "high": .high]
            if let range = table[args[i + 1]] { layer.preferredDynamicRange = range; print("override: Reel video layer now asks for \(args[i + 1])") }
        }
        try? await Task.sleep(for: .seconds(1.5))
        controller.model.pause()
        controller.window?.setContentSize(size)
        controller.window?.setFrameTopLeftPoint(NSPoint(x: screenFrame.minX + 20, y: screenFrame.maxY - 20))
        try? await Task.sleep(for: .seconds(0.5))
        controller.model.controlsVisible = false
        let engineName = controller.model.engineKind?.rawValue ?? "-"
        print("file: \(file.lastPathComponent)  reel engine=\(engineName) status=\(controller.model.status) time=\(String(format: "%.2f", controller.model.currentTime))")
        if let root = controller.window?.contentView?.layer {
            func dump(_ l: CALayer, _ depth: Int) -> String {
                let me = "\(String(repeating: " ", count: depth))\(type(of: l)) range=\(l.preferredDynamicRange.rawValue) contents=\(l.contents != nil)\n"
                return me + (l.sublayers ?? []).map { dump($0, depth + 1) }.joined()
            }
            print("reel layers:\n" + dump(root, 1))
        }
        if let engine = controller.model.engine {
            print("reel hdr: \(engine.hdrStatus.summary) · \(DebugCommands.hdrPathReport(engine.layer))")
        }

        // Apple's AVPlayerView, the reference (the .mp4 twin when the file is not an Apple container).
        var referenceURL = file
        if !["mp4", "mov", "m4v"].contains(file.pathExtension.lowercased()) {
            let twin = file.deletingPathExtension().appendingPathExtension("mp4")
            if FileManager.default.fileExists(atPath: twin.path) { referenceURL = twin }
        }
        var referenceWindow: NSWindow?
        var player: AVPlayer?
        if ["mp4", "mov", "m4v"].contains(referenceURL.pathExtension.lowercased()) {
            let view = AVPlayerView(frame: NSRect(origin: .zero, size: size))
            view.controlsStyle = .none
            view.videoGravity = .resizeAspect
            let p = AVPlayer(url: referenceURL)
            player = p
            view.player = p
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.contentView = view
            w.setContentSize(size)
            w.setFrameTopLeftPoint(NSPoint(x: screenFrame.minX + 40 + size.width, y: screenFrame.maxY - 20))
            w.makeKeyAndOrderFront(nil)
            referenceWindow = w
            p.play()
            try? await Task.sleep(for: .seconds(2.5))
            p.pause()
            try? await Task.sleep(for: .seconds(0.5))
            func dump(_ l: CALayer, _ depth: Int) -> String {
                let me = "\(String(repeating: " ", count: depth))\(type(of: l)) range=\(l.preferredDynamicRange.rawValue) contents=\(l.contents != nil)\n"
                return me + (l.sublayers ?? []).map { dump($0, depth + 1) }.joined()
            }
            if let root = view.layer { print("reference layers:\n" + dump(root, 1)) }
            print("reference: AVPlayerView on \(referenceURL.lastPathComponent) time=\(String(format: "%.2f", p.currentTime().seconds))")
        } else {
            print("reference: none (no .mp4 twin for \(file.lastPathComponent))")
        }

        print("band centers: 203 / 1000 / 4000 nits; expected relative to SDR white: \(fmt(HDRMath.expectedBandsRelative)) (HLG and SDR clips have their own meaning)")
        print(String(format: "%-20@ %-20@ %@", "mode" as NSString, "pixel format" as NSString, "interpreted as, color space, max stored value, band values (Reel | reference)"))
        for mode in [SCCaptureDynamicRange.hdrCanonicalDisplay, .hdrLocalDisplay, .SDR] {
            for format in formats {
                controller.window?.makeKeyAndOrderFront(nil)
                try? await Task.sleep(for: .seconds(0.3))
                guard let reel = await captureFrame(of: controller.window!, mode: mode, format: format) else { continue }
                referenceWindow?.makeKeyAndOrderFront(nil)
                try? await Task.sleep(for: .seconds(0.3))
                var line = "\(modeName(mode)) | \(format.name) | \(reel.encoding.rawValue) | \(reel.colorSpaceName) | max stored \(String(format: "%.3f", reel.maxStoredValue)) | raw \(reel.rawBands()) | Reel \(fmt(reel.bandValues()))"
                if let referenceWindow, let ref = await captureFrame(of: referenceWindow, mode: mode, format: format) {
                    line += " | reference \(fmt(ref.bandValues())) (max stored \(String(format: "%.3f", ref.maxStoredValue)))"
                }
                print(line)
                if mode == .SDR, format.code == kCVPixelFormatType_64RGBAHalf, let referenceWindow, let ref = await captureFrame(of: referenceWindow, mode: mode, format: format) {
                    for y in [0.15, 0.5, 0.7, 0.9] { print("  rows y=\(y): Reel \(fmt(reel.bandValues(yFraction: y))) | reference \(fmt(ref.bandValues(yFraction: y)))") }
                }
            }
        }
        for (name, intent, hdr) in [("SCScreenshot hdr/canonical", SCScreenshotConfiguration.DisplayIntent.canonical, true),
                                    ("SCScreenshot hdr/local", .local, true), ("SCScreenshot sdr/local", .local, false)] {
            guard let reel = await captureScreenshotAPI(of: controller.window!, intent: intent, wantHDR: hdr) else { continue }
            var line = "\(name) | \(reel.formatName) | \(reel.encoding.rawValue) | \(reel.colorSpaceName) | max stored \(String(format: "%.3f", reel.maxStoredValue)) | raw \(reel.rawBands()) | Reel \(fmt(reel.bandValues()))"
            if let referenceWindow, let ref = await captureScreenshotAPI(of: referenceWindow, intent: intent, wantHDR: hdr) {
                line += " | reference \(fmt(ref.bandValues())) (max stored \(String(format: "%.3f", ref.maxStoredValue)))"
            }
            print(line)
        }
        controller.window?.close()
        referenceWindow?.close()
        _ = player
    }
}
