import AVFoundation
import CoreVideo
import Foundation

extension HybridEngine {
    /// What the display layer is showing, as the system describes it: pixel format and attachments of the buffer it holds.
    /// The system answers only while the clock is stopped, and not for protected content.
    var displayedPictureReport: String {
        guard let buffer = displayLayer.sampleBufferRenderer.displayedPixelBuffer() else {
            return "no picture available (playing, nothing shown yet, or protected)"
        }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let code = String(bytes: [UInt8(format >> 24 & 0xff), UInt8(format >> 16 & 0xff), UInt8(format >> 8 & 0xff), UInt8(format & 0xff)], encoding: .ascii) ?? "\(format)"
        var parts = ["\(CVPixelBufferGetWidth(buffer))×\(CVPixelBufferGetHeight(buffer)) '\(code)'"]
        parts.append("attachments: " + VideoDecoder.attachmentKeys(of: buffer))
        if CVBufferCopyAttachment(buffer, DynamicHDRPayload.dolbyVisionRPUKey, nil) != nil { parts.append("Dolby Vision RPU: present (system is processing Dolby Vision)") }
        if let data = CVBufferCopyAttachment(buffer, DynamicHDRPayload.hdr10PlusKey, nil) as? Data {
            let summary = HDR10PlusSEI.summary(data).map { " (targets \($0.targetedDisplayNits) nits)" } ?? ""
            parts.append("HDR10+: present, \(data.count) bytes\(summary)")
        }
        return parts.joined(separator: " · ")
    }
}
