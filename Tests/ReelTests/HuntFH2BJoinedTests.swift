import XCTest
@testable import Reel

@MainActor
final class HuntFH2BJoinedTests: XCTestCase {
    private var px: PXPlay!
    override func tearDown() { px?.end(); px = nil }

    /// Between two files, the second one did not open; somebody signs in anew; the window is closed: nothing goes out under the new name.
    func testNothingBetweenTwoFilesIsToldUnderTheNextSignIn() throws {
        px = try PXPlay(realDurations: true)
        try px.standIn.fault("decision", ["code": "4000", "after": "1"])
        let model = px.player()
        PlexPlayer.play([PlexPlayable(item: PlexItemID("100050")!, title: "Two Reels", duration: 12, parts: 2)], from: .beginning, server: px.server.id, in: model)
        K6.spin(40) { model.url == self.px.url("100050", part: 1) && PXSeam.failure(model) != nil }
        XCTAssertNotNil(PXSeam.failure(model))
        K6.spin(1)
        let told = try px.reports("100050").count
        px.provider.hush()
        model.close()
        K6.spin(1.5)
        XCTAssertEqual(try px.reports("100050").count, told)
    }
}
