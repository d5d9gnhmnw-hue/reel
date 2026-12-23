import XCTest
@testable import Reel

/// Hunt X6, area 5: Program switches in a storm, with seeks and pauses in between, on a generated two-program transport stream.
@MainActor
final class BugHuntX6ProgramStormTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testProgramSwitchesSeeksAndPausesInAStormEndConsistent() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("x6-two-programs.ts")
        if !FileManager.default.fileExists(atPath: url.path) {
            try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                "-f", "lavfi", "-i", "smptebars=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:v", "-map", "3:a",
                "-c:v", "mpeg2video", "-c:a", "mp2", "-program", "program_num=1:title=One:st=0:st=1", "-program", "program_num=2:title=Two:st=2:st=3", "-t", "12", "-f", "mpegts", url.path]), "ffmpeg could not build the fixture")
        }
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready && !model.audioTracks.isEmpty }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        model.togglePlayPause()
        var g = SystemRandomNumberGenerator()
        for _ in 0..<80 {
            switch Int.random(in: 0..<6, using: &g) {
            case 0, 1: model.selectProgram(Int.random(in: 1...2, using: &g))
            case 2: model.selectProgram([0, 3, -1, Int.max, Int.min, 99].randomElement(using: &g)!)
            case 3: model.seek(to: Double.random(in: 0...11, using: &g))
            case 4: model.togglePlayPause()
            default: spin(Double.random(in: 0...0.15, using: &g))
            }
            spin(Double.random(in: 0...0.05, using: &g))
        }
        spin(1)
        if case .failed(let why) = model.status { return XCTFail("failed in the storm: \(why)") }
        // Settle on a known program and make sure it plays.
        model.selectProgram(1)
        spin(4) { model.selectedProgram == 1 && model.audioTracks.map(\.id) == ["s:1"] }
        model.selectProgram(2)
        spin(4) { model.selectedProgram == 2 && model.audioTracks.map(\.id) == ["s:3"] }
        XCTAssertEqual(model.selectedProgram, 2)
        XCTAssertEqual(model.audioTracks.map(\.id), ["s:3"])
        XCTAssertEqual(model.info?.primaryVideo?.index, 2)
        if !model.playIsWanted { model.togglePlayPause() }
        model.seek(to: 1)
        let before = model.currentTime
        spin(6) { model.currentTime > before + 1 }
        XCTAssertGreaterThan(model.currentTime, before + 1, "playback is stuck after the storm")
        XCTAssertTrue(model.currentTime.isFinite)
    }
}
