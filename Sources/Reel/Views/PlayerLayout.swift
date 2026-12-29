import CoreGraphics
import Foundation

/// Where the player window's floating pieces sit, as plain arithmetic so tests can check that none lands on another.
enum PlayerLayout {
    /// The statistics panel's offset from the top-left corner of the window content.
    static let statisticsOrigin = CGPoint(x: 16, y: 40)

    /// What the statistics panel and the subtitle do about each other.
    struct StatisticsAvoidance: Equatable {
        /// Width at the left edge the subtitle text keeps clear (the panel's right edge plus a gap), 0 when it is not in the way.
        var subtitleLeadingInset: CGFloat
        /// The tallest the statistics panel may draw (it drops its lower groups to fit, and hides if even the top rows do not),
        /// nil when it fits as it is.
        var maxPanelHeight: CGFloat?
    }

    /// Off only in `--snapshot --statistics-only --no-avoidance`, which draws the 0.1.21 behavior for a before picture.
    nonisolated(unsafe) static var statisticsAvoidanceEnabled = true

    /// Gap kept between the statistics panel and the subtitle text.
    static let statisticsGap: CGFloat = 10

    /// Keeps the subtitle clear of the statistics panel. `panel` is the panel's FULL size (every row), so the answer does
    /// not change while a compacted panel is on screen. The two-line block is always reserved, so the panel does not jump
    /// when a cue appears. When the panel reaches down into the subtitle's band the text first moves right of it (when
    /// 240 pt or more is left, the same minimum as beside the playlist panel); in a window too small for that the panel
    /// drops its lower groups instead, and hides when not even the top rows fit above the text.
    static func statisticsAvoidance(in size: CGSize, panel: CGSize, subtitleBottomPadding: CGFloat, subtitleFontSize: CGFloat, trailingInset: CGFloat, extraHeight: CGFloat = 0) -> StatisticsAvoidance {
        guard statisticsAvoidanceEnabled else { return StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: nil) }
        // `extraHeight`: the second subtitle track stacked above the main one (SecondSubtitleLayout).
        let block = SubtitleLayout.textBlockHeight(fontSize: subtitleFontSize, lines: 2) + extraHeight
        let textTop = BottomAnchoredLayout.top(viewHeight: size.height, bottomPadding: subtitleBottomPadding, height: block)
        let panelBottom = statisticsOrigin.y + panel.height
        if panelBottom + statisticsGap <= textTop { return StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: nil) }
        let besideLeft = statisticsOrigin.x + panel.width + statisticsGap
        if size.width - trailingInset - besideLeft >= SubtitleLayout.minimumBesidePanel {
            return StatisticsAvoidance(subtitleLeadingInset: besideLeft, maxPanelHeight: nil)
        }
        return StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: max(0, textTop - statisticsGap - statisticsOrigin.y))
    }

    /// What the trailing side panel asks of the window: the playlist and the transcript share one slot, one shown at a time.
    struct PanelSpec: Equatable {
        /// The width the panel keeps unless the window is very narrow.
        var preferredWidth: CGFloat = PlaylistPanel.width
        /// A panel that yields in a small window so a strip of the picture stays visible (the transcript); the playlist covers up to 24 pt from the edge.
        var leavesPicture = false

        static let playlist = PanelSpec()
        static func transcript(width: CGFloat) -> PanelSpec { PanelSpec(preferredWidth: width, leavesPicture: true) }
    }

    /// The least picture width the transcript leaves in a small window.
    static let pictureStrip: CGFloat = 110
    /// The range of widths the owner can drag the side panel to.
    static let panelWidthRange: ClosedRange<CGFloat> = 260...520

    /// The panel keeps its width unless the window is very narrow.
    static func panelWidth(in size: CGSize, panel: PanelSpec = .playlist) -> CGFloat {
        min(panel.preferredWidth, max(200, size.width - 24 - (panel.leavesPicture ? pictureStrip : 0)))
    }

    /// What the start page needs for its buttons two by two (`WelcomeButtons`).
    static let startPageRoom: CGFloat = 232
    /// Over the start page a panel that was dragged wider than usual gives that room back, down to the usual width. (72: the page's margins and the panel's.)
    static func startPagePanelWidth(in size: CGSize, panel: PanelSpec) -> CGFloat {
        let width = panelWidth(in: size, panel: panel)
        return min(width, max(PlaylistPanel.width, size.width - 72 - startPageRoom))
    }

    /// The control bar steps aside for the panel when the window is wide enough for both; otherwise the panel stops above the bar.
    static func insetsControls(in size: CGSize, panel: PanelSpec = .playlist) -> Bool { size.width - panelWidth(in: size, panel: panel) - 12 - 40 >= 620 }

    /// The least the panel may be: header, footer, their two dividers (the search field only shows when the panel is taller than this by its own height) and two full rows (from a 320 pt window up).
    static let panelMinimumHeight: CGFloat = PlaylistPanel.headerHeight + PlaylistPanel.footerHeight + 2 * PlaylistRow.height + 2

    /// The panel's top edge below the top of the layout area (which starts under the 32 pt title bar). It rises to
    /// `panelTopMinimum` (just under the traffic lights) when a short window needs the room for rows.
    static let panelTopPreferred: CGFloat = 44
    static let panelTopMinimum: CGFloat = 12

    /// Gap kept between the panel's bottom edge and the control bar when the panel is squeezed down to its minimum.
    private static let barGap: CGFloat = 2

    /// Largest distance from the window bottom to the panel's bottom that still leaves `panelMinimumHeight`.
    private static func roomForMinimumPanel(in size: CGSize) -> CGFloat { size.height - panelTopMinimum - panelMinimumHeight }

    /// The panel's top edge: the usual 44 pt, rising as far as 12 pt when the window is too short for two rows otherwise.
    static func panelTop(in size: CGSize, bottomPadding: CGFloat) -> CGFloat {
        max(panelTopMinimum, min(panelTopPreferred, size.height - bottomPadding - panelMinimumHeight))
    }

    /// Distance from the window bottom to the bottom of the text when subtitles sit above the control bar, under the panel.
    private static func stackedTextBottom(barShown: Bool) -> CGFloat {
        SubtitleLayout.abovePanelBottomPadding(bottomInset: barShown ? ControlBarLayout.reservedHeight : 0)
    }

    /// Whether a two-line cue can sit above the control bar with the panel (header, footer, two rows) still above it.
    static func canStackSubtitlesBelowPanel(in size: CGSize, barShown: Bool, subtitleFontSize: CGFloat) -> Bool {
        stackedTextBottom(barShown: barShown) + SubtitleLayout.textBlockHeight(fontSize: subtitleFontSize, lines: 2) <= roomForMinimumPanel(in: size)
    }

    /// Where subtitles go while the playlist panel is open: beside the panel when the picture leaves room, stacked under
    /// the panel when the window is narrow but tall enough for both, and otherwise squeezed beside the panel (a narrow
    /// column) so the list never gives way to the text.
    static func subtitlePlacement(in size: CGSize, videoMinX: CGFloat, barShown: Bool, subtitleFontSize: CGFloat, panel spec: PanelSpec = .playlist) -> SubtitleLayout.Placement {
        let panel = panelWidth(in: size, panel: spec) + 24
        let placement = SubtitleLayout.placement(viewWidth: size.width, videoMinX: videoMinX, panelWidth: panel)
        guard placement.abovePanel else { return placement }
        if canStackSubtitlesBelowPanel(in: size, barShown: barShown, subtitleFontSize: subtitleFontSize) { return placement }
        return SubtitleLayout.Placement(trailingInset: panel, abovePanel: false)
    }

    /// Distance from the window's bottom edge to the bottom of the playlist panel.
    static func panelBottomPadding(in size: CGSize, barShown: Bool, subtitleFontSize: CGFloat = 0, subtitlesAbovePanel: Bool = false, panel: PanelSpec = .playlist) -> CGFloat {
        let aboveBar = barShown && !insetsControls(in: size, panel: panel)
        let preferred: CGFloat = aboveBar ? 138 : 12
        // The panel stops above the bar, with a comfortable gap while the window is tall and a thin one when it is not,
        // so that two rows stay visible from 320 pt up. Below that the panel still stops at the bar.
        let clearance: CGFloat = aboveBar ? ControlBarLayout.barHeightAboveBottom + barGap : 12
        let base = max(clearance, min(preferred, roomForMinimumPanel(in: size)))
        guard subtitlesAbovePanel else { return base }
        // Subtitles that cannot sit beside the panel sit just above the bar; the panel stops above them (room for two lines).
        let twoLines = stackedTextBottom(barShown: barShown) + SubtitleLayout.textBlockHeight(fontSize: subtitleFontSize, lines: 2)
        return max(base, min(twoLines, max(base, roomForMinimumPanel(in: size))))
    }

    /// The playlist panel's frame in the window (top-left origin), where it is shown.
    static func panelFrame(in size: CGSize, bottomPadding: CGFloat, panel: PanelSpec = .playlist) -> CGRect {
        let width = panelWidth(in: size, panel: panel)
        let top = panelTop(in: size, bottomPadding: bottomPadding)
        return CGRect(x: size.width - 12 - width, y: top, width: width, height: max(0, size.height - top - bottomPadding))
    }

    /// Where the center message (volume, speed, A–B loop) goes: the middle of the window, unless that lands on one of the
    /// `avoid` rectangles (the statistics panel, the playlist panel); then the nearest free spot beside or above/below it.
    static func hudFrame(container: CGSize, hud: CGSize, avoid: [CGRect]) -> CGRect {
        let centered = CGRect(x: (container.width - hud.width) / 2, y: (container.height - hud.height) / 2, width: hud.width, height: hud.height)
        let gap: CGFloat = 12
        let keepClear = avoid.filter { !$0.isEmpty }.map { $0.insetBy(dx: -8, dy: -8) }
        func free(_ r: CGRect) -> Bool { !keepClear.contains { $0.intersects(r) } }
        if free(centered) { return centered }
        let bounds = CGRect(origin: .zero, size: container).insetBy(dx: gap, dy: gap)
        var candidates: [CGRect] = []
        for r in avoid where !r.isEmpty {
            candidates.append(centered.offsetBy(dx: r.maxX + gap - centered.minX, dy: 0))
            candidates.append(centered.offsetBy(dx: r.minX - gap - hud.width - centered.minX, dy: 0))
            candidates.append(centered.offsetBy(dx: 0, dy: r.maxY + gap - centered.minY))
            candidates.append(centered.offsetBy(dx: 0, dy: r.minY - gap - hud.height - centered.minY))
        }
        func distance(_ r: CGRect) -> CGFloat { hypot(r.midX - centered.midX, r.midY - centered.midY) }
        let fits = candidates.filter { bounds.contains($0) && free($0) }
        if let best = fits.min(by: { distance($0) < distance($1) }) { return best }
        // No free spot (a very small window): the position that covers the least of what it must avoid.
        func covered(_ r: CGRect) -> CGFloat {
            keepClear.reduce(0) { total, k in let i = k.intersection(r); return total + (i.isNull ? 0 : i.width * i.height) }
        }
        let clamped = candidates.map { CGRect(x: min(max($0.minX, bounds.minX), max(bounds.minX, bounds.maxX - $0.width)),
                                               y: min(max($0.minY, bounds.minY), max(bounds.minY, bounds.maxY - $0.height)),
                                               width: $0.width, height: $0.height) }
        return ([centered] + clamped).min { (covered($0), distance($0)) < (covered($1), distance($1)) } ?? centered
    }

    // MARK: Skip pill

    /// Gap between the pill and the window's right edge, and between the pill and what it keeps clear of.
    static let skipPillMargin: CGFloat = 20
    static let skipPillGap: CGFloat = 8
    /// Lowest the pill may sit below the top of the window (under the title bar).
    static let skipPillTopLimit: CGFloat = 40

    /// Where the subtitle text goes: the two-line block the overlay reserves (so the pill does not move when a cue appears), centered in what the
    /// insets leave of the window, at most 85 % of the picture's width.
    static func subtitleBand(container: CGSize, videoWidth: CGFloat, bottomPadding: CGFloat, fontSize: CGFloat, leadingInset: CGFloat, trailingInset: CGFloat) -> CGRect {
        let height = SubtitleLayout.textBlockHeight(fontSize: fontSize, lines: 2)
        let width = min(max(120, (videoWidth - trailingInset - leadingInset) * 0.85), max(0, container.width - leadingInset - trailingInset))
        let midX = leadingInset + (container.width - leadingInset - trailingInset) / 2
        let top = BottomAnchoredLayout.top(viewHeight: container.height, bottomPadding: bottomPadding, height: height)
        return CGRect(x: midX - width / 2, y: top, width: width, height: min(height, container.height - top))
    }

    /// The Skip pill: bottom trailing, above the control bar while it is shown (the bar's top is `barHeightAboveBottom` from the bottom), left of the
    /// playlist panel (`trailingInset`), and above the subtitle block when it would land on it (`subtitleBand` is nil without subtitles). Nil when the
    /// window is too small for the pill to sit anywhere without covering the subtitles (the menu item still works).
    static func skipPillFrame(container: CGSize, pill: CGSize, barShown: Bool, trailingInset: CGFloat, subtitleBand: CGRect?, avoid: [CGRect] = []) -> CGRect? {
        let x = max(skipPillMargin, container.width - trailingInset - skipPillMargin - pill.width)
        let bottomEdge: CGFloat = barShown ? ControlBarLayout.barHeightAboveBottom + 12 : 24
        var y = container.height - bottomEdge - pill.height
        if let band = subtitleBand, !band.isEmpty {
            let rect = CGRect(x: x, y: y, width: pill.width, height: pill.height).insetBy(dx: -skipPillGap, dy: -skipPillGap)
            if rect.intersects(band) { y = band.minY - skipPillGap - pill.height }
        }
        let obstacles = avoid.filter { !$0.isEmpty } + (subtitleBand.map { [$0] } ?? [])
        let bounds = CGRect(origin: .zero, size: container)
        func fits(_ r: CGRect) -> Bool {
            r.minY >= skipPillTopLimit && r.minX >= 0 && bounds.contains(r)
                && !obstacles.contains { $0.intersects(r.insetBy(dx: -skipPillGap / 2, dy: -skipPillGap / 2)) }
        }
        let preferred = CGRect(x: x, y: y, width: pill.width, height: pill.height)
        if fits(preferred) { return preferred }
        // Something else sits where the pill goes (the statistics panel in a narrow window, the playlist panel in a small one): next to it or above it.
        var candidates: [CGRect] = []
        for r in avoid where !r.isEmpty {
            candidates.append(preferred.offsetBy(dx: r.minX - skipPillGap - preferred.maxX, dy: 0))
            candidates.append(preferred.offsetBy(dx: 0, dy: r.minY - skipPillGap - preferred.maxY))
            candidates.append(preferred.offsetBy(dx: r.minX - skipPillGap - preferred.maxX, dy: r.minY - skipPillGap - preferred.maxY))
        }
        return candidates.first(where: fits)
    }
}
