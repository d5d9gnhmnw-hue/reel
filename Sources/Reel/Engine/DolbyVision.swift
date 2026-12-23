import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation

/// The Dolby Vision configuration record (the `dvcC` / `dvvC` box of an MP4 sample entry, Matroska's
/// BlockAdditionMapping with the same payload, FFmpeg's AV_PKT_DATA_DOVI_CONF).
///
/// Layout, 24 bytes (ETSI TS 103 572 / Dolby "Dolby Vision Streams Within the ISO Base Media File Format"):
/// major, minor, profile (7 bits) + level high bit, level low 5 bits + rpu/el/bl flags,
/// bl_signal_compatibility_id (4 bits) + md_compression (2 bits), then reserved zeros.
struct DolbyVisionConfig: Equatable, Sendable {
    var versionMajor = 1
    var versionMinor = 0
    var profile: Int
    var level: Int
    var rpuPresent: Bool
    var elPresent: Bool
    var blPresent: Bool
    /// 0 = no HDR-compatible base layer (profile 5), 1 = HDR10, 2 = SDR, 4 = HLG, 6 = HDR10 for profile 7.
    var compatibilityID: Int
    var metadataCompression = 0

    init(profile: Int, level: Int, rpuPresent: Bool = true, elPresent: Bool = false, blPresent: Bool = true,
         compatibilityID: Int, metadataCompression: Int = 0) {
        self.profile = profile
        self.level = level
        self.rpuPresent = rpuPresent
        self.elPresent = elPresent
        self.blPresent = blPresent
        self.compatibilityID = compatibilityID
        self.metadataCompression = metadataCompression
    }

    /// Parses the payload of a `dvcC` / `dvvC` / `dvwC` box (without the box header). Needs the first five bytes.
    init?(record bytes: [UInt8]) {
        guard bytes.count >= 5 else { return nil }
        versionMajor = Int(bytes[0])
        versionMinor = Int(bytes[1])
        profile = Int(bytes[2] >> 1)
        level = Int(bytes[2] & 1) << 5 | Int(bytes[3] >> 3)
        rpuPresent = bytes[3] & 0b100 != 0
        elPresent = bytes[3] & 0b010 != 0
        blPresent = bytes[3] & 0b001 != 0
        compatibilityID = Int(bytes[4] >> 4)
        metadataCompression = Int(bytes[4] >> 2 & 0b11)
    }

    init(_ r: AVDOVIDecoderConfigurationRecord) {
        versionMajor = Int(r.dv_version_major)
        versionMinor = Int(r.dv_version_minor)
        profile = Int(r.dv_profile)
        level = Int(r.dv_level)
        rpuPresent = r.rpu_present_flag != 0
        elPresent = r.el_present_flag != 0
        blPresent = r.bl_present_flag != 0
        compatibilityID = Int(r.dv_bl_signal_compatibility_id)
        metadataCompression = Int(r.dv_md_compression)
    }

    /// The stream's configuration record, when its codec parameters carry one.
    static func from(parameters par: UnsafeMutablePointer<AVCodecParameters>) -> DolbyVisionConfig? {
        let p = par.pointee
        guard let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF),
              sd.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return nil }
        return DolbyVisionConfig(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVDOVIDecoderConfigurationRecord.self))
    }

    /// The 24-byte record, as an MP4 sample entry carries it.
    var record: [UInt8] {
        var out = [UInt8](repeating: 0, count: 24)
        out[0] = UInt8(truncatingIfNeeded: versionMajor)
        out[1] = UInt8(truncatingIfNeeded: versionMinor)
        out[2] = UInt8(truncatingIfNeeded: profile << 1 | (level >> 5) & 1)
        out[3] = UInt8(truncatingIfNeeded: (level & 0x1f) << 3 | (rpuPresent ? 0b100 : 0) | (elPresent ? 0b010 : 0) | (blPresent ? 1 : 0))
        out[4] = UInt8(truncatingIfNeeded: compatibilityID << 4 | (metadataCompression & 0b11) << 2)
        return out
    }

    /// Profiles up to 7 are signaled in `dvcC`, 8 and above in `dvvC`.
    var atomKey: String { profile <= 7 ? "dvcC" : "dvvC" }

    /// "8.1" / "5" / "8.4": profile, and for profiles with a compatible base layer the compatibility id.
    var profileLabel: String { profile == 5 || compatibilityID == 0 ? "\(profile)" : "\(profile).\(compatibilityID)" }

    var compatibilityLabel: String {
        switch compatibilityID {
        case 0: "no compatible base layer"
        case 1: "HDR10-compatible"
        case 2: "SDR-compatible"
        case 4: "HLG-compatible"
        case 6: "HDR10-compatible (Blu-ray)"
        default: "compatibility \(compatibilityID)"
        }
    }

    /// "profile 8.1 · level 6 · HDR10-compatible".
    var summary: String { "profile \(profileLabel) · level \(level) · \(compatibilityLabel)" }

    /// Single-layer profiles that Apple's Dolby Vision decoder takes: 5 (IPT-PQ-C2, no HDR base) and 8.x (HDR10, SDR or HLG base).
    /// Profile 7 carries an enhancement layer FFmpeg does not decode and the system does not take from Matroska.
    var systemCanDecode: Bool { (profile == 5 || profile == 8) && rpuPresent && !elPresent && blPresent }

    /// The color tags the base layer is signaled with, for the compatibility ids that define one.
    var baseLayerTags: (primaries: String, transfer: String, matrix: String)? {
        switch compatibilityID {
        case 1: ("bt2020", "smpte2084", "bt2020nc")
        case 4: ("bt2020", "arib-std-b67", "bt2020nc")
        case 2: ("bt709", "bt709", "bt709")
        default: nil
        }
    }
}

