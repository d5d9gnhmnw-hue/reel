import XCTest
@testable import Reel

/// Hunt X5, part 5: picture quality switching and seeking at the same time on the loopback HLS stub.
@MainActor
final class BugHuntX5HLSTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws {
        let dir = try HLSVariantTests.makeHLS()
        server = try StubServer()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            server.serve("/hls/\(name)", data: try Data(contentsOf: dir.appendingPathComponent(name)))
        }
    }
    override func tearDown() { server?.stop() }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    func testQualitySwitchesDuringASeekStormEndWithAPictureAtTheRightPlace() throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        defer { model.shutdown() }
        model.open(server.base("/hls/master.m3u8"), autoplay: true)
        spin(40) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        let variants = model.videoVariants
        XCTAssertEqual(variants.count, 2)
        let descriptorsBefore = X5.openDescriptors()
        var rng = SystemRandomNumberGenerator()
        let duration = max(1, model.duration)
        var switches = 0, seeks = 0
        let started = Date()
        for i in 0..<150 {
            switch Int.random(in: 0..<4, using: &rng) {
            case 0: model.selectVideoVariant(variants.randomElement(using: &rng)?.index); switches += 1
            case 1: model.selectVideoVariant(nil); switches += 1
            default: model.seek(to: Double.random(in: 0..<(duration - 0.5), using: &rng)); seeks += 1
            }
            if i % 7 == 0 { model.togglePlayPause() }
            spin(Double.random(in: 0.0...0.05, using: &rng))
        }
        if !model.playIsWanted { model.togglePlayPause() }
        // Settle: a final seek and a final variant; the engine must show a picture at that place.
        model.selectVideoVariant(variants.first?.index)
        model.seek(to: 3.0)
        spin(15) { abs(model.currentTime - 3) < 1.0 && model.isPlaying }
        XCTAssertEqual(model.currentTime, 3.0, accuracy: 1.5, "ended near the last seek")
        XCTAssertEqual(engine.currentVideoStreamIndex, variants.first?.index)
        spin(10) { engine.statistics().videoCodec?.contains("320×180") == true }
        XCTAssertTrue(engine.statistics().videoCodec?.contains("320×180") == true, engine.statistics().videoCodec ?? "nil")
        let t = model.currentTime
        spin(1.5)
        XCTAssertGreaterThan(model.currentTime, t + 0.5, "playback moves on after the storm")
        XCTAssertEqual(model.status, .ready, "the storm failed the session: \(model.status)")
        let after = X5.openDescriptors()
        print(String(format: "X5-HLS storm: %d seeks, %d quality switches in %.1f s; ended at %.2f s; descriptors %d → %d", seeks, switches, Date().timeIntervalSince(started), model.currentTime, descriptorsBefore, after))
        XCTAssertLessThanOrEqual(after, descriptorsBefore + 6, "descriptors grew")
    }
}
