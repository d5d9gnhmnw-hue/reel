import XCTest
@testable import Reel

/// Lane R's ReplayGain track / album choice feeds Normalize Volume, the one place a loudness tag is applied.
@MainActor
final class ReplayGainNormalizeTests: XCTestCase {
    private let tags = ["REPLAYGAIN_TRACK_GAIN": "-6.50 dB", "REPLAYGAIN_ALBUM_GAIN": "-3.25 dB"]

    func testTheModePicksTheTagNormalizeVolumeReads() {
        let track = LoudnessTags.parse(tags, mode: .track)
        XCTAssertEqual(track?.lufs ?? 0, -18 + 6.5, accuracy: 1e-9)
        XCTAssertEqual(track?.source, "ReplayGain tag")
        let album = LoudnessTags.parse(tags, mode: .album)
        XCTAssertEqual(album?.lufs ?? 0, -18 + 3.25, accuracy: 1e-9)
        XCTAssertEqual(album?.source, "ReplayGain album tag")
        XCTAssertEqual(LoudnessTags.parse(tags)?.lufs ?? 0, -18 + 6.5, accuracy: 1e-9, "track is the default, as before")
    }

    func testAMissingKindFallsBackToTheOtherOne() {
        XCTAssertEqual(LoudnessTags.parse(["replaygain_track_gain": "-2 dB"], mode: .album)?.lufs ?? 0, -16, accuracy: 1e-9)
        XCTAssertEqual(LoudnessTags.parse(["replaygain_album_gain": "-2 dB"], mode: .track)?.lufs ?? 0, -16, accuracy: 1e-9)
        // R128 tags follow the same choice (Q7.8: -768 = -3 dB, -256 = -1 dB).
        XCTAssertEqual(LoudnessTags.parse(["r128_track_gain": "-768", "r128_album_gain": "-256"], mode: .album)?.lufs ?? 0, -22, accuracy: 1e-9)
        XCTAssertEqual(LoudnessTags.parse(["r128_track_gain": "-768", "r128_album_gain": "-256"], mode: .track)?.lufs ?? 0, -20, accuracy: 1e-9)
    }

    func testTheScannerReadsTheChosenTagFromARealFile() throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reel-rg-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "sine=frequency=997:sample_rate=48000", "-t", "3", "-c:a", "flac",
                       "-metadata", "REPLAYGAIN_TRACK_GAIN=-6.50 dB", "-metadata", "REPLAYGAIN_ALBUM_GAIN=-3.25 dB", "-y", url.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let track = try LoudnessScanner(url: url, streamIndex: nil, tagMode: .track).run()
        XCTAssertEqual(track.tag?.lufs ?? 0, -18 + 6.5, accuracy: 1e-6)
        let album = try LoudnessScanner(url: url, streamIndex: nil, tagMode: .album).run()
        XCTAssertEqual(album.tag?.lufs ?? 0, -18 + 3.25, accuracy: 1e-6)
        XCTAssertTrue(album.blocks.isEmpty, "a tagged file is not scanned")
    }

    func testTheChoiceIsInTheAudioPaneNextToNormalizeVolume() throws {
        let audio = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/AudioSettingsPane.swift"), encoding: .utf8)
        XCTAssertTrue(audio.contains("ReplayGainModeRow"))
        let settings = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(settings.contains("ReplayGainModeRow"), "one row, in one place")
    }
}

/// Video Adjustments, rotate, flip and crop stay off for every picture the projection view draws, including lane R's newer modes.
final class ProjectionNewModesRuleTests: XCTestCase {
    func testEveryNonFlatOrThreeDSetupRendersThroughTheProjectionView() {
        for kind in ProjectionKind.allCases where kind != .flat {
            XCTAssertTrue(ProjectionSetup(kind: kind).rendersThroughProjection, "\(kind.title)")
        }
        for layout in [StereoLayout.sideBySide, .topBottom] {
            XCTAssertTrue(ProjectionSetup(kind: .flat, layout: layout).rendersThroughProjection, "\(layout.title)")
        }
        XCTAssertTrue(ProjectionSetup(kind: .flat, layout: .multiView, view: .rightEye).rendersThroughProjection, "Two Views")
        XCTAssertFalse(ProjectionSetup.flat.rendersThroughProjection)
    }
}
