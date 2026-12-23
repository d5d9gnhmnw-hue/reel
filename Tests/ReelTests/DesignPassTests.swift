import AppKit
import XCTest
@testable import Reel

/// Rules from the design pass that can regress silently: contrast of the accent on the player's dark glass, the fixed
/// sizes of the playlist row, the corner-radius scale, and the strength of the dimming behind the control bar.
final class DesignPassTests: XCTestCase {
    /// The darkest the panel's glass is over a white picture was measured at luminance 0.09 (`--snapshot`); 0.12 leaves margin.
    private let worstPanelLuminance = 0.12

    private func luminance(of rgb: (r: Double, g: Double, b: Double)) -> Double {
        Contrast.luminance(r: rgb.r, g: rgb.g, b: rgb.b)
    }

    func testNowPlayingTitleMeetsFourPointFiveToOneForEveryAccentColor() {
        let accents: [(String, NSColor)] = [
            ("blue", NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1)),
            ("purple", NSColor(srgbRed: 0.69, green: 0.32, blue: 0.87, alpha: 1)),
            ("pink", NSColor(srgbRed: 1, green: 0.22, blue: 0.37, alpha: 1)),
            ("red", NSColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)),
            ("orange", NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1)),
            ("yellow", NSColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 1)),
            ("green", NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1)),
            ("graphite", NSColor(srgbRed: 0.6, green: 0.6, blue: 0.62, alpha: 1)),
        ]
        for (name, accent) in accents {
            let ratio = Contrast.ratio(luminance(of: AccentOnDark.rgb(accent: accent)), worstPanelLuminance)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) accent on dark glass: \(ratio)")
        }
    }

    func testPlainAccentBlueWouldHaveFailedSoTheMixIsNeeded() {
        let blue = (r: 0.04, g: 0.52, b: 1.0)
        XCTAssertLessThan(Contrast.ratio(luminance(of: blue), worstPanelLuminance), 4.5)
    }

    func testPlaylistRowKeepsItsFixedGeometry() {
        XCTAssertEqual(PlaylistRow.height, 48)
        XCTAssertEqual(PlaylistRow.thumbnailSize, CGSize(width: 64, height: 36))
        XCTAssertEqual(PlaylistRow.indicatorWidth, 16)
        XCTAssertEqual(PlaylistRow.durationWidth, 54)
        XCTAssertEqual(PlaylistPanel.headerHeight, 44)
        XCTAssertEqual(PlaylistPanel.footerHeight, 32)
    }

    func testCornerRadiiFormAScale() {
        XCTAssertGreaterThan(Radius.surface, Radius.card)
        XCTAssertGreaterThan(Radius.card, Radius.thumbnail)
        XCTAssertEqual(Radius.surface, 20)
    }

    func testControlBarStaysGlassAndTheGradientCarriesTheContrast() {
        // The bar keeps only a light tint (it is glass, not a slab); the dimming behind it must stay strong enough.
        XCTAssertLessThanOrEqual(SolidSurface.barTint, 0.5)
        XCTAssertGreaterThanOrEqual(SolidSurface.dimmingPeak, 0.8)
        // The bar fills the bottom 18...114 pt; the gradient must reach it, and cover more than just the bar.
        XCTAssertGreaterThan(SolidSurface.dimmingHeight, ControlBarLayout.reservedHeight + 80)
    }

    func testHUDAndCardsStillUseTheFullScrim() {
        XCTAssertGreaterThanOrEqual(SolidSurface.scrim, 0.5)
    }
}
