import CFFmpeg
import AVFoundation
import XCTest
@testable import Reel

/// Closed captions carried in the video (EIA-608 as ATSC A/53 data in H.264 SEI, HEVC SEI and MPEG-2 user data), caption files (.scc, .mcc),
/// and the caption menu entries. The fixtures are made by tools/make-caption-fixtures.py from one known caption script
/// (two pop-on captions, a roll-up one) and are checked against the script's times, frame for frame.
@MainActor
class CaptionCase: XCTestCase {
    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// The script's pop-on captions: shown at frame `show`, erased at `erase` (29.97 fps, frame 0 is the first picture).
    struct Expected { var start: Double; var end: Double; var text: String }

    func expectedCaptions() throws -> [Expected] {
        let data = try Data(contentsOf: fixture("cc-expected.json"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let list = try XCTUnwrap(object["popOn"] as? [[String: Any]])
        return list.map { Expected(start: $0["start"] as! Double, end: $0["end"] as! Double, text: $0["text"] as! String) }
    }

    /// Where the first picture sits on the player's timeline (the container's first timestamp is zero, the first video packet is a little later).
    func firstPictureTime(_ name: String) throws -> Double {
        let demuxer = try Demuxer(url: fixture(name))
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        var earliest = Double.infinity
        var seen = 0
        while seen < 60, case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == video.index else { continue }
            seen += 1
            if let t = FFmpeg.seconds(packet.pts, demuxer.timeBase(video.index)) { earliest = min(earliest, t) }
        }
        return earliest - demuxer.startOffsetSeconds
    }

    // MARK: Synthetic bitstreams

    static func parity(_ b: UInt8) -> UInt8 { (b & 0x7F).nonzeroBitCount % 2 == 0 ? b | 0x80 : b & 0x7F }

    /// A53 cc_data (ATSC): flags, em_data, triplets.
    static func ccData(_ triplets: [[UInt8]]) -> [UInt8] {
        [0x40 | UInt8(triplets.count), 0xFF] + triplets.flatMap { $0 } + [0xFF]
    }

    static func escaped(_ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []; var zeros = 0
        for b in rbsp {
            if zeros >= 2, b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    static func seiBody(_ triplets: [[UInt8]]) -> [UInt8] {
        let payload = [0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03] + ccData(triplets)
        return [4, UInt8(payload.count)] + payload + [0x80]
    }

    static let annexB: [UInt8] = [0, 0, 0, 1]
    /// One H.264 access unit: SPS-ish NAL, the SEI, a slice.
    static func h264Picture(_ triplets: [[UInt8]], annexB isAnnexB: Bool = true, seiAfterSlice: Bool = false) -> [UInt8] {
        let sei = [UInt8(0x06)] + escaped(seiBody(triplets))
        let slice: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x10, 0xFF, 0xFE]
        let units = seiAfterSlice ? [slice, sei] : [[0x67, 0x42, 0x00, 0x1E], sei, slice]
        if isAnnexB { return units.flatMap { annexB + $0 } }
        return units.flatMap { unit -> [UInt8] in
            let n = unit.count
            return [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)] + unit
        }
    }

    static func hevcPicture(_ triplets: [[UInt8]]) -> [UInt8] {
        annexB + [39 << 1, 1] + escaped(seiBody(triplets)) + annexB + [1 << 1, 1, 0xAF, 0x08]
    }

    static func mpeg2Picture(_ triplets: [[UInt8]]) -> [UInt8] {
        [0, 0, 1, 0x00, 0x00, 0x0F, 0xFF, 0xF8] + [0, 0, 1, 0xB2, 0x47, 0x41, 0x39, 0x34, 0x03] + ccData(triplets) + [0, 0, 1, 0x01, 0x10, 0x20, 0x30]
    }

    static func extract(_ bytes: [UInt8], _ carrier: CaptionCarrier) -> [UInt8] {
        var out: [UInt8] = []
        bytes.withUnsafeBufferPointer { _ = CaptionBitstream.appendTriplets(from: $0, carrier: carrier, to: &out) }
        return out
    }
}

final class CaptionBitstreamTests: CaptionCase {
    let pair: [UInt8] = [0xFC, 0xC8, 0x45]          // "H", "E" with parity
    let nulls: [UInt8] = [0xFD, 0x80, 0x80]

