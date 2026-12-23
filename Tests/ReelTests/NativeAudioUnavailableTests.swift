import XCTest
@testable import Reel

/// When the native engine cannot tap the sound (a stream the system will not hand over), the line names every audio feature that is switched on,
/// because they all work in that tap: Night Mode, Dialogue Boost, Volume Boost, the Equalizer, Stereo Mode and Normalize Volume.
@MainActor
final class NativeAudioUnavailableTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/tmp/a.mp4")
    private let stream = URL(string: "http://127.0.0.1:9/index.m3u8")!

    func testTheLineNamesOneTwoAndManyFeatures() {
        XCTAssertEqual(NativeEngine.unavailableText(for: file, features: ["Night Mode"]), "Night Mode cannot be applied to this video")
        XCTAssertEqual(NativeEngine.unavailableText(for: stream, features: ["Night Mode", "Equalizer"]), "Night Mode and Equalizer cannot be applied to streaming video")
        XCTAssertEqual(NativeEngine.unavailableText(for: file, features: ["Night Mode", "Stereo Mode", "Normalize Volume"]), "Night Mode, Stereo Mode and Normalize Volume cannot be applied to this video")
        let all = NativeEngine.unavailableText(for: stream)
        for name in ["Night Mode", "Dialogue Boost", "Volume Boost", "Equalizer", "Stereo Mode", "Normalize Volume"] { XCTAssertTrue(all.contains(name), "\(name) in: \(all)") }
    }

    func testEverySwitchIsNamedWhenItIsOn() throws {
        let engine = NativeEngine(url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("none.mp4"), info: nil)
        XCTAssertEqual(engine.audioFeaturesInUse, [])
        engine.setAudioEnhancement(night: true, dialogue: true)
        engine.enhancementBox.volumeBoost = 1.5
        var curve = EqualizerCurve()
        curve.enabled = true
        curve.gains[0] = 6
        engine.enhancementBox.stage.apply(stereoMode: .mono, equalizer: curve, normalize: true, passThrough: false)
        XCTAssertEqual(engine.audioFeaturesInUse, ["Night Mode", "Dialogue Boost", "Volume Boost", "Equalizer", "Stereo Mode", "Normalize Volume"])
        engine.enhancementBox.stage.apply(stereoMode: .stereo, equalizer: EqualizerCurve(), normalize: false, passThrough: false)
        engine.setAudioEnhancement(night: false, dialogue: false)
        XCTAssertEqual(engine.audioFeaturesInUse, ["Volume Boost"])
        engine.shutdown()
    }
}
