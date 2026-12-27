import XCTest
@testable import Reel

/// Lane PX-PLAY: the server's markers and the file's chapters, joined into what Reel's skip pill reads.
final class PlexMarksTests: XCTestCase {
    private func chapter(_ start: Double, _ end: Double, _ title: String?) -> ChapterInfo { ChapterInfo(start: start, end: end, title: title) }
    private let intro = PlexMarker(kind: .intro, start: 60, end: 150)
    private let credits = PlexMarker(kind: .credits, start: 1_700, end: 1_800)

    private func named(_ chapters: [ChapterInfo]) -> [String] { chapters.map { "\(Int($0.start))-\(Int($0.end)) \($0.title ?? "-")" } }

    func testMarkersCutTheChaptersOfTheFile() {
        let file = [chapter(0, 900, "Arrival"), chapter(900, 1_800, "Departure")]
        let joined = PlexMarks.chapters(fromFile: file, server: [], markers: [intro, credits], offset: 0, duration: 1_800)
        XCTAssertEqual(named(joined), ["0-60 Arrival", "60-150 Intro", "150-900 Arrival", "900-1700 Departure", "1700-1800 Credits"])
        let kinds = SkipMarker.markers(in: joined, duration: 1_800).values
        XCTAssertTrue(kinds.contains(.intro) && kinds.contains(.credits), "\(kinds)")
    }

    func testWithoutChaptersTheServersAreTakenAndWithNeitherOnlyTheMarkers() {
        let server = [PlexChapter(start: 0, end: 900, title: "One")]
        XCTAssertEqual(named(PlexMarks.chapters(fromFile: [], server: server, markers: [], offset: 0, duration: 1_800)), ["0-900 One"])
        XCTAssertEqual(named(PlexMarks.chapters(fromFile: [], server: [], markers: [intro], offset: 0, duration: 1_800)), ["0-60 -", "60-150 Intro", "150-1800 -"])
        XCTAssertEqual(PlexMarks.chapters(fromFile: [], server: [], markers: [], offset: 0, duration: 1_800), [])
    }

    func testTheSecondFileOfAFilmGetsItsOwnPartOfTheMarkersAndACommercialIsNothing() {
        let joined = PlexMarks.chapters(fromFile: [], server: [], markers: [credits, PlexMarker(kind: .commercial, start: 950, end: 1_000)], offset: 900, duration: 900)
        XCTAssertEqual(named(joined), ["0-800 -", "800-900 Credits"])
        XCTAssertEqual(PlexMarks.chapters(fromFile: [], server: [], markers: [intro], offset: 900, duration: 900), [])
    }

    func testMarksThatAreOutsideTheFileOrAlmostAtACutLeaveNothingShort() {
        let joined = PlexMarks.chapters(fromFile: [chapter(0, 60.2, "A"), chapter(60.2, 100, "B")], server: [], markers: [PlexMarker(kind: .intro, start: 60, end: 5_000)], offset: 0, duration: 100)
        XCTAssertEqual(named(joined), ["0-60 A", "60-100 Intro"])
        XCTAssertTrue(joined.allSatisfy { $0.end - $0.start >= 0.5 })
    }
}
