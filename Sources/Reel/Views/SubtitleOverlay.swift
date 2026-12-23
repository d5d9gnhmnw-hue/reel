import SwiftUI

/// Draws text cues near the bottom of the picture and bitmap cues where the disc put them.
struct SubtitleOverlay: View {
    let cues: [SubtitleCue]
    /// The picture as far as it is visible in the view (text is laid out against this).
    let videoRect: CGRect
    /// The whole picture when Fill, zoom or an aspect override pushes part of it out of the view; bitmap cues are placed on
    /// it and then kept inside the view. Nil when the picture is `videoRect`.
    var pictureRect: CGRect? = nil
    let scale: Double
    /// Height of chrome covering the bottom of the picture (the control bar), so text stays readable.
    var bottomInset: CGFloat = 0
    /// Width at the right edge the text keeps clear (the playlist panel, when the window is wide enough to show both).
    var trailingInset: CGFloat = 0
    /// Width at the left edge the text keeps clear (the statistics panel, when it reaches down to the text).
    var leadingInset: CGFloat = 0
    /// The window is too narrow for the text beside the playlist panel: it sits just above the control bar, where the panel stops.
    var abovePanel = false
    /// Color, background and position from Settings (read here so the overlay follows changes live).
    var style: SubtitleStyle = Preferences.shared.subtitleStyle
    /// The second subtitle track (Subtitles ▸ Second Subtitle Track): its text lines, where it goes, and how it looks.
    var secondaryCues: [SubtitleCue] = []
    var secondaryPlacement = SecondSubtitleLayout.Placement(mode: .hidden)
    var secondaryStyle = SecondSubtitleSettings.shared.style
    var secondaryFontSize: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            ForEach(cues.filter(\.isBitmap)) { cue in
                ForEach(Array(cue.bitmaps.enumerated()), id: \.offset) { _, bitmap in
                    let frame = place(bitmap.rect, canvas: cue.canvasSize)
                    Image(decorative: bitmap.image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            let text = cues.compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
            let stacked = secondaryPlacement.mode == .aboveMain ? secondaryText : ""
            if !text.isEmpty || !stacked.isEmpty {
                BottomAnchoredLayout(bottomPadding: bottomPadding, minTop: topLimit) {
                    // The second track above the main one is part of the same block, so the two can never overlap.
                    VStack(spacing: 4) {
                        if !stacked.isEmpty { StyledSubtitleText(text: stacked, fontSize: secondaryFontSize, style: secondaryStyle) }
                        if !text.isEmpty { StyledSubtitleText(text: text, fontSize: fontSize, style: style, runs: style.useCaptionStyle ? Self.runs(of: cues) : nil) }
                    }
                    .frame(maxWidth: max(120, (videoRect.width - trailingInset - leadingInset) * 0.85))
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
            }
        }
        .overlay(alignment: .top) {
            if secondaryPlacement.mode == .top, !secondaryText.isEmpty {
                StyledSubtitleText(text: secondaryText, fontSize: secondaryFontSize, style: secondaryStyle)
                    .frame(maxWidth: max(120, (videoRect.width - secondaryPlacement.trailingInset - secondaryPlacement.leadingInset) * 0.85))
                    .padding(.top, secondaryPlacement.topPadding)
                    .padding(.leading, secondaryPlacement.leadingInset)
                    .padding(.trailing, secondaryPlacement.trailingInset)
            }
        }
        .allowsHitTesting(false)
        .animation(nil, value: cues)
        // The words are already spoken in the audio; reading them again over VoiceOver would talk over the film.
        .accessibilityHidden(true)
    }

    /// The styled runs of the text cues, one line break between cues; nil when no cue carries any (everything but closed captions).
    static func runs(of cues: [SubtitleCue]) -> [CaptionRun]? {
        let texts = cues.filter { !($0.text ?? "").isEmpty }
        guard texts.contains(where: { $0.runs != nil }) else { return nil }
        var out: [CaptionRun] = []
        for (index, cue) in texts.enumerated() {
            if index > 0 { out.append(CaptionRun(text: "\n")) }
            out += cue.runs ?? [CaptionRun(text: cue.text ?? "")]
        }
        return out
    }

    /// The second track's text (text cues only; picture tracks cannot be the second track).
    var secondaryText: String { secondaryCues.compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n") }

    /// The overlay fills the whole view; the video rect tells us where the picture is.
    var viewHeight: CGFloat { videoRect.maxY + videoRect.minY }

    /// The least distance from the top of the view to the text: the top of the picture (a short picture in a tall window, with the control bar
    /// lifting the text, would otherwise put it in the black bar above the picture), and never closer than the usual clearance to the window's edge.
    var topLimit: CGFloat { max(BottomAnchoredLayout.topClearance, videoRect.minY + BottomAnchoredLayout.topClearance) }

    /// Space between the bottom of the view and the text: below the picture's edge (or the control bar), plus the chosen margin.
    var bottomPadding: CGFloat {
        if abovePanel { return SubtitleLayout.abovePanelBottomPadding(bottomInset: bottomInset) }
        let edge = min(videoRect.maxY, viewHeight - bottomInset)
        return max(0, viewHeight - edge) + videoRect.height * style.bottomMargin
    }

    var fontSize: CGFloat {
        max(13, videoRect.height * 0.045 * scale)
    }

    /// Bitmap rects come in canvas pixels; map them onto the displayed video rect.
    private func place(_ rect: CGRect, canvas: CGSize?) -> CGRect {
        let canvas = canvas ?? CGSize(width: max(rect.maxX, 720), height: max(rect.maxY, 480))
        let picture = pictureRect ?? videoRect
        let sx = picture.width / canvas.width
        let sy = picture.height / canvas.height
        var frame = CGRect(x: picture.minX + rect.minX * sx, y: picture.minY + rect.minY * sy, width: rect.width * sx, height: rect.height * sy)
        guard pictureRect != nil else { return frame }
        // The view is the centered picture's visible part's box: keep a subtitle that the crop would cut off inside it.
        let view = CGSize(width: videoRect.maxX + videoRect.minX, height: videoRect.maxY + videoRect.minY)
        if frame.width <= view.width { frame.origin.x = min(max(frame.minX, 0), view.width - frame.width) }
        if frame.height <= view.height { frame.origin.y = min(max(frame.minY, 0), view.height - frame.height) }
        return frame
    }
}

/// Puts its one child, centered, `bottomPadding` above the bottom edge, but never so high that the child's top leaves the
/// view: at the largest size with the margin at its maximum in a small window the chosen margin does not fit, and the
/// text is moved down (over the control bar if need be) instead of being cut off at the top.
struct BottomAnchoredLayout: Layout {
    var bottomPadding: CGFloat
    /// The least distance from the top of the view to the text (the picture's top, when the text must stay inside the picture).
    var minTop: CGFloat = BottomAnchoredLayout.topClearance
    /// Space kept above the text when it has to be pushed down.
    static let topClearance: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 180))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let top = max(bounds.minY + max(Self.topClearance, minTop), bounds.maxY - bottomPadding - size.height)
            subview.place(at: CGPoint(x: bounds.midX, y: top), anchor: .top, proposal: ProposedViewSize(size))
        }
    }

    /// Where the top of a child of `height` lands in a view of `viewHeight` (for tests).
    static func top(viewHeight: CGFloat, bottomPadding: CGFloat, height: CGFloat, minTop: CGFloat = topClearance) -> CGFloat {
        max(topClearance, minTop, viewHeight - bottomPadding - height)
    }
}

