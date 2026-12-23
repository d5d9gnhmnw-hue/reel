import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation

/// Hands a stream's compressed HEVC samples straight to the display layer, described as Dolby Vision, so the system
/// decodes them and applies Dolby Vision (profiles 5 and 8.x) and any HDR10+ in the stream itself.
///
/// Measured on macOS 27 with `AVAssetReader` samples and a display layer:
///  - a `dvh1` (or `hvc1`) format description with a `dvvC` atom and RPU NAL units in the stream is decoded by the
///    system Dolby Vision decoder; the pixel buffer it shows carries `DolbyVisionRPUData` and `DolbyCompatibilityID`;
///  - the same description over a stream with no RPU fails every frame with -12704 (`didFailToDecode`), which is what
///    triggers the engine's fallback to libavcodec;
///  - plain HEVC with HDR10+ SEI gets `HDR10PlusData` on its decoded buffers without any help.
final class CompressedVideoPath {
    let config: DolbyVisionConfig
    let formatDescription: CMVideoFormatDescription
    let lengthSize: Int
    private let timeBase: AVRational
    private let startOffset: CMTime
    private let fallbackFrameDuration: CMTime

    private init(config: DolbyVisionConfig, formatDescription: CMVideoFormatDescription, lengthSize: Int,
                 timeBase: AVRational, startOffset: CMTime, fallbackFrameDuration: CMTime) {
        self.config = config
        self.formatDescription = formatDescription
        self.lengthSize = lengthSize
        self.timeBase = timeBase
        self.startOffset = startOffset
        self.fallbackFrameDuration = fallbackFrameDuration
    }

    /// Nil when the stream does not qualify (see `SystemVideoPath.decide`) or the description cannot be built.
    static func make(parameters: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, startOffsetSeconds: Double,
                     frameRate: Double, container: HDRMetadata?, hardwareDecoding: Bool) -> (path: CompressedVideoPath?, reason: String?) {
        let p = parameters.pointee
        let extradata = p.extradata_size > 0 && p.extradata != nil ? [UInt8](UnsafeBufferPointer(start: p.extradata, count: Int(p.extradata_size))) : []
        let decision = SystemVideoPath.decide(isHEVC: p.codec_id == AV_CODEC_ID_HEVC, config: DolbyVisionConfig.from(parameters: parameters),
                                              extradata: extradata, hardwareDecoding: hardwareDecoding)
        guard case .use(let config) = decision, let lengthSize = HEVCStream.lengthSize(hvcC: extradata) else {
            if case .skip(let why) = decision { return (nil, why) }
            return (nil, "not eligible")
        }
        var mastering: Data?
        if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA),
           sd.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            mastering = VideoDecoder.masteringDisplayPayload(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVMasteringDisplayMetadata.self))
        }
        var light: Data?
        if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL),
           sd.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            light = VideoDecoder.contentLightLevelPayload(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVContentLightMetadata.self))
        }
        guard let description = formatDescription(config: config, hvcC: extradata, width: Int(p.width), height: Int(p.height),
                                                   container: container, mastering: mastering, contentLight: light,
                                                   fullRange: p.color_range == AVCOL_RANGE_JPEG) else {
            return (nil, "the system format description could not be built")
        }
        let frameDuration = frameRate > 0 ? CMTime(seconds: 1 / frameRate, preferredTimescale: 90_000) : CMTime(value: 1, timescale: 30)
        return (CompressedVideoPath(config: config, formatDescription: description, lengthSize: lengthSize, timeBase: timeBase,
                                    startOffset: CMTime(seconds: startOffsetSeconds, preferredTimescale: 90_000),
                                    fallbackFrameDuration: frameDuration), nil)
    }

    /// The `dvh1` format description the display layer decodes from: the stream's own hvcC, the Dolby Vision record in its
    /// `dvcC` / `dvvC` atom, and the color tags and static HDR metadata the container gave. Color tags the container left
    /// out come from the Dolby Vision compatibility id, which defines the base layer's signal; profile 5 has none and the
    /// system decides.
    static func formatDescription(config: DolbyVisionConfig, hvcC: [UInt8], width: Int, height: Int, container: HDRMetadata?,
                                  mastering: Data?, contentLight: Data?, fullRange: Bool) -> CMVideoFormatDescription? {
        guard width > 0, height > 0 else { return nil }
        let atoms: [String: Any] = ["hvcC": Data(hvcC), config.atomKey: Data(config.record)]
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms as CFDictionary,
            kCMFormatDescriptionExtension_FullRangeVideo: fullRange,
        ]
        let base = config.baseLayerTags
        if let primaries = (container?.primaries ?? base?.primaries).flatMap({ name in HDRMetadata.primariesNames.first { $0.value == name }?.key }) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = primaries
        }
        if let transfer = (container?.transfer ?? base?.transfer).flatMap({ name in HDRMetadata.transferNames.first { $0.value == name }?.key }) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = transfer
        }
        if let matrix = (container?.matrix ?? base?.matrix).flatMap({ name in HDRMetadata.matrixNames.first { $0.value == name }?.key }) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = matrix
        }
        if let mastering { extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = mastering }
        if let contentLight { extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] = contentLight }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_DolbyVisionHEVC,
                                                    width: Int32(width), height: Int32(height),
                                                    extensions: extensions as CFDictionary, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// One packet as a compressed sample. The first value is what the sample carries in its bitstream.
    func sample(for packet: Packet) -> (output: VideoDecoder.Output, scan: HEVCStream.Scan)? {
        let raw = packet.pointer.pointee
        guard let bytes = raw.data, raw.size > 0 else { return nil }
        let size = Int(raw.size)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block,
              CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == kCMBlockBufferNoErr
        else { return nil }

        let duration = raw.duration > 0 ? FFmpeg.cmTime(raw.duration, timeBase) : fallbackFrameDuration
        let pts = raw.pts != REEL_AV_NOPTS_VALUE ? FFmpeg.cmTime(raw.pts, timeBase) - startOffset : (raw.dts != REEL_AV_NOPTS_VALUE ? FFmpeg.cmTime(raw.dts, timeBase) - startOffset : .invalid)
        guard pts.isValid else { return nil }
        let dts = raw.dts != REEL_AV_NOPTS_VALUE ? FFmpeg.cmTime(raw.dts, timeBase) - startOffset : .invalid
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var sampleSize = size
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                                        sampleBufferOut: &sampleBuffer) == noErr, let sampleBuffer else { return nil }
        if !packet.isKeyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let scan = HEVCStream.scan(UnsafeBufferPointer(start: bytes, count: size), lengthSize: lengthSize)
        return (VideoDecoder.Output(sampleBuffer: sampleBuffer, presentationTime: pts, duration: duration), scan)
    }

    /// Marks a sample the system must decode (later pictures refer to it) but not show: it ends before the seek target.
    static func markPreRoll(_ output: VideoDecoder.Output, before target: CMTime) {
        guard output.endTime <= target,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(output.sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}
