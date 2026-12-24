import XCTest
@testable import Reel

/// A download that stopped coming while it was being watched, and then the Mac sleeps or its sound output changes: the film goes on standing where it stands.
@MainActor
final class HuntM9SleepTests: XCTestCase {
    private var folder: URL?

    override func tearDown() async throws {
        SleepTimer.shared.start(nil)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// A film half downloaded, whose writer has written a little more and stopped; playing has come to the edge and stands there.
    private func standing(_ name: String, _ ext: String = "mkv", timer: Bool = false) async throws -> (model: PlayerModel, url: URL, rest: () throws -> Void) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch(name)
        self.folder = folder
        let whole = try Fixtures.make("ma-stall.\(ext)", P8.film + (ext == "mp4" ? ["-movflags", "+faststart"] : []), seconds: 60)
        let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("film.\(ext)")
        let half = data.count / 2, stop = half + data.count / 20
        try data.prefix(half).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        let writer = Task.detached {
            var at = half
            while at < stop {
                let end = min(stop, at + data.count / 600)
                try? file.write(contentsOf: data[at..<end])
                at = end
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let model = P8.model()
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        await writer.value
        await P8.wait(3) { model.duration < 45 }
        model.seek(to: model.duration - 4)
        await P8.wait(5) { model.currentTime > 25 }
        if timer { SleepTimer.shared.start(.endOfVideo, in: model) }
        await P8.wait(20) { !model.playIsWanted }
        XCTAssertFalse(model.playIsWanted, "it stands")
        XCTAssertGreaterThan(model.currentTime, 25)
        XCTAssertGreaterThan(model.preferences.savedPosition(for: url) ?? 0, 20, "its place is kept")
        return (model, url, { try file.write(contentsOf: data[stop...]) })
    }

    private func sleepAndWake() async {
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        await P8.wait(1) { false }
        WorkspaceEventHub.shared.postForTesting(sleep: false)
    }

    /// So long that the writer counts as finished.
    private func quiet() async { await P8.wait(GrowthFollower.quietSeconds + 3) { false } }

    /// Play with nothing new: it stays where it is, and so does the place.
    private func playStays(_ model: PlayerModel, _ url: URL) async {
        model.togglePlayPause()
        var lowest = model.currentTime
        await P8.wait(4) { lowest = min(lowest, model.currentTime); return lowest < 20 }
        XCTAssertGreaterThan(lowest, 20, "Play went to the beginning of the film")
        model.pause()
        model.saveResumePoint()
        XCTAssertGreaterThan(model.preferences.savedPosition(for: url) ?? 0, 20, "its place was overwritten")
    }

    func testPlayAfterAnEveningWithoutASleep() async throws {
        let (model, url, _) = try await standing("m9-awake", timer: true)
        defer { model.shutdown() }
        await quiet()
        await playStays(model, url)
    }

    func testPlayAfterTheMacSlept() async throws {
        let (model, url, _) = try await standing("m9-slept", timer: true)
        defer { model.shutdown() }
        await sleepAndWake()
        await quiet()
        await playStays(model, url)
    }

    func testPlayAfterTheMacSleptWithAnMP4() async throws {
        let (model, url, _) = try await standing("m9-slept-mp4", "mp4", timer: true)
        defer { model.shutdown() }
        await sleepAndWake()
        await quiet()
        await playStays(model, url)
    }

    /// Headphones taken off, or another output chosen, while it stands.
    func testPlayAfterTheSoundOutputChanged() async throws {
        let (model, url, _) = try await standing("m9-output")
        defer { model.shutdown() }
        try XCTUnwrap(model.engine as? HybridEngine).handleAudioOutputConfigurationChanged()
        await quiet()
        await playStays(model, url)
    }

    /// The rest comes only after the writer was quiet long enough: one press of Play goes on.
    func testOnePressOfPlayGoesOnWhenTheRestCameLater() async throws {
        let (model, _, rest) = try await standing("m9-morning")
        defer { model.shutdown() }
        let stood = model.currentTime
        await sleepAndWake()
        await quiet()
        try rest()
        await P8.wait(2) { false }
        model.togglePlayPause()
        await P8.wait(10) { model.currentTime > stood + 1 || model.currentTime < 20 }
        XCTAssertGreaterThan(model.currentTime, stood + 1, "\(model.hud?.text ?? "no message"), playing \(model.isPlaying)")
    }

    /// The rest is there soon after the wake: that worked, and still does.
    func testPlayGoesOnWhenTheRestCameWithTheWake() async throws {
        let (model, _, rest) = try await standing("m9-rest", timer: true)
        defer { model.shutdown() }
        let stood = model.currentTime
        await sleepAndWake()
        try rest()
        await quiet()
        model.togglePlayPause()
        await P8.wait(10) { model.currentTime > stood + 1 || model.currentTime < 20 }
        XCTAssertGreaterThan(model.currentTime, stood + 1, "\(model.hud?.text ?? "no message"), playing \(model.isPlaying)")
    }

    /// A jump back while it stands ends the note: Play goes on from the new place.
    func testAJumpBackWhileItStands() async throws {
        let (model, _, _) = try await standing("m9-back")
        defer { model.shutdown() }
        await sleepAndWake()
        model.seek(to: 10)
        XCTAssertEqual((model.engine as? HybridEngine)?.readsOnAtPlay, false)
        await P8.wait(1) { false }
        model.togglePlayPause()
        await P8.wait(8) { model.currentTime > 11 }
        XCTAssertGreaterThan(model.currentTime, 11)
        XCTAssertLessThan(model.currentTime, 20)
    }
}
