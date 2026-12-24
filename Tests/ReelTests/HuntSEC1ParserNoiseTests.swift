import CFFmpeg
import XCTest
@testable import Reel

/// Reel's own readers of bytes that come out of a file (captions, Teletext, HDR and Dolby data, 3D marks, tag and box readers, cue sheets,
/// Video CD sectors) are given noise and near-valid data: none of them may stop the app, whatever the bytes are. A fixed seed, so a failure repeats.
final class HuntSEC1ParserNoiseTests: XCTestCase {
    private struct Noise: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Bytes of three kinds: plain noise, noise full of the values that mean "huge", "none" and "start code", and a given start with noise after it.
    private func sample(_ rng: inout Noise, start: [UInt8] = []) -> [UInt8] {
        let length = Int.random(in: 0...(Bool.random(using: &rng) ? 24 : 600), using: &rng)
        let kind = Int.random(in: 0..<3, using: &rng)
        let special: [UInt8] = [0x00, 0x01, 0xFF, 0x7F, 0x80, 0x03, 0xB5, 0x31, 0x47, 0x1A, 0x4E, 0x27]
        var out = (0..<length).map { _ in kind == 1 && Bool.random(using: &rng) ? special[Int.random(in: 0..<special.count, using: &rng)] : UInt8.random(in: 0...255, using: &rng) }
        if kind == 2 || !start.isEmpty && Bool.random(using: &rng) { out.replaceSubrange(0..<min(out.count, start.count), with: start.prefix(out.count)) }
        return out
    }

    func testCaptionAndTeletextReadersTakeAnyBytes() {
        var rng = Noise(state: 0x5EC1)
        let carriers: [CaptionCarrier] = [.h264(nalLengthSize: nil), .h264(nalLengthSize: 4), .h264(nalLengthSize: 1), .hevc(nalLengthSize: nil), .hevc(nalLengthSize: 2),
                                          .vvc(nalLengthSize: 3), .av1, .mpeg2]
        let starts: [[UInt8]] = [[0, 0, 1, 6, 4, 0xFF, 0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3, 0xDF], [0, 0, 1, 0xB2, 0x47, 0x41, 0x39, 0x34, 3, 0xFF],
                                 [0, 0, 0, 0xFF, 6, 4, 0xFF, 0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3, 0xDF], [0, 0, 1, 0xB2, 0x43, 0x43, 1, 0xF8, 0xFF],
                                 [0x2A, 0xFF, 0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3, 0xDF], [0, 0, 1, 0xB2, 3, 0x81, 0xFF]]
        let services = (1...3).map { Cea708Decoder(service: $0) }
        let lines = [Cea608Decoder(field: 1, channel: 1, text: false), Cea608Decoder(field: 2, channel: 2, text: true)]
        let teletext = [TeletextDecoder(page: nil), TeletextDecoder(page: TeletextPageSelection.firstSubtitlePage(inDescriptor: [0x65, 0x6E, 0x67, 0x10, 0x88]))]
        var time = 0.0
        for round in 0..<6000 {
            let bytes = sample(&rng, start: starts[round % starts.count])
            var triplets: [UInt8] = []
            bytes.withUnsafeBufferPointer { _ = CaptionBitstream.appendTriplets(from: $0, carrier: carriers[round % carriers.count], to: &triplets) }
            time += 0.03
            for feed in [triplets, bytes] {
                for decoder in services { _ = decoder.decode(triplets: feed, at: time) }
                for decoder in lines { _ = decoder.decode(triplets: feed, at: time) }
            }
            var damage = 0
            _ = DTVCCPacketAssembler.blocks(in: bytes, damage: &damage)
            _ = CaptionDescriptors.parseDescriptors(bytes)
            _ = CaptionDescriptors.serviceLanguages(inTransportStream: [0x47] + bytes + [UInt8](repeating: 0x47, count: 188))
            _ = CaptionFile.frames(in: bytes, frameDuration: 1 / 29.97)
            _ = TeletextPageSelection.firstSubtitlePage(inDescriptor: bytes)
            for decoder in teletext { bytes.withUnsafeBufferPointer { _ = decoder.decode(packet: $0, at: time) } }
            _ = CaptionCarrier.make(codecID: [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_VVC][round % 3], extradata: bytes)
        }
    }

    func testPictureAndSoundDataReadersTakeAnyBytes() {
        var rng = Noise(state: 0x5EC2)
        let starts: [[UInt8]] = [[0, 0, 0, 20, 0x4E, 1, 4, 0xFF, 0xB5, 0, 0x3C, 0, 1, 4, 1], [0x0B, 0x77], [0x77, 0x0B], [0, 0, 0, 8, 0x7C, 1], [0, 0, 0, 12, 6, 45, 8]]
        for round in 0..<6000 {
            let bytes = sample(&rng, start: starts[round % starts.count])
            _ = HEVCStream.lengthSize(hvcC: bytes)
            for size in 1...4 {
                bytes.withUnsafeBufferPointer { _ = HEVCStream.scan($0, lengthSize: size) }
                for nal in FramePackingSEI.nalUnits(in: bytes, lengthSize: size) {
                    _ = FramePackingSEI.unescaped(nal)
                    _ = FramePackingSEI.arrangement(inNAL: nal, hevc: round % 2 == 0)
                }
            }
            _ = HEVCStream.scan(Data(bytes), lengthSize: 4)
            _ = HDR10PlusSEI.isHDR10Plus(Data(bytes))
            _ = HDR10PlusSEI.summary(Data(bytes))
            _ = HDR10PlusSEI.summary(Data(HDR10PlusSEI.prefix + bytes))
            _ = FramePackingSEI.parse(bytes)
            bytes.withUnsafeBufferPointer { buffer in
                if let format = DolbyAudioFormat.parse(buffer) { _ = DolbyAudioFormat.frameCount(in: buffer, format: format) }
            }
        }
    }

    func testTagBoxDiscAndCueReadersTakeAnyBytes() {
        var rng = Noise(state: 0x5EC3)
        let starts: [[UInt8]] = [[0, 0, 0, 16, 0x74, 0x72, 0x61, 0x6B, 0, 0, 0, 8, 0x75, 0x75, 0x69, 0x64], [0x1A, 0x45, 0xDF, 0xA3, 0x84], [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF],
                                 Array("FILE \"a.flac\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 00:00:00\n".utf8), [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0],
                                 [0, 0, 0, 1, 0x75, 0x64, 0x74, 0x61, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]]
        for round in 0..<6000 {
            let bytes = sample(&rng, start: starts[round % starts.count])
            _ = MP4Tags.parse(moov: Data(bytes))
            _ = try? MatroskaEditor.children(bytes)
            for at in 0..<min(bytes.count, 4) { _ = MatroskaEditor.vint(bytes, at, id: round % 2 == 0) }
            let box = MP4Editor.Box("moov", children: [])
            _ = try? MP4Editor.parse(bytes, 0, bytes.count, into: box, depth: 1)
            _ = CueSheet.parse(data: Data(bytes))
            _ = VCDSectors.layout(head: bytes, fileSize: Int64(bitPattern: rng.next() >> UInt64(round % 64)))
            let sector = bytes + [UInt8](repeating: UInt8(truncatingIfNeeded: round), count: max(0, 2352 - bytes.count))
            sector.withUnsafeBufferPointer { _ = VCDSectors.extract($0) }
            bytes.withUnsafeBufferPointer { _ = VCDSectors.extract($0) }
            _ = SubtitleFile.legacyText(Data(bytes))
            _ = SubtitleEncodingDetector.utf16WithoutMark(Data(bytes))
        }
    }
}
