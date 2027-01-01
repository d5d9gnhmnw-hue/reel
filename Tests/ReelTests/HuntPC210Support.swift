import AVFoundation
import AppKit
import CoreImage
import Metal
import QuartzCore
import QuickLookPoster
import VideoToolbox
import XCTest
@testable import Reel

/// Hunt PC210: charts with known colors and shapes, and every way a picture of them gets out of Reel, read as numbers.
@MainActor
enum PC210 {
    /// Two films one after the other in one transport stream, as a broadcast joins them.
    static func joined(_ name: String, _ parts: [(size: String, dar: String)], _ encoder: [String], seconds: Int = 3) throws -> URL {
        let url = PC210.folder.appendingPathComponent(name + ".ts")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var whole = Data()
        for (i, p) in parts.enumerated() {
            let one = PC210.folder.appendingPathComponent("\(name)-\(i).ts")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=\(p.size):rate=25:duration=\(seconds)", "-vf", "setdar=\(p.dar)", "-output_ts_offset", "\(i * seconds)"] + encoder + ["-g", "12", "-y", one.path])
            whole.append(try Data(contentsOf: one))
            try? FileManager.default.removeItem(at: one)
        }
        try whole.write(to: url)
        return PC210.aged(url)
    }

    static func say(_ text: String) { print("PC210 " + text) }
    /// Eight patches, four beside each other in two rows, as sRGB-style codes.
    static let patches: [[Double]] = [[16, 16, 16], [235, 235, 235], [128, 128, 128], [200, 20, 20], [20, 180, 20], [20, 20, 200], [180, 160, 20], [220, 150, 120]]

