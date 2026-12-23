import XCTest
@testable import Reel

/// Lane O3, audit finding 14: when Convert for AirPlay finishes, the copy takes over only the window that still shows the film it was made from.
@MainActor
final class HuntO3AirPlayTests: XCTestCase {
    private final class Waiting: AirPlayPreparing {
        var unavailableReason: String? { nil }
        let copy: URL
        var finish: CheckedContinuation<Void, Never>?
        init(copy: URL) { self.copy = copy }
        func prepareAirPlayCopy(of source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            await withCheckedContinuation { finish = $0 }
            return copy
        }
    }

    private var scratch: URL!
    private var previous: (any AirPlayPreparing)?
    private var film: URL!
    private var other: URL!
    private var provider: Waiting!

    override func setUpWithError() throws {
        scratch = try X5.scratch("o3airplay")
        film = scratch.appendingPathComponent("film.mp4"); other = scratch.appendingPathComponent("other.mp4")
        let copy = scratch.appendingPathComponent("film AirPlay.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", film.path])
        try FileManager.default.copyItem(at: film, to: other)
        try FileManager.default.copyItem(at: film, to: copy)
        previous = AirPlayPreparation.provider
        provider = Waiting(copy: copy)
        AirPlayPreparation.provider = provider
    }

    override func tearDownWithError() throws {
        AirPlayPreparation.provider = previous
        try? FileManager.default.removeItem(at: scratch)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func converting() async -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(film, autoplay: false)
        await spin(15) { model.status == .ready }
        AirPlayActions.convertForAirPlay(model)
        await spin(5) { self.provider.finish != nil }
        XCTAssertNotNil(provider.finish)
        return model
    }

    private func complete() async {
        provider.finish?.resume(); provider.finish = nil
        await spin(5) { !AirPlayConversion.shared.isRunning }
        await spin(1.5)
    }

    func testTheCopyDoesNotCutOffAnotherFilm() async throws {
        let model = await converting()
        defer { model.shutdown() }
        model.open(other, autoplay: false)
        await spin(10) { model.status == .ready }
        await complete()
        XCTAssertEqual(model.url, other)
        XCTAssertNotNil(model.hud?.text, "the owner is told the copy is ready")
    }

    func testTheCopyDoesNotStartInAClosedWindow() async throws {
        let model = await converting()
        model.shutdown()
        await complete()
        XCTAssertEqual(model.url, film, "nothing may be opened in a window that is gone")
    }

    func testAWindowStillOnTheFilmMovesToTheCopyWhereItIsNow() async throws {
        let model = await converting()
        defer { model.shutdown() }
        model.seek(to: 12)
        await complete()
        await spin(10) { model.url == self.provider.copy && model.status == .ready }
        await spin(1)
        XCTAssertEqual(model.url, provider.copy)
        // It plays on from there while the test waits; the start of the conversion was near 0.
        XCTAssertGreaterThan(model.currentTime, 11.5, "it must not jump back to where the conversion started")
        XCTAssertLessThan(model.currentTime, 17)
    }

    func testAClosedWindowsPlayerIsNotKeptAlive() async throws {
        var model: PlayerModel? = await converting()
        weak let held = model
        model?.shutdown()
        model = nil
        await spin(3) { held == nil }
        XCTAssertNil(held, "the running conversion keeps the closed window's player alive")
        await complete()
    }
}