/// Where subtitles go while the playlist panel is open, so they stay readable at every window size.
enum SubtitleLayout {
    /// The least width worth centering text in beside the panel; below it the text is drawn over the panel instead.
    static let minimumBesidePanel: CGFloat = 240

    /// The most height `lines` lines of subtitle text take at `fontSize` (line height, 2 pt line spacing, 4 pt padding above and below).
    static func textBlockHeight(fontSize: CGFloat, lines: Int) -> CGFloat {
        CGFloat(lines) * fontSize * 1.25 + CGFloat(max(0, lines - 1)) * 2 + 9
    }

    /// Distance from the window bottom to the text when it sits above the control bar and under the playlist panel.
    static func abovePanelBottomPadding(bottomInset: CGFloat) -> CGFloat { max(bottomInset, 12) }

    struct Placement: Equatable {
        /// Width on the right the text keeps clear.
        var trailingInset: CGFloat
        /// The text is drawn above the panel (a window too narrow for both side by side).
        var abovePanel: Bool
    }

    static func placement(viewWidth: CGFloat, videoMinX: CGFloat, panelWidth: CGFloat?) -> Placement {
        guard let panelWidth else { return Placement(trailingInset: 0, abovePanel: false) }
        let free = viewWidth - panelWidth - videoMinX
        if free >= minimumBesidePanel { return Placement(trailingInset: panelWidth, abovePanel: false) }
        return Placement(trailingInset: 0, abovePanel: true)
    }
}
