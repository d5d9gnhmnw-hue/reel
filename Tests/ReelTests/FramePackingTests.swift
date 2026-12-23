import XCTest
@testable import Reel

/// The frame packing arrangement SEI of H.264 and HEVC: 3D files that say so only inside the stream.
@MainActor
final class FramePackingTests: XCTestCase {
    /// An H.264 SEI NAL carrying a frame packing arrangement: id 0, not cancelled, `type`, no quincunx, `interpretation`.
    private func sei(type: Int, interpretation: Int, cancel: Int = 0, hevc: Bool = false) -> [UInt8] {
        // ue(0) = "1", cancel u(1), type u(7), quincunx u(1), interpretation u(6), then padding to bytes.
        var bits = "1" + String(cancel) + String(type, radix: 2).leftPad(7) + "0" + String(interpretation, radix: 2).leftPad(6)
        bits += "10000"                                           // reserved bits and the end of the payload
        while bits.count % 8 != 0 { bits += "0" }
        var payload: [UInt8] = stride(from: 0, to: bits.count, by: 8).map { UInt8(bits[bits.index(bits.startIndex, offsetBy: $0)..<bits.index(bits.startIndex, offsetBy: $0 + 8)], radix: 2)! }
        let message: [UInt8] = [45, UInt8(payload.count)] + payload
        payload = message + [0x80]
        return (hevc ? [UInt8(39 << 1), 1] : [0x06]) + payload
    }

    func testSideBySideAndTopBottomAreRead() {
        for hevc in [false, true] {
            let sbs = FramePackingSEI.arrangement(inNAL: ArraySlice(sei(type: 3, interpretation: 1, hevc: hevc)), hevc: hevc)
            XCTAssertEqual(sbs, FramePackingSEI.Arrangement(kind: .sideBySide, rightFirst: false), "hevc \(hevc)")
            let tb = FramePackingSEI.arrangement(inNAL: ArraySlice(sei(type: 4, interpretation: 2, hevc: hevc)), hevc: hevc)
            XCTAssertEqual(tb, FramePackingSEI.Arrangement(kind: .topBottom, rightFirst: true), "right eye first, hevc \(hevc)")
        }
    }

    func testOtherArrangementsAndCancelledMessagesGiveNoLayout() {
        XCTAssertEqual(FramePackingSEI.arrangement(inNAL: ArraySlice(sei(type: 5, interpretation: 0)), hevc: false)?.kind, .other, "temporal interleaving is not packed")
        XCTAssertNil(FramePackingSEI.arrangement(inNAL: ArraySlice(sei(type: 3, interpretation: 1, cancel: 1)), hevc: false), "a cancelled message")
        XCTAssertNil(FramePackingSEI.arrangement(inNAL: ArraySlice([0x65, 1, 2, 3, 4]), hevc: false), "a picture NAL is not an SEI")
        XCTAssertNil(FramePackingSEI.arrangement(inNAL: ArraySlice([UInt8](repeating: 0xFF, count: 40)), hevc: false), "junk")
        XCTAssertNil(FramePackingSEI.arrangement(inNAL: ArraySlice([0x06]), hevc: false), "an empty SEI")
    }

    func testNALUnitsAreFoundInBothPacketLayouts() {
        let nal = sei(type: 3, interpretation: 1)
        let prefixed: [UInt8] = [0, 0, 0, UInt8(nal.count)] + nal + [0, 0, 0, 3, 0x65, 1, 2]
        XCTAssertEqual(FramePackingSEI.nalUnits(in: prefixed, lengthSize: 4).count, 2)
        let annexB: [UInt8] = [0, 0, 0, 1] + nal + [0, 0, 1, 0x65, 1, 2]
        XCTAssertEqual(FramePackingSEI.nalUnits(in: annexB, lengthSize: 4).count, 2)
        XCTAssertTrue(FramePackingSEI.nalUnits(in: [1, 2, 3], lengthSize: 4).isEmpty)
        XCTAssertTrue(FramePackingSEI.nalUnits(in: [0, 0, 0, 200, 1, 2, 3, 4, 5], lengthSize: 4).isEmpty, "a length that runs past the packet")
        XCTAssertEqual(FramePackingSEI.unescaped(ArraySlice([0, 0, 3, 1, 0, 0, 3, 0, 0, 3])), [0, 0, 1, 0, 0, 0, 0])
    }

