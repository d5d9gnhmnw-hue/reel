import CoreGraphics
import Foundation

/// Where the second subtitle track goes, as plain arithmetic so tests can check that it never lands on the main track, the statistics panel, the
/// playlist panel, the sleep offer, the skip pill or the control bar.
enum SecondSubtitleLayout {
    enum Mode: Equatable {
        /// Nothing is drawn: no second track, or the window is too small to show it without covering something.
        case hidden
        /// Centered at the top of the picture.
        case top
        /// Stacked directly above the main track, inside the same block.
        case aboveMain
    }

    struct Placement: Equatable {
        var mode: Mode
        /// Distance from the top of the window to the text (top mode).
        var topPadding: CGFloat = 0
        /// Space kept clear at the sides (top mode): the statistics panel at the left, the playlist panel at the right.
        var leadingInset: CGFloat = 0
        var trailingInset: CGFloat = 0
        /// Height the main block grows by when the second track is stacked above it (above-main mode), for the layouts that reserve room.
        var extraHeight: CGFloat = 0
    }

    /// Lowest the top text starts (under the title bar and level with the statistics panel's first row).
    static let topMinimum: CGFloat = 44
    static let gap: CGFloat = 10

    /// Font size of the second track: its own scale against the same base as the main one.
    static func fontSize(videoHeight: CGFloat, scale: Double) -> CGFloat { max(12, videoHeight * 0.045 * scale) }

    /// - Parameters:
    ///   - container: the window's content size.
    ///   - videoRect: where the picture is.
    ///   - mainTop: top of the main track's reserved two-line block (distance from the top of the window).
    ///   - trailingInset: width the playlist panel takes at the right (0 when none, or when the text goes above it).
    ///   - abovePanel: the main text sits over the panel (a window too narrow for both).
    ///   - statistics: the statistics panel's frame while it is shown.
    ///   - sleepOffer: the sleep offer pill (top center) is on screen.
    static func placement(position: SecondSubtitleSettings.Position, container: CGSize, videoRect: CGRect, secondFontSize: CGFloat, mainTop: CGFloat,
                          trailingInset: CGFloat, abovePanel: Bool, statistics: CGRect?, sleepOffer: Bool) -> Placement {
        let block = SubtitleLayout.textBlockHeight(fontSize: secondFontSize, lines: 2)
        func stacked() -> Placement {
            // Above the main block: needs the room between the top of the window and the main block.
            guard mainTop - block - gap >= max(4, videoRect.minY + 4) else { return Placement(mode: .hidden) }
            return Placement(mode: .aboveMain, extraHeight: block + gap)
        }
        if position == .aboveMain || abovePanel || sleepOffer { return stacked() }
        let lines = topLines(videoRect: videoRect, statistics: statistics)
        let top = lines.topPadding, leading = lines.leadingInset
        let usable = container.width - leading - trailingInset
        guard usable >= SubtitleLayout.minimumBesidePanel else { return stacked() }
        // The band must end above the main block, or the two would meet in a short window.
        guard top + block + gap <= mainTop else { return stacked() }
        return Placement(mode: .top, topPadding: top, leadingInset: leading, trailingInset: trailingInset)
    }

    /// The place of text at the top: below the title of the window (and whatever else ends at `under`), beside the statistics panel where that one
    /// reaches down to it.
    static func topLines(videoRect: CGRect, statistics: CGRect? = nil, trailingInset: CGFloat = 0, under: CGFloat = 0) -> Placement {
        let top = max(topMinimum, max(0, videoRect.minY) + max(12, videoRect.height * 0.03), under > 0 ? under + gap : 0)
        var leading: CGFloat = 0
        if let statistics, !statistics.isEmpty, statistics.maxY + gap > top { leading = statistics.maxX + gap }
        return Placement(mode: .top, topPadding: top, leadingInset: leading, trailingInset: trailingInset)
    }

    /// The rectangle the top text may occupy (for the skip pill and the tests).
    static func topBand(_ placement: Placement, container: CGSize, videoWidth: CGFloat, fontSize: CGFloat) -> CGRect {
        guard placement.mode == .top else { return .null }
        let height = SubtitleLayout.textBlockHeight(fontSize: fontSize, lines: 2)
        let room = container.width - placement.leadingInset - placement.trailingInset
        let width = min(max(120, (videoWidth - placement.leadingInset - placement.trailingInset) * 0.85), max(0, room))
        let midX = placement.leadingInset + room / 2
        return CGRect(x: midX - width / 2, y: placement.topPadding, width: width, height: height)
    }
}
