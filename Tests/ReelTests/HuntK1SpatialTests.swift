import CFFmpeg
import XCTest
@testable import Reel

/// Lane K1: "hardware decoding" of a spatial (MV-HEVC) video. One view goes through VideoToolbox, both views through software.
@MainActor
final class HuntK1SpatialTests: XCTestCase {
    private final class Feed {
        let demuxer: Demuxer
        let index: Int
        let decoder: VideoDecoder
        init() throws {
            demuxer = try Demuxer(url: ProjectionDetectionTests.fixture("spatial-mvhevc.mov"))
            let video = try XCTUnwrap(demuxer.info.primaryVideo)
            index = video.index
            demuxer.setActiveStreams([index])
            decoder = try VideoDecoder(parameters: demuxer.codecParameters(index), timeBase: demuxer.timeBase(index), frameRate: demuxer.averageFrameRate(index),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true)
        }
        /// As a seek does: from the start, with the decoder flushed (the view switch happens there).
        func restart() throws {
            try demuxer.seek(to: 0)
            decoder.flush()
        }
        /// Decodes until `count` pictures came out.
        func pictures(_ count: Int) {
            var got = 0, reads = 0
            while got < count, reads < 2_000 {
                reads += 1
                guard case .packet(let packet) = demuxer.readPacket() else { return }
                guard packet.streamIndex == index else { continue }
                _ = decoder.send(packet)
                while case .frame = decoder.receive() { got += 1 }
            }
        }
    }

    private func requireHardware() throws {
        let probe = try Feed()
        probe.pictures(3)
        try reelSkipUnless(probe.decoder.hardwareFrames > 0, "this Mac does not decode the fixture in hardware")
    }

    func testTwoViewsBeforeTheFirstHardwarePictureDoNotStickAsSoftware() throws {
        try requireHardware()
        let feed = try Feed()
        feed.decoder.setStereoViews(true)
        try feed.restart()
        XCTAssertEqual(feed.decoder.usesHardware, false, "both views are decoded in software, known at the switch")
        feed.pictures(3)
        XCTAssertEqual(feed.decoder.usesHardware, false)
        feed.decoder.setStereoViews(false)
        try feed.restart()
        XCTAssertNil(feed.decoder.usesHardware, "no picture of the hardware decoder yet")
        feed.pictures(3)
        XCTAssertEqual(feed.decoder.usesHardware, true, "one view is back on VideoToolbox")
    }

    func testTwoViewsAfterHardwarePicturesReadAsSoftware() throws {
        try requireHardware()
        let feed = try Feed()
        feed.pictures(3)
        XCTAssertEqual(feed.decoder.usesHardware, true)
        let hardware = feed.decoder.hardwareFrames
        feed.decoder.setStereoViews(true)
        try feed.restart()
        feed.pictures(3)
        XCTAssertTrue(feed.decoder.isStereoActive)
        XCTAssertEqual(feed.decoder.usesHardware, false, "the pictures shown now are software pictures")
        XCTAssertEqual(feed.decoder.hardwareFrames, hardware, "software pictures were counted as hardware")
        XCTAssertGreaterThan(feed.decoder.softwareFrames, 0)
        XCTAssertEqual(feed.decoder.dynamicHDR.path, .software)
        XCTAssertEqual(feed.decoder.softwareConversion?.why.contains("deinterlacing"), false, "\(feed.decoder.softwareConversion?.why ?? "-")")
    }
}
