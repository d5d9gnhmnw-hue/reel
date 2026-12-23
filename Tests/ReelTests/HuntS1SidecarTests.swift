import XCTest
@testable import Reel

/// Lane S1: what a subtitle file's name says, and which one comes first.
final class HuntS1SidecarTests: XCTestCase {
    private func info(_ name: String, video: String = "Movie.mkv") -> (language: String?, forced: Bool, hearingImpaired: Bool) {
        SubtitleSidecars.nameInfo(of: URL(fileURLWithPath: "/x/" + name), video: URL(fileURLWithPath: "/x/" + video))
    }

    func testWhatANameSays() {
        XCTAssertEqual(info("Movie.en.srt").language, "en")
        XCTAssertEqual(info("Movie_ger.srt").language, "de")
        XCTAssertEqual(info("Movie.English.srt").language, "en")
        XCTAssertEqual(info("Movie.zh-Hant.srt").language, "zh")
        XCTAssertEqual(info("Movie.pt-BR.srt").language, "pt")
        XCTAssertTrue(info("Movie.en.forced.srt").forced)
        XCTAssertTrue(info("Movie.en.sdh.srt").hearingImpaired)
        XCTAssertTrue(info("Movie.en.hi.srt").hearingImpaired)
        XCTAssertEqual(info("Movie.hi.srt").language, "hi")
        XCTAssertNil(info("Movie.srt").language)
        XCTAssertNil(info("Movie.final.srt").language)
        XCTAssertNil(info("Movie.sdh.srt").language)
        XCTAssertNil(info("It.srt", video: "It.mkv").language, "the video's own name is not a language")
        XCTAssertEqual(info("downloaded.fr.srt").language, "fr")
        XCTAssertNil(info("the.it.crowd.srt").language)
    }

    private func order(_ names: [String], series: SeriesSubtitleChoice? = nil, preferred: String) -> [String] {
        let video = URL(fileURLWithPath: "/x/Movie.mkv")
        let files = names.map { name -> SubtitleSidecars.File in
            let url = URL(fileURLWithPath: "/x/" + name)
            let info = SubtitleSidecars.nameInfo(of: url, video: video)
            return SubtitleSidecars.File(url: url, language: info.language, isForced: info.forced, isHearingImpaired: info.hearingImpaired)
        }
        return SubtitleSidecars.ordered(files, wanted: SubtitleSidecars.Wanted(series: series, preferred: preferred)).map(\.url.lastPathComponent)
    }

    func testWhichComesFirst() {
        let names = ["Movie.de.srt", "Movie.en.forced.srt", "Movie.en.srt", "Movie.srt"]
        XCTAssertEqual(order(names, preferred: "en").first, "Movie.en.srt")
        XCTAssertEqual(order(names, preferred: "fr").first, "Movie.srt")
        XCTAssertEqual(order(names, preferred: ""), names)
        XCTAssertEqual(order(names, preferred: "off"), names)
        XCTAssertEqual(order(["Movie.de.srt", "Movie.en.forced.srt"], preferred: "en").first, "Movie.en.forced.srt")
        XCTAssertEqual(order(names, series: SeriesSubtitleChoice(kind: .external, language: "de", isForced: false, isHearingImpaired: false), preferred: "en").first, "Movie.de.srt")
        XCTAssertEqual(order(names, series: SeriesSubtitleChoice(kind: .track, language: "en", isForced: true, isHearingImpaired: false), preferred: "de").first, "Movie.en.forced.srt")
    }

    func testAnotherTrackOfAFileHasItsOwnReferenceAndBack() {
        let url = URL(fileURLWithPath: "/x/A #1.idx")
        XCTAssertEqual(SubtitleSidecars.reference(url, stream: 0), url)
        let second = SubtitleSidecars.reference(url, stream: 2)
        XCTAssertNotEqual(second, url)
        XCTAssertEqual(SubtitleSidecars.split(second).file.path, url.path)
        XCTAssertEqual(SubtitleSidecars.split(second).stream, 2)
        XCTAssertEqual(SubtitleSidecars.split(url).stream, 0)
    }
}