/// Which way the picture reaches the display layer.
enum VideoPath: Equatable, Sendable {
    case notStarted
    /// Compressed HEVC with a Dolby Vision configuration goes to the display layer; the system decodes and applies Dolby Vision.
    case systemDolbyVision
    /// libavcodec parses, VideoToolbox decodes, decoded pixel buffers go to the display layer.
    case videoToolboxViaFFmpeg
    case software

    var label: String {
        switch self {
        case .notStarted: "starting"
        case .systemDolbyVision: "system Dolby Vision decode"
        case .videoToolboxViaFFmpeg: "VideoToolbox via FFmpeg"
        case .software: "software"
        }
    }
}

/// What a stream says about Dolby Vision and HDR10+ and what Reel did with it. Filled by the video decoder while
/// frames flow; read for statistics, `--probe`, `--decode-test` and the HDR report.
struct DynamicHDRReport: Equatable, Sendable {
    var path: VideoPath = .notStarted
    /// Why the system Dolby Vision decode is not in use, or what happened to it (fallback reason, profile 5 warning).
    var pathNote: String?
    /// The system Dolby Vision decoder was tried and refused the stream; libavcodec shows it instead.
    var fellBack = false
    var dolbyVision: DolbyVisionConfig?
    /// Frames or samples looked at.
    var framesSeen = 0
    /// Frames that carry HDR10+ (ST 2094-40) dynamic metadata, and how many Reel put on the pixel buffer it showed.
    var hdr10PlusSeen = 0
    var hdr10PlusAttached = 0
    /// Frames that carry a Dolby Vision RPU, and how many Reel handed on as a pixel buffer attachment.
    var rpuSeen = 0
    var rpuAttached = 0
    /// Frames with an ambient viewing environment SEI, and how many were attached.
    var ambientSeen = 0
    var ambientAttached = 0
    /// Compressed samples handed to the system decoder (system path only).
    var systemSamples = 0
    /// Decode failures the system reported for them.
    var systemFailures = 0

    /// The system decodes the stream itself, so metadata in the stream reaches it untouched.
    var metadataGoesToSystem: Bool { path == .systemDolbyVision }

    /// One line for `--probe`, `--decode-test` and the HDR report.
    var line: String {
        var parts = ["path=\(path.label)"]
        if let dv = dolbyVision {
            parts.append("Dolby Vision \(dv.summary) rpu=\(dv.rpuPresent ? "yes" : "no") el=\(dv.elPresent ? "yes" : "no") bl=\(dv.blPresent ? "yes" : "no")")
        } else {
            parts.append("Dolby Vision none")
        }
        parts.append("RPU frames seen \(rpuSeen)" + (metadataGoesToSystem ? " (in the stream, decoded by the system)" : " attached \(rpuAttached)"))
        parts.append("HDR10+ frames seen \(hdr10PlusSeen)" + (metadataGoesToSystem ? " (in the stream, decoded by the system)" : " attached \(hdr10PlusAttached)"))
        if ambientSeen > 0 { parts.append("ambient viewing frames seen \(ambientSeen) attached \(ambientAttached)") }
        if path == .systemDolbyVision { parts.append("samples to the system \(systemSamples) · decode failures \(systemFailures)") }
        if let pathNote { parts.append("note: \(pathNote)") }
        return parts.joined(separator: " · ")
    }

