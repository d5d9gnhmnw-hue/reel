import CoreVideo
import Foundation
import VideoToolbox

/// The media engine hands out ProRes 4444 with transparency as one packed 16-bit plane ('y416'). The display layer takes it, but Core Image reads
/// it as empty and the other picture stages work on two planes. This turns it into the two-plane 16-bit 4:4:4 picture (same tags) for those stages,
/// with every color code as it is stored. The alpha is left out: these pictures carry no alpha mode, so the display layer takes their colors as already
/// multiplied by the alpha and draws them over Reel's black as they are stored. Multiplying here would darken half-transparent parts a second time.
/// `forCoreImage` also serves the other 16-bit two-plane pictures.
final class DeepPicture: @unchecked Sendable {
    static let shared = DeepPicture()
    private let lock = NSLock()
    private let idleSeconds: Double
    private var session: VTPixelTransferSession?
    private var pools: [String: CVPixelBufferPool] = [:]
    private var lastUse: UInt64 = 0
    private var releaseScheduled = false

    /// The buffers and the transfer session are let go after `idleSeconds` without a picture (an 8K picture's pool holds hundreds of megabytes).
    init(idleSeconds: Double = 2) { self.idleSeconds = idleSeconds }

    var holdsBuffers: Bool { lock.lock(); defer { lock.unlock() }; return !pools.isEmpty || session != nil }

    /// For the Metal stages: 'y416' as two 16-bit planes. Every other picture is handed back as it is.
    static func readable(_ buffer: CVPixelBuffer) -> CVPixelBuffer {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_4444AYpCbCr16 else { return buffer }
        return shared.twoPlanes(buffer) ?? buffer
    }

    /// For Core Image, which reads the 16-bit two-plane formats with black and the color center a little high (as if they were 16/255 and 128/255 of
    /// 65535), and 'y416' not at all: the 10-bit picture of the same layout, which it reads exactly. Its results are 10 bits or fewer anyway.
    static func forCoreImage(_ buffer: CVPixelBuffer) -> CVPixelBuffer {
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange:
            return shared.copy(buffer, as: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange) ?? buffer
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            return shared.copy(buffer, as: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange) ?? buffer
        case kCVPixelFormatType_4444AYpCbCr16:
            guard let two = shared.twoPlanes(buffer) else { return buffer }
            return shared.copy(two, as: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange) ?? two
        default:
            return buffer
        }
    }

    func twoPlanes(_ source: CVPixelBuffer) -> CVPixelBuffer? { copy(source, as: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange) }

    private func copy(_ source: CVPixelBuffer, as format: OSType) -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        if session == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) }
        guard let session, let out = buffer(format, like: source), VTPixelTransferSessionTransferImage(session, from: source, to: out) == noErr else { return nil }
        Self.copyTags(from: source, to: out)
        return out
    }

    /// A pooled buffer of the source's size. Called with the lock held.
    private func buffer(_ format: OSType, like source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let key = "\(format) \(width)x\(height)"
        if pools[key] == nil {
            // A new size replaces the old one of this format.
            for old in pools.keys where old.hasPrefix("\(format) ") { pools[old] = nil }
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            pools[key] = pool
        }
        lastUse = DispatchTime.now().uptimeNanoseconds
        if !releaseScheduled { scheduleRelease(after: idleSeconds) }
        var out: CVPixelBuffer?
        guard let pool = pools[key], CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    /// One pending check at a time, and none once everything is let go: an idle app is not woken again. Called with the lock held.
    private func scheduleRelease(after seconds: Double) {
        releaseScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            lock.lock(); defer { lock.unlock() }
            let idle = Double(DispatchTime.now().uptimeNanoseconds &- lastUse) / 1e9
            if idle < idleSeconds { scheduleRelease(after: idleSeconds - idle); return }
            releaseScheduled = false
            pools = [:]
            if let session { VTPixelTransferSessionInvalidate(session) }
            session = nil
        }
    }

    private static func copyTags(from source: CVPixelBuffer, to out: CVPixelBuffer) {
        // A transfer writes tags of its own; the source's are the truth (the pool may also have kept an earlier picture's).
        CVBufferRemoveAllAttachments(out)
        for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
            guard let all = CVBufferCopyAttachments(source, mode) as? [String: Any] else { continue }
            for (key, value) in all { CVBufferSetAttachment(out, key as CFString, value as CFTypeRef, mode) }
        }
    }
}