    func testH264AnnexBGivesItsTriplets() {
        XCTAssertEqual(Self.extract(Self.h264Picture([pair, nulls]), .h264(nalLengthSize: nil)), pair + nulls)
    }

    func testH264LengthPrefixedGivesItsTriplets() {
        XCTAssertEqual(Self.extract(Self.h264Picture([pair, nulls], annexB: false), .h264(nalLengthSize: 4)), pair + nulls)
    }

    func testHEVCPrefixSEIGivesItsTriplets() {
        XCTAssertEqual(Self.extract(Self.hevcPicture([pair]), .hevc(nalLengthSize: nil)), pair)
    }

    func testMPEG2UserDataGivesItsTriplets() {
        XCTAssertEqual(Self.extract(Self.mpeg2Picture([pair, nulls]), .mpeg2), pair + nulls)
    }

    /// 00 00 in the caption bytes is escaped in the stream (00 00 03); the reader takes the escape out.
    func testEmulationPreventionIsRemoved() {
        let zeros: [UInt8] = [0xFE, 0x00, 0x00]      // a CEA-708 triplet whose data bytes are zero
        let picture = Self.h264Picture([zeros, [0xFC, 0x01, 0x02]])
        XCTAssertTrue(picture.contains(3), "the fixture must have an escape in it")
        XCTAssertEqual(Self.extract(picture, .h264(nalLengthSize: nil)), zeros + [0xFC, 0x01, 0x02])
    }

    func testTripletsMarkedNotValidAreLeftOut() {
        let invalid: [UInt8] = [0xF8, 0x41, 0x42]
        XCTAssertEqual(Self.extract(Self.h264Picture([invalid, pair]), .h264(nalLengthSize: nil)), pair)
    }

    /// An SEI after the slice is not looked at (it cannot belong to this picture), and a packet without captions gives nothing.
    func testNothingIsReadAfterTheFirstSlice() {
        XCTAssertEqual(Self.extract(Self.h264Picture([pair], seiAfterSlice: true), .h264(nalLengthSize: nil)), [])
        XCTAssertEqual(Self.extract([0, 0, 0, 1, 0x65, 1, 2, 3, 4, 5, 6, 7, 8], .h264(nalLengthSize: nil)), [])
    }

    func testOtherSEIMessagesAreSkipped() {
        // A user_data_unregistered message (type 5) before the caption message, in the same SEI NAL unit.
        let other: [UInt8] = [5, 4, 1, 2, 3, 4]
        let caption = Array(Self.seiBody([pair]).dropLast())
        let nal: [UInt8] = Self.annexB + [0x06] + other + caption + [0x80] + Self.annexB + [0x65, 0x88, 0x84, 0x00]
        XCTAssertEqual(Self.extract(nal, .h264(nalLengthSize: nil)), pair)
    }

    func testWrongCountryOrIdentifierIsIgnored() {
        var picture = Self.h264Picture([pair])
        let at = picture.firstIndex(of: 0xB5)!
        picture[at] = 0xB4
        XCTAssertEqual(Self.extract(picture, .h264(nalLengthSize: nil)), [])
        var other = Self.h264Picture([pair])
        let g = other.firstIndex(of: 0x47)!
        other[g] = 0x48
        XCTAssertEqual(Self.extract(other, .h264(nalLengthSize: nil)), [])
    }

    func testCountsOfTripletsAreBounded() {
        // cc_count says 31 but the SEI holds one triplet: only what is there is read.
        var picture = Self.h264Picture([pair])
        let flag = picture.firstIndex(of: 0x41)!   // the flags byte follows "GA94\x03": find it by its pattern instead
        _ = flag
        let at = picture.indices.first { picture[$0] == 0x03 && picture[$0 - 1] == 0x34 }! + 1
        picture[at] = 0x40 | 31
        XCTAssertEqual(Self.extract(picture, .h264(nalLengthSize: nil)), pair)
    }

