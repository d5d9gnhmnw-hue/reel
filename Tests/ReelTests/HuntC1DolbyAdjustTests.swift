import XCTest
@testable import Reel

/// Video Adjustments on Dolby Vision with an HDR base layer (profile 8.1 and 8.4, which includes every iPhone HDR clip): the system's
/// Dolby Vision decoder hands pictures straight to the display, so while a slider is set the HDR base layer is decoded and adjusted instead.
@MainActor
final class HuntC1DolbyAdjustTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func makePrefs() -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.rememberTracks = true
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        prefs.carrySeriesChoices = false
        return prefs
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func mp4(_ source: String, _ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return try Fixtures.transcode(root.appendingPathComponent("Fixtures/\(source)"), to: name, ["-c", "copy", "-strict", "unofficial", "-tag:v", "hvc1"])
    }

    private func open(_ model: PlayerModel, _ url: URL) {
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
    }

    private func path(_ model: PlayerModel) -> VideoPath? { (model.engine as? HybridEngine)?.hdrStatus.dynamic.path }
    private func processed(_ model: PlayerModel) -> Int { (model.engine as? HybridEngine)?.pictureStage.report.processedFrames ?? 0 }

    /// The finding: an iPhone-style clip on the native engine; one slider restarted it in the extended engine where nothing changed.
    func testASliderOnADolbyVisionMP4ReachesThePictureAndCanBeReset() throws {
        let url = try mp4("dv-p84-rpu.mkv", "c1-dv84.mp4")
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertNil(model.pictureUnavailableReason)
        model.setPicture(.with { $0.contrast = 1.2 })
        spin(15) { model.engineKind == .extended && model.status == .ready }
        XCTAssertEqual(model.engineKind, .extended)
        model.play()
        spin(10) { processed(model) > 2 }
        XCTAssertGreaterThan(processed(model), 2, "the slider has to reach the picture")
        if let r = (model.engine as? HybridEngine)?.pictureStage.report { print("HuntC1Dolby stage \(r.format) \(r.averageGPUMilliseconds) ms of GPU a frame") }
        XCTAssertNil(model.pictureUnavailableReason, "the panel stays usable")
        XCTAssertNotEqual(path(model), .systemDolbyVision)
        let status = try XCTUnwrap(model.engine as? HybridEngine).hdrStatus
        XCTAssertEqual(status.format, .hlg, "an HDR file stays HDR: the HLG base layer is shown")
        XCTAssertTrue(model.videoProcessingStatisticsText.contains("Dolby Vision is off"), model.videoProcessingStatisticsText)
        model.pause()
        model.resetPicture()
        model.play()
        spin(10) { path(model) == .systemDolbyVision }
        XCTAssertEqual(path(model), .systemDolbyVision, "neutral again: Dolby Vision comes back")
        XCTAssertNil(model.pictureUnavailableReason)
        model.shutdown()
    }

    func testARememberedSliderAppliesWhenTheClipIsOpenedAgain() throws {
        let url = try mp4("dv-p81-rpu.mkv", "c1-dv81.mp4")
        let prefs = makePrefs()
        let first = PlayerModel(preferences: prefs)
        open(first, url)
        first.setPicture(.with { $0.saturation = 0.4 })
        first.rememberVideo()
        first.shutdown()
        let model = PlayerModel(preferences: prefs)
        open(model, url)
        XCTAssertEqual(model.engineKind, .extended)
        model.play()
        spin(10) { processed(model) > 2 }
        XCTAssertGreaterThan(processed(model), 2)
        model.shutdown()
    }

    func testSwitchingBetweenTheTwoPathsKeepsTheTime() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: root.appendingPathComponent("Fixtures/dv-p81-rpu.mkv").path), "dv fixture missing")
        let model = PlayerModel(preferences: makePrefs())
        open(model, root.appendingPathComponent("Fixtures/dv-p81-rpu.mkv"))
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        spin(5) { path(model) == .systemDolbyVision }
        let target = model.duration / 2
        engine.seek(to: target)
        spin(3)
        model.setPicture(.with { $0.contrast = 1.3 })
        spin(2)
        XCTAssertEqual(engine.currentTime, target, accuracy: 0.3)
        XCTAssertNotEqual(path(model), .systemDolbyVision)
        model.setPictureOn(false)
        spin(2)
        XCTAssertEqual(engine.currentTime, target, accuracy: 0.3)
        XCTAssertEqual(path(model), .systemDolbyVision, "the bypass shows the file as it is")
        XCTAssertFalse(model.videoProcessingStatisticsText.contains("Dolby Vision is off"), model.videoProcessingStatisticsText)
        model.shutdown()
    }

    /// The panel and the menu keep Reset on whenever something is set, also for a video that cannot be adjusted.
    func testASetLookCanAlwaysBeReset() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: root.appendingPathComponent("Fixtures/dv-p5-tagged.mkv").path), "dv fixture missing")
        let prefs = makePrefs()
        prefs.pictureForEveryVideo = true
        prefs.everyVideoPicture = .with { $0.contrast = 1.2 }
        let model = PlayerModel(preferences: prefs)
        open(model, root.appendingPathComponent("Fixtures/dv-p5-tagged.mkv"))
        XCTAssertNotNil(model.pictureUnavailableReason)
        XCTAssertTrue(model.canResetPicture)
        model.resetPicture()
        XCTAssertTrue(model.look.picture.isNeutral)
        XCTAssertFalse(model.canResetPicture)
        model.shutdown()
    }

    /// Profile 8.2 has a standard-range picture underneath: adjusting that would turn an HDR picture into SDR, so it says so instead.
    func testDolbyVisionOverAStandardRangePictureIsNotAdjusted() throws {
        let url = root.appendingPathComponent("Fixtures/dv-p81-rpu.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "dv fixture missing")
        var info = try MediaProbe.probe(url)
        XCTAssertNil(PlayerModel.pictureStageRefusal(info), "8.1 can be adjusted")
        let video = try XCTUnwrap(info.streams.firstIndex { $0.index == info.primaryVideo?.index })
        info.streams[video].hdr.dolbyVisionCompatibility = 2
        XCTAssertEqual(PlayerModel.pictureStageRefusal(info), "This Dolby Vision video has no HDR picture underneath to adjust")
    }
}