    /// Plain words for the statistics panel: "Video path" row (short: the panel hugs its longest line).
    var pathSummary: String {
        switch path {
        case .notStarted: return "Starting…"
        case .systemDolbyVision: return "System Dolby Vision decode"
        case .videoToolboxViaFFmpeg: return fellBack ? "VideoToolbox via FFmpeg (after a fallback)" : "VideoToolbox via FFmpeg"
        case .software: return fellBack ? "Software decode (after a fallback)" : "Software decode"
        }
    }

    /// Plain words for the "Dolby Vision" row; nil when the stream has none.
    var dolbyVisionSummary: String? {
        guard let dv = dolbyVision else { return nil }
        var text = "Profile \(dv.profileLabel) · level \(dv.level) · "
        switch path {
        case .systemDolbyVision:
            text += "handled by the system decoder"
        case .notStarted:
            text += "starting"
        default:
            if dv.profile == 5 {
                text += "NOT applied, colors are wrong"
            } else if dv.elPresent {
                text += "base layer only"
            } else {
                text += "base layer only (\(dv.compatibilityLabel))"
            }
            if fellBack { text += ", system decoder refused it" }
        }
        return text
    }

    /// Plain words for the "HDR10+" row; nil when no frame carried any.
    var hdr10PlusSummary: String? {
        guard hdr10PlusSeen > 0 else { return nil }
        if metadataGoesToSystem { return "In the stream, handed to the system" }
        if hdr10PlusAttached == hdr10PlusSeen { return "\(hdr10PlusSeen) frames, passed on with every picture" }
        return "\(hdr10PlusSeen) frames, passed on with \(hdr10PlusAttached)"
    }
}

/// The warning for Dolby Vision that is on screen without being processed. Nil when nothing is wrong.
enum DolbyVisionNotice {
    static func text(for report: DynamicHDRReport) -> String? {
        guard let dv = report.dolbyVision, report.path != .systemDolbyVision, report.path != .notStarted else { return nil }
        if dv.profile == 5 {
            return "Dolby Vision profile 5 is not being decoded as Dolby Vision, so its colors will look wrong (green and purple)."
        }
        return nil
    }
}

// MARK: - Choosing the system path

/// Whether a stream goes to the display layer as compressed samples, so the system decodes it and applies Dolby Vision.
enum SystemVideoPath {
    enum Decision: Equatable {
        case use(DolbyVisionConfig)
        case skip(String)
    }

    /// `REEL_SYSTEM_DV=0` turns the system path off (A/B comparison); anything else leaves it to the rules.
    static var disabledByEnvironment: Bool { ProcessInfo.processInfo.environment["REEL_SYSTEM_DV"] == "0" }

    /// The pure rules. `extradata` must be an HEVCDecoderConfigurationRecord (MP4 / Matroska style): the system reads
    /// length-prefixed samples, which is what those containers store; Annex B streams (MPEG-TS) stay on the decoding path.
    static func decide(isHEVC: Bool, config: DolbyVisionConfig?, extradata: [UInt8], hardwareDecoding: Bool,
                       disabled: Bool = disabledByEnvironment) -> Decision {
        guard isHEVC else { return .skip("not HEVC") }
        guard let config else { return .skip("no Dolby Vision configuration") }
        if disabled { return .skip("turned off (REEL_SYSTEM_DV=0)") }
        guard hardwareDecoding else { return .skip("hardware decoding is off") }
        guard config.systemCanDecode else {
            if config.elPresent { return .skip("profile \(config.profile) has an enhancement layer the system does not take from this container") }
            if !config.rpuPresent { return .skip("the configuration says no RPU is present") }
            return .skip("profile \(config.profile) is not one the system decodes")
        }
        guard HEVCStream.lengthSize(hvcC: extradata) != nil else { return .skip("stream is not in length-prefixed (hvcC) form") }
        return .use(config)
    }
}

// MARK: - HEVC bitstream scanning

/// Looks inside length-prefixed HEVC samples for the NAL units that carry dynamic HDR metadata.
enum HEVCStream {
    struct Scan: Equatable {
        /// A Dolby Vision RPU (NAL unit type 62).
        var hasRPU = false
        /// An enhancement-layer NAL unit (type 63, Dolby Vision profile 7).
        var hasEnhancementLayer = false
        /// A user-data-registered T.35 SEI that is HDR10+ (ST 2094-40).
        var hasHDR10Plus = false
        /// An ambient viewing environment SEI (payload type 148).
        var hasAmbientViewing = false
    }

