import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore

/// What the screen showing a video can do with HDR, and what it is doing right now.
struct DisplayHDR: Equatable {
    var name = ""
    /// The most the display can exceed SDR white by (1.0 = SDR only, or HDR turned off for it in System Settings).
    var potentialHeadroom = 1.0
    /// What it is delivering at this moment; rises above 1.0 only while HDR content is on screen.
    var currentHeadroom = 1.0

    var isHDRCapable: Bool { potentialHeadroom > 1.01 }
    var isShowingHDR: Bool { currentHeadroom > 1.01 }
}

/// Extended Dynamic Range plumbing shared by both engines.
///
/// The rule: an HDR file always plays at the display's full HDR range, and an SDR file stays SDR.
/// Both follow from one request. AVPlayerLayer and AVSampleBufferDisplayLayer start out asking for
/// the full range (`preferredDynamicRange == .high`), and whatever is set on them is copied to the
/// inner layer that draws the picture; `.automatic` lets the system hold highlights back and
/// `.standard` tone-maps HDR to SDR, so Reel never sets either. The request does nothing to SDR
/// video: the display raises its range only for frames that carry HDR (PQ or HLG) tagging. It
/// also does not depend on Reel recognizing a file as HDR, so a missed detection cannot dim one.
@MainActor
enum EDR {
    static func requestFullRange(on layer: CALayer) {
        layer.preferredDynamicRange = .high
    }

    static func requestsFullRange(_ layer: CALayer) -> Bool {
        layer.preferredDynamicRange == .high
    }

    /// The screen a video layer is on. Falls back to the key window's screen while the layer is not in a window yet.
    static func display(showing layer: CALayer) -> DisplayHDR {
        // No application object exists in command-line tools and unit tests.
        let app = NSApp as NSApplication?
        let window = window(containing: layer) ?? app?.keyWindow ?? app?.mainWindow
        return display(of: window?.screen ?? NSScreen.main)
    }

    /// The window a layer is drawn in: found through the view that owns any layer above it (so a layer in a child
    /// view of a window whose content view is not layer-backed still resolves), else through the content view's layer.
    static func window(containing layer: CALayer) -> NSWindow? {
        var ancestors = Set<ObjectIdentifier>()
        var current: CALayer? = layer
        while let l = current {
            if let window = (l.delegate as? NSView)?.window { return window }
            ancestors.insert(ObjectIdentifier(l)); current = l.superlayer
        }
        return (NSApp as NSApplication?)?.windows.first { w in w.contentView?.layer.map { ancestors.contains(ObjectIdentifier($0)) } ?? false }
    }

    static func display(of screen: NSScreen?) -> DisplayHDR {
        guard let screen else { return DisplayHDR() }
        return DisplayHDR(name: screen.localizedName,
                          potentialHeadroom: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                          currentHeadroom: Double(screen.maximumExtendedDynamicRangeColorComponentValue))
    }
}


extension HDRMetadata {
    /// The color tags and HDR metadata AVFoundation attached to a track's format description.
    static func from(formatDescription description: CMFormatDescription) -> HDRMetadata {
        var metadata = HDRMetadata()
        func string(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(description, extensionKey: key) as? String }
        func data(_ key: CFString) -> Data? { CMFormatDescriptionGetExtension(description, extensionKey: key) as? Data }
        if let t = string(kCMFormatDescriptionExtension_TransferFunction) {
            metadata.transfer = Self.transferNames[t] ?? t
        }
        if let p = string(kCMFormatDescriptionExtension_ColorPrimaries) {
            metadata.primaries = Self.primariesNames[p] ?? p
        }
        if let m = string(kCMFormatDescriptionExtension_YCbCrMatrix) {
            metadata.matrix = Self.matrixNames[m] ?? m
        }
        if let mastering = data(kCMFormatDescriptionExtension_MasteringDisplayColorVolume).map(Array.init), mastering.count >= 24 {
            let maxL = mastering[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let minL = mastering[20..<24].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            if maxL > 0 { metadata.maxLuminance = Double(maxL) / 10000 }
            metadata.minLuminance = Double(minL) / 10000
        }
        if let light = data(kCMFormatDescriptionExtension_ContentLightLevelInfo).map(Array.init), light.count >= 4 {
            let cll = Int(light[0]) << 8 | Int(light[1]), fall = Int(light[2]) << 8 | Int(light[3])
            if cll > 0 { metadata.maxCLL = cll }
            if fall > 0 { metadata.maxFALL = fall }
        }
        // Dolby Vision configuration box (dvcC / dvvC / dvwC) in the sample description.
        if let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let record = ((atoms["dvcC"] ?? atoms["dvvC"] ?? atoms["dvwC"]) as? Data).map(Array.init), record.count >= 5 {
            metadata.dolbyVisionProfile = Int(record[2] >> 1)
            metadata.dolbyVisionLevel = Int((record[2] & 1) << 5 | record[3] >> 3)
            metadata.dolbyVisionCompatibility = Int(record[4] >> 4)
        }
        return metadata
    }
}

extension HDRMetadata {
    /// CoreVideo color constants → FFmpeg-style names, so both engines report the same vocabulary.
    static let transferNames: [String: String] = [
        kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String: "smpte2084",
        kCVImageBufferTransferFunction_ITU_R_2100_HLG as String: "arib-std-b67",
        kCVImageBufferTransferFunction_ITU_R_709_2 as String: "bt709",
        kCVImageBufferTransferFunction_sRGB as String: "iec61966-2-1",
        kCVImageBufferTransferFunction_ITU_R_2020 as String: "bt2020-10",
        kCVImageBufferTransferFunction_SMPTE_240M_1995 as String: "smpte240m",
    ]
    static let primariesNames: [String: String] = [
        kCVImageBufferColorPrimaries_ITU_R_2020 as String: "bt2020",
        kCVImageBufferColorPrimaries_ITU_R_709_2 as String: "bt709",
        kCVImageBufferColorPrimaries_P3_D65 as String: "smpte432",
        kCVImageBufferColorPrimaries_DCI_P3 as String: "smpte431",
        kCVImageBufferColorPrimaries_EBU_3213 as String: "bt470bg",
        kCVImageBufferColorPrimaries_SMPTE_C as String: "smpte170m",
    ]
    static let matrixNames: [String: String] = [
        kCVImageBufferYCbCrMatrix_ITU_R_2020 as String: "bt2020nc",
        kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String: "bt709",
        kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String: "bt470bg",
        kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String: "smpte240m",
    ]
}
