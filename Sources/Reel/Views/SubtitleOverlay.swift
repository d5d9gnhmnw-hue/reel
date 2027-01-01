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
    /// Where lines go that their author put at the top: below the title of the window, clear of the panels (SecondSubtitleLayout.topLines). Hidden: there is no
    /// room, and every line goes to the ordinary ones.
    var topPlacement: SecondSubtitleLayout.Placement? = nil

    var body: some View {
        ZStack(alignment: .bottom) {
            ForEach(cues.filter(\.isBitmap)) { cue in
                let frames = place(cue)
                ForEach(Array(cue.bitmaps.enumerated()), id: \.offset) { index, bitmap in
                    let frame = frames[index]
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
            let text = text(at: .bottom)
            let stacked = secondaryPlacement.mode == .aboveMain ? secondaryText : ""
            if hasLinesElsewhere {
                placedLines(bottom: text, stacked: stacked)
            } else if !text.isEmpty || !stacked.isEmpty {
                BottomAnchoredLayout(bottomPadding: bottomPadding, minTop: topLimit) {
                    // The second track above the main one is part of the same block, so the two can never overlap.
                    VStack(spacing: 4) {
                        if !stacked.isEmpty { StyledSubtitleText(text: stacked, fontSize: secondaryFontSize, style: secondaryStyle) }
                        if !text.isEmpty { StyledSubtitleText(text: text, fontSize: fontSize, style: style, runs: style.useCaptionStyle ? Self.runs(of: cues(at: .bottom)) : nil) }
                    }
                    .frame(maxWidth: max(120, (videoRect.width - trailingInset - leadingInset) * 0.85))
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
            }
        }
        .overlay(alignment: .top) {
            if secondaryPlacement.mode == .top, !secondaryText.isEmpty, !hasLinesElsewhere {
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

    private func cues(at place: SubtitlePlace) -> [SubtitleCue] { topPlacement?.mode == .hidden ? (place == .bottom ? cues : []) : cues.filter { $0.place == place } }

    private func text(at place: SubtitlePlace) -> String { cues(at: place).compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n") }

    /// Some line that shows now was put at the top or in the middle by its author. Without one, everything is drawn as always.
    private var hasLinesElsewhere: Bool { topPlacement?.mode != .hidden && cues.contains { $0.place != .bottom && !($0.text ?? "").isEmpty } }

    /// The ordinary lines where they always are, and beside them those for the middle and the top (under the second track when that one is at the top).
    private func placedLines(bottom: String, stacked: String) -> some View {
        let top = text(at: .top), middle = text(at: .middle)
        let upper = secondaryPlacement.mode == .top ? secondaryText : ""
        let placement = secondaryPlacement.mode == .top ? secondaryPlacement : (topPlacement ?? SecondSubtitleLayout.topLines(videoRect: videoRect))
        return PlacedLinesLayout(topPadding: placement.topPadding, topLeading: placement.leadingInset, topTrailing: placement.trailingInset, middle: videoRect.midY,
                                 bottomPadding: bottomPadding, minTop: topLimit, leading: leadingInset, trailing: trailingInset) {
            VStack(spacing: 4) {
                if !upper.isEmpty { StyledSubtitleText(text: upper, fontSize: secondaryFontSize, style: secondaryStyle) }
                if !top.isEmpty { StyledSubtitleText(text: top, fontSize: fontSize, style: style) }
            }
            .frame(maxWidth: max(120, (videoRect.width - placement.leadingInset - placement.trailingInset) * 0.85))
            VStack { if !middle.isEmpty { StyledSubtitleText(text: middle, fontSize: fontSize, style: style) } }
                .frame(maxWidth: max(120, (videoRect.width - leadingInset - trailingInset) * 0.85))
            VStack(spacing: 4) {
                if !stacked.isEmpty { StyledSubtitleText(text: stacked, fontSize: secondaryFontSize, style: secondaryStyle) }
                if !bottom.isEmpty { StyledSubtitleText(text: bottom, fontSize: fontSize, style: style, runs: style.useCaptionStyle ? Self.runs(of: cues(at: .bottom)) : nil) }
            }
            .frame(maxWidth: max(120, (videoRect.width - trailingInset - leadingInset) * 0.85))
        }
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
        max(13, Self.letterBase(videoRect: videoRect, film: pictureRect) * 0.045 * scale)
    }

    /// What the size of the letters follows: the height of the visible picture, and in an upright film its smaller side, so that a line of two rows stays
    /// two rows. `film`: the whole picture where part of it is pushed out of the view.
    static func letterBase(videoRect: CGRect, film: CGRect? = nil) -> CGFloat {
        let whole = film ?? videoRect
        return whole.height > whole.width ? min(videoRect.width, videoRect.height) : videoRect.height
    }

    /// Bitmap rects come in canvas pixels; map them onto the displayed video rect.
    private func place(_ cue: SubtitleCue) -> [CGRect] {
        PictureSubtitleLayout.frames(cue.bitmaps.map(\.rect), canvas: cue.canvasSize, picture: pictureRect ?? videoRect,
                                     view: CGSize(width: videoRect.maxX + videoRect.minX, height: videoRect.maxY + videoRect.minY),
                                     staysInView: pictureRect != nil, bottomInset: bottomInset)
    }
}

/// The lines of three places at once: its children are the block at the top, the one in the middle and the ordinary one at the bottom, each centered between
/// its insets. The bottom one lies exactly where BottomAnchoredLayout puts it; the others do not cover it, as long as the view has room for all.
struct PlacedLinesLayout: Layout {
    var topPadding: CGFloat
    var topLeading: CGFloat
    var topTrailing: CGFloat
    var middle: CGFloat
    var bottomPadding: CGFloat
    var minTop: CGFloat
    var leading: CGFloat
    var trailing: CGFloat
    static let gap: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 180))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let insets = [(topLeading, topTrailing), (leading, trailing), (leading, trailing)]
        let sizes = subviews.indices.map { subviews[$0].sizeThatFits(ProposedViewSize(width: bounds.width - insets[$0].0 - insets[$0].1, height: nil)) }
        let tops = Self.tops(viewHeight: bounds.height, heights: sizes.map(\.height), topPadding: topPadding, middle: middle, bottomPadding: bottomPadding, minTop: minTop)
        for index in subviews.indices {
            let x = bounds.midX + (insets[index].0 - insets[index].1) / 2
            subviews[index].place(at: CGPoint(x: x, y: bounds.minY + tops[index]), anchor: .top, proposal: ProposedViewSize(sizes[index]))
        }
    }

    /// Where the tops of the three blocks land (0 high: there is none).
    static func tops(viewHeight: CGFloat, heights: [CGFloat], topPadding: CGFloat, middle: CGFloat, bottomPadding: CGFloat, minTop: CGFloat) -> [CGFloat] {
        var bottom = BottomAnchoredLayout.top(viewHeight: viewHeight, bottomPadding: bottomPadding, height: heights[2], minTop: minTop)
        var floor = heights[2] > 0 ? bottom - gap : viewHeight
        let top = max(BottomAnchoredLayout.topClearance, min(topPadding, floor - heights[0]))
        // A window so low that the control bar lifts the ordinary lines to its very top: they go under the others, over the bar if need be.
        if heights[0] > 0, heights[2] > 0, top + heights[0] > floor { bottom = top + heights[0] + gap; floor = bottom - gap }
        let under = heights[0] > 0 ? top + heights[0] + gap : BottomAnchoredLayout.topClearance
        let center = max(under, min(middle - heights[1] / 2, floor - heights[1]))
        return [top, center, bottom]
    }
}

/// Where subtitles that are pictures (PGS, VobSub, DVB) go.
enum PictureSubtitleLayout {
    /// `rects` (pixels of `canvas`) in a view of `view`, over a film that lies at `picture`.
    ///
    /// The page of a Blu-ray is the whole 16:9 picture. When the black bars of the film were cut off afterwards, the page is larger than the film: it
    /// keeps its shape, lies centered over the film, and what then falls outside the view is moved inside. Every other page (a DVD's has no square pixels)
    /// fills the picture.
    static func frames(_ rects: [CGRect], canvas: CGSize?, picture: CGRect, view: CGSize, staysInView: Bool, bottomInset: CGFloat = 0) -> [CGRect] {
        let union = rects.reduce(CGRect.null) { $0.union($1) }
        let canvas = canvas ?? CGSize(width: max(union.maxX, 720), height: max(union.maxY, 480))
        guard canvas.width > 0, canvas.height > 0, picture.width > 0, picture.height > 0 else { return rects }
        var sx = picture.width / canvas.width, sy = picture.height / canvas.height
        let isCut = canvas.height >= 720 && abs(canvas.width / canvas.height - 16 / 9) < 0.02 && abs(sx / sy - 1) > 0.01
        if isCut { sx = max(sx, sy); sy = sx }
        let page = CGPoint(x: picture.midX - canvas.width * sx / 2, y: picture.midY - canvas.height * sy / 2)
        var frames = rects.map { CGRect(x: page.x + $0.minX * sx, y: page.y + $0.minY * sy, width: $0.width * sx, height: $0.height * sy) }
        // A line wider than what is left of the picture gets smaller, not cut off.
        if isCut, let widest = frames.map(\.width).max(), widest > view.width {
            let k = view.width / widest
            frames = frames.map { CGRect(x: $0.midX - $0.width * k / 2, y: $0.midY - $0.height * k / 2, width: $0.width * k, height: $0.height * k) }
        }
        if staysInView || isCut {
            // A subtitle that the crop would cut off is kept inside; the pictures of one cue in the same half keep their places to each other.
            let margin = isCut ? view.height * 0.02 : 0
            move(&frames, where: { $0.midY > view.height / 2 }) { min(0, view.height - margin - $0.maxY) }
            move(&frames, where: { $0.midY <= view.height / 2 }) { max(0, margin - $0.minY) }
            for i in frames.indices {
                if frames[i].width <= view.width { frames[i].origin.x = min(max(frames[i].minX, 0), view.width - frames[i].width) }
                if frames[i].height <= view.height { frames[i].origin.y = min(max(frames[i].minY, 0), view.height - frames[i].height) }
            }
        }
        // The control bar lifts what lies under it, as it lifts text.
        if bottomInset > 0 {
            move(&frames, where: { $0.midY > view.height / 2 }) { max(min(0, view.height - bottomInset - $0.maxY), min(0, -$0.minY)) }
        }
        return frames
    }

    private static func move(_ frames: inout [CGRect], where belongs: (CGRect) -> Bool, by distance: (CGRect) -> CGFloat) {
        let together = frames.indices.filter { belongs(frames[$0]) }
        guard !together.isEmpty else { return }
        let dy = distance(together.reduce(CGRect.null) { $0.union(frames[$1]) })
        for i in together { frames[i].origin.y += dy }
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
