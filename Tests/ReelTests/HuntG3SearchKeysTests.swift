import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Keys and Escape while the playlist search is in use, and what another playlist starts with.
@MainActor
final class HuntG3SearchKeysTests: XCTestCase {
    private func model(_ count: Int) -> PlayerModel {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(count, "g3-keys"))
        return model
    }

    func testEscapeClearsTheSearchBeforeItClosesThePanel() {
        let model = model(5)
        model.showsPlaylist = true
        model.listPanel.filter = "03"
        XCTAssertTrue(model.handleEscape())
        XCTAssertTrue(model.showsPlaylist, "the first Escape clears the search")
        XCTAssertEqual(model.listPanel.filter, "")
        XCTAssertTrue(model.handleEscape())
        XCTAssertFalse(model.showsPlaylist)
    }

    func testAnotherPlaylistStartsWithoutTheOldSearchAndUndo() throws {
        let model = model(6)
        model.listPanel.filter = "00003"
        model.listPanel.orderBeforeSort = model.playlist.items.reversed()
        let others = PlaylistHarness.urls(4, "g3-other")
        model.adoptPlaylist(Playlist.explicit(others), for: others[0])
        XCTAssertEqual(model.listPanel.filter, "")
        XCTAssertFalse(model.canUndoSort)
    }

    func testMovingWithinTheSameListKeepsTheSearch() {
        let model = model(6)
        model.listPanel.filter = "0000"
        model.listPanel.orderBeforeSort = model.playlist.items.reversed()
        model.adoptPlaylist(model.playlist, for: model.playlist.items[2])
        XCTAssertEqual(model.listPanel.filter, "0000")
        XCTAssertTrue(model.canUndoSort)
        model.adoptPlaylist(nil, for: model.playlist.items[3])
        XCTAssertEqual(model.listPanel.filter, "0000")
    }
}