    func testRealFilesAreDetectedFromTheirStream() throws {
        let sbs = ProjectionDetector.detect(url: try ProjectionDetectionTests.fixture("fp-sbs-h264.mp4"), width: 640, height: 180)
        XCTAssertEqual(sbs.setup.layout, .sideBySide)
        XCTAssertTrue(sbs.source?.contains("frame packing SEI") ?? false, "\(String(describing: sbs.source))")
        let tb = ProjectionDetector.detect(url: try ProjectionDetectionTests.fixture("fp-tb-h264.mkv"), width: 320, height: 360)
        XCTAssertEqual(tb.setup.layout, .topBottom)
        let hevc = ProjectionDetector.detect(url: try ProjectionDetectionTests.fixture("fp-sbs-hevc.mp4"), width: 640, height: 180)
        XCTAssertEqual(hevc.setup.layout, .sideBySide, "HEVC carries the message in a prefix SEI")
        let none = ProjectionDetector.detect(url: try ProjectionDetectionTests.fixture("fp-none-h264.mp4"), width: 640, height: 180)
        XCTAssertFalse(none.found, "a flat file with no message stays flat")
        XCTAssertEqual(none.setup.layout, .mono)
    }

    func testTheScanReadsFewPacketsAndStaysFast() throws {
        let url = try ProjectionDetectionTests.fixture("fp-none-h264.mp4")
        let start = Date()
        for _ in 0..<20 { _ = ProjectionDetector.detect(url: url, width: 640, height: 180) }
        XCTAssertLessThan(Date().timeIntervalSince(start) / 20, 0.25, "a flat file's detection (container tags, then the first packets) is a quick background job")
    }

    // MARK: In the player

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func opened(_ name: String, detects: Bool = true) throws -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false; prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        model.open(try ProjectionDetectionTests.fixture(name), autoplay: false)
        spin(15) { model.status == .ready && (!detects || model.projection.detection.source != nil) }
        if !detects { spin(1.0) }
        try reelSkipUnless(model.status == .ready, "\(name) did not open")
        return model
    }

    /// A 3D file that says so only inside its stream: one eye (the left) shows, at one eye's shape, with the layout named as detected and
    /// changeable in the menu; anaglyph carries its note; swapping the eyes takes the other half.
    func testAFramePackedFileShowsOneEyeAtItsOwnShapeAndTheLayoutCanBeChanged() throws {
        let model = try opened("fp-sbs-h264.mp4"); defer { model.shutdown() }
        let p = model.projection
        XCTAssertEqual(p.setup.layout, .sideBySide)
        XCTAssertEqual(p.setup.view, .leftEye, "one eye by default")
        XCTAssertTrue(p.isActive)
        XCTAssertEqual(model.naturalSize.width / model.naturalSize.height, 320.0 / 180.0, accuracy: 0.02, "the window has the shape of one eye (a 640x180 frame holds two 320x180 halves)")
        XCTAssertTrue(p.statisticsRows.contains { $0.label == "Projection" && $0.value.contains("frame packing SEI") }, "\(p.statisticsRows)")
        // The source layout is overridable: top and bottom, then back to what was detected.
        p.choose(layout: .topBottom)
        XCTAssertEqual(p.setup.layout, .topBottom)
        p.useDetected()
        XCTAssertEqual(p.setup.layout, .sideBySide)
        p.choose(view: .anaglyphRedCyan)
        XCTAssertTrue(p.statisticsRows.contains { $0.value.contains("not color-accurate") }, "anaglyph says it is not color-accurate: \(p.statisticsRows)")
        p.choose(view: .leftEye)
        p.toggleSwapEyes()
        XCTAssertTrue(p.setup.swapEyes)
    }

    func testAFlatFileWithoutTheMessageStaysFlat() throws {
        let model = try opened("fp-none-h264.mp4", detects: false); defer { model.shutdown() }
        XCTAssertFalse(model.projection.isActive)
        XCTAssertEqual(model.projection.setup.layout, .mono)
    }
}

private extension String {
    func leftPad(_ n: Int) -> String { String(repeating: "0", count: max(0, n - count)) + self }
}
