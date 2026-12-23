import CoreMedia
import XCTest
@testable import Reel

/// Lane P1: the picture rate asked of a camera is one the camera lists. AVFoundation compares exactly and ends the app over any other. No camera is
/// opened here: the ranges are what macOS makes of a USB camera's own numbers.
final class HuntP1DeviceTests: XCTestCase {
    private typealias Range = (min: CMTime, max: CMTime)

    /// macOS lists a fixed rate in millionths of a picture a second, and the four television rates as exact fractions.
    private func listed(_ rate: Double) -> CMTime {
        for (near, scale) in [(29.97, 30_000), (59.94, 60_000), (47.95, 48_000), (23.98, 24_000)] where abs(rate - near) <= 0.01 { return CMTime(value: 1001, timescale: CMTimeScale(scale)) }
        return CMTime(value: 1_000_000, timescale: CMTimeScale(rate * 1_000_000))
    }
    private func fixed(_ rate: Double) -> Range { (listed(rate), listed(rate)) }

    /// USB video counts the time of a picture in steps of 100 ns, so "30 pictures a second" is 333,333 or 333,334 of them and never a thirtieth.
    func testEveryRateTheSheetOffersForAUSBCameraIsOneTheCameraLists() throws {
        for interval in [333_333, 333_334, 166_666, 166_667, 83_333, 416_666, 666_666, 333_667, 400_000, 200_000, 1_000_000] {
            let rate = 10_000_000 / Double(interval), range = fixed(rate)
            let formats = LiveFormatList.formats(from: [(1920, 1080, rate, rate)])
            for offered in try XCTUnwrap(formats.first).frameRates {
                let asked = try XCTUnwrap(AVCaptureLiveBackend.frameDuration(for: offered, in: [range]), "\(offered) of \(rate)")
                XCTAssertTrue(asked >= range.min && asked <= range.max, "\(offered) of \(rate): \(asked.value)/\(asked.timescale) asked, \(range.min.value)/\(range.min.timescale) listed")
            }
        }
    }

    func testTheNearestListedTimeIsAsked() {
        let thirty = CMTime(value: 1_000_000, timescale: 30_000_030)
        XCTAssertEqual(AVCaptureLiveBackend.frameDuration(for: 30, in: [(thirty, thirty)]), thirty)
        let sixty = CMTime(value: 1_000_000, timescale: 59_999_880)
        XCTAssertEqual(AVCaptureLiveBackend.frameDuration(for: 60, in: [(thirty, thirty), (sixty, sixty)]), sixty)
    }

    /// Devices that have 30 and 60 and nothing between them: 25 is not asked for at all, and the camera keeps its own rate.
    func testARateNoRangeHasIsNotAsked() {
        XCTAssertNil(AVCaptureLiveBackend.frameDuration(for: 25, in: [fixed(30.000030), fixed(60.000240)]))
        XCTAssertNil(AVCaptureLiveBackend.frameDuration(for: 60, in: [(CMTime(value: 1, timescale: 30), CMTime(value: 1, timescale: 1))]))
        XCTAssertNil(AVCaptureLiveBackend.frameDuration(for: 30, in: []))
        XCTAssertNil(AVCaptureLiveBackend.frameDuration(for: 30, in: [(.invalid, .invalid), (.indefinite, .positiveInfinity)]))
        XCTAssertNil(AVCaptureLiveBackend.frameDuration(for: 0, in: [fixed(30)]), "no rate chosen")
    }

    /// The Mac's own camera lists one range from 1 to 30.
    func testARateInsideAWideRangeIsAskedAsItIs() {
        let wide: Range = (CMTime(value: 1, timescale: 30), CMTime(value: 1, timescale: 1))
        for rate in [5.0, 10, 15, 24, 25, 30] { XCTAssertEqual(AVCaptureLiveBackend.frameDuration(for: rate, in: [wide]), CMTime(value: 1, timescale: CMTimeScale(rate))) }
        XCTAssertEqual(AVCaptureLiveBackend.frameDuration(for: 29.97, in: [wide])?.seconds ?? 0, 1 / 29.97, accuracy: 0.000_001)
    }

    /// A list with one entry for each range: 25 and 50 are not offered by a device that has only 30 and 60.
    func testSeparateRangesAreNotJoined() {
        XCTAssertEqual(LiveFormatList.formats(from: [(1920, 1080, 30.000030, 30.000030), (1920, 1080, 60.000240, 60.000240)]).first?.frameRates, [30, 60])
    }
}
