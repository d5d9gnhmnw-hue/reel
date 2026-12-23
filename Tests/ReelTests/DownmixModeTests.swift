import XCTest
@testable import Reel

/// Audio ▸ Downmix: Stereo, Dolby Surround-Compatible and Night, measured on a 5.1 file with sound in one rear channel only.
final class DownmixModeTests: XCTestCase {
    private func rearOnly() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("downmix-rear-only.wav")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-y", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1", "-af", "pan=5.1|BL=c0", "-c:a", "pcm_s16le", url.path]
        p.standardError = Pipe(); p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
        return url
    }

    private func left(_ s: [Float]) -> [Float] { stride(from: 0, to: s.count - 1, by: 2).map { s[$0] } }
    private func right(_ s: [Float]) -> [Float] { stride(from: 1, to: s.count, by: 2).map { s[$0] } }
    private func rms(_ s: [Float]) -> Double { sqrt(s.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, s.count))) }
    private func correlation(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in 0..<n { ab += Double(a[i] * b[i]); aa += Double(a[i] * a[i]); bb += Double(b[i] * b[i]) }
        return ab / max(1e-12, (aa * bb).squareRoot())
    }

    func testPlainStereoPutsALeftRearSoundOnTheLeftOnly() throws {
        let probe = try AudioOutputTests.probe(try rearOnly(), preferStereo: true)
        XCTAssertEqual(probe.channels, 2)
        XCTAssertGreaterThan(rms(left(probe.samples)), 0.03)
        XCTAssertLessThan(rms(right(probe.samples)), 0.001, "plain folding keeps the rear-left sound out of the right speaker")
        XCTAssertEqual(probe.report?.matrixEncoded, false)
    }

    func testSurroundCompatibleEncodesTheRearSoundInOppositePhaseOnBothSides() throws {
        let probe = try AudioOutputTests.probe(try rearOnly(), preferStereo: true, matrixEncoding: DownmixMode.surroundCompatible.matrixEncoding)
        XCTAssertEqual(probe.channels, 2)
        XCTAssertGreaterThan(rms(left(probe.samples)), 0.03)
        XCTAssertGreaterThan(rms(right(probe.samples)), 0.03, "a Pro Logic receiver finds the surround sound in what both sides share, out of phase")
        XCTAssertLessThan(correlation(left(probe.samples), right(probe.samples)), -0.5)
        XCTAssertEqual(probe.report?.matrixEncoded, true)
        XCTAssertTrue(probe.report?.line.contains("Dolby Surround encoding") == true)
    }

    func testTheModesSayWhatTheyDo() {
        XCTAssertFalse(DownmixMode.automatic.forcesStereo)
        for mode in [DownmixMode.stereo, .surroundCompatible, .night] { XCTAssertTrue(mode.forcesStereo, mode.title) }
        XCTAssertTrue(DownmixMode.night.turnsNightOn)
        XCTAssertFalse(DownmixMode.stereo.turnsNightOn)
        XCTAssertEqual(DownmixMode.surroundCompatible.matrixEncoding, 2)
        XCTAssertEqual(Set(DownmixMode.allCases.map(\.title)).count, 4)
        XCTAssertEqual(DownmixMode(rawValue: "night"), .night)
    }
}
