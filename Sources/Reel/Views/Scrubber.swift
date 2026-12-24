import SwiftUI

/// Timeline with chapter ticks, hover time, and drag-to-seek.
struct Scrubber: View {
    @Bindable var model: PlayerModel
    @State private var pointerFraction: Double?
    @State private var dragging = false
    @State private var pillWidth: CGFloat = 48
    @FocusState private var focused: Bool
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr
    /// Where the pointer is; the snapshot gate can pin it (`pinnedHoverFraction`) because it has no real pointer.
    private var hoverFraction: Double? { pointerFraction ?? model.pinnedHoverFraction }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let progress = model.progress
            ZStack(alignment: .leading) {
                Capsule().fill(.hdrWhite(a11y.increaseContrast ? 0.5 : 0.25)).frame(height: 4)
                // A buffered live stream: the span that can be reached is lighter than the rest; the red dot at the end is the live edge.
                if let span = model.liveTimeline, span.kind == .timeShift, model.duration > 0 {
                    let from = width * CGFloat(min(1, max(0, span.start / model.duration)))
                    Capsule().fill(.hdrWhite(a11y.increaseContrast ? 0.75 : 0.5)).frame(width: max(0, width - from), height: 4).offset(x: from)
                    Circle().fill(.hdr(Color.red)).frame(width: 6, height: 6).offset(x: width - 3).allowsHitTesting(false)
                }
                if let hoverFraction {
                    Capsule().fill(.hdrWhite(0.18)).frame(width: max(0, width * hoverFraction), height: 4)
                }
                Capsule().fill(hdr.color(.timelineFill)).frame(width: max(0, width * progress), height: 4)
                // Intro, recap and credits chapters: a faint tint on the track, over the progress, under the ticks.
                ForEach(Array(model.skipMarkerRanges.enumerated()), id: \.offset) { _, item in
                    if model.duration > 0 {
                        let from = width * CGFloat(min(1, max(0, item.range.lowerBound / model.duration)))
                        let to = width * CGFloat(min(1, max(0, item.range.upperBound / model.duration)))
                        Rectangle().fill(.hdr(Color.teal.opacity(0.55))).frame(width: max(2, to - from), height: 4).offset(x: from)
                            .allowsHitTesting(false)
                    }
                }
                loopMarkers(width: width)
                ForEach(Array(Self.tickPositions(chapters: model.chapters, duration: model.duration, width: width).enumerated()), id: \.offset) { _, x in
                    Rectangle().fill(.black.opacity(a11y.increaseContrast ? 0.85 : 0.6)).frame(width: 2, height: 4)
                        .offset(x: x - 1)
                        .allowsHitTesting(false)
                }
                // Bookmarks: a small downward triangle above the track (a shape no chapter tick or loop mark has), never in the way of a drag.
                ForEach(BookmarkList.markerPositions(model.bookmarks, duration: model.duration, width: Double(width)), id: \.bookmark.id) { item in
                    BookmarkMarkerShape().fill(.hdr(Color.orange)).frame(width: Self.bookmarkWidth, height: Self.bookmarkHeight)
                        .overlay(BookmarkMarkerShape().stroke(.black.opacity(0.7), lineWidth: 1))
                        .offset(x: CGFloat(item.x) - Self.bookmarkWidth / 2, y: -8)
                        .allowsHitTesting(false)
                }
                Circle()
                    .fill(hdr.color(.timelineKnob))
                    .frame(width: 12, height: 12)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .offset(x: width * progress - 6)
                    .opacity(hoverFraction != nil || dragging || focused ? 1 : 0)
                if let hoverFraction, model.duration > 0, !dragging {
                    let hoverTime = hoverFraction * model.duration
                    let chapter = model.chapterTitle(at: hoverTime)
                    let mark = width > 0 ? BookmarkList.near(hoverTime, tolerance: Self.bookmarkReach / Double(width) * model.duration, in: model.bookmarks) : nil
                    let lines = CGFloat((chapter == nil ? 0 : 1) + (mark == nil ? 0 : 1))
                    thumbnail(width: width, fraction: hoverFraction, lift: lines * Self.chapterLine)
                    VStack(spacing: 1) {
                        if let mark {
                            Text("\(Image(systemName: "bookmark.fill")) \(mark.shownName)")   // HDR-exempt: a one-part symbol inside a text, raised with it
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 220)
                                .foregroundStyle(.hdr(Color.orange))
                        }
                        if let chapter {
                            Text(chapter)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 220)
                                .foregroundStyle(.hdrWhite(0.92))
                        }
                        Text(TimeFormatting.clock(hoverTime, forceHours: model.duration >= 3600))
                            .timeStyle()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pillWidth = $0 }
                    .offset(x: min(max(0, width * hoverFraction - pillWidth / 2), max(0, width - pillWidth)),
                            y: -24 - lines * Self.chapterLine)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: geometry.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    pointerFraction = width > 0 ? min(1, max(0, point.x / width)) : nil
                    if let hoverFraction, model.duration > 0, !dragging { model.hoverTimeline(at: hoverFraction * model.duration) }
                case .ended:
                    pointerFraction = nil
                    model.endHoverTimeline()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard model.duration > 0, width > 0 else { return }
                        if !dragging { dragging = true; model.beginScrub() }
                        model.scrub(to: min(1, max(0, value.location.x / width)) * model.duration)
                    }
                    .onEnded { _ in
                        dragging = false
                        if model.isScrubbing { model.endScrub() }
                    }
            )
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay { if focused { BarFocusRing(cornerRadius: 6) } }
        // A real slider for assistive technology: VoiceOver's increment and decrement seek by the skip interval. The A–B
        // markers, chapter ticks and the hover preview are drawn only; the spoken value says everything they show.
        .accessibilityRepresentation {
            let span = max(1, model.duration)
            Slider(value: Binding(get: { min(span, model.displayTime) }, set: { model.seek(to: $0) }),   // HDR-exempt: for assistive technology only, never drawn
                   in: 0...span, step: min(span, max(1, Preferences.shared.skipInterval)))
                .accessibilityLabel("Timeline")
                .accessibilityValue(model.timelineSpokenValue)
                .accessibilityHint("Adjust to seek by \(Int(Preferences.shared.skipInterval)) seconds")
                .accessibilityActions {
                    Button("Add Bookmark") { model.addBookmark() }
                    if !model.bookmarks.isEmpty {
                        Button("Next Bookmark") { model.nextBookmark() }
                        Button("Previous Bookmark") { model.previousBookmark() }
                        ForEach(model.bookmarks) { item in Button("Go to bookmark \(item.shownName)") { model.jumpToBookmark(item) } }
                    }
                }
        }
    }
}

