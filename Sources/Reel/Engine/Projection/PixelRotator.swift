import CoreVideo
import VideoToolbox

/// Turns decoded pictures upright by quarter turns (the file's display rotation). AVFoundation's video outputs hand out pictures as they are stored,
/// while the player layer turns them for display; what the projection view draws itself has to be turned here. Zero turns cost nothing.
final class PixelRotator {
    private var session: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var poolKey: (OSType, Int, Int)?
    private var turns = 0

    deinit { if let session { VTPixelRotationSessionInvalidate(session) } }

    /// `quarterTurns` counterclockwise, the sense `StreamInfo.rotation` uses. The buffer's color and HDR tags go with the turned picture; the
    /// buffer comes back unchanged when there is nothing to turn or the turn fails.
    func upright(_ source: CVPixelBuffer, quarterTurns: Int) -> CVPixelBuffer {
        let wanted = ((quarterTurns % 4) + 4) % 4
        guard wanted != 0 else { return source }
        let sideways = wanted % 2 == 1
        let width = sideways ? CVPixelBufferGetHeight(source) : CVPixelBufferGetWidth(source)
        let height = sideways ? CVPixelBufferGetWidth(source) : CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || poolKey! != (format, width, height) {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
            pool = created
            poolKey = (format, width, height)
        }
        if session == nil || turns != wanted {
            if let session { VTPixelRotationSessionInvalidate(session) }
            session = nil
            var made: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(kCFAllocatorDefault, &made) == noErr, let made else { return source }
            let rotation = [kVTRotation_0, kVTRotation_CCW90, kVTRotation_180, kVTRotation_CW90][wanted]
            VTSessionSetProperty(made, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
            session = made
            turns = wanted
        }
        var out: CVPixelBuffer?
        guard let pool, let session, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let destination = out,
              VTPixelRotationSessionRotateImage(session, source, destination) == noErr else { return source }
        CVBufferPropagateAttachments(source, destination)
        return destination
    }
}
