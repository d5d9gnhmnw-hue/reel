import AppKit
import XCTest
@testable import Reel

/// Hunt ST210: Settings, Network, Forget Saved Logins signs out of the server too. It asks as Sign Out does, with the marks that would be thrown away. (An invented account; nobody is asked.)
@MainActor
final class HuntST210LoginTests: XCTestCase {
    override func setUp() async throws { PlexFeature.forced = true }
    override func tearDown() async throws {
        PlexHouse.shared.forget()
        await PlexHouse.shared.hasLeft()
        PlexFeature.forced = nil
        ST210.leaveSettings()
    }
    private func wait(_ limit: Double = 8, _ until: () -> Bool) async { let end = Date().addingTimeInterval(limit); while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) } }

    func testForgettingLoginsAsksFirstWhenSomebodyIsSignedIn() async throws {
        let house = PlexHouse.shared
        house.desk = PlexSample.desk(films: 3)
        house.signIn = .signedIn
        PlexOutbox.shared.put(server: PlexSample.server.id.raw, item: "1", session: "a", state: "paused", place: 5, length: 100, when: Date(), ended: false, continuing: false)
        let settings = try ST210.pane(.network)
        var done = 0
        NetworkSettingsPane.askAndForget { done += 1 }
        await wait { settings.attachedSheet != nil }
        XCTAssertNotNil(house.desk, "nothing goes before the yes")
        settings.endSheet(try XCTUnwrap(settings.attachedSheet), returnCode: .alertSecondButtonReturn)
        await wait { settings.attachedSheet == nil }
        XCTAssertNotNil(house.desk); XCTAssertEqual(PlexOutbox.shared.all.count, 1); XCTAssertEqual(done, 0)
        NetworkSettingsPane.askAndForget { done += 1 }
        await wait { settings.attachedSheet != nil }
        settings.endSheet(try XCTUnwrap(settings.attachedSheet), returnCode: .alertFirstButtonReturn)
        await wait { done == 1 }
        await house.hasLeft()
        XCTAssertNil(house.desk); XCTAssertEqual(PlexOutbox.shared.all.count, 0)
        // Signed out there is nothing to ask about.
        NetworkSettingsPane.askAndForget { done += 1 }
        XCTAssertEqual(done, 2); XCTAssertNil(settings.attachedSheet)
    }
}
