import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The owner, Dec 27 2026: the Xelp button is on the start page all the time, and for somebody who is not signed in it leads to the sign-in page.
final class WelcomeXelpTests: PlexHouseCase {
    private var services: PlexHouseServices!

    override func setUp() async throws {
        try await super.setUp()
        // The button opens the one house of the app: here it gets stand-ins, never the Keychain or a server.
        services = PlexHouse.shared.services
        PlexHouse.shared.services = world.services
        world.account.signInState = .signedOut
        PlexHouse.shared.wasSignedIn = false
    }

    override func tearDown() async throws {
        PlexHouse.shared.windows.forEach { $0.close() }
        PlexHouse.shared.forget()
        PlexHouse.shared.services = services
        try await super.tearDown()
    }

    private func window<Content: View>(_ view: Content, _ size: NSSize) async -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: ZStack { Color.black; view }.preferredColorScheme(.dark))
        window.orderBack(nil)
        await pause(0.3)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func width(_ form: WelcomeButtons.Form) -> CGFloat {
        let host = NSHostingView(rootView: WelcomeButtons(form: form))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.width
    }

    func testTheButtonIsThereBeforeAnybodyHasSignedIn() {
        for form in [WelcomeButtons.Form.wide, .compact] {
            PlexFeature.forced = false
            let without = width(form)
            PlexFeature.forced = true
            let signedOut = width(form)
            PlexHouse.shared.wasSignedIn = true
            let signedIn = width(form)
            PlexHouse.shared.wasSignedIn = false
            XCTAssertGreaterThan(signedOut, without + 40, "\(form): the button is missing")
            XCTAssertEqual(signedOut, signedIn, accuracy: 0.5, "\(form): it looks the same for everybody")
        }
    }

    func testPressedBySomebodyWhoIsNotSignedInItShowsTheSignInPage() async throws {
        let size = NSHostingView(rootView: WelcomeButtons(form: .wide)).fittingSize
        let window = await window(WelcomeButtons(form: .wide), size)
        defer { window.close() }
        // The last button of the row.
        let place = NSPoint(x: size.width - 60, y: size.height / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                              context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await wait({ PlexHouse.shared.windows.count == 1 }, "the Xelp window")
        await wait({ PlexHouse.shared.entry == .signIn(nil) }, "the sign-in page")
        XCTAssertNil(PlexHouse.shared.desk)
        XCTAssertEqual(world.pages.opened, [], "the browser waits for the button on that page")
    }

    /// The smallest player window is 320 x 200 (PlayerWindowController), with 24 points at each side of the page: "Open URL…" was cut to "Open…" there.
    func testNoButtonIsCutInTheSmallestWindow() async throws {
        XCTAssertLessThanOrEqual(width(WelcomeButtons.forms.last!), 320 - 48)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        // (168: what the title bar leaves of the smallest window.)
        for (width, height) in [(320, 168), (320, 200), (320, 260), (380, 240), (480, 270)] {
            let window = await window(WelcomeView(model: model), NSSize(width: width, height: height))
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: picture)
            let scale = max(1, picture.pixelsHigh / height)
            func isLit(_ x: Int, _ y: Int) -> Bool { (picture.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0) > 0.12 }
            let rows = (0..<picture.pixelsHigh).filter { y in (0..<picture.pixelsWide).contains { isLit($0, y) } }
            let columns = (0..<picture.pixelsWide).filter { x in (0..<picture.pixelsHigh).contains { isLit(x, $0) } }
            XCTAssertGreaterThanOrEqual((rows.first ?? 0) / scale, 20, "\(width)x\(height): cut at the top")
            XCTAssertLessThanOrEqual((rows.last ?? 0) / scale, height - 20, "\(width)x\(height): cut at the bottom")
            XCTAssertGreaterThanOrEqual((columns.first ?? 0) / scale, 20, "\(width)x\(height): cut at the left")
            XCTAssertLessThanOrEqual((columns.last ?? 0) / scale, width - 20, "\(width)x\(height): cut at the right")
        }
    }
}
