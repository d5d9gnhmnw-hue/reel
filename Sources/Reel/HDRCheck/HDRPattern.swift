import AVFoundation
import CoreMedia
import CoreVideo

/// The generated HDR test picture: four bands at known PQ luma codes, as a 10-bit BT.2020 / PQ pixel buffer,
/// the same kind of frame the extended engine hands to AVSampleBufferDisplayLayer.
enum HDRPattern {
    static let bandNits: [Double] = [100, 203, 1000, 4000]
    /// 10-bit limited-range PQ luma codes for `bandNits`.
    static let bandCodes: [Int] = [509, 573, 723, 855]
    static let neutralChroma = 512
    static let labels = ["100 nits", "203 nits · SDR white", "1,000 nits", "4,000 nits"]
    static let width = 1280
    static let height = 480

    /// One 10-bit value stored the way P010 does: in the top ten bits of a 16-bit word.
    static func word(_ code: Int) -> UInt16 { UInt16(code << 6) }

    static func makePixelBuffer(width: Int = HDRPattern.width, height: Int = HDRPattern.height) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                         attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
            for y in 0..<h {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w { row[x] = word(bandCodes[min(bandCodes.count - 1, x * bandCodes.count / w)]) }
            }
        }
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let w = CVPixelBufferGetWidthOfPlane(buffer, 1), h = CVPixelBufferGetHeightOfPlane(buffer, 1)
            for y in 0..<h {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<(w * 2) { row[x] = word(neutralChroma) }
            }
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        return buffer
    }

    /// Reads the 10-bit luma code at a pixel.
    static func lumaCode(in buffer: CVPixelBuffer, x: Int, y: Int) -> Int? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
        return Int(row[x] >> 6)
    }

    /// A sample buffer that shows as soon as it is enqueued.
    static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// The one plain-words conclusion shown under the picture.
enum HDRVerdict: Equatable {
    case working(headroom: Double)
    case checking
    case notRaised
    case displayIsSDR

    /// How long the display must stay at 1.0 while the pattern is up before we call it stuck.
    static let patienceSeconds = 3.0

    static func choose(isHDRCapable: Bool, currentHeadroom: Double, secondsWithoutHeadroom: Double) -> HDRVerdict {
        if !isHDRCapable { return .displayIsSDR }
        if currentHeadroom > 1.05 { return .working(headroom: currentHeadroom) }
        return secondsWithoutHeadroom >= patienceSeconds ? .notRaised : .checking
    }

    var text: String {
        switch self {
        case .working(let h):
            return "This display is showing HDR: highlights up to \(HDRStatus.times(h)) white. The two right bands should look much brighter than this text."
        case .checking:
            return "Checking whether this display raises its brightness…"
        case .notRaised:
            return "This display can do HDR but is not raising its brightness for Reel. Try: put this window on the HDR display, don't view the Mac through Screen Sharing, turn Low Power Mode off, and on a laptop panel keep the display brightness below maximum."
        case .displayIsSDR:
            return "macOS reports this display as SDR. If it is an HDR display, turn on High Dynamic Range in System Settings ▸ Displays, and make sure you are not viewing this Mac through Screen Sharing."
        }
    }

    var isGood: Bool { if case .working = self { return true } else { return false } }
}

/// Everything the plain-text report says, gathered by the caller so the text itself is a pure function.
struct HDRReportInput: Equatable {
    struct Screen: Equatable {
        var name: String
        var width: Int
        var height: Int
        var scale: Int
        var refreshRate: Int
        var potentialHeadroom: Double
        var currentHeadroom: Double
        var referenceHeadroom: Double
        var holdsPattern: Bool
    }
    struct Video: Equatable {
        var fileName: String
        var engine: String
        var hdrFormat: String
        var dynamicRange: String
        /// The Dolby Vision / HDR10+ line (`dynamic hdr:` in `--decode-test`): decode path, what the stream carries, what was passed on.
        var dynamicHDR = ""
        /// The video is no longer playing: this is the last one that was.
        var isLastPlayed = false
    }
    var appVersion = ""
    var build = ""
    var osVersion = ""
    var modelIdentifier = ""
    var screens: [Screen] = []
    var layerRequest = ""
    var eligibleForHDRPlayback = false
    var lowPowerMode = false
    var thermalState = ""
    var video: Video?
    /// What the interface's HDR highlights are doing (nil in reports from before they existed).
    var interface: InterfaceHighlights?

    struct InterfaceHighlights: Equatable {
        var setting: String
        var displayHeadroom: Double
        /// The top multiple of SDR white the interface asks for (1 = nothing above white).
        var peak: Double
        /// Why it is not asking for more than white; empty when it is.
        var offReasons: [String] = []
    }
}

enum HDRReport {
    static func text(_ input: HDRReportInput) -> String {
        func x(_ v: Double) -> String { String(format: "%.2f×", v) }
        var lines = [
            "Reel HDR report",
            "Reel: \(input.appVersion) (build \(input.build))",
            "macOS: \(input.osVersion)",
            "Mac: \(input.modelIdentifier)",
            "Screens: \(input.screens.count)",
        ]
        for (i, s) in input.screens.enumerated() {
            lines.append("  \(i + 1). \(s.name) · \(s.width)×\(s.height) @\(s.scale)x · \(s.refreshRate) Hz · headroom potential \(x(s.potentialHeadroom)), current \(x(s.currentHeadroom)), reference \(x(s.referenceHeadroom)) · \(s.potentialHeadroom > 1.01 ? "HDR capable" : "SDR only")"
                + (s.holdsPattern ? " · holds the test pattern window" : ""))
        }
        lines.append("Reel's layer asks for: \(input.layerRequest)")
        lines.append("AVPlayer.eligibleForHDRPlayback: \(input.eligibleForHDRPlayback ? "yes" : "no")")
        lines.append("Low Power Mode: \(input.lowPowerMode ? "on" : "off")")
        lines.append("Thermal state: \(input.thermalState)")
        if let i = input.interface {
            lines.append("Interface highlights: \(i.setting) · display headroom \(x(i.displayHeadroom)) · interface asks for up to \(x(i.peak)) SDR white"
                + (i.offReasons.isEmpty ? "" : " (off: \(i.offReasons.joined(separator: ", ")))"))
        }
        if let v = input.video {
            lines.append((v.isLastPlayed ? "Last played: " : "Playing: ") + v.fileName)
            lines.append("  Engine: \(v.engine)")
            lines.append("  HDR format: \(v.hdrFormat)")
            lines.append("  Dynamic range: \(v.dynamicRange)")
            if !v.dynamicHDR.isEmpty { lines.append("  Dynamic hdr: \(v.dynamicHDR)") }
        } else {
            lines.append("Playing: nothing")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