extension PlayerModel {
    /// "1 minute 20 seconds of 42 minutes", plus the A–B loop when one is set.
    var timelineSpokenValue: String {
        var text = Self.timelineSpokenValue(time: displayTime, duration: duration, loopStart: abLoop.a, loopEnd: abLoop.b)
        if let chapter = chapterSpokenDescription { text += ", " + chapter.prefix(1).lowercased() + chapter.dropFirst() }
        if let marks = bookmarksSpokenSummary { text += ", " + marks }
        return text
    }

    static func timelineSpokenValue(time: Double, duration: Double, loopStart: Double?, loopEnd: Double?) -> String {
        var text = "\(TimeFormatting.spoken(time)) of \(TimeFormatting.spoken(duration))"
        switch (loopStart, loopEnd) {
        case let (a?, b?): text += ", loop from \(TimeFormatting.spoken(a)) to \(TimeFormatting.spoken(b))"
        case let (a?, nil): text += ", loop starts at \(TimeFormatting.spoken(a))"
        default: break
        }
        return text
    }
}

/// The bookmark marker: a triangle pointing down at the moment.
struct BookmarkMarkerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

extension Scrubber {
    /// Height the chapter title adds to the hover label.
    static let chapterLine: CGFloat = 15
    static let bookmarkWidth: CGFloat = 9
    static let bookmarkHeight: CGFloat = 7
    /// How close in points the pointer must be to a marker for the hover preview to name it.
    static let bookmarkReach = 6.0

    /// x of each chapter start after the first, thinned so ticks never sit closer than `minimumGap` points (hundreds of
    /// chapters on a narrow bar would otherwise turn the track into a barcode).
    static func tickPositions(chapters: [ChapterInfo], duration: Double, width: CGFloat, minimumGap: CGFloat = 4) -> [CGFloat] {
        guard duration > 0, width > 0, !chapters.isEmpty else { return [] }
        var result: [CGFloat] = []
        var last: CGFloat = 0
        for chapter in chapters where chapter.start > 0.5 {
            let x = width * CGFloat(min(1, max(0, chapter.start / duration)))
            if x - last >= minimumGap, width - x >= 1 { result.append(x); last = x }
        }
        return result
    }

    /// Preview frame shown above the hover time; sized from the picture, floats over the video (no layout effect).
    @ViewBuilder
    fileprivate func thumbnail(width: CGFloat, fraction: Double, lift: CGFloat = 0) -> some View {
        if let image = model.hoverThumbnail {
            let size = Self.thumbnailSize(for: image)
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: Radius.thumbnail + 2, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.thumbnail + 2, style: .continuous).strokeBorder(.hdrWhite(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
                .offset(x: min(max(0, width * fraction - size.width / 2), max(0, width - size.width)), y: -(36 + lift + size.height / 2))
                .allowsHitTesting(false)
        }
    }

    /// Fits the picture in 176 × 100 points, keeping its shape.
    static func thumbnailSize(for image: CGImage) -> CGSize {
        let w = CGFloat(max(1, image.width)), h = CGFloat(max(1, image.height))
        let scale = min(176 / w, 100 / h)
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    /// The A–B range as a tinted band on the track with a tick at each end.
    @ViewBuilder
    fileprivate func loopMarkers(width: CGFloat) -> some View {
        if model.duration > 0 {
            let a = model.abLoop.a.map { width * min(1, $0 / model.duration) }
            let b = model.abLoop.b.map { width * min(1, $0 / model.duration) }
            if let a, let b {
                Rectangle().fill(hdr.color(.loopBand, sdr: Color.yellow.opacity(0.85), opacity: 0.85)).frame(width: max(0, b - a), height: 4).offset(x: a)
            }
            if let a {
                Rectangle().fill(hdr.color(.loopBand)).frame(width: 3, height: 12).offset(x: a - 1.5)
            }
            if let b {
                Rectangle().fill(hdr.color(.loopBand)).frame(width: 3, height: 12).offset(x: b - 1.5)
            }
        }
    }
}
