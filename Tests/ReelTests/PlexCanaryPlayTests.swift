import XCTest
@testable import Reel

/// Lane PX-PLAY: the tokens of the stand-in are searched for in everything this lane shows, keeps or says after a film was played, left unsent and ended.
@MainActor
final class PlexCanaryPlayTests: XCTestCase {
    private var px: PXPlay!

    override func setUp() { LogStore.shared.clear() }
    override func tearDown() {
        px?.end()
        px = nil
    }

    func testNoTokenIsInWhatTheLaneShowsOrKeeps() throws {
        px = try PXPlay()
        var found: [(String, String)] = []
        func look(_ place: String, _ text: Any) { found.append((place, "\(text)")) }
        let model = px.play(["100009"], title: "The Harbor")
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        K6.spin(2)
        look("title", model.title)
        look("rows", model.sourceRows)
        look("list", model.playlist.items.map { "\($0) \(PlaylistText.title(for: $0))" })
        look("Now Playing", NowPlayingController.info(for: model, artwork: nil))
        look("subtitles", model.externalSubtitles.map { "\($0.id) \($0.title ?? "")" })
        try px.standIn.fault("gone")
        model.pause()
        K6.spin(1.5)
        look("unsent", (try? String(contentsOf: px.folder.appendingPathComponent("unsent.json"), encoding: .utf8)) ?? "")
        look("outbox", px.outbox.all)
        look("entry", "\(String(describing: px.provider.entry(px.url("100009"))?.media))")
        model.close()
        model.open(px.url("100009"))
        K6.spin(30) { PXSeam.failure(model) != nil }
        XCTAssertNotNil(PXSeam.failure(model))
        look("failure", PXSeam.failure(model) ?? "")
        if let card = model.sourceCard(for: PXSeam.failure(model) ?? "") { look("card", "\(card.heading) \(card.text)") }
        look("report", DiagnosticReport.text(model: model))
        look("log", LogStore.shared.snapshot().map(\.message).joined(separator: "\n"))
        look("settings", model.preferences.defaults.dictionaryRepresentation())
        for (place, text) in found {
            XCTAssertNil(text.range(of: "STAND-IN-TOKEN", options: .caseInsensitive), "\(place): \(text.prefix(300))")
        }
        XCTAssertGreaterThan(found.count, 12)
    }
}
