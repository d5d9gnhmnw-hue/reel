import XCTest
@testable import Reel

/// Lane P1: Edit Details on a Matroska file with a part that ends in the middle of a header.
final class HuntP1MatroskaTests: AdvO1Case {
    /// A cluster whose last byte begins an element: its size would be read from the cluster behind it. It counts only when the clusters have to move.
    func testAPartThatEndsInTheMiddleOfAHeaderIsRefusedInWords() throws {
        let file = try MKV(try ffmpeg(h264, to: "whole.mkv"))
        let second = file.all(0x1F43_B675)[1]
        var body = Array(file.data[file.segment.body.lowerBound..<second.at])
        body += [0x1F, 0x43, 0xB6, 0x75, 0x84, 0xE7, 0x81, 0x00, 0xEC]
        body += file.data[second.at..<file.segment.body.upperBound]
        let url = try write(Array(file.data[..<file.segment.at]) + Self.el([0x18, 0x53, 0x80, 0x67], body), "odd.mkv")
        let before = try Data(contentsOf: url)
        // Longer than the room in front of the clusters, so that they move.
        let outcome = edit(url, [("title", String(repeating: "t", count: 20_000))])
        guard case .refused(let why) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(why.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), before, "the original is as it was")
        XCTAssertEqual(leftovers(), [])
    }
    /// Every saved change is checked packet by packet, and that check adds a packet's length to its time.
    func testDetailsOfAFilmWithAPictureOfImpossibleLengthCanBeEdited() throws {
        let film = try P1.film(in: folder)
        for length in [Int64.max, 5_000_000_000_000_000_000] {
            let url = try P1.damaged(film, cluster: 2, pictureLasts: length)
            let outcome = edit(url, [("title", "A new title")])
            XCTAssertTrue(outcome.isSaved, "\(length): \(outcome)")
            XCTAssertEqual(leftovers(), [])
        }
    }
}