    /// Every truncation and a few thousand seeded mutations of valid packets: no crash, no read past the end, and a bounded answer.
    func testMutatedAndTruncatedPacketsAreHarmless() {
        var seed: UInt64 = 4900
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let samples: [([UInt8], CaptionCarrier)] = [
            (Self.h264Picture([pair, nulls]), .h264(nalLengthSize: nil)), (Self.h264Picture([pair, nulls], annexB: false), .h264(nalLengthSize: 4)),
            (Self.hevcPicture([pair, nulls]), .hevc(nalLengthSize: nil)), (Self.mpeg2Picture([pair, nulls]), .mpeg2),
        ]
        for (packet, carrier) in samples {
            for end in 0...packet.count { _ = Self.extract(Array(packet[..<end]), carrier) }
            for _ in 0..<1500 {
                var copy = packet
                for _ in 0..<(1 + Int(next() % 6)) { copy[Int(next() % UInt64(copy.count))] = UInt8(truncatingIfNeeded: next()) }
                if next() % 4 == 0 { copy.removeLast(Int(next() % UInt64(copy.count))) }
                let found = Self.extract(copy, carrier)
                XCTAssertLessThanOrEqual(found.count, 31 * 3 * CaptionBitstream.maximumNALUnits)
                XCTAssertEqual(found.count % 3, 0)
            }
            // Pure noise, and a packet that is one huge length.
            for _ in 0..<500 { _ = Self.extract((0..<Int(1 + next() % 200)).map { _ in UInt8(truncatingIfNeeded: next()) }, carrier) }
        }
        _ = Self.extract([0xFF, 0xFF, 0xFF, 0xFF, 0x06, 0, 0, 0], .h264(nalLengthSize: 4))
    }

    func testPresenceCountsFieldsAndIgnoresNullsOnField2() {
        var presence = CaptionPresence()
        presence.add(triplets: pair + nulls + nulls)
        XCTAssertTrue(presence.hasField1)
        XCTAssertFalse(presence.hasField2, "null pairs on field 2 are not captions")
        presence.add(triplets: [0xFD, 0xC1, 0x42])
        XCTAssertTrue(presence.hasField2)
    }

    func testCarrierIsChosenFromTheStreamsExtradata() {
        XCTAssertEqual(CaptionCarrier.make(codecID: AV_CODEC_ID_H264, extradata: []), .h264(nalLengthSize: nil))
        XCTAssertEqual(CaptionCarrier.make(codecID: AV_CODEC_ID_H264, extradata: [1, 100, 0, 30, 0xFF, 0xE1, 0]), .h264(nalLengthSize: 4))
        XCTAssertEqual(CaptionCarrier.make(codecID: AV_CODEC_ID_H264, extradata: [1, 100, 0, 30, 0xFD, 0xE1, 0]), .h264(nalLengthSize: 2))
        XCTAssertEqual(CaptionCarrier.make(codecID: AV_CODEC_ID_MPEG2VIDEO, extradata: []), .mpeg2)
        XCTAssertNil(CaptionCarrier.make(codecID: AV_CODEC_ID_VP9, extradata: []))
    }
}

final class CaptionReorderTests: XCTestCase {
    private func t(_ n: UInt8) -> [UInt8] { [0xFC, n, n] }

    /// Decode order I P B B (display I B B P): entries come out in display order, and only once nothing can still overtake them.
    func testEntriesLeaveInPresentationOrder() {
        var buffer = CaptionReorderBuffer()
        var out: [Double] = []
        // (pts, dts) in frames of 0.1 s: I 0/-0.1… the decode times run one picture behind the display times of the first ones.
        let packets: [(pts: Double, dts: Double)] = [(0.3, 0.0), (0.6, 0.1), (0.4, 0.2), (0.5, 0.3), (0.9, 0.4), (0.7, 0.5), (0.8, 0.6)]
        for p in packets { out += buffer.push(time: p.pts, decodeTime: p.dts, triplets: t(1)).map(\.time) }
        out += buffer.drain().map(\.time)
        XCTAssertEqual(out, out.sorted())
        XCTAssertEqual(out.count, packets.count)
    }

