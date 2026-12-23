import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore
import simd

/// What the renderer needs to know about one decoded frame: how its planes are laid out and what its colors mean.
struct ProjectionFrameFormat: Equatable, Sendable {
    var width = 0
    var height = 0
    /// 8, 10 (held in the top bits of 16) or 16.
    var bits = 8
    var fullRange = false
    /// One BGRA plane instead of luma and chroma planes.
    var isRGB = false
    /// 0 = BT.601, 1 = BT.709, 2 = BT.2020.
    var matrix: UInt32 = 1
    /// 0 = gamma (SDR), 1 = PQ, 2 = HLG.
    var transfer: UInt32 = 0
    /// Wide-gamut primaries (BT.2020 or P3) in the frame's tags.
    var widePrimaries = false
    /// Which P3 the tags name (nil for BT.709, BT.2020 and everything else): P3 values must not be shown as BT.2020 ones.
    var p3Primaries: String?
    var fourCC = ""

    var isHDR: Bool { transfer != 0 }

    var transferName: String { transfer == 1 ? "PQ" : (transfer == 2 ? "HLG" : "SDR") }
    var matrixName: String { matrix == 0 ? "BT.601" : (matrix == 2 ? "BT.2020" : "BT.709") }

    /// Pixel formats the planes of which the shader reads directly.
    /// ('y416', the packed 16-bit picture with transparency, is turned into two planes before it is read; see `DeepPicture`.)
    static let supported: Set<String> = ["420v", "420f", "422v", "422f", "444v", "444f", "x420", "xf20", "x422", "xf22", "x444", "xf44", "sv22", "sv44", "y416", "BGRA"]

    static func describe(_ buffer: CVPixelBuffer) -> ProjectionFrameFormat? {
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let code = String(format: "%c%c%c%c", Int(type >> 24) & 0xff, Int(type >> 16) & 0xff, Int(type >> 8) & 0xff, Int(type) & 0xff)
        guard supported.contains(code) else { return nil }
        var f = ProjectionFrameFormat()
        f.fourCC = code
        f.width = CVPixelBufferGetWidth(buffer)
        f.height = CVPixelBufferGetHeight(buffer)
        switch code {
        case "420v", "422v", "444v": f.bits = 8
        case "420f", "422f", "444f": f.bits = 8; f.fullRange = true
        case "x420", "x422", "x444": f.bits = 10
        case "xf20", "xf22", "xf44": f.bits = 10; f.fullRange = true
        case "sv22", "sv44", "y416": f.bits = 16
        default: f.isRGB = true
        }
        func attachment(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        let transferTag = attachment(kCVImageBufferTransferFunctionKey)
        switch transferTag {
        case .some(let t) where t == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String): f.transfer = 1
        case .some(let t) where t == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String): f.transfer = 2
        default: f.transfer = 0
        }
        let primaries = attachment(kCVImageBufferColorPrimariesKey)
        f.widePrimaries = primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) || primaries == (kCVImageBufferColorPrimaries_P3_D65 as String)
            || primaries == (kCVImageBufferColorPrimaries_DCI_P3 as String)
        if primaries == (kCVImageBufferColorPrimaries_P3_D65 as String) || primaries == (kCVImageBufferColorPrimaries_DCI_P3 as String) { f.p3Primaries = primaries }
        switch attachment(kCVImageBufferYCbCrMatrixKey) {
        case .some(let m) where m == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String): f.matrix = 2
        case .some(let m) where m == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String): f.matrix = 0
        case .some(let m) where m == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String): f.matrix = 1
        default:
            // Untagged: HDR is BT.2020, and standard-definition pictures are BT.601.
            f.matrix = f.isHDR ? 2 : (f.height >= 720 ? 1 : 0)
        }
        return f
    }

    /// The color space the layer is tagged with so the system reads what the shader writes (the frame's own encoding, passed through).
    var layerColorSpace: CGColorSpace {
        if let p3Primaries { return Self.p3ColorSpace(primaries: p3Primaries, transfer: transfer) }
        switch transfer {
        case 1: return CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        case 2: return CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        default:
            if widePrimaries || matrix == 2 { return CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpace(name: CGColorSpace.sRGB)! }
            return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        }
    }

    /// P3 with the frame's own curve: the named Display P3 spaces for HDR, and for SDR the space the system makes from the same tags flat
    /// playback carries (BT.709 gamma, not Display P3's sRGB curve).
    private static func p3ColorSpace(primaries: String, transfer: UInt32) -> CGColorSpace {
        let fallback = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if transfer == 1 { return CGColorSpace(name: CGColorSpace.displayP3_PQ) ?? fallback }
        if transfer == 2 { return CGColorSpace(name: CGColorSpace.displayP3_HLG) ?? fallback }
        let tags = [kCVImageBufferColorPrimariesKey: primaries as CFString, kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
                    kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2] as CFDictionary
        return CVImageBufferCreateColorSpaceFromAttachments(tags)?.takeRetainedValue() ?? fallback
    }

    /// 16-bit float holds PQ and HLG; 8-bit is enough for SDR.
    var outputPixelFormat: MTLPixelFormat { isHDR ? .rgba16Float : .bgra8Unorm }
}