    static let rpuNALType = 62
    static let enhancementNALType = 63
    static let prefixSEI = 39
    static let suffixSEI = 40

    /// NAL unit length field size from an HEVCDecoderConfigurationRecord (nil when it is not one).
    static func lengthSize(hvcC: [UInt8]) -> Int? {
        guard hvcC.count >= 23, hvcC[0] == 1 else { return nil }
        return Int(hvcC[21] & 3) + 1
    }

    static func scan(_ bytes: UnsafeBufferPointer<UInt8>, lengthSize: Int) -> Scan {
        var result = Scan()
        guard (1...4).contains(lengthSize) else { return result }
        var offset = 0
        while offset + lengthSize <= bytes.count {
            var length = 0
            for i in 0..<lengthSize { length = length << 8 | Int(bytes[offset + i]) }
            offset += lengthSize
            guard offset + length <= bytes.count else { break }
            // An empty unit (padding in a muxed sample) says nothing; the units after it still count.
            if length == 0 { continue }
            let nal = UnsafeBufferPointer(rebasing: bytes[offset..<offset + length])
            offset += length
            guard nal.count >= 2 else { continue }
            switch Int(nal[0] >> 1) & 0x3f {
            case rpuNALType: result.hasRPU = true
            case enhancementNALType: result.hasEnhancementLayer = true
            case prefixSEI, suffixSEI: scanSEI(UnsafeBufferPointer(rebasing: nal[2...]), into: &result)
            default: break
            }
        }
        return result
    }

    static func scan(_ data: Data, lengthSize: Int) -> Scan {
        data.withUnsafeBytes { scan($0.bindMemory(to: UInt8.self), lengthSize: lengthSize) }
    }

    private static func scanSEI(_ payload: UnsafeBufferPointer<UInt8>, into result: inout Scan) {
        var i = 0
        // SEI messages: payloadType and payloadSize, each a run of 0xFF bytes plus a last byte, then the payload.
        while i + 2 <= payload.count {
            var type = 0
            while i < payload.count, payload[i] == 0xff { type += 255; i += 1 }
            guard i < payload.count else { return }
            type += Int(payload[i]); i += 1
            var size = 0
            while i < payload.count, payload[i] == 0xff { size += 255; i += 1 }
            guard i < payload.count else { return }
            size += Int(payload[i]); i += 1
            guard i + size <= payload.count else { return }
            let body = UnsafeBufferPointer(rebasing: payload[i..<i + size])
            if type == 4, HDR10PlusSEI.isHDR10Plus(body) { result.hasHDR10Plus = true }
            if type == 148 { result.hasAmbientViewing = true }
            i += size
            // Trailing bits of the SEI RBSP: a lone 0x80.
            if i < payload.count, payload[i] == 0x80, i + 1 == payload.count { return }
        }
    }
}

/// HDR10+ dynamic metadata (SMPTE ST 2094-40) as an ITU-T T.35 SEI payload.
enum HDR10PlusSEI {
    /// itu_t_t35_country_code 0xB5 (USA), terminal_provider_code 0x003C (Samsung), oriented code 0x0001, application identifier 4.
    static let prefix: [UInt8] = [0xb5, 0x00, 0x3c, 0x00, 0x01, 0x04]

    static func isHDR10Plus(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes.count > prefix.count + 1 && prefix.indices.allSatisfy { bytes[$0] == prefix[$0] }
    }

    static func isHDR10Plus(_ data: Data) -> Bool {
        data.withUnsafeBytes { isHDR10Plus($0.bindMemory(to: UInt8.self)) }
    }

    struct Summary: Equatable {
        var applicationVersion: Int
        var windows: Int
        /// Display the grading targets, in nits (ST 2094-40 targeted_system_display_maximum_luminance).
        var targetedDisplayNits: Int
    }