    func testWithoutDecodeTimesOnlyTheWindowHoldsEntriesBack() {
        var buffer = CaptionReorderBuffer()
        var released = 0
        for i in 0..<40 { released += buffer.push(time: Double(i), decodeTime: nil, triplets: t(1)).count }
        XCTAssertEqual(released, 40 - CaptionReorderBuffer.window)
        XCTAssertEqual(buffer.drain().count, CaptionReorderBuffer.window)
    }

    func testPicturesWithoutCaptionsStillAdvanceTheRelease() {
        var buffer = CaptionReorderBuffer()
        XCTAssertTrue(buffer.push(time: 1.0, decodeTime: 0.5, triplets: t(1)).isEmpty)
        let ready = buffer.push(time: 2.0, decodeTime: 1.5, triplets: [])
        XCTAssertEqual(ready.map(\.time), [1.0])
    }
}

final class CaptionDecoderTests: CaptionCase {
    private func word(_ s: String) -> [[UInt8]] {
        var data = Array(s.utf8)
        if data.count % 2 == 1 { data.append(0) }
        return stride(from: 0, to: data.count, by: 2).map { [0xFC, Self.parity(data[$0]), data[$0 + 1] == 0 ? 0x80 : Self.parity(data[$0 + 1])] }
    }

    private func control(_ code: UInt8) -> [[UInt8]] { Array(repeating: [0xFC, Self.parity(0x14), Self.parity(code)], count: 2) }

    private func pac(row14: Bool) -> [[UInt8]] { Array(repeating: [0xFC, Self.parity(0x14), Self.parity(0x70)], count: 2) }

    /// A pop-on caption appears at the pair that flips it (the EOC), not at the pair that started writing it, and is cleared by the erase.
    func testPopOnCaptionAppearsWhenFlippedAndEndsWhenErased() throws {
        let decoder = try CaptionDecoder(field: 0)
        var pairs: [[UInt8]] = control(0x20) + control(0x2E) + pac(row14: true) + word("HELLO WORLD")
        let flipAt = pairs.count
        pairs += control(0x2F)
        let eraseAt = pairs.count + 20
        let track = SubtitleTrack()
        let frame = 1001.0 / 30000.0
        for (i, p) in pairs.enumerated() { track.add(decoder.decode(triplets: p, at: 5 + Double(i) * frame)) }
        XCTAssertTrue(track.cues(at: 5 + Double(flipAt - 2) * frame).isEmpty, "the caption was visible while still being written")
        let shown = track.cues(at: 5 + Double(flipAt + 3) * frame)
        XCTAssertEqual(shown.first?.text, "HELLO WORLD")
        XCTAssertEqual(try XCTUnwrap(shown.first).start, 5 + Double(flipAt) * frame, accuracy: 0.0005)
        track.add(decoder.decode(triplets: control(0x2C)[0], at: 5 + Double(eraseAt) * frame))
        XCTAssertTrue(track.cues(at: 5 + Double(eraseAt) * frame + 0.1).isEmpty, "the erase did not clear the caption")
    }

    func testFlushForgetsWhatWasOnScreen() throws {
        let decoder = try CaptionDecoder(field: 0)
        let pairs: [[UInt8]] = control(0x20) + control(0x2E) + pac(row14: true) + word("HI") + control(0x2F)
        for (i, p) in pairs.enumerated() { _ = decoder.decode(triplets: p, at: Double(i) * 0.0334) }
        decoder.flush()
        // After the flush an erase has nothing to clear and says nothing.
        XCTAssertTrue(decoder.decode(triplets: control(0x2C)[0], at: 5).isEmpty)
    }

    func testGarbageTripletsAreHarmless() throws {
        let decoder = try CaptionDecoder(field: 0)
        var seed: UInt64 = 4901
        for i in 0..<3000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let n = 1 + Int(seed >> 60) % 4
            var bytes: [UInt8] = []
            for _ in 0..<(n * 3) { seed = seed &* 6364136223846793005 &+ 1442695040888963407; bytes.append(UInt8(truncatingIfNeeded: seed >> 33)) }
            _ = decoder.decode(triplets: bytes, at: Double(i) * 0.0334)
        }
        XCTAssertTrue(decoder.decode(triplets: [1, 2], at: 1).isEmpty, "a packet that is not whole triplets gives nothing")
    }
}

// MARK: - Fixtures

