import CoreGraphics
import XCTest
@testable import Reel

/// Round X9: a headless check that subtitles, closed captions and the second subtitle track are placed inside the visible picture in every projection
/// and 3D view mode and in the Mini Video Player at its smallest. The frames come from the real layout code (SubtitleRects, SubtitleOverlay,
/// BottomAnchoredLayout, SecondSubtitleLayout, PlayerLayout, ProjectionSetup.displaySize); nothing is drawn, so no display is needed.
/// Closed captions are drawn by the same overlay as every other text cue (their own style only changes color and background), so they share these frames.
enum CaptionPlacementHarness {
    struct Case: CustomStringConvertible {
        var setup: ProjectionSetup
        var frame: CGSize
        var window: CGSize
        var barShown: Bool
        var playlist: Bool
        var margin: Double
        var description: String {
            "\(setup.kind.title)/\(setup.layout.title)/\(setup.view.title) frame \(Int(frame.width))x\(Int(frame.height)) window \(Int(window.width))x\(Int(window.height)) bar \(barShown) playlist \(playlist) margin \(margin)"
        }
    }

    struct Result { var picture: CGRect; var main: CGRect; var second: CGRect? }

    /// The setups of every projection kind and every 3D view mode (a flat picture with each layout; a projected picture with each layout).
    static var setups: [ProjectionSetup] {
        var out: [ProjectionSetup] = [.flat]
        for kind in ProjectionKind.allCases {
            for layout in [StereoLayout.mono, .sideBySide, .topBottom, .multiView] {
                for view in StereoView.allCases {
                    if layout == .mono && view != .leftEye { continue }
                    out.append(ProjectionSetup(kind: kind, layout: layout, view: view, swapEyes: false))
                }
            }
        }
        return out
    }

    /// The picture's shape in the window as the player computes it.
    static func shownSize(_ setup: ProjectionSetup, frame: CGSize) -> CGSize {
        if setup.rendersThroughProjection, setup.looksAround { return CGSize(width: 1280, height: 720) }
        return setup.rendersThroughProjection ? (setup.displaySize(frameWidth: frame.width, frameHeight: frame.height) ?? frame) : frame
    }

    static func evaluate(_ c: Case, secondSubtitle position: SecondSubtitleSettings.Position?) -> Result {
        let natural = shownSize(c.setup, frame: c.frame)
        let looksAround = c.setup.rendersThroughProjection && c.setup.looksAround
        let rect = SubtitleRects.videoRect(natural: natural, framing: Framing(), looksAround: looksAround, in: c.window)
        let style = SubtitleStyle(textColor: .white, background: .box, bottomMargin: c.margin, useCaptionStyle: false)
        let fontSize = SubtitleOverlay(cues: [], videoRect: rect, scale: 1, style: style).fontSize
        let placement = c.playlist ? PlayerLayout.subtitlePlacement(in: c.window, videoMinX: rect.minX, barShown: c.barShown, subtitleFontSize: fontSize)
                                   : SubtitleLayout.Placement(trailingInset: 0, abovePanel: false)
        let overlay = SubtitleOverlay(cues: [], videoRect: rect, scale: 1, bottomInset: c.barShown ? ControlBarLayout.reservedHeight : 0,
                                      abovePanel: placement.abovePanel, style: style)
        let height = SubtitleLayout.textBlockHeight(fontSize: fontSize, lines: 2)
        let width = max(120, (rect.width - placement.trailingInset) * 0.85)
        let midX = (c.window.width - placement.trailingInset) / 2
        let top = BottomAnchoredLayout.top(viewHeight: c.window.height, bottomPadding: overlay.bottomPadding, height: height, minTop: overlay.topLimit)
        var main = CGRect(x: midX - width / 2, y: top, width: width, height: height)
        var second: CGRect?
        if let position {
            let secondFont = SecondSubtitleLayout.fontSize(videoHeight: rect.height, scale: 1)
            let p = SecondSubtitleLayout.placement(position: position, container: c.window, videoRect: rect, secondFontSize: secondFont, mainTop: top,
                                                   trailingInset: placement.trailingInset, abovePanel: placement.abovePanel, statistics: nil, sleepOffer: false)
            switch p.mode {
            case .hidden: break
            case .top: second = SecondSubtitleLayout.topBand(p, container: c.window, videoWidth: rect.width, fontSize: secondFont)
            case .aboveMain:
                // Stacked inside the main block: the block grows upward by `extraHeight`.
                let grown = BottomAnchoredLayout.top(viewHeight: c.window.height, bottomPadding: overlay.bottomPadding, height: height + p.extraHeight, minTop: overlay.topLimit)
                second = CGRect(x: main.minX, y: grown, width: main.width, height: p.extraHeight)
                main = CGRect(x: main.minX, y: grown + p.extraHeight, width: main.width, height: height)
            }
        }
        return Result(picture: rect, main: main, second: second)
    }

