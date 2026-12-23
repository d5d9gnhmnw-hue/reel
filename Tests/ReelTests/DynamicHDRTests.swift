import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import Reel
import CFFmpeg

/// HDR10+ and Dolby Vision in the extended engine.
///
/// Real fixtures (Fixtures/, built by tools/make-dynamic-hdr-fixtures.sh with stock FFmpeg, nothing downloaded):
///  - hdr10plus.mkv: real HDR10+ T.35 SEI on every frame (libx265, x265's own --dhdr10-info input)
///  - dv-p81-rpu.mkv / dv-p84-rpu.mkv: a real RPU per frame (libx265 -dolbyvision, identity mapping) and a real dvcC/dvvC record
///  - dv-p5-tagged.mkv: the 8.1 stream with a profile 5 record (pictures are not IPT-PQ-C2; routing and notices only)
///  - dv-p81-norpu.mkv: a Dolby Vision record over a stream with no RPU (the system decoder rejects it; fallback case)
/// Hand-built: configuration records, NAL units, T.35 payloads and ambient viewing values, written from the specs.
@MainActor
final class DynamicHDRTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        var notices: [String] = []
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, hdrNotice text: String) { notices.append(text) }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: - Configuration record (hand-built bytes)

    /// The dvvC payload measured from the system's own reading of dv-p81-rpu: 8.1, level 1, RPU + BL, compatibility 1.
    func testRecordParsesAndRoundTrips() throws {
        // major 1, minor 0, profile 8 (0x10 = 8 << 1, level bit 5 = 0), level 6 / rpu / bl (6 << 3 | 0b101 = 0x35), compat 1.
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes.replaceSubrange(0..<5, with: [0x01, 0x00, 0x10, 0x35, 0x10])
        let config = try XCTUnwrap(DolbyVisionConfig(record: bytes))
        XCTAssertEqual(config.profile, 8)
        XCTAssertEqual(config.level, 6)
        XCTAssertTrue(config.rpuPresent)
        XCTAssertFalse(config.elPresent)
        XCTAssertTrue(config.blPresent)
        XCTAssertEqual(config.compatibilityID, 1)
        XCTAssertEqual(config.record, bytes, "writing a parsed record must give the same 24 bytes")
        XCTAssertEqual(config.atomKey, "dvvC")
        XCTAssertEqual(config.profileLabel, "8.1")
        XCTAssertEqual(config.summary, "profile 8.1 · level 6 · HDR10-compatible")
    }

    func testProfile5RecordUsesDvcCAndHasNoCompatibleBaseLayer() throws {
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes.replaceSubrange(0..<5, with: [0x01, 0x00, 0x0a, 0x35, 0x00])
        let config = try XCTUnwrap(DolbyVisionConfig(record: bytes))
        XCTAssertEqual(config.profile, 5)
        XCTAssertEqual(config.atomKey, "dvcC")
        XCTAssertEqual(config.profileLabel, "5")
        XCTAssertEqual(config.compatibilityLabel, "no compatible base layer")
        XCTAssertNil(config.baseLayerTags, "profile 5 has no base-layer color signal to borrow")
        XCTAssertTrue(config.systemCanDecode)
    }

    func testLevelUsesItsSixthBit() throws {
        // Level 63 = 0b111111: the top bit lives in the profile byte.
        let config = DolbyVisionConfig(profile: 8, level: 63, compatibilityID: 4)
        let parsed = try XCTUnwrap(DolbyVisionConfig(record: config.record))
        XCTAssertEqual(parsed.level, 63)
        XCTAssertEqual(parsed.profile, 8)
        XCTAssertEqual(parsed.compatibilityID, 4)
        XCTAssertEqual(parsed.baseLayerTags?.transfer, "arib-std-b67")
    }

    func testRecordTooShortIsRejected() {
        XCTAssertNil(DolbyVisionConfig(record: [1, 0, 0x10, 0x35]))
    }

    func testSystemCanDecodeRules() {
        XCTAssertTrue(DolbyVisionConfig(profile: 8, level: 6, compatibilityID: 1).systemCanDecode)
        XCTAssertTrue(DolbyVisionConfig(profile: 5, level: 6, compatibilityID: 0).systemCanDecode)
        XCTAssertFalse(DolbyVisionConfig(profile: 7, level: 6, elPresent: true, compatibilityID: 6).systemCanDecode, "dual layer: the enhancement layer is not decoded")
        XCTAssertFalse(DolbyVisionConfig(profile: 8, level: 6, rpuPresent: false, compatibilityID: 1).systemCanDecode)
        XCTAssertFalse(DolbyVisionConfig(profile: 8, level: 6, blPresent: false, compatibilityID: 1).systemCanDecode)
    }

    // MARK: - Choosing the path

    /// A syntactically valid HEVCDecoderConfigurationRecord header: version 1, length size 4 (byte 21 & 3 == 3).
    private var hvcC: [UInt8] {
        var b = [UInt8](repeating: 0, count: 23)
        b[0] = 1
        b[21] = 0xfc | 3
        return b
    }

    func testPathRules() {
        let dv = DolbyVisionConfig(profile: 8, level: 6, compatibilityID: 1)
        func decide(hevc: Bool = true, _ config: DolbyVisionConfig?, extradata: [UInt8]? = nil, hardware: Bool = true, disabled: Bool = false) -> SystemVideoPath.Decision {
            SystemVideoPath.decide(isHEVC: hevc, config: config, extradata: extradata ?? hvcC, hardwareDecoding: hardware, disabled: disabled)
        }
        XCTAssertEqual(decide(dv), .use(dv))
        XCTAssertEqual(decide(hevc: false, dv), .skip("not HEVC"))
        XCTAssertEqual(decide(nil), .skip("no Dolby Vision configuration"))
        XCTAssertEqual(decide(dv, disabled: true), .skip("turned off (REEL_SYSTEM_DV=0)"))
        XCTAssertEqual(decide(dv, hardware: false), .skip("hardware decoding is off"))
        XCTAssertEqual(decide(dv, extradata: [0, 0, 1, 0x42]), .skip("stream is not in length-prefixed (hvcC) form"), "Annex B extradata starts with a start code")
        guard case .skip(let el) = decide(DolbyVisionConfig(profile: 7, level: 6, elPresent: true, compatibilityID: 6)) else { return XCTFail("profile 7 must stay on the decoding path") }
        XCTAssertTrue(el.contains("enhancement layer"))
        guard case .skip(let none) = decide(DolbyVisionConfig(profile: 8, level: 6, rpuPresent: false, compatibilityID: 1)) else { return XCTFail() }
        XCTAssertTrue(none.contains("no RPU"))
    }

    func testHvccLengthSize() {
        XCTAssertEqual(HEVCStream.lengthSize(hvcC: hvcC), 4)
        XCTAssertNil(HEVCStream.lengthSize(hvcC: [0, 0, 0, 1]))
        XCTAssertNil(HEVCStream.lengthSize(hvcC: [1, 2, 3]))
    }

    // MARK: - HEVC NAL scanning (hand-built)

    private func nal(type: Int, payload: [UInt8], lengthSize: Int = 4) -> [UInt8] {
        let body: [UInt8] = [UInt8(type << 1), 0x01] + payload
        var length: [UInt8] = []
        for i in stride(from: lengthSize - 1, through: 0, by: -1) { length.append(UInt8((body.count >> (8 * i)) & 0xff)) }
        return length + body
    }

    /// SEI NAL payload: payloadType, payloadSize, payload bytes, then the RBSP trailing bits.
    private func sei(type: Int, body: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var t = type; while t >= 255 { out.append(0xff); t -= 255 }; out.append(UInt8(t))
        var s = body.count; while s >= 255 { out.append(0xff); s -= 255 }; out.append(UInt8(s))
        return out + body + [0x80]
    }

    func testScanFindsRPUAndEnhancementLayer() {
        let sample = nal(type: 1, payload: [0xaa, 0xbb]) + nal(type: 62, payload: [0x19, 0x08, 0x09]) + nal(type: 63, payload: [0x01])
        let scan = HEVCStream.scan(Data(sample), lengthSize: 4)
        XCTAssertTrue(scan.hasRPU)
        XCTAssertTrue(scan.hasEnhancementLayer)
        XCTAssertFalse(scan.hasHDR10Plus)
    }

    func testScanFindsHDR10PlusAndNothingElse() {
        // user_data_registered_itu_t_t35 (payload type 4) starting with the HDR10+ identifiers, then a few bytes of metadata.
        let t35: [UInt8] = HDR10PlusSEI.prefix + [0x00, 0x40, 0x00, 0x0c, 0x80]
        let sample = nal(type: 39, payload: sei(type: 4, body: t35)) + nal(type: 19, payload: [0x01, 0x02])
        let scan = HEVCStream.scan(Data(sample), lengthSize: 4)
        XCTAssertTrue(scan.hasHDR10Plus)
        XCTAssertFalse(scan.hasRPU)
        // The same SEI in a 2-byte-length stream.
        XCTAssertTrue(HEVCStream.scan(Data(nal(type: 40, payload: sei(type: 4, body: t35), lengthSize: 2)), lengthSize: 2).hasHDR10Plus)
    }

    func testScanIgnoresOtherT35AndOtherSEI() {
        // A T.35 message from another provider (Dolby's 0x003B) is not HDR10+; closed-caption data (provider 0x0031) neither.
        let other: [UInt8] = [0xb5, 0x00, 0x3b, 0x00, 0x00, 0x08, 0x00, 0x00]
        XCTAssertFalse(HEVCStream.scan(Data(nal(type: 39, payload: sei(type: 4, body: other))), lengthSize: 4).hasHDR10Plus)
        // Mastering display colour volume (type 137) is a different message.
        XCTAssertFalse(HEVCStream.scan(Data(nal(type: 39, payload: sei(type: 137, body: [UInt8](repeating: 1, count: 24)))), lengthSize: 4).hasHDR10Plus)
        // Ambient viewing environment (type 148).
        XCTAssertTrue(HEVCStream.scan(Data(nal(type: 39, payload: sei(type: 148, body: [UInt8](repeating: 1, count: 8)))), lengthSize: 4).hasAmbientViewing)
    }

    func testScanSurvivesTruncatedAndEmptyInput() {
        XCTAssertEqual(HEVCStream.scan(Data(), lengthSize: 4), HEVCStream.Scan())
        // A length that runs past the data stops the scan without a crash.
        XCTAssertEqual(HEVCStream.scan(Data([0, 0, 0xff, 0xff, 0x7c, 0x01]), lengthSize: 4), HEVCStream.Scan())
        XCTAssertEqual(HEVCStream.scan(Data([0, 0, 0, 2, 0x7c]), lengthSize: 4), HEVCStream.Scan())
        XCTAssertEqual(HEVCStream.scan(Data([1, 2, 3, 4]), lengthSize: 9), HEVCStream.Scan())
    }

    // MARK: - HDR10+ payload

    /// The T.35 bytes the system's decoder attached to a decoded buffer of this stream (measured), frame 4 of hdr10plus.mkv.
    private let systemBytesForFrame4 = "b5003c0001040040000c800000000000000104000041903224000000000000000000000000"

    func testHDR10PlusSummaryOfMeasuredBytes() throws {
        let data = Data(stride(from: 0, to: systemBytesForFrame4.count, by: 2).map {
            UInt8(systemBytesForFrame4[systemBytesForFrame4.index(systemBytesForFrame4.startIndex, offsetBy: $0)...].prefix(2), radix: 16)!
        })
        XCTAssertTrue(HDR10PlusSEI.isHDR10Plus(data))
        let summary = try XCTUnwrap(HDR10PlusSEI.summary(data))
        XCTAssertEqual(summary.applicationVersion, 0)
        XCTAssertEqual(summary.windows, 1)
        XCTAssertEqual(summary.targetedDisplayNits, 400, "the JSON that built the fixture asks for 400 nits")
        XCTAssertFalse(HDR10PlusSEI.isHDR10Plus(Data([0xb5, 0x00, 0x3c, 0x00, 0x01, 0x05, 0, 0])), "application identifier 5 is not HDR10+")
        XCTAssertNil(HDR10PlusSEI.summary(Data([1, 2, 3])))
    }

    /// FFmpeg's serialization of frame 4's metadata, with the stream's own application version, is byte for byte the payload
    /// the system derives from the same stream.
    func testFFmpegHDR10PlusBytesEqualTheSystemsForTheSameFrame() throws {
        let demuxer = try Demuxer(url: fixture("hdr10plus.mkv"))
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: 24, startOffsetSeconds: demuxer.startOffsetSeconds, hardware: false)
        demuxer.setActiveStreams([video.index])
        var frames: [Double: CMSampleBuffer] = [:]
        reading: while true {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == video.index else { continue }
                _ = decoder.send(packet)
            default:
                _ = decoder.send(nil)
            }
            while case .frame(let out) = decoder.receive() { frames[out.presentationTime.seconds] = out.sampleBuffer }
            if frames.count >= 8 { break reading }
            if case .endOfStream = decoder.receive() { break }
        }
        let ordered = frames.sorted { $0.key < $1.key }
        XCTAssertGreaterThanOrEqual(ordered.count, 6)
        let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(ordered[4].value))
        let attached = try XCTUnwrap(CVBufferCopyAttachment(buffer, DynamicHDRPayload.hdr10PlusKey, nil) as? Data)
        XCTAssertEqual(attached.map { String(format: "%02x", $0) }.joined(), systemBytesForFrame4)
        XCTAssertGreaterThan(decoder.dynamicHDR.hdr10PlusSeen, 5)
        XCTAssertEqual(decoder.dynamicHDR.hdr10PlusSeen, decoder.dynamicHDR.hdr10PlusAttached)
        XCTAssertEqual(decoder.dynamicHDR.path, .software)
    }

    func testHDR10PlusSurvivesVideoToolboxAndSoftwareDecodeAlike() throws {
        let hardware = try XCTUnwrap(MediaProbe.dynamicHDRSample(fixture("hdr10plus.mkv"), frames: 16, hardware: true))
        let software = try XCTUnwrap(MediaProbe.dynamicHDRSample(fixture("hdr10plus.mkv"), frames: 16, hardware: false))
        XCTAssertEqual(hardware.report.hdr10PlusSeen, hardware.framesDecoded, "every frame carries HDR10+ and VideoToolbox decoding keeps the side data")
        XCTAssertEqual(hardware.report.hdr10PlusAttached, hardware.report.hdr10PlusSeen)
        XCTAssertEqual(software.report.hdr10PlusSeen, software.framesDecoded)
        XCTAssertEqual(software.report.hdr10PlusAttached, software.report.hdr10PlusSeen)
        XCTAssertEqual(hardware.report.path, .videoToolboxViaFFmpeg)
        XCTAssertEqual(software.report.path, .software)
        XCTAssertEqual(hardware.plan, .videoToolboxViaFFmpeg, "HDR10+ alone does not need the system path: the stream still goes through libavcodec")
        XCTAssertNil(hardware.report.dolbyVision)
    }

    func testAmbientViewingPayloadLayout() throws {
        // 314 lux, D65 white point (0.3127, 0.3290): illuminance in 0.0001 lux, x and y in 0.00002 units, big-endian.
        let a = AVAmbientViewingEnvironment(ambient_illuminance: AVRational(num: 314, den: 1), ambient_light_x: AVRational(num: 3127, den: 10000),
                                            ambient_light_y: AVRational(num: 3290, den: 10000))
        let data = try XCTUnwrap(DynamicHDRPayload.ambientViewingPayload(a))
        XCTAssertEqual(data.count, 8)
        XCTAssertEqual(Array(data), [0x00, 0x2f, 0xe9, 0xa0,   // 3,140,000 = 0x002FE9A0
                                     0x3d, 0x13,               // 15635 = 0x3D13
                                     0x40, 0x42])              // 16450 = 0x4042
        let bad = AVAmbientViewingEnvironment(ambient_illuminance: AVRational(num: 1, den: 0), ambient_light_x: AVRational(num: 1, den: 1), ambient_light_y: AVRational(num: 1, den: 1))
        XCTAssertNil(DynamicHDRPayload.ambientViewingPayload(bad), "a zero denominator is not a value")
    }

    // MARK: - Fixtures through the probe

    func testProbeSeesDolbyVisionAndRPUs() throws {
        let sample = try XCTUnwrap(MediaProbe.dynamicHDRSample(fixture("dv-p81-rpu.mkv"), frames: 12))
        let dv = try XCTUnwrap(sample.report.dolbyVision)
        XCTAssertEqual(dv.profile, 8)
        XCTAssertEqual(dv.compatibilityID, 1)
        XCTAssertTrue(dv.rpuPresent)
        XCTAssertEqual(sample.report.rpuSeen, sample.framesDecoded, "the encoder wrote an RPU into every frame")
        XCTAssertEqual(sample.plan, .systemDolbyVision)
        XCTAssertTrue(sample.line.contains("planned path=system Dolby Vision decode"))
        XCTAssertTrue(sample.line.contains("Dolby Vision profile 8.1"))
        XCTAssertEqual(sample.report.rpuAttached, 0, "decoded pictures do not carry the RPU unless asked to")
    }

    func testProbeOfStreamWithoutRPUStillPlansTheSystemPath() throws {
        let sample = try XCTUnwrap(MediaProbe.dynamicHDRSample(fixture("dv-p81-norpu.mkv"), frames: 8))
        XCTAssertEqual(sample.report.rpuSeen, 0)
        XCTAssertEqual(sample.plan, .systemDolbyVision, "the record says RPU present; the fallback exists for streams that lie")
    }

    func testHLGDolbyVisionRecord() throws {
        let sample = try XCTUnwrap(MediaProbe.dynamicHDRSample(fixture("dv-p84-rpu.mkv"), frames: 6))
        XCTAssertEqual(sample.report.dolbyVision?.profileLabel, "8.4")
        XCTAssertEqual(sample.report.dolbyVision?.compatibilityLabel, "HLG-compatible")
    }

    // MARK: - Compressed samples for the system

    private func compressedDecoder(_ name: String, hardware: Bool = true) throws -> (Demuxer, VideoDecoder, Int) {
        let demuxer = try Demuxer(url: fixture(name))
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: 24, startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware,
                                       containerColor: video.hdr, systemDolbyVision: true)
        demuxer.setActiveStreams([video.index])
        return (demuxer, decoder, video.index)
    }

    func testDolbyVisionStreamBecomesDvh1SamplesWithTheRecordInItsDescription() throws {
        let (demuxer, decoder, index) = try compressedDecoder("dv-p81-rpu.mkv")
        XCTAssertTrue(decoder.passesCompressedSamples)
        XCTAssertEqual(decoder.dynamicHDR.path, .systemDolbyVision)
        var samples: [VideoDecoder.Output] = []
        while samples.count < 10, case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == index else { continue }
            XCTAssertEqual(decoder.send(packet), 0)
            while case .frame(let out) = decoder.receive() { samples.append(out) }
        }
        XCTAssertEqual(samples.count, 10)
        let first = try XCTUnwrap(samples.first)
        XCTAssertNil(CMSampleBufferGetImageBuffer(first.sampleBuffer), "the samples are compressed; the system decodes them")
        XCTAssertNotNil(CMSampleBufferGetDataBuffer(first.sampleBuffer))
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(first.sampleBuffer))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_DolbyVisionHEVC)
        let atoms = try XCTUnwrap(CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any])
        let record = try XCTUnwrap(atoms["dvvC"] as? Data)
        XCTAssertEqual(record.count, 24)
        XCTAssertEqual(Array(record.prefix(5)), [0x01, 0x00, 0x08 << 1, UInt8(1 << 3 | 0b101), 0x10], "profile 8, level 1, RPU + base layer, compatibility id 1")
        XCTAssertNotNil(atoms["hvcC"] as? Data)
        XCTAssertEqual(CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        // Timing: presentation order has gaps for B-frames, decode order never goes backward in time.
        XCTAssertEqual(first.presentationTime.seconds, 0, accuracy: 0.001)
        XCTAssertGreaterThan(first.duration.seconds, 0.03)
        let dynamic = decoder.dynamicHDR
        XCTAssertEqual(dynamic.rpuSeen, 10)
        XCTAssertEqual(dynamic.systemSamples, 10)
        // Key frame flag: only the first sample may lack NotSync.
        func isNotSync(_ sb: CMSampleBuffer) -> Bool {
            guard let array = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false), CFArrayGetCount(array) > 0 else { return false }
            return (unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFDictionary.self) as? [CFString: Any])?[kCMSampleAttachmentKey_NotSync] as? Bool == true
        }
        XCTAssertFalse(isNotSync(first.sampleBuffer))
        XCTAssertTrue(samples.dropFirst().contains { isNotSync($0.sampleBuffer) })
    }

    func testPreRollSamplesAreMarkedNotToBeShown() throws {
        let (demuxer, decoder, index) = try compressedDecoder("dv-p81-rpu.mkv")
        var outputs: [VideoDecoder.Output] = []
        while outputs.count < 6, case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == index else { continue }
            _ = decoder.send(packet)
            while case .frame(let out) = decoder.receive() { outputs.append(out) }
        }
        let target = CMTime(seconds: 0.1, preferredTimescale: 90_000)
        for output in outputs { decoder.markPreRoll(output, before: target) }
        func doNotDisplay(_ sb: CMSampleBuffer) -> Bool {
            guard let array = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false), CFArrayGetCount(array) > 0 else { return false }
            return (unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFDictionary.self) as? [CFString: Any])?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool == true
        }
        for output in outputs {
            XCTAssertEqual(doNotDisplay(output.sampleBuffer), output.endTime <= target, "pts \(output.presentationTime.seconds)")
        }
        XCTAssertTrue(outputs.contains { doNotDisplay($0.sampleBuffer) })
        XCTAssertTrue(outputs.contains { !doNotDisplay($0.sampleBuffer) })
    }

    func testFlushAndEndOfStreamOnTheSystemPath() throws {
        let (demuxer, decoder, index) = try compressedDecoder("dv-p81-rpu.mkv")
        guard case .packet(let packet) = demuxer.readPacket() else { return XCTFail() }
        XCTAssertEqual(packet.streamIndex, index)
        _ = decoder.send(packet)
        decoder.flush()
        guard case .needsInput = decoder.receive() else { return XCTFail("a flush drops queued samples") }
        _ = decoder.send(nil)
        guard case .endOfStream = decoder.receive() else { return XCTFail("after the drain request the stream ends") }
        decoder.flush()
        guard case .needsInput = decoder.receive() else { return XCTFail("a flush reopens the decoder for input") }
    }

    func testStreamsThatDoNotQualifyStayOnTheDecodingPath() throws {
        // Plain HDR10+ has no Dolby Vision record.
        let (_, plain, _) = try compressedDecoder("hdr10plus.mkv")
        XCTAssertFalse(plain.passesCompressedSamples)
        // With hardware decoding off the system path is not used.
        let (_, software, _) = try compressedDecoder("dv-p81-rpu.mkv", hardware: false)
        XCTAssertFalse(software.passesCompressedSamples)
        XCTAssertEqual(software.systemPathSkipReason, "hardware decoding is off")
    }

    // MARK: - Playing it

    private func play(_ name: String, seconds: Double = 3, environment: [String: String] = [:]) throws -> (HybridEngine, Events) {
        for (key, value) in environment { setenv(key, value, 1) }
        defer { for key in environment.keys { unsetenv(key) } }
        let events = Events()
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(seconds) { events.reachedEnd || events.failure != nil }
        return (engine, events)
    }

    func testDolbyVisionWithRPUPlaysThroughTheSystemDecoderToTheEnd() throws {
        let (engine, events) = try play("dv-p81-rpu.mkv")
        XCTAssertNil(events.failure)
        XCTAssertTrue(events.reachedEnd, "the last frames must come out of the system decoder's reorder queue")
        let status = engine.hdrStatus
        XCTAssertEqual(status.dynamic.path, .systemDolbyVision)
        XCTAssertEqual(status.dynamic.systemFailures, 0)
        XCTAssertGreaterThanOrEqual(status.dynamic.systemSamples, 48)
        XCTAssertEqual(status.dynamic.dolbyVision?.profile, 8)
        XCTAssertEqual(engine.usesHardwareDecoding, true)
        XCTAssertNil(engine.systemVideoFallbackReason)
        XCTAssertTrue(engine.decoderDescription.contains("system Dolby Vision decoder"))
        let stats = engine.statistics()
        XCTAssertEqual(stats.decoder, "System Dolby Vision decoder (hardware)")
        XCTAssertEqual(stats.hdr.dynamic.pathSummary, "System Dolby Vision decode")
        XCTAssertEqual(stats.droppedFrames ?? 0, 0)
        XCTAssertTrue(events.notices.isEmpty)
        engine.shutdown()
    }

    func testDolbyVisionWithoutRPUFallsBackToLibavcodecAndSaysSo() throws {
        let (engine, events) = try play("dv-p81-norpu.mkv", seconds: 6)
        XCTAssertNil(events.failure, "the system decoder refusing the stream must not fail playback")
        XCTAssertTrue(events.reachedEnd, "playback continues through libavcodec")
        let status = engine.hdrStatus
        XCTAssertNotEqual(status.dynamic.path, .systemDolbyVision)
        XCTAssertTrue(status.dynamic.fellBack)
        XCTAssertNotNil(engine.systemVideoFallbackReason)
        XCTAssertTrue(status.dynamic.line.contains("fell back to libavcodec"))
        XCTAssertTrue(status.dynamic.dolbyVisionSummary?.contains("system decoder refused it") ?? false)
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 0)
        XCTAssertEqual(status.metadata.dolbyVisionProfile, 8)
        // Profile 8.1 still shows right through its HDR10 base layer: no wrong-color warning.
        XCTAssertNil(DolbyVisionNotice.text(for: status.dynamic))
        engine.shutdown()
    }

    func testProfile5OffTheSystemPathSaysItsColorsAreWrong() throws {
        let (engine, events) = try play("dv-p5-tagged.mkv", environment: ["REEL_SYSTEM_DV": "0"])
        let status = engine.hdrStatus
        XCTAssertNotEqual(status.dynamic.path, .systemDolbyVision)
        XCTAssertEqual(status.metadata.dolbyVisionProfile, 5)
        let notice = try XCTUnwrap(DolbyVisionNotice.text(for: status.dynamic))
        XCTAssertTrue(notice.contains("profile 5"))
        XCTAssertTrue(notice.contains("wrong"))
        XCTAssertTrue(status.details.contains("colors will be wrong"))
        XCTAssertTrue(status.dynamic.dolbyVisionSummary?.contains("NOT applied") ?? false)
        XCTAssertFalse(events.notices.isEmpty, "the player is told at load, not only on the statistics panel")
        XCTAssertEqual(events.notices.first, notice)
        engine.shutdown()
    }

    func testProfile5OnTheSystemPathHasNoWarning() throws {
        let (engine, events) = try play("dv-p5-tagged.mkv")
        let status = engine.hdrStatus
        XCTAssertEqual(status.dynamic.path, .systemDolbyVision)
        XCTAssertNil(DolbyVisionNotice.text(for: status.dynamic))
        XCTAssertFalse(status.details.contains("colors will be wrong"))
        XCTAssertTrue(events.notices.isEmpty)
        engine.shutdown()
    }

    func testStatisticsStaysQuietForNativeAndSDR() {
        XCTAssertEqual(HDRStatus().dynamic.path, .notStarted)
        XCTAssertNil(HDRStatus().dynamic.dolbyVisionSummary)
        XCTAssertNil(HDRStatus().dynamic.hdr10PlusSummary)
    }

    // MARK: - Seeking on the system path

    func testSeekOnTheSystemPathShowsTheRightPictureWhateverTheRoute() throws {
        let events = Events()
        let engine = try HybridEngine(url: fixture("dv-p81-rpu.mkv"), options: EngineOptions())
        engine.delegate = events
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        engine.layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        window.contentView?.layer?.addSublayer(engine.layer)
        window.orderBack(nil)
        defer { engine.shutdown(); engine.layer.removeFromSuperlayer(); window.close() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        // Forward, backward and repeated seeks: the first frame after each covers the target (pre-roll and B-frame
        // reordering must not change that), and the system reports a displayed picture carrying the stream's RPU.
        for target in [1.0, 1.8, 1.0, 0.2, 1.5] {
            engine.seek(to: target)
            spin(5) { engine.firstFrameSpan != nil && engine.currentTime >= target - 0.001 }
            // The first sample enqueued after a seek is the keyframe before the target (decoded, not shown); it never starts after it.
            let frame = try XCTUnwrap(engine.firstFrameSpan, "no frame for a seek to \(target)")
            XCTAssertLessThanOrEqual(frame.start, target + 0.001)
            spin(0.4)
            XCTAssertGreaterThanOrEqual(engine.currentTime, target - 0.001, "the clock follows the seek")
        }
        engine.pause()
        spin(0.7)
        let shown = engine.displayedPictureReport
        XCTAssertFalse(shown.isEmpty)
        XCTAssertNil(events.failure)
        XCTAssertEqual(engine.hdrStatus.dynamic.systemFailures, 0)
    }

    // MARK: - What the owner reads back

    func testReportLinesAreSelfExplanatory() throws {
        var report = DynamicHDRReport()
        report.path = .videoToolboxViaFFmpeg
        report.dolbyVision = DolbyVisionConfig(profile: 8, level: 6, compatibilityID: 1)
        report.framesSeen = 48; report.hdr10PlusSeen = 48; report.hdr10PlusAttached = 48; report.rpuSeen = 48
        let line = report.line
        XCTAssertTrue(line.contains("path=VideoToolbox via FFmpeg"))
        XCTAssertTrue(line.contains("Dolby Vision profile 8.1 · level 6 · HDR10-compatible rpu=yes el=no bl=yes"))
        XCTAssertTrue(line.contains("RPU frames seen 48 attached 0"))
        XCTAssertTrue(line.contains("HDR10+ frames seen 48 attached 48"))
        XCTAssertEqual(report.hdr10PlusSummary, "48 frames, passed on with every picture")
        XCTAssertEqual(report.dolbyVisionSummary, "Profile 8.1 · level 6 · base layer only (HDR10-compatible)")
        report.path = .systemDolbyVision
        report.systemSamples = 48
        XCTAssertTrue(report.line.contains("RPU frames seen 48 (in the stream, decoded by the system)"))
        XCTAssertTrue(report.line.contains("samples to the system 48 · decode failures 0"))
        XCTAssertEqual(report.dolbyVisionSummary, "Profile 8.1 · level 6 · handled by the system decoder")
        XCTAssertEqual(report.hdr10PlusSummary, "In the stream, handed to the system")
        XCTAssertEqual(DynamicHDRReport().line, "path=starting · Dolby Vision none · RPU frames seen 0 attached 0 · HDR10+ frames seen 0 attached 0")
    }

    func testHDRReportEndsWithTheLastPlayedFilesDynamicHDRLine() {
        var input = HDRReportInput()
        input.video = HDRReportInput.Video(fileName: "Movie.mkv", engine: "Extended · FFmpeg + AVFoundation", hdrFormat: "HDR10 (PQ) · Dolby Vision profile 8.1 (HDR10-compatible)",
                                           dynamicRange: "HDR10 (PQ) · full HDR", dynamicHDR: "path=system Dolby Vision decode · Dolby Vision profile 8.1", isLastPlayed: true)
        let text = HDRReport.text(input)
        XCTAssertTrue(text.contains("Last played: Movie.mkv"))
        XCTAssertTrue(text.contains("  Dynamic hdr: path=system Dolby Vision decode · Dolby Vision profile 8.1"))
        input.video?.isLastPlayed = false
        XCTAssertTrue(HDRReport.text(input).contains("Playing: Movie.mkv"))
        input.video?.dynamicHDR = ""
        XCTAssertFalse(HDRReport.text(input).contains("Dynamic hdr:"), "a native-engine video has no such line to print")
    }

    func testLastPlayedIsKeptAfterShutdown() throws {
        LastPlayedVideo.reset()
        let model = PlayerModel()
        Preferences.shared.queueNextEpisodes = false
        model.open(fixture("dv-p81-rpu.mkv"), autoplay: true)
        spin(5) { model.status == .ready && model.currentTime > 0.2 }
        model.shutdown()
        let last = try XCTUnwrap(LastPlayedVideo.latest)
        XCTAssertEqual(last.fileName, "dv-p81-rpu.mkv")
        XCTAssertTrue(last.dynamicHDR.contains("path=system Dolby Vision decode"), last.dynamicHDR)
        XCTAssertTrue(HDRReport.text(HDRReportInput.current()).contains("Last played: dv-p81-rpu.mkv"))
    }

    func testAttachmentKeysListsWhatTheBufferCarries() throws {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &pixelBuffer)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVBufferSetAttachment(buffer, DynamicHDRPayload.hdr10PlusKey, Data([1, 2, 3]) as CFData, .shouldPropagate)
        let keys = VideoDecoder.attachmentKeys(of: buffer)
        XCTAssertTrue(keys.contains("HDR10PlusData(3 B)"), keys)
    }
}
