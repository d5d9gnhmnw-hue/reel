import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane E204, point 6: the start buttons are whole beside a playlist panel that was dragged to its widest.
@MainActor
final class HuntE204StartPageTests: PlexHouseCase {
    /// The start page with its panel, as the player window draws it.
    private func picture(_ width: Int, panel: CGFloat) async throws -> NSBitmapImageRep {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.listPanel.isShown = true
        model.transcript.width = panel
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: PlayerRootView(model: model).preferredColorScheme(.dark))
        window.orderBack(nil)
        defer { window.close() }
        await pause(0.6)
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        if let folder = ProcessInfo.processInfo.environment["E204_CAPTURES"] {
            try? picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("start-\(width)-\(Int(panel)).png"))
        }
        return picture
    }

    /// The first column with something lit, in points.
    private func leftEdge(_ picture: NSBitmapImageRep, _ width: Int) -> Int {
        let scale = max(1, picture.pixelsWide / width)
        let first = (0..<picture.pixelsWide).first { x in (0..<picture.pixelsHigh).contains { (picture.colorAt(x: x, y: $0)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0) > 0.12 } }
        return (first ?? 0) / scale
    }

    func testTheButtonsAreWholeBesideTheWidestPanel() async throws {
        for width in [640, 700, 740, 800] {
            let edge = leftEdge(try await picture(width, panel: 520), width)
            XCTAssertGreaterThanOrEqual(edge, 20, "\(width): cut at the left")
        }
    }

    func testThePanelKeepsItsWidthWhereThereIsRoom() {
        for (width, preferred, expected) in [(1200.0, 520.0, 520.0), (640, 330, 330), (600, 330, 330), (700, 260, 260), (320, 520, 296)] {
            XCTAssertEqual(PlayerLayout.startPagePanelWidth(in: CGSize(width: width, height: 400), panel: .init(preferredWidth: preferred)), expected, "\(width), \(preferred)")
        }
    }

    func testTheRoomKeptIsThatOfTheSmallestButtons() {
        let host = NSHostingView(rootView: WelcomeButtons(form: .twoRows))
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, PlayerLayout.startPageRoom)
        XCTAssertGreaterThan(host.fittingSize.width, PlayerLayout.startPageRoom - 40)
    }
}