    /// Frames that do not sit inside the visible picture (and the window), with a half-point tolerance.
    static func violations(_ c: Case, secondSubtitle: SecondSubtitleSettings.Position? = nil) -> [String] {
        let r = evaluate(c, secondSubtitle: secondSubtitle)
        let window = CGRect(origin: .zero, size: c.window)
        var out: [String] = []
        func check(_ name: String, _ rect: CGRect?) {
            guard let rect else { return }
            let allowed = r.picture.intersection(window).insetBy(dx: -0.5, dy: -0.5)
            // A block larger than the picture on one axis cannot be inside it on that axis: text keeps a readable least width (120 pt) and
            // is two lines tall at the least font size, so a very narrow or very short picture is judged on the other axis only.
            let fitsAcross = rect.width <= allowed.width, fitsDown = rect.height <= allowed.height
            let insideAcross = rect.minX >= allowed.minX && rect.maxX <= allowed.maxX
            let insideDown = rect.minY >= allowed.minY && rect.maxY <= allowed.maxY
            if (fitsAcross && !insideAcross) || (fitsDown && !insideDown) { out.append("\(name) \(rect.integral) leaves the picture \(r.picture.integral)") }
        }
        check("subtitle", r.main)
        check("second subtitle", r.second)
        return out
    }
}

final class RoundX9CaptionPlacementTests: XCTestCase {
    nonisolated(unsafe) private static var evaluated = 0
    private let frames = [CGSize(width: 1920, height: 1080), CGSize(width: 3840, height: 1080), CGSize(width: 1920, height: 2160), CGSize(width: 1080, height: 1920), CGSize(width: 4096, height: 2048)]
    private var windows: [CGSize] {
        [CGSize(width: 960, height: 540), CGSize(width: 1280, height: 720), CGSize(width: 800, height: 450), CGSize(width: 480, height: 270), CGSize(width: 1920, height: 1080), CGSize(width: 1100, height: 400)]
    }

    /// `windows` nil: the Mini Video Player, whose window takes the shape of the picture shown and is never narrower than its minimum.
    private func run(windows: [CGSize]?, playlist: [Bool], margins: [Double], bars: [Bool] = [true, false], second: [SecondSubtitleSettings.Position?] = [nil, .top, .aboveMain]) -> [String] {
        var found: [String] = []
        for setup in CaptionPlacementHarness.setups {
            for frame in frames {
                let shown = CaptionPlacementHarness.shownSize(setup, frame: frame)
                let shape = MiniPlayerLayout.sanitized(shown)
                let mini = CGSize(width: MiniPlayerLayout.minimumWidth, height: (MiniPlayerLayout.minimumWidth * shape.height / shape.width).rounded())
                for window in windows ?? [mini] {
                    for bar in bars { for list in playlist { for margin in margins { for position in second {
                        let c = CaptionPlacementHarness.Case(setup: setup, frame: frame, window: window, barShown: bar, playlist: list, margin: margin)
                        Self.evaluated += 1
                        for v in CaptionPlacementHarness.violations(c, secondSubtitle: position) { found.append("\(c) second \(String(describing: position)): \(v)") }
                    } } } }
                }
            }
        }
        return found
    }

    func testEverySetupKeepsSubtitlesInsideThePictureAtOrdinaryWindowSizes() {
        Self.evaluated = 0
        let found = run(windows: windows, playlist: [false], margins: [SubtitleStyle.defaultMargin])
        XCTAssertGreaterThan(Self.evaluated, 5000, "the harness really went through the cases")
        XCTAssertTrue(found.isEmpty, "\(found.count) placements leave the picture, first: \(found.prefix(8).joined(separator: "\n"))")
        if ProcessInfo.processInfo.environment["REEL_X9_SUMMARY"] == "1" {
            var groups: [String: Int] = [:]
            for line in found { let parts = line.components(separatedBy: " second "); groups[(line.contains("bar true") ? "bar " : "nobar ") + (parts.last?.components(separatedBy: ":").first ?? "") + " " + (line.contains("subtitle (") ? "" : "") + String(parts.last?.split(separator: ":").dropFirst().first?.prefix(18) ?? ""), default: 0] += 1 }
            for (k, v) in groups.sorted(by: { $0.key < $1.key }) { print("GROUP \(k): \(v)") }
        }
    }

    func testEverySetupKeepsSubtitlesInsideThePictureInTheMiniVideoPlayerAtItsSmallestWidth() {
        let found = run(windows: nil, playlist: [false], margins: [SubtitleStyle.defaultMargin])
        XCTAssertTrue(found.isEmpty, "\(found.count) placements leave the picture, first: \(found.prefix(8).joined(separator: "\n"))")
    }

    /// The largest bottom margin lifts the text far up; in a letterboxed picture it stops at the picture's top edge, not in the black bar above it.
    /// (With the playlist panel open the text deliberately sits beside the panel or just above the control bar, which can be outside a narrow picture,
    /// so that layout is not part of this check.)
    func testTheLargestMarginKeepsSubtitlesInsideThePicture() {
        let found = run(windows: windows, playlist: [false], margins: [SubtitleStyle.marginRange.upperBound])
        XCTAssertTrue(found.isEmpty, "\(found.count) placements leave the picture, first: \(found.prefix(8).joined(separator: "\n"))")
    }
}