final class CaptionFixtureTests: CaptionCase {
    private let carriers = ["cc-h264.ts", "cc-h264.mp4", "cc-hevc.mp4", "cc-mpeg2.ts"]

    func testEveryCarrierGivesTheScriptsCaptionsAtTheScriptsTimes() throws {
        let script = try expectedCaptions()
        for name in carriers {
            let result = try CaptionReader.read(url: fixture(name), field: 0)
            let offset = try firstPictureTime(name)
            XCTAssertEqual(result.cues.map { $0.text ?? "" }, script.map(\.text), name)
            for (cue, want) in zip(result.cues, script) {
                // A caption is shown on the picture that flips it and gone on the picture that erases it: one frame of slack.
                XCTAssertEqual(cue.start, want.start + offset, accuracy: 0.04, "\(name) start of \(want.text)")
                XCTAssertEqual(cue.end, want.end + offset, accuracy: 0.04, "\(name) end of \(want.text)")
            }
            XCTAssertEqual(result.statistics.packets, 150, name)
            XCTAssertEqual(result.statistics.packetsWithCaptions, 150, name)
        }
    }

    func testRollUpCaptionsGrowLineByLineAndScrollNeverBlank() throws {
        let result = try CaptionReader.read(url: fixture("cc-rollup.ts"), field: 0)
        let texts = result.cues.map { $0.text ?? "" }
        XCTAssertEqual(texts.last, "ROLL ONE\nROLL TWO\nROLL THREE")
        XCTAssertTrue(texts.contains("ROLL ONE"))
        // No gap between one window and the next (that is the flicker): every cue starts where the one before it ended.
        for (a, b) in zip(result.cues, result.cues.dropFirst()) { XCTAssertEqual(a.end, b.start, accuracy: 0.0005) }
        // Updates are spaced by the decoder's latency, not one per frame.
        XCTAssertLessThan(result.cues.count, 12)
    }

    func testAStreamWithOnlyNullPairsHasNoCuesButListsCC1() throws {
        let result = try CaptionReader.read(url: fixture("cc-none.ts"), field: 0)
        XCTAssertTrue(result.cues.isEmpty)
        let presence = try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-none.ts")))
        XCTAssertTrue(presence.hasField1)
        XCTAssertFalse(presence.hasField2)
    }

    func testPresenceOfCaptionsInTheStartOfEachFixture() throws {
        for name in carriers {
            let presence = try XCTUnwrap(CaptionDetector.scan(url: fixture(name)), name)
            XCTAssertTrue(presence.hasField1, name)
            XCTAssertFalse(presence.hasField2, name)
            XCTAssertEqual(presence.field1Data, 40, name)
        }
        // A file without captions in its pictures says nothing, and a codec that cannot carry them is not scanned.
        XCTAssertFalse(CaptionDetector.scan(url: fixture("pattern-h264-aac.mp4"))?.hasAny ?? false)
        XCTAssertNil(CaptionDetector.scan(url: fixture("pattern-vp9-opus.webm")))
    }

    func testRangeReadEndsWithTheCaptionAfterTheStartingPoint() throws {
        let script = try expectedCaptions()
        let offset = try firstPictureTime("cc-h264.ts")
        let result = try CaptionReader.read(url: fixture("cc-h264.ts"), field: 0, from: script[1].start - 0.5 + offset)
        // The read starts at the keyframe before the target (a transport stream may even start over), so earlier captions can come with it.
        XCTAssertEqual(result.cues.last?.text, script[1].text)
    }

    // MARK: Files

    func testSCCFileGivesTheScriptsCaptions() throws {
        let script = try expectedCaptions()
        let cues = try SubtitleFile.load(fixture("cc-captions.scc"))
        XCTAssertEqual(cues.map { $0.text ?? "" }, script.map(\.text))
        for (cue, want) in zip(cues, script) {
            XCTAssertEqual(cue.start, want.start, accuracy: 0.02)
            XCTAssertEqual(cue.end, want.end, accuracy: 0.02)
        }
    }

