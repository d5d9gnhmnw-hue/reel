import SwiftUI
import XCTest
@testable import Reel

/// Seams between the music lane and the 360 / 3D lane, and a layout fault found while folding them together.
@MainActor
final class IntegrationMusicVideoTests: XCTestCase {
    /// The gradient behind the control bar was a fixed 260 points tall, so a window shorter than that (the 200-point Mini Player) was laid
    /// out 260 points tall and the top of the page, or the control bar, was cut off.
    func testTheDimmingBehindTheControlsNeverMakesTheLayoutTallerThanTheWindow() {
        let tall = NSHostingController(rootView: VStack(spacing: 0) { Spacer(minLength: 0); ControlsDimming() })
        for height in [188.0, 200, 240] as [CGFloat] {
            let fit = tall.sizeThatFits(in: CGSize(width: 420, height: height))
            XCTAssertLessThanOrEqual(fit.height, height, "a \(Int(height))-point window must not be laid out \(Int(fit.height)) points tall")
        }
        XCTAssertEqual(tall.sizeThatFits(in: CGSize(width: 420, height: 800)).height, 800, accuracy: 0.5)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func open(_ model: PlayerModel, _ name: String) throws {
        let url = try ProjectionDetectionTests.fixture(name)
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && model.url == url }
        try reelSkipUnless(model.status == .ready, "\(name) did not open")
        spin(1.5)
    }

    /// A song never enters the projection path, whatever the menu or a remembered choice says; and the statistics panel never shows the
    /// projection rows and the music rows together, in either order of files.
    func testASongNeverEntersTheProjectionPathAndTheTwoSetsOfStatisticsRowsNeverMeet() throws {
        let saved = ProjectionMemory.defaults
        ProjectionMemory.defaults = MemoryDefaults()
        defer { ProjectionMemory.defaults = saved }
        let model = makeModel(); defer { model.shutdown() }
        try open(model, "tone.flac")
        XCTAssertTrue(model.isAudioOnly)
        XCTAssertFalse(model.projection.isActive)
        XCTAssertFalse(model.canChangeProjection)
        XCTAssertNotNil(model.projectionUnavailableReason, "the Projection menu says why it is off")
        XCTAssertTrue(model.projection.statisticsRows.isEmpty)
        XCTAssertFalse(model.musicStatisticsRows.isEmpty, "a song shows its music rows")
        // Even a choice forced in through the controller shows no projection row for a song.
        model.projection.choose(kind: .equirect360)
        XCTAssertFalse(model.projection.isActive)
        XCTAssertFalse(model.projection.isManual)
        XCTAssertTrue(model.projection.statisticsRows.isEmpty)
        XCTAssertFalse(model.musicStatisticsRows.isEmpty)
        // A 360 video next: its rows, never the music rows. Then a song again: music rows, no projection.
        try open(model, "proj-equirect360-sv3d.mp4")
        XCTAssertFalse(model.isAudioOnly)
        XCTAssertTrue(model.musicStatisticsRows.isEmpty, "a video shows no music rows")
        XCTAssertFalse(model.projection.statisticsRows.isEmpty)
        try open(model, "tone.flac")
        XCTAssertFalse(model.projection.isActive)
        XCTAssertTrue(model.projection.statisticsRows.isEmpty)
        XCTAssertFalse(model.musicStatisticsRows.isEmpty)
    }

    /// Every command that opens a file headlessly or in a real window must run on scratch state, never the owner's recents and settings.
    func testTheMusicAndProjectionDebugCommandsRunOnScratchState() {
        for flag in ["--music-info", "--music-energy", "--music-formats", "--music-snapshot", "--projection-live", "--projection-test", "--projection-bench", "--sync-subtitles"] {
            XCTAssertTrue(StateIsolation.isDebugRun(["Reel", flag, "x"]), "\(flag) must use scratch state")
        }
    }

    /// The title bar's document icon carries the file's name; a lowercase name such as "tone.flac" is not an SF Symbol name.
    func testAFileNameIsNotMistakenForASymbolName() {
        XCTAssertFalse(AccessibilityDump.looksLikeSymbolName("tone.flac"))
        XCTAssertFalse(AccessibilityDump.looksLikeSymbolName("clip.mkv"))
        XCTAssertTrue(AccessibilityDump.looksLikeSymbolName("backward.end.fill"))
        XCTAssertTrue(AccessibilityDump.looksLikeSymbolName("speaker.wave.2"))
    }

    /// Seed 4720 of the 360 soak: the run moved between the native engine (about 40 system threads) and the extended one (about 20, its 16
    /// decoder workers not counted), and the last quarter happened to hold more extended samples than the second. That is the mix, not growth.
    func testAThreadTrendIsJudgedWithinOneKindOfPlayback() {
        var series: [(value: Double, mix: String)] = []
        for i in 0..<48 {
            // second quarter (12...23) mostly native, last quarter (36...47) mostly extended, each kind flat
            let nativeShare = i < 24 ? 3 : 1
            let native = i % 4 < nativeShare
            let entry: (value: Double, mix: String) = native ? (41.0, "native/picture") : (19.0, "extended/picture")
            series.append(entry)
        }
        let lastMean: Double = series[36...].map(\.value).reduce(0, +) / 12
        let secondMean: Double = series[12..<24].map(\.value).reduce(0, +) / 12
        let plain = lastMean - secondMean
        XCTAssertLessThan(plain, -8, "the plain trend reads the mix as a change (\(plain))")
        XCTAssertEqual(ThreadOwners.trendByMix(series), 0, accuracy: 0.001, "like with like, nothing grew")
        // Real growth inside one kind is still found, whatever else the run did.
        var growing = series
        for i in 36..<48 where growing[i].mix == "native/picture" { growing[i].value += 12 }
        XCTAssertGreaterThan(ThreadOwners.trendByMix(growing), 8)
        // One kind only: the plain trend.
        let single: [(value: Double, mix: String)] = (0..<40).map { (value: $0 < 20 ? 30.0 : 45.0, mix: "native/picture") }
        XCTAssertEqual(ThreadOwners.trendByMix(single), 15, accuracy: 0.001)
        // Too few samples of a kind in a quarter: no verdict.
        let sparse: [(value: Double, mix: String)] = (0..<8).map { (value: Double($0 * 10), mix: "m\($0)") }
        XCTAssertEqual(ThreadOwners.trendByMix(sparse), 0)
    }
}
