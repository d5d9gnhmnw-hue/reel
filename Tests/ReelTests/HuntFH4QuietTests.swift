import AppKit
import XCTest
@testable import Reel

/// Hardening lane FH4: what Reel 2.0 does for somebody who never opens a window of the feature.
final class HuntFH4QuietTests: PlexHouseCase {
    /// The wall's drag watches every press, drag and release of the mouse in Reel. Nobody watches them until there is a window with a wall.
    func testNobodyWatchesTheMouseUntilAWindowOfTheFeatureIsThere() async throws {
        PlexDrag.uninstall()
        Preferences.shared.defaults.removeObject(forKey: PlexRestoration.key)
        PlexRestoration.launched()
        XCTAssertFalse(PlexDrag.isInstalled, "Reel has started without a window of the feature, and every mouse event of the player goes through its drag")
        house.show(.library("1"))
        XCTAssertNotNil(house.windows.last)
        XCTAssertTrue(PlexDrag.isInstalled, "a window with a wall is there: its posters can be dragged")
    }
}