    func testMCCFileGivesTheScriptsCaptionsAtExactTimes() throws {
        let script = try expectedCaptions()
        let cues = try SubtitleFile.load(fixture("cc-captions.mcc"))
        XCTAssertEqual(cues.map { $0.text ?? "" }, script.map(\.text))
        for (cue, want) in zip(cues, script) {
            XCTAssertEqual(cue.start, want.start, accuracy: 0.005)
            XCTAssertEqual(cue.end, want.end, accuracy: 0.005)
        }
    }

    func testCaptionFilesAreSubtitleFiles() {
        XCTAssertTrue(SubtitleFile.extensions.contains("scc"))
        XCTAssertTrue(SubtitleFile.extensions.contains("mcc"))
        XCTAssertTrue(MediaTypes.isSubtitle(URL(fileURLWithPath: "/tmp/Movie.SCC")))
    }

    func testSameNameCaptionFilesAreFoundBesideTheVideo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-cc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("Show.mp4")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mp4"), to: video)
        try FileManager.default.copyItem(at: fixture("cc-captions.scc"), to: folder.appendingPathComponent("Show.scc"))
        try FileManager.default.copyItem(at: fixture("cc-captions.mcc"), to: folder.appendingPathComponent("Show.en.mcc"))
        XCTAssertEqual(SubtitleFile.siblings(of: video).map(\.lastPathComponent), ["Show.en.mcc", "Show.scc"])
    }

    /// The caption files are text a stranger can write: every truncation point and a few hundred seeded mutations load or fail, never crash or hang.
    func testMutatedCaptionFilesNeverCrashOrHang() throws {
        var seed: UInt64 = 4902
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-ccfuzz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = Date()
        for name in ["cc-captions.scc", "cc-captions.mcc", "cc-rollup.scc"] {
            let original = try Data(contentsOf: fixture(name))
            let ext = (name as NSString).pathExtension
            for i in 0..<120 {
                var bytes = [UInt8](original)
                switch i % 4 {
                case 0: bytes = Array(bytes.prefix(Int(next() % UInt64(bytes.count))))
                case 1: for _ in 0..<(1 + Int(next() % 8)) { bytes[Int(next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: next()) }
                case 2: bytes = bytes.map { $0 == 0x20 || $0 == 0x09 ? UInt8(truncatingIfNeeded: next()) : $0 }
                default: bytes += (0..<Int(next() % 4000)).map { _ in UInt8(truncatingIfNeeded: next()) }
                }
                let url = folder.appendingPathComponent("m\(i).\(ext)")
                try Data(bytes).write(to: url)
                _ = try? SubtitleFile.load(url)
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 60, "mutated caption files took too long")
    }
}

// MARK: - The engine

final class CaptionEngineTests: CaptionCase {
    private func engine(_ name: String) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        return engine
    }

    func testCaptionChannelIsListedAfterTheFirstSecondsAreScanned() throws {
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        XCTAssertNil(engine.subtitleTracks.first { $0.id == "cc:1" }?.disabledReason)
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id == "cc:1" })
        XCTAssertEqual(track.title, "Closed Captions (CC1)")
        XCTAssertNil(track.disabledReason)
        XCTAssertFalse(engine.subtitleTracks.contains { $0.id == "cc:3" }, "field 2 only sent nulls")
    }

    func testAFileWithoutCaptionsListsNone() throws {
        let engine = try engine("pattern-h264-aac.mkv")
        defer { engine.shutdown() }
        spin(1.5)
        XCTAssertFalse(engine.subtitleTracks.contains { $0.id.hasPrefix("cc:") })
    }

    func testSelectedCaptionsReachTheCueStoreAtTheirTimesWhilePlaying() throws {
        let script = try expectedCaptions()
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        engine.selectSubtitleTrack("cc:1")
        XCTAssertEqual(engine.selectedSubtitleTrackID, "cc:1")
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        engine.play()
        spin(8) { track.count >= 2 }
        let offset = try firstPictureTime("cc-h264.ts")
        XCTAssertEqual(track.cues(at: script[0].start + offset + 0.3).first?.text, script[0].text)
        XCTAssertTrue(track.cues(at: script[0].start + offset - 0.2).isEmpty)
        XCTAssertEqual(track.cues(at: script[1].start + offset + 0.2).first?.text, script[1].text)
        // The statistics say what the captions cost, and the video still decoded in hardware (no picture was touched).
        let line = try XCTUnwrap(engine.statistics().captions)
        XCTAssertTrue(line.hasPrefix("CC1"), line)
        XCTAssertEqual(engine.usesHardwareDecoding, true, "reading captions must not move the video off the zero-copy hardware path")
    }

    func testNothingIsParsedWhileNoChannelIsSelected() throws {
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        engine.play()
        spin(2)
        XCTAssertNil(engine.statistics().captions)
        XCTAssertNil(engine.captions.pump)
        XCTAssertEqual(engine.embeddedSubtitles?.count, 0)
    }

    func testSeekingIntoACaptionShowsItAndSeekingAwayClearsIt() throws {
        let script = try expectedCaptions()
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        engine.selectSubtitleTrack("cc:1")
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        let offset = try firstPictureTime("cc-h264.ts")
        let middle = (script[0].start + script[0].end) / 2 + offset
        engine.seek(to: middle)
        spin(5) { !track.cues(at: middle).isEmpty }
        XCTAssertEqual(track.cues(at: middle).first?.text, script[0].text, "a caption already on screen at the seek target must be shown")
        engine.seek(to: 0.2)
        spin(1)
        XCTAssertTrue(track.cues(at: 0.2).isEmpty)
    }

    func testOffRemovesTheCaptions() throws {
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        engine.selectSubtitleTrack("cc:1")
        engine.play()
        spin(4) { (engine.embeddedSubtitles?.count ?? 0) > 0 }
        engine.selectSubtitleTrack(nil)
        XCTAssertNil(engine.selectedSubtitleTrackID)
        XCTAssertEqual(engine.embeddedSubtitles?.count, 0)
        XCTAssertNil(engine.statistics().captions)
    }

    func testNegativeSubtitleDelayReadsCaptionsAhead() throws {
        let script = try expectedCaptions()
        let engine = try engine("cc-h264.ts")
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        engine.selectSubtitleTrack("cc:1")
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        engine.subtitleLookahead = 3
        spin(6) { track.count >= 2 }
        let offset = try firstPictureTime("cc-h264.ts")
        XCTAssertEqual(track.cues(at: script[1].start + offset + 0.2).first?.text, script[1].text, "the second caption must be in the store long before the clock reaches it")
        XCTAssertTrue(engine.statistics().captions?.contains("reading ahead") ?? false)
    }

    func testCaptionTrackInAMovieIsDecodedByTheCaptionDecoder() throws {
        let script = try expectedCaptions()
        let engine = try engine("cc-c608.mov")
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") })
        XCTAssertEqual(track.title, "Closed Captions")
        engine.selectSubtitleTrack(track.id)
        engine.play()
        spin(8) { (engine.embeddedSubtitles?.count ?? 0) >= 2 }
        let cues = engine.embeddedSubtitles?.all ?? []
        XCTAssertEqual(cues.first?.text, script[0].text)
        XCTAssertEqual(try XCTUnwrap(cues.first).start, script[0].start, accuracy: 0.05)
    }
}