    /// The fields a statistics line needs. Nil when the bytes are not an HDR10+ payload.
    static func summary(_ data: Data) -> Summary? {
        let b = [UInt8](data)
        guard isHDR10Plus(data), b.count >= prefix.count + 5 else { return nil }
        var reader = BitReader(bytes: Array(b[prefix.count...]))
        let version = reader.read(8)
        let windows = reader.read(2)
        // Extra windows each carry 8 x 16-bit geometry fields and more; only single-window metadata is summarized.
        guard windows == 1, let target = reader.readChecked(27) else { return Summary(applicationVersion: version, windows: windows, targetedDisplayNits: 0) }
        return Summary(applicationVersion: version, windows: windows, targetedDisplayNits: target)
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        init(bytes: [UInt8]) { self.bytes = bytes }
        mutating func read(_ n: Int) -> Int { readChecked(n) ?? 0 }
        mutating func readChecked(_ n: Int) -> Int? {
            guard position + n <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0..<n {
                value = value << 1 | Int(bytes[position / 8] >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }
    }
}

// MARK: - Per-frame payloads from FFmpeg frames

/// The bytes CoreVideo and CoreMedia want for the dynamic metadata FFmpeg exports on a decoded frame.
enum DynamicHDRPayload {
    /// CoreVideo's attachment keys the system's own decoder uses on the pixel buffers it produces (measured with
    /// `copyDisplayedPixelBuffer()` on a system-decoded stream; they are not declared in the public headers).
    static let hdr10PlusKey = "HDR10PlusData" as CFString
    static let dolbyVisionRPUKey = "DolbyVisionRPUData" as CFString
    static let dolbyVisionCompatibilityKey = "DolbyCompatibilityID" as CFString

    /// The ITU-T T.35 bytes of the frame's HDR10+ metadata, starting with country code 0xB5 as CoreMedia requires (FFmpeg's
    /// serializer leaves the 6 header bytes out: country code, provider, oriented code, application identifier), or nil.
    static func hdr10Plus(from f: UnsafeMutablePointer<AVFrame>) -> Data? {
        guard let sd = av_frame_get_side_data(f, AV_FRAME_DATA_DYNAMIC_HDR_PLUS),
              sd.pointee.size >= MemoryLayout<AVDynamicHDRPlus>.size else { return nil }
        var out: UnsafeMutablePointer<UInt8>?
        var size = 0
        let metadata = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVDynamicHDRPlus.self)
        guard av_dynamic_hdr_plus_to_t35(metadata, &out, &size) >= 0, let out else { return nil }
        defer { av_free(out) }
        var bytes = HDR10PlusSEI.prefix + [UInt8](UnsafeBufferPointer(start: out, count: size))
        // FFmpeg's serializer always writes application_version 1; the stream's own value is what the system's decoder
        // reports for the same picture (checked byte for byte against it), so put that back.
        bytes[HDR10PlusSEI.prefix.count] = metadata.pointee.application_version
        let data = Data(bytes)
        return HDR10PlusSEI.isHDR10Plus(data) ? data : nil
    }

    /// The Dolby Vision RPU of the frame, as the NAL unit payload FFmpeg keeps (what the system's decoder also reports).
    static func dolbyVisionRPU(from f: UnsafeMutablePointer<AVFrame>) -> Data? {
        guard let sd = av_frame_get_side_data(f, AV_FRAME_DATA_DOVI_RPU_BUFFER), sd.pointee.size > 0 else { return nil }
        return Data(bytes: sd.pointee.data, count: sd.pointee.size)
    }

    /// The 8-byte ambient viewing environment payload (illuminance in 0.0001 lux, then x and y in 0.00002), big-endian.
    static func ambientViewing(from f: UnsafeMutablePointer<AVFrame>) -> Data? {
        guard let sd = av_frame_get_side_data(f, AV_FRAME_DATA_AMBIENT_VIEWING_ENVIRONMENT),
              sd.pointee.size >= MemoryLayout<AVAmbientViewingEnvironment>.size else { return nil }
        let a = UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVAmbientViewingEnvironment.self)
        return ambientViewingPayload(a)
    }

    static func ambientViewingPayload(_ a: AVAmbientViewingEnvironment) -> Data? {
        guard a.ambient_illuminance.den != 0, a.ambient_light_x.den != 0, a.ambient_light_y.den != 0 else { return nil }
        let lux = UInt32(clamping: FFmpeg.clampedInt64((FFmpeg.rationalDouble(a.ambient_illuminance) * 10000).rounded()))
        let x = UInt16(clamping: FFmpeg.clampedInt64((FFmpeg.rationalDouble(a.ambient_light_x) * 50000).rounded()))
        let y = UInt16(clamping: FFmpeg.clampedInt64((FFmpeg.rationalDouble(a.ambient_light_y) * 50000).rounded()))
        return Data([UInt8(lux >> 24), UInt8(lux >> 16 & 0xff), UInt8(lux >> 8 & 0xff), UInt8(lux & 0xff),
                     UInt8(x >> 8), UInt8(x & 0xff), UInt8(y >> 8), UInt8(y & 0xff)])
    }
}