/// The shader's parameter block (the same layout as `Params` in ProjectionShaders).
struct ProjectionParams {
    var rot0 = SIMD4<Float>(1, 0, 0, 0)
    var rot1 = SIMD4<Float>(0, 1, 0, 0)
    var rot2 = SIMD4<Float>(0, 0, 1, 0)
    var tanHalf = SIMD2<Float>(1, 1)
    var frameSize = SIMD2<Float>(1, 1)
    var kind: UInt32 = 0
    var layout: UInt32 = 0
    var view: UInt32 = 0
    var swapEyes: UInt32 = 0
    var transfer: UInt32 = 0
    var matrixKind: UInt32 = 1
    var bits: UInt32 = 8
    var fullRange: UInt32 = 0
    var isRGB: UInt32 = 0
    var cubeColumns: UInt32 = 3
    var cubeRows: UInt32 = 2
    var pad2: UInt32 = 0
}

/// Which face of the 3x2 sheet is which, and how each face's picture is turned.
enum CubemapSheet {
    /// Face order in the sheet, left to right, top to bottom: right, left, up, down, front, back (the layout FFmpeg's `v360` calls c3x2 "rludfb").
    /// Each face: the direction it looks along, the direction of its picture's right edge, and of its picture's top edge.
    struct Face { var normal: SIMD3<Float>; var right: SIMD3<Float>; var up: SIMD3<Float> }

    /// Indexed by direction: +x, -x, +y, -y, +z, -z (the shader's face numbers).
    static var faces: [Face] = [
        Face(normal: [1, 0, 0], right: [0, 0, -1], up: [0, 1, 0]),
        Face(normal: [-1, 0, 0], right: [0, 0, 1], up: [0, 1, 0]),
        Face(normal: [0, 1, 0], right: [1, 0, 0], up: [0, 0, 1]),
        Face(normal: [0, -1, 0], right: [1, 0, 0], up: [0, 0, -1]),
        Face(normal: [0, 0, 1], right: [1, 0, 0], up: [0, 1, 0]),
        Face(normal: [0, 0, -1], right: [-1, 0, 0], up: [0, 1, 0]),
    ]

    /// How the six faces share the frame: three across and two down (the usual), a row of six, or a column of six. Each keeps the same face order.
    enum Grid: Hashable { case c3x2, c6x1, c1x6
        var columns: Int { self == .c3x2 ? 3 : (self == .c6x1 ? 6 : 1) }
        var rows: Int { self == .c3x2 ? 2 : (self == .c6x1 ? 1 : 6) }
        /// Where each face sits (column, row): right, left, up, down, front, back.
        var cells: [(Int, Int)] {
            switch self {
            case .c3x2: [(0, 0), (1, 0), (2, 0), (0, 1), (1, 1), (2, 1)]
            case .c6x1: (0..<6).map { ($0, 0) }
            case .c1x6: (0..<6).map { (0, $0) }
            }
        }
        /// True for a frame shape one of the three layouts fits (a sheet of 3x2 squares, a row of six or a column of six).
        static func isStandard(width: Int, height: Int) -> Bool {
            guard width > 0, height > 0 else { return true }
            let aspect = Double(width) / Double(height)
            return abs(aspect - 1.5) < 0.06 || abs(aspect - 6) < 0.3 || abs(aspect - 1.0 / 6) < 0.03
        }
        /// The layout a frame's shape says it has (a cube face is square: 3:2, 6:1 or 1:6 overall).
        static func of(width: Int, height: Int) -> Grid {
            let aspect = Double(width) / Double(max(height, 1))
            if aspect >= 4 { return .c6x1 }
            if aspect <= 0.25 { return .c1x6 }
            return .c3x2
        }
    }