// MARK: - Bitmap broadcast subtitles and streams this build cannot decode

final class BroadcastSubtitleTests: CaptionCase {
    private func engine(_ name: String) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        return engine
    }

    /// Fixtures/bitmap-dvbsub.ts: events at 0–1 s and 2–3 s (page time out 1 s; ffmpeg moves the first event of a stream to the start), a 200×60 picture (tools/make-dvb-fixtures.sh).
    func testDVBSubtitlesShowAsPicturesAtTheirTimes() throws {
        let engine = try engine("bitmap-dvbsub.ts")
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") && $0.isBitmapSubtitle }, "the DVB stream is not in the menu")
        XCTAssertTrue(track.title.contains("DVB"), track.title)
        XCTAssertNil(track.disabledReason)
        engine.selectSubtitleTrack(track.id)
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(8) { store.count >= 2 }
        let first = try XCTUnwrap(store.cues(at: 0.8).first, "no picture at 0.8 s")
        XCTAssertTrue(first.isBitmap)
        XCTAssertEqual(first.bitmaps.first?.rect.size, CGSize(width: 200, height: 60))
        XCTAssertEqual(first.canvasSize, CGSize(width: 720, height: 576), "a DVB stream without a display definition is 720×576")
        XCTAssertTrue(store.cues(at: 1.5).isEmpty, "the picture stayed after its end: \(store.all.map { "\($0.start)-\($0.end) bitmap=\($0.isBitmap)" })")
        XCTAssertEqual(store.cues(at: 2.8).count, 1)
    }

    func testXSUBSubtitlesInAnAVIShowAsPicturesAtTheirTimes() throws {
        let engine = try engine("bitmap-xsub.avi")
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") && $0.isBitmapSubtitle }, "the XSUB stream is not in the menu")
        engine.selectSubtitleTrack(track.id)
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(8) { store.count >= 2 }
        let first = try XCTUnwrap(store.cues(at: 1.5).first, "no picture at 1.5 s")
        XCTAssertTrue(first.isBitmap)
        XCTAssertEqual(first.canvasSize, CGSize(width: 320, height: 180))
        XCTAssertEqual(store.cues(at: 3.5).count, 1)
    }

    func testDVDSubtitlesInMatroskaStillShow() throws {
        let engine = try engine("bitmap-dvdsub.mkv")
        defer { engine.shutdown() }
        engine.selectSubtitleTrack("s:2")
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(6) { store.count >= 1 }
        XCTAssertTrue(store.cues(at: 3).first?.isBitmap ?? false)
    }

    /// A Teletext stream is in the menu and can be chosen (Reel decodes it itself). The lane P fixture carries junk data units: nothing shows, nothing breaks.
    func testTeletextIsListedAndCanBeChosenButTheJunkFixtureShowsNothing() throws {
        let engine = try engine("cc-teletext.ts")
        defer { engine.shutdown() }
        let teletext = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") }, "the Teletext stream is missing from the menu")
        XCTAssertNil(teletext.disabledReason)
        XCTAssertTrue(teletext.title.contains("Teletext"), teletext.title)
        XCTAssertFalse(teletext.title.contains("not supported"), teletext.title)
        engine.selectSubtitleTrack(teletext.id)
        XCTAssertEqual(engine.selectedSubtitleTrackID, teletext.id)
        // The picture and sound keep playing.
        engine.play()
        spin(2) { engine.currentTime > 0.5 }
        XCTAssertGreaterThan(engine.currentTime, 0.4)
    }

    /// No libzvbi and no ARIB library in this FFmpeg: the evidence behind the notice.
    func testThisFFmpegHasNoTeletextOrARIBDecoder() {
        for name in ["dvb_teletext", "arib_caption"] {
            let descriptor = avcodec_descriptor_get_by_name(name)
            XCTAssertNotNil(descriptor, name)
            if let descriptor { XCTAssertNil(avcodec_find_decoder(descriptor.pointee.id), "\(name) now has a decoder: drop the notice and wire it up") }
        }
        XCTAssertNotNil(avcodec_find_decoder(AV_CODEC_ID_DVB_SUBTITLE))
        XCTAssertNotNil(avcodec_find_decoder(AV_CODEC_ID_XSUB))
        XCTAssertNotNil(avcodec_find_decoder(AV_CODEC_ID_DVD_SUBTITLE))
        XCTAssertNotNil(avcodec_find_decoder(AV_CODEC_ID_HDMV_PGS_SUBTITLE))
        XCTAssertNotNil(avcodec_find_decoder(AV_CODEC_ID_EIA_608))
    }

    /// What AVPlayer offers by itself for captions in MP4 and QuickTime files shows in the same menu through the native engine.
    func testSystemCaptionOptionsReachTheSameMenu() async throws {
        for (name, expected) in [("cc-h264.mp4", "Transcribed"), ("cc-c608.mov", "Closed Captions")] {
            let engine = NativeEngine(url: fixture(name), info: nil)
            engine.load()
            var tracks: [TrackOption] = []
            for _ in 0..<200 where tracks.isEmpty {
                tracks = engine.subtitleTracks
                if tracks.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            }
            XCTAssertTrue(tracks.contains { $0.title.contains(expected) }, "\(name): \(tracks.map(\.title))")
            engine.shutdown()
        }
    }
}
