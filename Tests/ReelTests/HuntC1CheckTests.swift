import CFFmpeg
import XCTest
@testable import Reel

/// What the check of lane C1 added: a slider dragged over its neutral place on a Dolby Vision clip, ordinary films converted to standard range,
/// and Remove Black Bars on Dolby Vision profile 5.
@MainActor
final class HuntC1CheckTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func open(_ name: String) throws -> PlayerModel {
        let url = root.appendingPathComponent("Fixtures/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "dv fixture missing")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return model
    }

    /// Each change between the two decoders is a short stop of picture and sound; the neutral place under a moving slider is not worth two of them.
    func testASliderDraggedOverItsNeutralPlaceDoesNotChangeDecoders() throws {
        let model = try open("dv-p81-rpu.mkv")
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        func path() -> VideoPath { engine.hdrStatus.dynamic.path }
        model.setPicture(.with { $0.contrast = 0.98 })
        XCTAssertNotEqual(path(), .systemDolbyVision)
        model.setPicture(PictureAdjustments())
        XCTAssertNotEqual(path(), .systemDolbyVision, "the slider is only passing")
        XCTAssertNil(engine.pictureStage.current, "but nothing is applied there")
        model.setPicture(.with { $0.contrast = 1.02 })
        spin(1) { path() == .systemDolbyVision }
        XCTAssertNotEqual(path(), .systemDolbyVision, "it moved on: no change is left waiting")
        model.resetPicture()
        spin(3) { path() == .systemDolbyVision }
        XCTAssertEqual(path(), .systemDolbyVision, "at rest, Dolby Vision comes back")
        model.resetPicture()
        model.setPicture(.with { $0.contrast = 1.1 })
        model.resetPicture()
        model.shutdown()
        spin(0.7)
        XCTAssertEqual(engine.lateStartAttempts, 0, "a closed video is not started again")
    }

    private func headroom(maxCLL: UInt32? = nil, mastering: AVRational? = nil) throws -> Double {
        var owner = av_frame_alloc()
        defer { av_frame_free(&owner) }
        let frame = try XCTUnwrap(owner)
        if let maxCLL { try XCTUnwrap(av_content_light_metadata_create_side_data(frame)).pointee.MaxCLL = maxCLL }
        if let mastering {
            let display = try XCTUnwrap(av_mastering_display_metadata_create_side_data(frame))
            display.pointee.max_luminance = mastering
            display.pointee.has_luminance = 1
        }
        return ColorStage.sourceHeadroom(frame)
    }

    /// Films made for 1000 nits, HLG and films that state nothing convert exactly as in 1.0.3 (1000 / 203); only what states more is limited to that.
    func testOrdinaryFilmsConvertAsBefore() throws {
        let ordinary = 1000.0 / 203
        XCTAssertEqual(try headroom(), ordinary, accuracy: 1e-9)
        XCTAssertEqual(try headroom(maxCLL: 0), ordinary, accuracy: 1e-9)
        XCTAssertEqual(try headroom(maxCLL: 1000, mastering: AVRational(num: 4000, den: 1)), ordinary, accuracy: 1e-9)
        XCTAssertEqual(try headroom(mastering: AVRational(num: 10_000_000, den: 10_000)), ordinary, accuracy: 1e-9)
        XCTAssertEqual(try headroom(maxCLL: 600), 600.0 / 203, accuracy: 1e-9)
        XCTAssertEqual(try headroom(maxCLL: 120), 1.5, accuracy: 1e-9)
        for bright: UInt32 in [4000, 10_000, 65_535] { XCTAssertEqual(try headroom(maxCLL: bright), ordinary, accuracy: 1e-9) }
        XCTAssertEqual(try headroom(mastering: AVRational(num: 4000, den: 1)), ordinary, accuracy: 1e-9)
        for nonsense in [AVRational(num: 0, den: 1), AVRational(num: 5, den: 0), AVRational(num: -1000, den: 1)] {
            XCTAssertEqual(try headroom(mastering: nonsense), ordinary, accuracy: 1e-9)
        }
    }

    /// No picture is shown from profile 5 in MKV, but bars can still be measured in one.
    func testRemoveBlackBarsStillLooksAtProfileFiveInMKV() throws {
        let model = try open("dv-p5-tagged.mkv")
        model.detectBlackBars()
        spin(20) { if case .said = model.barDetection { true } else { false } }
        guard case .said(let answer) = model.barDetection else { return XCTFail("no answer") }
        XCTAssertFalse(answer.contains("too dark"), answer)
        model.shutdown()
    }
}
