import XCTest
@testable import Reel

/// Lane PX-PLAY: which file of a film, for a table of versions and Macs.
final class PlexVersionChoiceTests: XCTestCase {
    private func version(_ id: Int, _ codec: String, _ width: Int, _ height: Int, depth: Int = 8, chroma: String = "4:2:0", range: HDRFormat = .sdr, rate: Int = 1_000, parts: Int = 1) -> PlexVersion {
        PlexVersion(id: id, index: id, width: width, height: height, bitrate: rate, videoCodec: codec, bitDepth: depth, chroma: chroma, range: range,
                    parts: (0..<parts).map { .init(id: $0, key: "/p", size: 1, duration: 1) })
    }

    private func best(_ versions: [PlexVersion], av1: Bool = true) -> Int? { PlexVersionChoice.best(of: versions, mac: MediaEngineFacts(decodesAV1: av1), link: .home)?.id }

    func testTheTableOfVersionsAndMacs() {
        // What the media engine decodes comes first, also when the other is larger.
        XCTAssertEqual(best([version(1, "av1", 3840, 2160), version(2, "h264", 1920, 1080)], av1: false), 2)
        XCTAssertEqual(best([version(1, "av1", 3840, 2160), version(2, "h264", 1920, 1080)], av1: true), 1)
        XCTAssertEqual(best([version(1, "mpeg2video", 1920, 1080), version(2, "hevc", 1280, 720)]), 2)
        XCTAssertEqual(best([version(1, "hevc", 3840, 2160, depth: 10, chroma: "4:4:4"), version(2, "hevc", 1920, 1080)]), 2)
        XCTAssertEqual(best([version(1, "h264", 3840, 2160, depth: 10), version(2, "hevc", 1920, 1080, depth: 10)]), 2, "10-bit H.264 has no decoder block")
        // Then the largest picture, then HDR, then the higher data rate.
        XCTAssertEqual(best([version(1, "hevc", 1920, 1080, range: .hdr10, rate: 90_000), version(2, "hevc", 3840, 2160, rate: 10_000)]), 2)
        XCTAssertEqual(best([version(1, "hevc", 3840, 2160, rate: 90_000), version(2, "hevc", 3840, 2160, depth: 10, range: .dolbyVision, rate: 40_000)]), 2)
        XCTAssertEqual(best([version(1, "h264", 1920, 1080, rate: 8_000), version(2, "h264", 1920, 1080, rate: 20_000)]), 2)
        // Equal ones: the server's order. Without a file: not a version. Nothing at all: none.
        XCTAssertEqual(best([version(3, "h264", 1920, 1080), version(4, "h264", 1920, 1080)]), 3)
        XCTAssertEqual(best([version(1, "hevc", 3840, 2160, parts: 0), version(2, "h264", 640, 360)]), 2)
        XCTAssertNil(best([]))
        // Software only: still the best of them is offered, never a conversion.
        XCTAssertEqual(best([version(1, "vc1", 720, 480), version(2, "vc1", 1920, 1080)]), 2)
    }
}
