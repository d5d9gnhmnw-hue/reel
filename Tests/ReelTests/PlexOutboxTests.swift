import XCTest
@testable import Reel

/// Lane PX-PLAY: what the outbox makes of what it is told, and which subtitle beside the film is shown. No server, no player.
final class PlexOutboxTests: XCTestCase {
    private let begun = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func put(_ box: PlexOutbox, _ state: String?, _ place: Double, item: String = "1", after seconds: Double = 0, ended: Bool = false) {
        box.put(server: "s", item: item, session: "one", state: state, place: place, length: 40, when: begun.addingTimeInterval(seconds), ended: ended, continuing: false)
    }

    func testAPauseThatLastsKeepsTheTimeItBegan() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "paused", 10)
        let first = try XCTUnwrap(box.next(server: "s"))
        XCTAssertFalse(first.repeated)
        box.sent(first)
        put(box, "paused", 10.2, after: 10)
        let again = try XCTUnwrap(box.next(server: "s"))
        XCTAssertTrue(again.repeated)
        XCTAssertEqual(again.when, begun)
        box.sent(again)
        put(box, "stopped", 10.2, after: 20)
        XCTAssertEqual(box.all.map(\.repeated), [true])
        XCTAssertEqual(box.all.map(\.when), [begun])
    }

    func testAJumpAndPlayingAreNews() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "paused", 10)
        box.sent(try XCTUnwrap(box.next(server: "s")))
        put(box, nil, 25, after: 10)
        XCTAssertEqual(box.all.map(\.repeated), [false])
        XCTAssertEqual(box.all.map(\.when), [begun.addingTimeInterval(10)])
        box.sent(try XCTUnwrap(box.next(server: "s")))
        put(box, "playing", 25, after: 20)
        XCTAssertEqual(box.all.map(\.repeated), [false])
        box.sent(try XCTUnwrap(box.next(server: "s")))
        put(box, "stopped", 25, after: 21)
        XCTAssertEqual(box.all.map(\.repeated), [false], "it has just played")
    }

    func testTheEndIsNewsAlsoAfterAPause() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "paused", 40)
        box.sent(try XCTUnwrap(box.next(server: "s")))
        put(box, "stopped", 40, after: 5, ended: true)
        XCTAssertEqual(box.all.map(\.repeated), [false])
        XCTAssertEqual(box.all.map(\.ended), [true])
    }

    func testAfterAMarkByHandOnlyTheStopIsKept() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "paused", 10)
        box.sent(try XCTUnwrap(box.next(server: "s")))
        XCTAssertNotNil(box.mark(server: "s", item: "1", session: "one"))
        XCTAssertNil(box.mark(server: "s", item: "1", session: "one"), "nothing to take back: it was marked before")
        put(box, "paused", 10, after: 10)
        put(box, nil, 10, after: 11)
        XCTAssertEqual(box.all, [])
        put(box, "stopped", 10, after: 20)
        XCTAssertEqual(box.all.map(\.yields), [true])
        box.drop(try XCTUnwrap(box.next(server: "s")))
        put(box, "playing", 11, after: 30)
        put(box, "paused", 12, after: 40)
        XCTAssertEqual(box.all.map(\.yields), [false])
    }

    func testAMarkSetWhileItPlaysSilencesNothing() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "playing", 10)
        XCTAssertNil(box.mark(server: "s", item: "1", session: "one"))
        box.sent(try XCTUnwrap(box.next(server: "s")))
        XCTAssertNil(box.mark(server: "s", item: "1", session: "one"))
        put(box, "paused", 12, after: 2)
        XCTAssertEqual(box.all.map(\.state), ["paused"])
        XCTAssertEqual(box.all.map(\.yields), [false])
    }

    func testAMarkTheServerRefusedIsTakenBack() throws {
        let box = PlexOutbox(folder: nil)
        box.unmark(try XCTUnwrap(box.mark(server: "s", item: "1", session: "one")))
        put(box, "paused", 10)
        XCTAssertEqual(box.all.map(\.state), ["paused"])
    }

    func testWhatWasRefusedComesLast() {
        let box = PlexOutbox(folder: nil)
        for n in 1...3 { put(box, "stopped", 10, item: "\(n)", after: Double(n)) }
        func order(_ refused: [String: Date]) -> [String] {
            var passed: Set<String> = [], order: [String] = []
            while let next = box.next(server: "s", but: passed, refused: refused) { order.append(next.item); passed.insert(next.key) }
            return order
        }
        let keys = box.all.map(\.key)
        XCTAssertEqual(order([:]), ["1", "2", "3"])
        XCTAssertEqual(order([keys[0]: begun]), ["2", "3", "1"])
        XCTAssertEqual(order([keys[0]: begun.addingTimeInterval(5), keys[1]: begun]), ["3", "2", "1"])
    }

    func testAnAnswerAboutAnEntryThatIsGoneTakesNoNewerOneAway() throws {
        let box = PlexOutbox(folder: nil)
        put(box, "playing", 10)
        let underWay = try XCTUnwrap(box.next(server: "s"))
        box.forget(server: "s", item: "1", before: begun)
        put(box, "stopped", 30, after: 1)
        box.sent(underWay)
        XCTAssertEqual(box.all.map(\.state), ["stopped"])
    }

    // MARK: Which subtitle

    private let film = PlexItemAddress(server: PlexServerKey(raw: "00000000000000aa")!, item: PlexItemID("100009")!, part: 0).url

    private func outside(_ id: Int, _ language: String?, selected: Bool = false, forced: Bool = false) -> PlexSubtitles.Outside {
        PlexSubtitles.Outside(id: id, key: "/library/streams/\(id).srt", title: nil, language: language, isSelected: selected, isForced: forced)
    }
    private func own(_ one: PlexSubtitles.Outside) -> TrackChoice {
        TrackChoice(kind: .external, id: PlexSubtitles.newFolder().appendingPathComponent(PlexSubtitles.fileName(one, of: film)).absoluteString, language: nil, title: nil)
    }
    private func shown(_ all: [PlexSubtitles.Outside], own: TrackChoice? = nil, show: SeriesSubtitleChoice? = nil) -> Int? { PlexSubtitles.shown(of: all, beside: film, own: own, show: show) }

    func testTheOneChosenForTheFilmComesFirstThenTheShowsThenTheServers() {
        let german = outside(11, "deu"), forced = outside(12, "deu", forced: true), english = outside(1, "eng", selected: true), all = [german, forced, english]
        XCTAssertEqual(shown(all), 1)
        XCTAssertEqual(shown(all, own: own(german)), 11)
        XCTAssertEqual(shown(all, own: own(forced)), 12)
        XCTAssertEqual(shown(all, own: own(english)), 1, "1 is not 11")
        XCTAssertEqual(shown(all, show: SeriesSubtitleChoice(kind: .external, language: "de", isForced: false, isHearingImpaired: false)), 11)
        XCTAssertEqual(shown(all, show: SeriesSubtitleChoice(kind: .external, language: "de", isForced: true, isHearingImpaired: false)), 12)
        XCTAssertNil(shown(all, show: SeriesSubtitleChoice(kind: .external, language: "fr", isForced: false, isHearingImpaired: false)))
        XCTAssertEqual(shown(all, own: own(german), show: .off), 11, "the film's own choice counts more than the show's")
        XCTAssertNil(shown(all, show: .off))
        XCTAssertNil(shown(all, own: TrackChoice(kind: .off)))
        XCTAssertNil(shown(all, own: TrackChoice(kind: .track, id: "3")))
        XCTAssertNil(shown(all, own: TrackChoice(kind: .external, id: "file:///Films/subtitle-11.srt")), "a file from this Mac, which Reel brings back itself")
        XCTAssertEqual(shown(all, own: own(outside(99, "fra"))), 1, "the one that was chosen is not beside the film any more")
    }
}
