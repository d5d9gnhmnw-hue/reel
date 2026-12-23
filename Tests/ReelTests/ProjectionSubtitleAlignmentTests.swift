import XCTest
@testable import Reel

/// Subtitles and captions stay on the screen, not on the picture: they do not turn with a 360 view, and they sit at the bottom of the
/// window that shows the view (a 360 picture fills the window whatever its shape).
@MainActor
final class ProjectionSubtitleAlignmentTests: XCTestCase {
    func testASphereFillsTheWindowSoItsSubtitlesSitAtTheWindowsBottom() {
        let window = CGSize(width: 900, height: 900)
        let natural = CGSize(width: 1280, height: 720)
        let flat = SubtitleRects.videoRect(natural: natural, framing: Framing(), looksAround: false, in: window)
        XCTAssertEqual(flat.height, 506.25, accuracy: 0.01, "a flat 16:9 picture is letterboxed in a square window")
        let sphere = SubtitleRects.videoRect(natural: natural, framing: Framing(), looksAround: true, in: window)
        XCTAssertEqual(sphere, CGRect(origin: .zero, size: window), "a 360 view fills the window, and so do its subtitles")
    }

    func testTheSubtitleOverlayDoesNotDependOnTheLookDirection() throws {
        // Source guard: the arguments of the subtitle overlay in the player view never mention the look, so a turn of the view cannot move a subtitle.
        let url = HDRWholeInterfaceTests.sources.appendingPathComponent("Views/PlayerRootView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "SubtitleOverlay(cues:"))
        let end = try XCTUnwrap(text.range(of: ".zIndex(subtitlePlacement", range: start.upperBound..<text.endIndex))
        let call = String(text[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(call.contains("projection.look"), call)
        XCTAssertFalse(call.contains("revision"), call)
    }
}
