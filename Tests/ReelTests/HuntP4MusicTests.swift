import MediaPlayer
import XCTest
@testable import Reel

/// The Now Playing card of a song keeps one artwork object for one cover.
@MainActor
final class HuntP4MusicTests: XCTestCase {
    private func picture() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    func testTheSameCoverGivesTheSameArtwork() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        func artwork() -> MPMediaItemArtwork? {
            var info: [String: Any] = [:]
            MusicNowPlaying.apply(to: &info, model: model)
            return info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        }
        model.music.art = CoverArt.Art(image: try picture(), source: "embedded", originalSize: CGSize(width: 8, height: 8))
        let first = try XCTUnwrap(artwork())
        XCTAssertTrue(first === artwork())
        model.music.art = CoverArt.Art(image: try picture(), source: "embedded", originalSize: CGSize(width: 8, height: 8))
        XCTAssertFalse(first === artwork(), "another cover needs a new one")
    }
}