    /// The table the shader reads: 18 vectors (normal, right, up per face) then 6 cells.
    static func shaderTable(_ grid: Grid = .c3x2) -> [SIMD4<Float>] {
        var out: [SIMD4<Float>] = []
        for f in faces { out.append(SIMD4(f.normal, 0)); out.append(SIMD4(f.right, 0)); out.append(SIMD4(f.up, 0)) }
        for c in grid.cells { out.append(SIMD4(Float(c.0), Float(c.1), 0, 0)) }
        return out
    }
}

/// Textures made from one frame, kept alive until the GPU is done with them.
struct ProjectionTextures {
    var luma: MTLTexture
    var chroma: MTLTexture?
    /// The second view of a spatial video (MV-HEVC): the right eye's own planes.
    var secondLuma: MTLTexture?
    var secondChroma: MTLTexture?
    /// The cache's wrappers; the textures are valid while these live.
    var keepAlive: [CVMetalTexture] = []
    /// The frame was copied through the CPU because the system would not share its memory with the GPU.
    var copied = false
}

/// The projection renderer: reads a decoded frame's planes on the GPU and draws the view into a texture (a layer's drawable, or an offscreen
/// texture for snapshots and tests). One per window while a projected video is open; nothing exists while videos are flat.
final class ProjectionRenderer: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var textureCache: CVMetalTextureCache?
    private var pipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    private let lock = NSLock()
    private let faceTables: [CubemapSheet.Grid: [SIMD4<Float>]] = [.c3x2: CubemapSheet.shaderTable(.c3x2), .c6x1: CubemapSheet.shaderTable(.c6x1), .c1x6: CubemapSheet.shaderTable(.c1x6)]
    /// Frames drawn, frames whose planes had to be copied by the CPU, and the GPU time of the latest ones.
    private(set) var statistics = ProjectionRenderStatistics()

    /// Why no renderer could be made (no GPU, a shader that did not compile).
    enum Failure: Error, CustomStringConvertible {
        case noGPU, shader(String), queue
        var description: String {
            switch self {
            case .noGPU: "no GPU"
            case .shader(let m): "shader: \(m)"
            case .queue: "no command queue"
            }
        }
    }

    init(device: MTLDevice? = nil) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else { throw Failure.noGPU }
        guard let queue = device.makeCommandQueue() else { throw Failure.queue }
        self.device = device
        self.queue = queue
        do { library = try device.makeLibrary(source: ProjectionShaders.source, options: nil) } catch { throw Failure.shader("\(error)") }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        textureCache = cache
        ProjectionDiagnostics.shared.bump { $0.renderersCreated += 1 }
    }

    deinit { ProjectionDiagnostics.shared.bump { $0.renderersFreed += 1 } }

    private func pipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        lock.lock(); defer { lock.unlock() }
        if let existing = pipelines[format] { return existing }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "projVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "projFragment")
        descriptor.colorAttachments[0].pixelFormat = format
        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        pipelines[format] = state
        return state
    }

    // MARK: Textures

    func textures(for buffer: CVPixelBuffer, format: ProjectionFrameFormat) -> ProjectionTextures? {
        let buffer = DeepPicture.readable(buffer)
        if let cache = textureCache, let shared = sharedTextures(buffer, format: format, cache: cache) { return shared }
        return copiedTextures(buffer, format: format)
    }

    /// The planes of both views of a spatial video; the second view must have the first one's size and pixel format.
    func textures(for buffer: CVPixelBuffer, second: CVPixelBuffer?, format: ProjectionFrameFormat) -> ProjectionTextures? {
        guard var first = textures(for: buffer, format: format) else { return nil }
        guard let second else { return first }
        guard let other = ProjectionFrameFormat.describe(second), other.width == format.width, other.height == format.height, other.fourCC == format.fourCC,
              let right = textures(for: second, format: other) else { return first }
        first.secondLuma = right.luma
        first.secondChroma = right.chroma
        first.keepAlive += right.keepAlive
        first.copied = first.copied || right.copied
        return first
    }

    private func sharedTextures(_ buffer: CVPixelBuffer, format: ProjectionFrameFormat, cache: CVMetalTextureCache) -> ProjectionTextures? {
        func make(plane: Int, _ pixelFormat: MTLPixelFormat, _ width: Int, _ height: Int) -> CVMetalTexture? {
            var out: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, pixelFormat, width, height, plane, &out)
            return status == kCVReturnSuccess ? out : nil
        }
        if format.isRGB {
            guard let t = make(plane: 0, .bgra8Unorm, format.width, format.height), let tex = CVMetalTextureGetTexture(t) else { return nil }
            return ProjectionTextures(luma: tex, chroma: nil, keepAlive: [t])
        }
        let wide = format.bits > 8
        let lumaFormat: MTLPixelFormat = wide ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = wide ? .rg16Unorm : .rg8Unorm
        guard let y = make(plane: 0, lumaFormat, CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0)),
              let c = make(plane: 1, chromaFormat, CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1)),
              let yTex = CVMetalTextureGetTexture(y), let cTex = CVMetalTextureGetTexture(c) else { return nil }
        return ProjectionTextures(luma: yTex, chroma: cTex, keepAlive: [y, c])
    }

    /// The slow path: the CPU copies the planes into textures of its own. Counted in the statistics, so it can never go unnoticed.
    private func copiedTextures(_ buffer: CVPixelBuffer, format: ProjectionFrameFormat) -> ProjectionTextures? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        func texture(plane: Int, _ pixelFormat: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
            d.usage = .shaderRead
            guard let t = device.makeTexture(descriptor: d) else { return nil }
            let base = format.isRGB ? CVPixelBufferGetBaseAddress(buffer) : CVPixelBufferGetBaseAddressOfPlane(buffer, plane)
            let stride = format.isRGB ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            guard let base else { return nil }
            t.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: stride)
            return t
        }
        if format.isRGB {
            guard let t = texture(plane: 0, .bgra8Unorm, format.width, format.height) else { return nil }
            return ProjectionTextures(luma: t, chroma: nil, copied: true)
        }
        let wide = format.bits > 8
        guard let y = texture(plane: 0, wide ? .r16Unorm : .r8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0)),
              let c = texture(plane: 1, wide ? .rg16Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1)) else { return nil }
        return ProjectionTextures(luma: y, chroma: c, copied: true)
    }

    // MARK: Drawing

    static func parameters(format: ProjectionFrameFormat, setup: ProjectionSetup, look: ProjectionLook, outputWidth: Int, outputHeight: Int) -> ProjectionParams {
        var p = ProjectionParams()
        let r = look.rotation
        p.rot0 = SIMD4(r[0], r[1], r[2], 0)
        p.rot1 = SIMD4(r[3], r[4], r[5], 0)
        p.rot2 = SIMD4(r[6], r[7], r[8], 0)
        var aspect = Double(outputWidth) / Double(max(outputHeight, 1))
        if setup.layout != .mono, setup.view == .sideBySide { aspect /= 2 }
        if setup.layout != .mono, setup.view == .topBottom { aspect *= 2 }
        let t = tan(look.fov / 2)
        p.tanHalf = SIMD2(Float(t * aspect), Float(t))
        p.frameSize = SIMD2(Float(format.width), Float(format.height))
        p.kind = setup.kind.shaderCode
        p.layout = setup.layout.shaderCode
        p.view = setup.view.shaderCode
        p.swapEyes = setup.swapEyes ? 1 : 0
        p.transfer = format.transfer
        p.matrixKind = format.matrix
        p.bits = UInt32(format.bits)
        p.fullRange = format.fullRange ? 1 : 0
        p.isRGB = format.isRGB ? 1 : 0
        if setup.kind == .cubemap {
            let grid = CubemapSheet.Grid.of(width: format.width, height: format.height)
            p.cubeColumns = UInt32(grid.columns)
            p.cubeRows = UInt32(grid.rows)
        }
        return p
    }

    /// Draws the view of `textures` into `target`. `completion` gets the GPU time in milliseconds (nil when the GPU did not say).
    @discardableResult
    func draw(textures: ProjectionTextures, format: ProjectionFrameFormat, setup: ProjectionSetup, look: ProjectionLook,
              into target: MTLTexture, present drawable: CAMetalDrawable? = nil, completion: (@Sendable (Double?) -> Void)? = nil) -> MTLCommandBuffer? {
        guard let state = pipeline(for: target.pixelFormat), let buffer = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var params = Self.parameters(format: format, setup: setup, look: look, outputWidth: target.width, outputHeight: target.height)
        encoder.setRenderPipelineState(state)
        encoder.setFragmentBytes(&params, length: MemoryLayout<ProjectionParams>.stride, index: 0)
        let grid = setup.kind == .cubemap ? CubemapSheet.Grid.of(width: format.width, height: format.height) : .c3x2
        faceTables[grid, default: []].withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        encoder.setFragmentTexture(textures.luma, index: 0)
        encoder.setFragmentTexture(textures.chroma ?? textures.luma, index: 1)
        encoder.setFragmentTexture(textures.secondLuma ?? textures.luma, index: 2)
        encoder.setFragmentTexture(textures.secondChroma ?? textures.secondLuma ?? textures.chroma ?? textures.luma, index: 3)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        if let drawable { buffer.present(drawable) }
        let keep = textures.keepAlive
        let copied = textures.copied
        buffer.addCompletedHandler { [weak self] cb in
            _ = keep
            var ms: Double?
            if cb.gpuEndTime > cb.gpuStartTime, cb.gpuStartTime > 0 { ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000 }
            self?.record(milliseconds: ms, copied: copied)
            completion?(ms)
        }
        buffer.commit()
        return buffer
    }

    private func record(milliseconds: Double?, copied: Bool) {
        lock.lock(); defer { lock.unlock() }
        statistics.frames += 1
        if copied { statistics.copiedFrames += 1 }
        if let milliseconds { statistics.note(milliseconds) }
    }

    func resetStatistics() { lock.lock(); statistics = ProjectionRenderStatistics(); lock.unlock() }
    var statisticsSnapshot: ProjectionRenderStatistics { lock.lock(); defer { lock.unlock() }; return statistics }

    // MARK: Offscreen

    struct Image {
        var width: Int
        var height: Int
        /// BGRA8 for SDR, or 16-bit float RGBA (8 bytes a pixel) when `isHDR`.
        var bytes: [UInt8]
        var isHDR: Bool
        var gpuMilliseconds: Double?

        /// A picture to save: BGRA8 as is; half floats as 16-bit integers (the video's color space says what they mean).
        func cgImage(colorSpace: CGColorSpace) -> CGImage? {
            if !isHDR {
                guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
                return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: colorSpace,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
            var out = [UInt16](repeating: 0, count: width * height * 4)
            for i in 0..<(width * height * 4) {
                let half = Float16(bitPattern: UInt16(bytes[i * 2]) | UInt16(bytes[i * 2 + 1]) << 8)
                out[i] = UInt16(max(0, min(65535, (Float(half) * 65535).rounded())))
            }
            guard let provider = CGDataProvider(data: out.withUnsafeBytes { Data($0) } as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: colorSpace,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }

        func pixel(x: Int, y: Int) -> (r: Double, g: Double, b: Double) {
            let i = (y * width + x) * (isHDR ? 8 : 4)
            if isHDR {
                func half(_ o: Int) -> Double { Double(Float16(bitPattern: UInt16(bytes[i + o]) | UInt16(bytes[i + o + 1]) << 8)) }
                return (half(0), half(2), half(4))
            }
            return (Double(bytes[i + 2]) / 255, Double(bytes[i + 1]) / 255, Double(bytes[i]) / 255)
        }
    }

    /// Renders one view of `buffer` into memory and waits for it. Used by snapshots, the benchmark and the tests.
    func renderImage(of buffer: CVPixelBuffer, second: CVPixelBuffer? = nil, setup: ProjectionSetup, look: ProjectionLook, width: Int, height: Int, hdr forced: Bool? = nil) -> Image? {
        guard let format = ProjectionFrameFormat.describe(buffer), let textures = textures(for: buffer, second: second, format: format) else { return nil }
        let hdr = forced ?? format.isHDR
        let pixelFormat: MTLPixelFormat = hdr ? .rgba16Float : .bgra8Unorm
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let target = device.makeTexture(descriptor: d) else { return nil }
        guard let cb = draw(textures: textures, format: format, setup: setup, look: look, into: target) else { return nil }
        cb.waitUntilCompleted()
        let bytesPerPixel = hdr ? 8 : 4
        var bytes = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        bytes.withUnsafeMutableBytes { target.getBytes($0.baseAddress!, bytesPerRow: width * bytesPerPixel, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        let ms = cb.gpuEndTime > cb.gpuStartTime ? (cb.gpuEndTime - cb.gpuStartTime) * 1000 : nil
        return Image(width: width, height: height, bytes: bytes, isHDR: hdr, gpuMilliseconds: ms)
    }
}

/// Running numbers of the renderer for the statistics row and the benchmark.
struct ProjectionRenderStatistics: Equatable, Sendable {
    var frames = 0
    var copiedFrames = 0
    /// GPU milliseconds of the newest frames (a sliding window of 120).
    private(set) var recent: [Double] = []
    private(set) var worst = 0.0

    mutating func note(_ ms: Double) {
        recent.append(ms)
        if recent.count > 120 { recent.removeFirst(recent.count - 120) }
        worst = max(worst, ms)
    }

    var averageMilliseconds: Double? { recent.isEmpty ? nil : recent.reduce(0, +) / Double(recent.count) }
}
