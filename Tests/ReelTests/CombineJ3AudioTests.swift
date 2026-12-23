import XCTest
@testable import Reel

/// Lane T's downmix (done by the decoder before the audio stage) with lane V's effects (inside the stage): the spatial effects see the folded stereo,
/// so Karaoke takes the center out of a 5.1 film's stereo mix and Crossfeed reaches the other ear. Measured on generated signals; nothing was heard.
final class CombineJ3AudioTests: XCTestCase {
    private func fiveOne(_ name: String, pan: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("\(name).wav")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=2", "-af", pan, "-c:a", "pcm_f32le", url.path]
        p.standardError = Pipe(); p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "ffmpeg could not build \(name)")
        return url
    }

    private func level(_ s: [Float], channel: Int) -> Double { AudioStageEngineTests.level(s, channels: 2, channel: channel) }

    private func box(_ settings: AudioEffectsSettings) -> AudioEnhancementBox {
        let box = AudioEnhancementBox()
        box.stage.effects.apply(settings, passThrough: false)
        return box
    }

    func testKaraokeTakesTheCenterOutOfADownmixedFiveOneFilm() throws {
        let url = try fiveOne("j3-center-only", pan: "pan=5.1|FC=c0")
        let folded = try AudioOutputTests.probe(url, preferStereo: true)
        let karaoke = try AudioOutputTests.probe(url, preferStereo: true, enhancement: box(AudioEffectsSettings(karaoke: .full)))
        XCTAssertEqual(folded.channels, 2)
        XCTAssertEqual(karaoke.channels, 2)
        XCTAssertGreaterThan(level(folded.samples, channel: 0), -40, "the folded mix has the center in it")
        let drop = level(karaoke.samples, channel: 0) - level(folded.samples, channel: 0)
        XCTAssertLessThan(drop, -30, "Karaoke on the folded mix: \(drop) dB")
    }

    func testCrossfeedReachesTheOtherEarOfADownmixedLeftSound() throws {
        let url = try fiveOne("j3-left-only", pan: "pan=5.1|FL=c0")
        let folded = try AudioOutputTests.probe(url, preferStereo: true)
        let fed = try AudioOutputTests.probe(url, preferStereo: true, enhancement: box(AudioEffectsSettings(crossfeed: .natural)))
        XCTAssertLessThan(level(folded.samples, channel: 1), -80, "no right-hand sound before")
        XCTAssertGreaterThan(level(fed.samples, channel: 1), -50, "crossfeed puts some of the left sound in the right ear")
    }
}
