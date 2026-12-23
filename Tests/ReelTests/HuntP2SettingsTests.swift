import AVFoundation
import XCTest
@testable import Reel

/// Lane P2: how a recording of a screen or camera is encoded (nothing is encoded here).
final class HuntP2SettingsTests: XCTestCase {
    private func codec(_ width: Int, _ height: Int) -> AVVideoCodecType? { LiveFileRecorder.videoSettings(width: width, height: height)[AVVideoCodecKey] as? AVVideoCodecType }
    private func compression(_ width: Int, _ height: Int) -> [String: Any] {
        LiveFileRecorder.videoSettings(width: width, height: height)[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
    }

    func testScreensTooLargeForTheChipsH264AreWrittenAsHEVC() {
        for (width, height) in [(320, 180), (1920, 1080), (3840, 2160), (4096, 2304)] {
            XCTAssertEqual(codec(width, height), .h264, "\(width) x \(height)")
            XCTAssertEqual(compression(width, height)[AVVideoProfileLevelKey] as? String, AVVideoProfileLevelH264HighAutoLevel)
        }
        // A 16-inch MacBook Pro set to more space, a 24-inch iMac, a 5K and a 6K display, and a display turned upright.
        for (width, height) in [(4112, 2658), (4480, 2520), (5120, 2880), (6016, 3384), (2160, 3840)] {
            XCTAssertEqual(codec(width, height), .hevc, "\(width) x \(height)")
            XCTAssertNil(compression(width, height)[AVVideoProfileLevelKey], "HEVC does not take the H.264 profile")
        }
    }

    func testTheRestOfTheSettingsIsTheSameForBoth() {
        let small = compression(3840, 2160), large = compression(5120, 2880)
        for key in [AVVideoAverageBitRateKey, AVVideoMaxKeyFrameIntervalKey, AVVideoExpectedSourceFrameRateKey] { XCTAssertEqual(small[key] as? Int, large[key] as? Int, key) }
        XCTAssertEqual(large[AVVideoAverageBitRateKey] as? Int, 20_000_000)
        XCTAssertEqual(LiveFileRecorder.videoSettings(width: 5120, height: 2880)[AVVideoWidthKey] as? Int, 5120)
    }

    /// Only a screen's pictures can be seconds apart: they are stored in the order they are shown, with a key picture every few seconds. Cameras are recorded as before.
    func testAScreenIsStoredInOrderAndACameraAsBefore() {
        for (width, height) in [(1920, 1080), (5120, 2880)] {
            let screen = LiveFileRecorder.videoSettings(width: width, height: height, standsStill: true)[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
            XCTAssertEqual(screen[AVVideoAllowFrameReorderingKey] as? Bool, false)
            XCTAssertEqual(screen[AVVideoMaxKeyFrameIntervalDurationKey] as? Double, LiveFileRecorder.stillKeySeconds)
            XCTAssertEqual(screen[AVVideoMaxKeyFrameIntervalKey] as? Int, 60)
            let camera = compression(width, height)
            XCTAssertNil(camera[AVVideoAllowFrameReorderingKey])
            XCTAssertNil(camera[AVVideoMaxKeyFrameIntervalDurationKey])
        }
    }
}
