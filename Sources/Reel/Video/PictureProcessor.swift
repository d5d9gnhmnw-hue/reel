import CoreMedia
import CoreVideo
import Foundation
import Metal

/// The GPU stage of the picture adjustments: one compute kernel over the decoded pixel buffer (IOSurface-backed, two-plane Y'CbCr, 8 or 10 bit),
/// writing a second pixel buffer of the same format from a pool (4:2:0, 4:2:2 and 4:4:4). No CPU copies; the color tags and every HDR attachment travel with the picture.
final class PictureProcessor: @unchecked Sendable {
    /// Why a frame was passed on untouched, for the statistics ("" while everything is processed).
    struct Report: Equatable {
        var processedFrames = 0
        var skippedFrames = 0
        var lastNote = ""
        /// GPU time of the last frame, milliseconds.
        var lastGPUMilliseconds = 0.0
        var averageGPUMilliseconds = 0.0
        var format = ""
    }

    private static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float brightness, contrast, gamma, saturation;
        float hueCos, hueSin, pivot, sharpen;
        float denoise, deband, texScale, maxCode;
        float yBlack, yRange, cMid, cRange;
        uint width, height, frame, flags;
        uint subX, subY;
    };

    constant uint kColor = 1;
    constant uint kFilters = 2;
    
    inline float codeAt(texture2d<float, access::read> t, int2 p, int2 size, float scale) {
        p = clamp(p, int2(0), size - 1);
        return t.read(uint2(p)).r * scale;
    }

    inline float hash(uint2 p, uint frame) {
        uint h = p.x * 374761393u + p.y * 668265263u + frame * 2246822519u;
        h = (h ^ (h >> 13)) * 1274126177u;
        return float((h ^ (h >> 16)) & 0xFFFFu) / 65535.0;
    }

    kernel void adjust(texture2d<float, access::read> yIn [[texture(0)]],
                       texture2d<float, access::read> cIn [[texture(1)]],
                       texture2d<float, access::write> yOut [[texture(2)]],
                       texture2d<float, access::write> cOut [[texture(3)]],
                       constant Params &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int2 size = int2(p.width, p.height);
        int2 sub = int2(p.subX, p.subY);
        int2 base = int2(gid) * sub;
        if (base.x >= size.x || base.y >= size.y) { return; }
        bool color = (p.flags & kColor) != 0;
        bool filters = (p.flags & kFilters) != 0;
        float scale = p.texScale;
        float quant = 1.0 / scale;
        float step = (p.maxCode + 1.0) / 256.0;

        for (int j = 0; j < sub.y; j++) {
            for (int i = 0; i < sub.x; i++) {
                int2 q = base + int2(i, j);
                if (q.x >= size.x || q.y >= size.y) { continue; }
                float y = codeAt(yIn, q, size, scale);
                if (filters) {
                    float n[9];
                    int k = 0;
                    for (int dy = -1; dy <= 1; dy++) { for (int dx = -1; dx <= 1; dx++) { n[k++] = codeAt(yIn, q + int2(dx, dy), size, scale); } }
                    float mn = n[0], mx = n[0];
                    for (int t = 1; t < 9; t++) { mn = min(mn, n[t]); mx = max(mx, n[t]); }
                    float center = n[4];
                    float out = center;
                    if (p.denoise > 0.0) {
                        float sigma = p.yRange * (0.004 + 0.04 * p.denoise);
                        float sum = 0.0, wsum = 0.0;
                        for (int t = 0; t < 9; t++) {
                            float d = n[t] - center;
                            float w = exp(-(d * d) / (2.0 * sigma * sigma)) * ((t == 4) ? 1.0 : (t % 2 == 1 ? 0.8 : 0.6));
                            sum += w * n[t]; wsum += w;
                        }
                        out = sum / wsum;
                    }
                    if (p.deband > 0.0) {
                        float thr = (0.8 + 3.2 * p.deband) * step;
                        float r = 3.0 + 5.0 * p.deband;
                        int2 o = int2(r);
                        float a0 = codeAt(yIn, q + int2(o.x, 0), size, scale), a1 = codeAt(yIn, q - int2(o.x, 0), size, scale);
                        float a2 = codeAt(yIn, q + int2(0, o.y), size, scale), a3 = codeAt(yIn, q - int2(0, o.y), size, scale);
                        float dmax = max(max(abs(a0 - center), abs(a1 - center)), max(abs(a2 - center), abs(a3 - center)));
                        if (dmax < thr * 2.0 && (mx - mn) < thr) {
                            float avg = (a0 + a1 + a2 + a3 + center * 2.0) / 6.0;
                            out = avg + (hash(uint2(q), p.frame) - 0.5) * (step > 1.0 ? step * 0.5 : 1.0);
                        }
                    }
                    if (p.sharpen > 0.0) {
                        float blur = (n[0] + 2.0 * n[1] + n[2] + 2.0 * n[3] + 4.0 * n[4] + 2.0 * n[5] + n[6] + 2.0 * n[7] + n[8]) / 16.0;
                        float s = out + (center - blur) * (2.0 * p.sharpen);
                        float margin = 0.03 * p.yRange;
                        out = clamp(s, mn - margin, mx + margin);
                    }
                    y = out;
                }
                if (color) {
                    float v = clamp((y - p.yBlack) / p.yRange, 0.0, 1.0);
                    if (p.gamma != 1.0) { v = pow(v, 1.0 / p.gamma); }
                    if (p.contrast != 1.0) { v = (v - p.pivot) * p.contrast + p.pivot; }
                    if (p.brightness != 0.0) { v += p.brightness * 0.3; }
                    v = clamp(v, 0.0, 1.0);
                    y = p.yBlack + v * p.yRange;
                }
                y = clamp(round(y), 0.0, p.maxCode);
                yOut.write(float4(y * quant, 0.0, 0.0, 1.0), uint2(q));
            }
        }

        int2 cs = int2(cIn.get_width(), cIn.get_height());
        int2 c0 = int2(gid);
        if (c0.x >= cs.x || c0.y >= cs.y) { return; }
        float2 uv = cIn.read(uint2(c0)).rg * scale;
        if (filters && p.denoise > 0.0) {
            float2 sum = uv * 4.0; float w = 4.0;
            for (int dy = -1; dy <= 1; dy++) { for (int dx = -1; dx <= 1; dx++) {
                if (dx == 0 && dy == 0) { continue; }
                sum += cIn.read(uint2(clamp(c0 + int2(dx, dy), int2(0), cs - 1))).rg * scale; w += 1.0;
            } }
            uv = mix(uv, sum / w, 0.7 * p.denoise);
        }
        if (color && (p.saturation != 1.0 || p.hueSin != 0.0)) {
            float u = (uv.x - p.cMid) / p.cRange, v = (uv.y - p.cMid) / p.cRange;
            float u2 = clamp((u * p.hueCos - v * p.hueSin) * p.saturation, -0.5, 0.5);
            float v2 = clamp((u * p.hueSin + v * p.hueCos) * p.saturation, -0.5, 0.5);
            uv = float2(p.cMid + u2 * p.cRange, p.cMid + v2 * p.cRange);
        }
        uv = clamp(round(uv), 0.0, p.maxCode);
        cOut.write(float4(uv * quant, 0.0, 1.0), uint2(c0));
    }
    """#

    private struct Params {
        var brightness: Float, contrast: Float, gamma: Float, saturation: Float
        var hueCos: Float, hueSin: Float, pivot: Float, sharpen: Float
        var denoise: Float, deband: Float, texScale: Float, maxCode: Float
        var yBlack: Float, yRange: Float, cMid: Float, cRange: Float
        var width: UInt32, height: UInt32, frame: UInt32, flags: UInt32
        var subX: UInt32, subY: UInt32
    }

    private struct Shared {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLComputePipelineState
    }

    private static let shared: Shared? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: source, options: nil)
            guard let function = library.makeFunction(name: "adjust") else { return nil }
            return Shared(device: device, queue: queue, pipeline: try device.makeComputePipelineState(function: function))
        } catch {
            return nil
        }
    }()

    /// False on a Mac with no Metal device (never on supported hardware).
    static var isAvailable: Bool { shared != nil }

    private let lock = NSLock()
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolKey: (OSType, Int, Int)?
    private var frameCounter: UInt32 = 0
    private var _report = Report()
    private var gpuSamples = 0

    init() {
        if let shared = Self.shared { CVMetalTextureCacheCreate(nil, nil, shared.device, nil, &cache) }
    }

    var report: Report { lock.lock(); defer { lock.unlock() }; return _report }

    private func note(_ text: String, skipped: Bool) {
        lock.lock()
        if skipped { _report.skippedFrames += 1 }
        _report.lastNote = text
        lock.unlock()
    }

    /// The picture with `adjustments` applied, or nil when this frame cannot be processed (the caller then shows it as it is).
    func process(_ input: CVPixelBuffer, _ adjustments: PictureAdjustments) -> CVPixelBuffer? {
        guard let shared = Self.shared, let cache else { note("no GPU available", skipped: true); return nil }
        let input = DeepPicture.readable(input)
        guard let format = PictureFormat(pixelFormat: CVPixelBufferGetPixelFormatType(input)) else {
            note("pixel format \(Self.fourCC(CVPixelBufferGetPixelFormatType(input))) is not supported", skipped: true)
            return nil
        }
        guard CVPixelBufferGetPlaneCount(input) == 2, CVPixelBufferGetIOSurface(input) != nil else {
            note("the frame is not in GPU memory", skipped: true)
            return nil
        }
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        guard let output = makeOutput(like: input, width: width, height: height) else { note("no output buffer", skipped: true); return nil }
        let transfer = PictureTransfer(attachment: CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, nil))

        func texture(_ buffer: CVPixelBuffer, plane: Int, write: Bool) -> (MTLTexture, CVMetalTexture)? {
            let eight = format.bitDepth == 8
            let pf: MTLPixelFormat = plane == 0 ? (eight ? .r8Unorm : .r16Unorm) : (eight ? .rg8Unorm : .rg16Unorm)
            let attributes: CFDictionary? = write ? [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderWrite]).rawValue] as CFDictionary : nil
            var cv: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, attributes, pf, CVPixelBufferGetWidthOfPlane(buffer, plane),
                                                                   CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &cv)
            guard status == kCVReturnSuccess, let cv, let t = CVMetalTextureGetTexture(cv) else { return nil }
            return (t, cv)
        }
        guard let yIn = texture(input, plane: 0, write: false), let cIn = texture(input, plane: 1, write: false),
              let yOut = texture(output, plane: 0, write: true), let cOut = texture(output, plane: 1, write: true),
              let commands = shared.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            note("could not wrap the frame for the GPU", skipped: true)
            return nil
        }
        lock.lock(); frameCounter &+= 1; let counter = frameCounter; lock.unlock()
        var flags: UInt32 = 0
        if adjustments.hasColor { flags |= 1 }
        if adjustments.hasFilters { flags |= 2 }
        let theta = adjustments.hue * .pi / 180
        var params = Params(brightness: Float(adjustments.brightness), contrast: Float(adjustments.contrast), gamma: Float(adjustments.gamma),
                            saturation: Float(adjustments.saturation), hueCos: Float(cos(theta)), hueSin: Float(sin(theta)), pivot: Float(transfer.pivot),
                            sharpen: Float(adjustments.sharpen), denoise: Float(adjustments.denoise), deband: Float(adjustments.deband),
                            texScale: Float(format.textureScale), maxCode: Float(format.maxCode), yBlack: Float(format.lumaBlack), yRange: Float(format.lumaRange),
                            cMid: Float(format.chromaMid), cRange: Float(format.chromaRange), width: UInt32(width), height: UInt32(height), frame: counter, flags: flags,
                            subX: UInt32(format.chromaStepX), subY: UInt32(format.chromaStepY))
        encoder.setComputePipelineState(shared.pipeline)
        encoder.setTexture(yIn.0, index: 0); encoder.setTexture(cIn.0, index: 1)
        encoder.setTexture(yOut.0, index: 2); encoder.setTexture(cOut.0, index: 3)
        encoder.setBytes(&params, length: MemoryLayout<Params>.size, index: 0)
        let w = shared.pipeline.threadExecutionWidth, h = max(1, shared.pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: (width + format.chromaStepX - 1) / format.chromaStepX, height: (height + format.chromaStepY - 1) / format.chromaStepY, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((yIn.1, cIn.1, yOut.1, cOut.1)) {}
        CVMetalTextureCacheFlush(cache, 0)
        guard commands.status == .completed else { note("the GPU did not finish a frame", skipped: true); return nil }
        let gpu = max(0, (commands.gpuEndTime - commands.gpuStartTime) * 1000)
        lock.lock()
        _report.processedFrames += 1
        gpuSamples += 1
        _report.lastGPUMilliseconds = gpu
        _report.averageGPUMilliseconds += (gpu - _report.averageGPUMilliseconds) / Double(min(gpuSamples, 120))
        _report.format = format.label
        _report.lastNote = ""
        lock.unlock()
        copyAttachments(from: input, to: output)
        return output
    }

    /// The same for a sample buffer: a new one around the processed picture with the old one's timing and sample attachments. The old sample
    /// itself is returned when the picture cannot be processed.
    func process(_ sample: CMSampleBuffer, _ adjustments: PictureAdjustments) -> CMSampleBuffer {
        guard let image = CMSampleBufferGetImageBuffer(sample), let processed = process(image, adjustments) else { return sample }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else { return sample }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: processed, formatDescriptionOut: &description) == noErr, let description else { return sample }
        var made: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: processed, formatDescription: description, sampleTiming: &timing, sampleBufferOut: &made) == noErr, let made else { return sample }
        if let source = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = source.first, let target = CMSampleBufferGetSampleAttachmentsArray(made, createIfNecessary: true) as? [NSMutableDictionary], let dict = target.first {
            for (key, value) in first { dict[key] = value }
        }
        return made
    }

    private func makeOutput(like input: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(input)
        lock.lock(); defer { lock.unlock() }
        if pool == nil || poolKey?.0 != format || poolKey?.1 != width || poolKey?.2 != height {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary, attributes as CFDictionary, &made)
            pool = made
            poolKey = (format, width, height)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        let aux: CFDictionary = [kCVPixelBufferPoolAllocationThresholdKey as String: 12] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    /// Every attachment of the decoded frame (color tags, mastering display, light levels, whatever the decoder or the stream added) goes on the new buffer.
    private func copyAttachments(from input: CVPixelBuffer, to output: CVPixelBuffer) {
        for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
            guard let all = CVBufferCopyAttachments(input, mode) as? [String: Any] else { continue }
            for (key, value) in all { CVBufferSetAttachment(output, key as CFString, value as CFTypeRef, mode) }
        }
    }

    static func fourCC(_ code: OSType) -> String {
        let bytes = [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255), UInt8((code >> 8) & 255), UInt8(code & 255)]
        let text = String(bytes: bytes, encoding: .ascii) ?? ""
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " } ? text : String(code)
    }
}