    static var folder: URL {
        let url = Fixtures.dir.appendingPathComponent("pc210", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// A finished film is an old file (one of a moment ago looks like a recording that still goes on).
    static func aged(_ url: URL) -> URL {
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    // MARK: Charts

    enum Matrix: String { case m601, m601pal, m709, m2020
        var k: (Double, Double) { switch self { case .m601, .m601pal: (0.299, 0.114); case .m709: (0.2126, 0.0722); case .m2020: (0.2627, 0.0593) } }
        var space: String { switch self { case .m601: "smpte170m"; case .m601pal: "bt470bg"; case .m709: "bt709"; case .m2020: "bt2020nc" } }
        var primaries: String { switch self { case .m601: "smpte170m"; case .m601pal: "bt470bg"; case .m709: "bt709"; case .m2020: "bt2020" } }
    }
    struct Chart {
        var name: String, w = 1280, h = 720, matrix = Matrix.m709, full = false, depth = 8, sub = "420", tagged = true, trc = "bt709", ext = "mkv", encoder: [String] = x264, frames = 30, rgb: String? = nil
        /// Primaries other than the matrix's own.
        var primaries: String? = nil
    }
    static let x264 = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "1"]
    static let x265 = ["-c:v", "libx265", "-preset", "veryfast", "-crf", "4", "-tag:v", "hvc1", "-x265-params", "log-level=error"]

    static func codes(_ rgb: [Double], _ m: Matrix, full: Bool, depth: Int) -> [Int] {
        let (kr, kb) = m.k, r = rgb[0] / 255, g = rgb[1] / 255, b = rgb[2] / 255
        let y = kr * r + (1 - kr - kb) * g + kb * b, cb = (b - y) / (2 * (1 - kb)), cr = (r - y) / (2 * (1 - kr)), top = Double((1 << depth) - 1), s = Double(1 << (depth - 8))
        let v = full ? [y * top, cb * top + 128 * s, cr * top + 128 * s] : [(16 + 219 * y) * s, (128 + 224 * cb) * s, (128 + 224 * cr) * s]
        return v.map { Int(max(0, min(top, $0.rounded()))) }
    }

    /// One raw picture of the chart: planar Y'CbCr, or packed RGB when `rgb` names a format.
    private static func raw(_ c: Chart) -> Data {
        var data = Data()
        if let rgb = c.rgb {
            let alpha = rgb.hasSuffix("a"), deep = rgb.contains("48") || rgb.contains("64")
            for y in 0..<c.h { for x in 0..<c.w {
                for v in patches[(y * 2 / c.h) * 4 + x * 4 / c.w] { let b = UInt8(v); data.append(b); if deep { data.append(b) } }
                if alpha { data.append(255); if deep { data.append(255) } }
            } }
            return data
        }
        let cw = c.sub == "444" ? c.w : c.w / 2, ch = c.sub == "420" ? c.h / 2 : c.h
        let all = patches.map { codes($0, c.matrix, full: c.full, depth: c.depth) }
        for (p, size) in [(c.w, c.h), (cw, ch), (cw, ch)].enumerated() {
            if c.sub == "400", p > 0 { break }
            for row in 0..<2 {
                var line = Data()
                for col in 0..<4 {
                    let v = all[row * 4 + col][p]
                    let one = c.depth > 8 ? Data([UInt8(v & 255), UInt8(v >> 8)]) : Data([UInt8(v)])
                    for _ in 0..<(size.0 / 4) { line.append(one) }
                }
                for _ in 0..<(size.1 / 2) { data.append(line) }
            }
        }
        return data
    }

    static func film(_ c: Chart) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = folder.appendingPathComponent(c.name + "." + c.ext)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let source = folder.appendingPathComponent(c.name + ".raw")
        let one = raw(c)
        var many = Data(capacity: one.count * c.frames)
        for _ in 0..<c.frames { many.append(one) }
        try many.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let pix = c.rgb ?? (c.sub == "400" ? "gray" + (c.depth > 8 ? "\(c.depth)le" : "") : "yuv\(c.sub)p" + (c.depth > 8 ? "\(c.depth)le" : ""))
        var args = ["-f", "rawvideo", "-pix_fmt", pix, "-s", "\(c.w)x\(c.h)", "-r", "10", "-i", source.path]
        if c.rgb == nil {
            args += ["-vf", "setparams=range=\(c.full ? "pc" : "tv")" + (c.tagged ? ":colorspace=\(c.matrix.space):color_primaries=\(c.primaries ?? c.matrix.primaries):color_trc=\(c.trc)" : "")]
        }
        args += c.encoder
        if c.rgb == nil {
            if c.encoder.contains("mjpeg") { args += ["-pix_fmt", c.sub == "422" ? "yuvj422p" : "yuvj420p"] }
            args += ["-color_range", c.full ? "pc" : "tv"]
            if c.tagged { args += ["-colorspace", c.matrix.space, "-color_primaries", c.primaries ?? c.matrix.primaries, "-color_trc", c.trc] }
        }
        try X5.ffmpeg(args + ["-y", url.path])
        return aged(url)
    }

    // MARK: Reading

    typealias Colors = [[Int]]
    static func middle(_ i: Int, _ w: Int, _ h: Int) -> (x: Int, y: Int) { ((2 * (i % 4) + 1) * w / 8, (2 * (i / 4) + 1) * h / 4) }

    /// The patches of an image as sRGB codes.
    static func read(_ image: CGImage) -> Colors {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (0..<8).map { i in let m = middle(i, w, h), at = (m.y * w + m.x) * 4; return [Int(px[at]), Int(px[at + 1]), Int(px[at + 2])] }
    }

    private static let device = MTLCreateSystemDefaultDevice()
    private static let queue = device?.makeCommandQueue()
    /// Core Animation's own drawing of a layer, as extended sRGB codes (half float), row 0 at the top.
    static func draw(_ layer: CALayer, _ size: CGSize) throws -> (w: Int, h: Int, px: [Float16]) {
        guard let device, let queue else { throw reelSkip("no Metal device") }
        let w = Int(size.width), h = Int(size.height)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: d))
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace as String: CGColorSpace(name: CGColorSpace.extendedSRGB)!, kCARendererMetalCommandQueue as String: queue])
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.isGeometryFlipped = true
        root.backgroundColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        root.addSublayer(layer)
        renderer.layer = root; renderer.bounds = root.frame
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil); renderer.addUpdate(renderer.bounds); renderer.render(); renderer.endFrame()
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        buffer.commit(); buffer.waitUntilCompleted()
        var px = [Float16](repeating: 0, count: w * h * 4)
        texture.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        renderer.layer = nil
        layer.removeFromSuperlayer()
        return (w, h, px)
    }

    /// What the window shows of a picture that was handed to a layer: Core Animation draws the same buffer with the same tags.
    static func draw(_ buffer: CVPixelBuffer) throws -> Colors {
        let layer = CALayer()
        layer.contents = buffer; layer.contentsGravity = .resize
        layer.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        let p = try draw(layer, CGSize(width: 640, height: 360))
        return (0..<8).map { i in let m = middle((i + 4) % 8, p.w, p.h), at = (m.y * p.w + m.x) * 4; return (0..<3).map { Int((Double(p.px[at + $0]) * 255).rounded()) } }
    }

    static func text(_ c: Colors) -> String { c.map { $0.map(String.init).joined(separator: ",") }.joined(separator: " ") }
    /// The largest step between two readings, and the patch it is at.
    static func apart(_ a: Colors, _ b: Colors) -> (Int, Int) {
        guard a.count == b.count, !a.isEmpty else { return (-1, -1) }
        var worst = (0, 0)
        for i in 0..<a.count { for j in 0..<3 where abs(a[i][j] - b[i][j]) > worst.0 { worst = (abs(a[i][j] - b[i][j]), i) } }
        return worst
    }
    static func fourCC(_ b: CVPixelBuffer) -> String { let t = CVPixelBufferGetPixelFormatType(b); return String(format: "%c%c%c%c", Int(t >> 24) & 255, Int(t >> 16) & 255, Int(t >> 8) & 255, Int(t) & 255) }
    /// "x420 1920x1080 matrix ITU_R_2020 …": what was handed over, in words.
    static func tags(_ b: CVPixelBuffer) -> String {
        func t(_ k: CFString) -> String { (CVBufferCopyAttachment(b, k, nil) as? String)?.replacingOccurrences(of: "ITU_R_", with: "").replacingOccurrences(of: "SMPTE_", with: "") ?? "-" }
        func hex(_ k: CFString) -> String { (CVBufferCopyAttachment(b, k, nil) as? Data)?.map { String(format: "%02x", $0) }.joined() ?? "-" }
        var s = "\(fourCC(b)) \(CVPixelBufferGetWidth(b))x\(CVPixelBufferGetHeight(b)) \(t(kCVImageBufferYCbCrMatrixKey))/\(t(kCVImageBufferColorPrimariesKey))/\(t(kCVImageBufferTransferFunctionKey))"
        if let par = CVBufferCopyAttachment(b, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any], let x = par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String], let y = par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] { s += " par \(x):\(y)" }
        if CVBufferCopyAttachment(b, kCVImageBufferCGColorSpaceKey, nil) == nil { s += " no-space" }
        if let f = CVBufferCopyAttachment(b, kCVImageBufferFieldCountKey, nil) { s += " fields \(f)" }
        if let f = CVBufferCopyAttachment(b, kCVImageBufferFieldDetailKey, nil) { s += " \(f)" }
        if hex(kCVImageBufferMasteringDisplayColorVolumeKey) != "-" { s += " mdcv \(hex(kCVImageBufferMasteringDisplayColorVolumeKey).suffix(16))" }
        if hex(kCVImageBufferContentLightLevelInfoKey) != "-" { s += " cll \(hex(kCVImageBufferContentLightLevelInfoKey))" }
        if CVBufferCopyAttachment(b, kCVImageBufferAmbientViewingEnvironmentKey, nil) != nil { s += " amve" }
        return s
    }

    // MARK: The other ways out

    static func wait<T>(_ limit: Double = 20, _ work: @escaping () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { @MainActor in do { result = .success(try await work()) } catch { result = .failure(error) } }
        K6.spin(limit) { result != nil }
        guard let result else { throw FrameError("no answer after \(limit) s") }
        return try result.get()
    }
    static func ways(_ url: URL, _ info: MediaInfo, seconds: Double = 1) -> [(String, CGImage)] {
        var all: [(String, CGImage)] = []
        for kind in [EngineKind.extended, .native] {
            if kind == .native, !EngineSelector.decideAutomatically(info) { continue }
            let name = kind == .native ? "native" : "extended"
            do { all.append(("Save Frame \(name)", try wait { try await FrameExporter.render(url: url, info: info, engine: kind, seconds: seconds) }.image)) } catch { say("   Save Frame \(name): \(error)") }
            do { all.append(("preview \(name)", try wait { try await FrameExporter.thumbnail(url: url, info: info, engine: kind, seconds: seconds) }.image)) } catch { say("   preview \(name): \(error)") }
        }
        do { all.append(("Finder", try PosterExtractor.poster(for: url).image)) } catch { say("   Finder: \(error)") }
        return all
    }
    static func gif(_ url: URL, picture: ConvertPicture = .neutral) throws -> CGImage {
        let out = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(UUID().uuidString.prefix(4)).gif")
        var options = GifExporter.Options()
        options.width = 640; options.frameRate = 10; options.start = 0.2; options.end = 1.2; options.picture = picture
        _ = try GifExporter(source: url, destination: out, options: options).run()
        defer { try? FileManager.default.removeItem(at: out) }
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try Data(contentsOf: out) as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
    }

    // MARK: The window

    static func shown(_ room: U206Room) -> CVPixelBuffer? {
        room.hybrid?.displayLayer.sampleBufferRenderer.displayedPixelBuffer() ?? room.native?.playerLayer.displayedPixelBuffer()
    }
    /// Opens a film and leaves it standing on a picture.
    static func open(_ url: URL, _ room: U206Room, at seconds: Double? = nil) {
        room.model.open(url, playlist: .explicit([url]), autoplay: false)
        room.watch(12) { room.model.status == .ready && shown(room) != nil && !(room.hybrid?.isSeekWaitingForItsPicture ?? false) }
        if case .failed(let m) = room.model.status { say("   FAILED \(m)") }
        if let seconds { room.model.seek(to: seconds); room.watch(0.6); room.watch(5) { !(room.hybrid?.isSeekWaitingForItsPicture ?? false) } }
    }
    /// Where the film's whole picture stands on the window's content (points, from the bottom left), and the part of it that is not cut away.
    static func place(_ room: U206Room) -> (whole: CGRect, seen: CGRect)? {
        guard let layer = room.model.engine?.layer, let root = room.window.contentView?.layer else { return nil }
        room.window.contentView?.layoutSubtreeIfNeeded()
        let rect: CGRect
        if let l = layer as? AVPlayerLayer { rect = l.videoRect } else { rect = (layer.value(forKey: "videoRect") as? CGRect) ?? .zero }
        let whole = layer.convert(rect, to: root)
        var seen = whole.intersection(root.bounds), up = layer.superlayer
        while let u = up, u !== root { if u.masksToBounds { seen = seen.intersection(u.convert(u.bounds, to: root)) }; up = u.superlayer }
        return (whole, seen)
    }
    static func text(_ r: CGRect) -> String { String(format: "%.2f,%.2f %.2fx%.2f", r.minX, r.minY, r.width, r.height) }

    /// The light of a picture's rows and columns, 0…255 of the video range, whatever its planes.
    static func luma(_ source: CVPixelBuffer) -> (w: Int, h: Int, at: [UInt8]) {
        // The system's own player hands out compressed buffers ('&8v0'), which only the system can read.
        var b = source
        if fourCC(source).hasPrefix("&") {
            var session: VTPixelTransferSession?, plain: CVPixelBuffer?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            CVPixelBufferCreate(nil, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &plain)
            guard let session, let plain, VTPixelTransferSessionTransferImage(session, from: source, to: plain) == noErr else { return (0, 0, []) }
            b = plain
        }
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        var out = [UInt8](repeating: 0, count: w * h)
        let planar = CVPixelBufferIsPlanar(b), base = planar ? CVPixelBufferGetBaseAddressOfPlane(b, 0)! : CVPixelBufferGetBaseAddress(b)!
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(b, 0) : CVPixelBufferGetBytesPerRow(b), code = fourCC(b)
        let step: Int, offset: Int
        switch code {
        case "2vuy": (step, offset) = (2, 1)
        case "yuvs", "yuvf": (step, offset) = (2, 0)
        case "BGRA": (step, offset) = (4, 1)
        default: (step, offset) = code.hasPrefix("x") || code.hasPrefix("sv") ? (2, 1) : (1, 0)
        }
        for y in 0..<h { for x in 0..<w { out[y * w + x] = base.load(fromByteOffset: y * stride + x * step + offset, as: UInt8.self) } }
        return (w, h, out)
    }
    /// The share (percent) of points brighter or darker than both the row above and the one below: teeth of two woven moments.
    static func comb(_ l: (w: Int, h: Int, at: [UInt8])) -> Double {
        var teeth = 0
        for y in 1..<(l.h - 1) { for x in 0..<l.w {
            let a = Int(l.at[(y - 1) * l.w + x]), m = Int(l.at[y * l.w + x]), b = Int(l.at[(y + 1) * l.w + x])
            if (m - a > 12 && m - b > 12) || (a - m > 12 && b - m > 12) { teeth += 1 }
        } }
        return 100 * Double(teeth) / Double(l.w * (l.h - 2))
    }
}
