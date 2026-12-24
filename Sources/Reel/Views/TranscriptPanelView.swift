import AppKit
import SwiftUI

/// The transcript panel at the trailing edge of the player window (View ▸ Show Transcript): the lines of the selected text subtitle track
/// with their start times, a search field, and a Follow button. It is the playlist panel's sibling: the same glass card, header and footer
/// heights and corner radius, drawn in the same slot, so opening one closes the other and nothing around them moves.
struct TranscriptPanelView: View {
    let model: PlayerModel
    let panel: TranscriptPanel
    /// The window's width, for the resize handle's limits.
    var containerWidth: CGFloat = 0
    /// Draws the search text as plain text instead of a field. Only for off-screen renders (the whole-interface report): after
    /// ImageRenderer draws a real text field, system buttons drawn later in the same process come out differently.
    var drawsSearchAsText = false

    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr
    @State private var dragStartWidth: CGFloat?
    /// The panel's own width, for the search row (a narrow panel drops the count and the arrows so the field keeps room to type).
    @State private var panelWidth: CGFloat = PlaylistPanel.width
    static let countMinimumPanelWidth: CGFloat = 300
    static let arrowsMinimumPanelWidth: CGFloat = 230

    static let rowHeight: CGFloat = 52
    static let timeWidth: CGFloat = 54
    static let indicatorWidth: CGFloat = 16
    static let searchHeight: CGFloat = 40
    static let followWidth: CGFloat = 84
    /// Space above the first row and below the last.
    static let listInset: CGFloat = 4

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            HDRDivider()
            if let reason = panel.reason { empty(reason) } else { TranscriptListView(model: model, panel: panel, listFocused: $listFocused) }
            HDRDivider()
            footer
        }
        .foregroundStyle(.hdrPrimary)
        .clipShape(RoundedRectangle(cornerRadius: Radius.surface, style: .continuous))
        .reelGlass(cornerRadius: Radius.surface, tint: Color.black.opacity(SolidSurface.scrim))   // HDR-exempt: the glass scrim behind the panel
        .overlay(alignment: .leading) { resizeHandle }
        .focusSection()
        .onHover { hovering in
            model.panelHoverChanged(hovering)
            if hovering { model.noteActivity() } else { model.scheduleHide() }
        }
        .onExitCommand { escape() }
        .onChange(of: panel.searchReleaseRequest) { _, _ in searchFocused = false; listFocused = true }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { panelWidth = $0 }
        .onChange(of: searchFocused) { _, focused in panel.searchHasFocus = focused }
        .onChange(of: listFocused) { _, focused in panel.listHasFocus = focused }
        .onChange(of: panel.searchFocusRequest) { _, _ in searchFocused = true }
        .onChange(of: model.displayTime) { _, _ in panel.update(time: model.subtitleClock(model.displayTime)) }
        .onChange(of: model.subtitleShownDelay) { _, _ in model.refreshTranscript() }
        .onChange(of: model.subtitleRate) { _, _ in model.refreshTranscript() }
        .onChange(of: model.selectedSubtitleTrackID) { _, _ in model.refreshTranscript() }
        .onChange(of: model.hasMedia) { _, _ in model.refreshTranscript() }
        .task {
            if panel.searchFocusRequest > 0 { searchFocused = true }
            model.refreshTranscript()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                model.tickTranscript()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcript")
    }

    // MARK: Header and search

    private var header: some View {
        HStack(spacing: 2) {
            Text("Transcript")
                .font(.headline)
                .foregroundStyle(.hdrWhite)
                .padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            BarButton(symbol: "doc.on.doc", help: "Copy transcript", size: 30, iconSize: 14, name: "Copy transcript") { panel.copyTranscript(delay: model.subtitleShownDelay, rate: model.subtitleRate) }
                .disabled(panel.transcript.isEmpty)
            BarButton(symbol: "xmark", help: "Hide transcript", size: 30, iconSize: 12) { model.showsTranscript = false }
        }
        .padding(.horizontal, 10)
        .frame(height: PlaylistPanel.headerHeight)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").hdrSymbol()
                .font(.system(size: 12))
                .foregroundStyle(.hdrSecondary)
                .accessibilityHidden(true)
            searchEntry
                .font(.system(size: 13))
                .foregroundStyle(.hdrWhite)
                .focused($searchFocused)
                .onKeyPress(.return, phases: .down) { press in
                    model.seekToNextTranscriptMatch(forward: !press.modifiers.contains(.shift))
                    return .handled
                }
                .accessibilityLabel("Search subtitles")
                .accessibilityValue(panel.matchSummary)
                .accessibilityHint("Press Return for the next match")
            if panelWidth >= Self.countMinimumPanelWidth {
                Text(panel.matchSummary)
                    .font(.system(size: 11, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(.hdrSecondary)
                    .frame(width: 70, alignment: .trailing)
                    .accessibilityLabel(panel.matchSummary.isEmpty ? "No search" : panel.matchSummary)
            }
            if panelWidth >= Self.arrowsMinimumPanelWidth {
                BarButton(symbol: "chevron.up", help: "Previous match", size: 26, iconSize: 11, name: "Previous match") { model.seekToNextTranscriptMatch(forward: false) }
                    .disabled(panel.matches.isEmpty)
                BarButton(symbol: "chevron.down", help: "Next match", size: 26, iconSize: 11, name: "Next match") { model.seekToNextTranscriptMatch(forward: true) }
                    .disabled(panel.matches.isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.searchHeight)
    }

    @ViewBuilder
    private var searchEntry: some View {
        @Bindable var panel = panel
        if drawsSearchAsText {
            Text(panel.query.isEmpty ? "Search subtitles" : panel.query)
                .foregroundStyle(panel.query.isEmpty ? .hdrSecondary : .hdrWhite)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            TextField("Search subtitles", text: $panel.query).hdrControl().textFieldStyle(.plain)
        }
    }

    private func escape() {
        if !panel.escape() { model.showsTranscript = false }
    }

    // MARK: Empty state

    private func empty(_ reason: TranscriptEmptyReason) -> some View {
        ContentUnavailableView {
            Label(reason.title, systemImage: reason == .pictures ? "photo" : "captions.bubble")
                .foregroundStyle(.hdrWhite(0.9))
        } description: {
            Text(reason.detail)
                .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
        } actions: {
            if reason.offersGenerate, model.hasMedia {
                Button("Generate Subtitles…") { model.showsGenerateSheet = true }
                    .disabled(model.generateSubtitlesUnavailableReason != nil)
            }
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(panel.transcript.count == 1 ? "1 line" : "\(panel.transcript.count) lines")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.hdrSecondary)
            Spacer(minLength: 8)
            // The slot is always there; the button only shows while the list is not following, so nothing resizes.
            Button { panel.resumeFollowing() } label: {
                Label("Follow", systemImage: "arrow.down.to.line")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: Self.followWidth, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.hdr(.accentColor))
            .opacity(panel.isPausedByHand && !panel.transcript.isEmpty ? 1 : 0)
            .allowsHitTesting(panel.isPausedByHand && !panel.transcript.isEmpty)
            .accessibilityHidden(!(panel.isPausedByHand && !panel.transcript.isEmpty))
            .accessibilityHint("Scrolls back to the line that is playing")
        }
        .padding(.horizontal, 16)
        .frame(height: PlaylistPanel.footerHeight)
    }

    // MARK: Resizing

    /// A thin strip on the panel's leading edge: drag to change the width (kept with the window).
    private var resizeHandle: some View {
        Color.clear   // HDR-exempt: an invisible hit area
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStartWidth ?? panel.width
                    dragStartWidth = start
                    model.setTranscriptWidth(start - drag.translation.width)
                }
                .onEnded { _ in dragStartWidth = nil })
            .accessibilityLabel("Resize transcript")
            .accessibilityAdjustableAction { direction in
                model.setTranscriptWidth(panel.width + (direction == .increment ? 20 : -20))
            }
    }
}

/// The list of lines. A view of its own so that a jump (which changes the rows in sight) re-evaluates this and nothing around it.
private struct TranscriptListView: View {
    let model: PlayerModel
    let panel: TranscriptPanel
    @FocusState.Binding var listFocused: Bool
    @Environment(\.reelA11y) private var a11y
    @State private var position = ScrollPosition(y: 0)
    /// What the scrolling logic remembers between events. A class, so changing it never re-evaluates the rows.
    @State private var scrolling = ScrollBookkeeping()
    /// The rows that exist right now (see TranscriptWindow); the rest of the list's height is padding, so every update costs the rows in sight.
    @State private var window: Range<Int> = 0..<0

    private static var rowHeight: CGFloat { TranscriptPanelView.rowHeight }
    private static var listInset: CGFloat { TranscriptPanelView.listInset }

    var body: some View {
        Group {
            ScrollView {
                let rows = liveRows
                VStack(spacing: 0) {
                    ForEach(rows, id: \.self) { index in
                        let line = panel.transcript.lines[index]
                        TranscriptRow(line: line, total: panel.transcript.count, query: panel.query, delay: model.subtitleShownDelay, rate: model.subtitleRate,
                                      isActive: panel.activeIndex == line.id,
                                      isSelected: panel.selection.contains(line.id),
                                      isMatch: !panel.query.isEmpty && panel.matches.binarySearchContains(line.id),
                                      isCurrentMatch: panel.matchPosition.map { panel.matches.indices.contains($0) && panel.matches[$0] == line.id } ?? false)
                            .id(line.id)
                            .contentShape(Rectangle())
                            .onTapGesture { click(line.id) }
                            .contextMenu {
                                Button("Jump to This Line") { model.seekToTranscriptLine(line.id) }
                                Divider()
                                Button("Copy Line") { panel.copyLine(line.id) }
                                Button("Copy Transcript") { panel.copyTranscript(delay: model.subtitleShownDelay, rate: model.subtitleRate) }
                            }
                    }
                }
                .padding(.top, Self.listInset + CGFloat(rows.lowerBound) * Self.rowHeight)
                .padding(.bottom, Self.listInset + CGFloat(max(0, panel.transcript.count - rows.upperBound)) * Self.rowHeight)
            }
            .scrollContentBackground(.hidden)
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollMetrics.self) { g in ScrollMetrics(offset: g.contentOffset.y, height: g.containerSize.height) } action: { old, new in
                scrolling.viewportHeight = new.height
                scrolling.lastOffset = new.offset
                let first = max(0, Int(((new.offset - Self.listInset) / Self.rowHeight).rounded(.down)))
                let last = max(first, Int(((new.offset - Self.listInset + new.height) / Self.rowHeight).rounded(.up)) - 1)
                scrolling.visible = first...last
                panel.viewReportedTop(first)
                let wanted = TranscriptWindow.rows(offset: new.offset, viewport: new.height, count: panel.transcript.count, rowHeight: Self.rowHeight, inset: Self.listInset)
                // While a jump is building its rows frame by frame the stages decide.
                if !scrolling.staging.isStaging, wanted != window { window = wanted }
                // A change of position nobody asked for is the viewer's own scrolling (wheel, trackpad, scroll bar).
                if abs(new.offset - old.offset) > 0.5, Date().timeIntervalSince(scrolling.scrolledByCode) > 0.8, old.height == new.height { panel.userScrolled() }
            }
            .onScrollPhaseChange { _, phase in
                // The viewer's own hands on the list (wheel, trackpad, scroll bar, a flick still coasting): the steps of a jump that was under way
                // describe a place they have left, and following waits. A scroll the code made reports as animating.
                guard phase == .tracking || phase == .interacting || phase == .decelerating else { return }
                scrolling.staging.cancel()
                panel.userScrolled()
                let wanted = TranscriptWindow.rows(offset: scrolling.lastOffset, viewport: scrolling.viewportHeight, count: panel.transcript.count, rowHeight: Self.rowHeight, inset: Self.listInset)
                if wanted != window { window = wanted }
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in keyPress(press) }
            .onCopyCommand {
                let text = panel.selectedText
                return text.isEmpty ? [] : [NSItemProvider(object: text as NSString)]
            }
            .onChange(of: panel.scrollRequest?.serial) { _, _ in
                guard let request = panel.scrollRequest else { return }
                scroll(to: request.index)
            }
            .onChange(of: panel.lineShift?.serial) { _, _ in
                // Lines arrived above the ones in sight: move by their number of rows so the same lines stay where they were.
                guard let shift = panel.lineShift else { return }
                scrolling.scrolledByCode = Date()
                let height = max(scrolling.viewportHeight, Self.rowHeight)
                let contentHeight = 2 * Self.listInset + CGFloat(panel.transcript.count) * Self.rowHeight
                jump(to: min(max(0, scrolling.lastOffset + CGFloat(shift.rows) * Self.rowHeight), max(0, contentHeight - height)), viewport: height)
            }
            .onAppear {
                window = 0..<0
                panel.viewReportedTop(nil)
                if let anchor = panel.anchorIndex { DispatchQueue.main.async { scroll(to: anchor, force: true) } }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Subtitle lines")
            .accessibilityValue(listValue)
            .modifier(TranscriptListActions(model: model, panel: panel))
        }
    }

    /// The window clamped to the lines there are now (a track can shrink under the panel), or the first screenful before the first scroll report.
    private var liveRows: Range<Int> {
        let count = panel.transcript.count
        if window.isEmpty { return TranscriptWindow.rows(offset: 0, viewport: scrolling.viewportHeight, count: count, rowHeight: Self.rowHeight, inset: Self.listInset) }
        let lower = min(window.lowerBound, count)
        return lower..<min(max(lower, window.upperBound), count)
    }

    /// What VoiceOver hears when it reaches the list; changing it is not announced.
    private var listValue: String {
        let count = panel.transcript.count
        let lines = count == 1 ? "1 line" : "\(count) lines"
        if let active = panel.activeIndex { return "\(lines), line \(active + 1) is playing" }
        return lines
    }

    private func click(_ index: Int) {
        if NSEvent.modifierFlags.contains(.shift) { panel.select(index, extending: true); return }
        listFocused = true
        model.seekToTranscriptLine(index)
    }

    private func keyPress(_ press: KeyPress) -> KeyPress.Result {
        guard panel.reason == nil else { return .ignored }
        // The keys are the ones in Help ▸ Keyboard Shortcuts (they can be changed there); Shift with a move key extends the selection.
        guard let hit = PlayerKeyAction.transcriptHit(for: ShortcutBinding(press: press)) else { return .ignored }
        let extending = hit.extending
        switch hit.action {
        case .transcriptPrevious: panel.moveSelection(by: -1, extending: extending); return .handled
        case .transcriptNext: panel.moveSelection(by: 1, extending: extending); return .handled
        case .transcriptPageUp: panel.moveSelection(by: -max(1, scrolling.visible.count - 1), extending: extending); return .handled
        case .transcriptPageDown: panel.moveSelection(by: max(1, scrolling.visible.count - 1), extending: extending); return .handled
        case .transcriptFirst: panel.moveSelection(by: -panel.transcript.count, extending: extending); return .handled
        case .transcriptLast: panel.moveSelection(by: panel.transcript.count, extending: extending); return .handled
        case .transcriptGo:
            if let index = panel.focusedIndex ?? panel.selection.min() { model.seekToTranscriptLine(index) }
            return .handled
        case .transcriptSelectAll: panel.selectAll(); return .handled
        default: return .ignored
        }
    }

    /// Brings a line into view: nothing happens while it already sits inside the visible rows (clicking a line must not move it under the pointer).
    /// The rows have one fixed height, so the offset that centers a line is plain arithmetic: nothing between the old and the new place is measured,
    /// which keeps a jump across 5,000 lines as cheap as one across five.
    private func scroll(to index: Int, force: Bool = false) {
        guard panel.transcript.lines.indices.contains(index) else { return }
        let visible = scrolling.visible
        if !force, visible.count > 2, (visible.lowerBound + 1...visible.upperBound - 1).contains(index) { return }
        scrolling.scrolledByCode = Date()
        let height = max(scrolling.viewportHeight, Self.rowHeight)
        let contentHeight = 2 * Self.listInset + CGFloat(panel.transcript.count) * Self.rowHeight
        let y = min(max(0, Self.listInset + CGFloat(index) * Self.rowHeight - (height - Self.rowHeight) / 2), max(0, contentHeight - height))
        let far = abs(Int(y - scrolling.lastOffset)) > Int(height * 2)
        if !a11y.reduceMotion, !force, !far {
            // A short move is animated; the rows it passes are added as it goes (the scroll reports every step, and the window keeps rows beyond the edge).
            withAnimation(.easeInOut(duration: 0.25)) { position.scrollTo(y: y) }
            return
        }
        jump(to: y, viewport: height, focus: index)
    }

    /// A move without animation. The rows at the new place must exist in the same update that moves there, but building them all at once holds the
    /// main thread up for longer than a frame, so the middle ones come first and the rest on the next frames.
    private func jump(to y: CGFloat, viewport: CGFloat, focus: Int? = nil) {
        let stages = TranscriptWindow.stages(offset: y, viewport: viewport, count: panel.transcript.count, rowHeight: Self.rowHeight, inset: Self.listInset, focus: focus)
        let token = scrolling.staging.begin(stageCount: stages.count)
        window = stages[0]
        position.scrollTo(y: y)
        guard stages.count > 1 else { return }
        Task { @MainActor in
            for stage in stages.dropFirst() {
                try? await Task.sleep(for: .milliseconds(20))
                guard scrolling.staging.isCurrent(token) else { return }
                window = stage
            }
            try? await Task.sleep(for: .milliseconds(20))
            guard scrolling.staging.isCurrent(token) else { return }
            scrolling.staging.finish(token)
            // Where the list really came to rest (the end of a short list clamps the offset).
            let settled = TranscriptWindow.rows(offset: scrolling.lastOffset, viewport: scrolling.viewportHeight, count: panel.transcript.count, rowHeight: Self.rowHeight, inset: Self.listInset)
            if settled != window { window = settled }
        }
    }

}

/// Only the rows in sight exist, so VoiceOver reaches the others by scrolling or by these actions.
private struct TranscriptListActions: ViewModifier {
    let model: PlayerModel
    let panel: TranscriptPanel

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: "Go to Playing Line") { if let anchor = panel.anchorIndex { panel.requestScroll(to: anchor) } }
            .accessibilityAction(named: "Go to First Line") { panel.requestScroll(to: 0) }
            .accessibilityAction(named: "Go to Last Line") { panel.requestScroll(to: max(0, panel.transcript.count - 1)) }
            .accessibilityAction(named: "Next Match") { model.seekToNextTranscriptMatch(forward: true) }
            .accessibilityAction(named: "Previous Match") { model.seekToNextTranscriptMatch(forward: false) }
    }
}

private final class ScrollBookkeeping {
    var visible = 0...0
    var viewportHeight: CGFloat = 0
    var lastOffset: CGFloat = 0
    var scrolledByCode = Date.distantPast
    /// A jump building its rows over several frames (see `jump(to:viewport:)`); the token tells a newer jump from an older one.
    var staging = TranscriptStaging()
}

private struct ScrollMetrics: Equatable {
    var offset: CGFloat
    var height: CGFloat
}

private extension Array where Element == Int {
    /// `contains` for a sorted list.
    func binarySearchContains(_ value: Int) -> Bool {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low < count && self[low] == value
    }
}

/// One line. Every part has a fixed size, so nothing moves when the playing line, the selection or a match changes: an indicator column,
/// the start time, the text clamped to two lines. State is color plus a symbol, not weight.
struct TranscriptRow: View {
    let line: TranscriptLine
    /// How many lines the whole list has, for "line 5 of 20,000" (only a dozen rows exist at a time, so VoiceOver cannot count them).
    var total = 0
    var query = ""
    /// The subtitle delay and speed in force: the time on a row is when the line is shown (where a click on it jumps to), not the number in the file.
    var delay = 0.0
    var rate = 1.0
    var isActive = false
    var isSelected = false
    var isMatch = false
    var isCurrentMatch = false
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr

    /// How much of full white the text of a line takes: the playing line is the brightest in the list (the accent mixed toward white measures
    /// 0.73 luminance against 1.0 for white), the others stay above 4.5:1 over the lightest the glass gets. The accent marks the playing line
    /// by its marker and its fill instead.
    static func textWhite(isActive: Bool) -> Double { isActive ? 1 : 0.84 }
    private var textColor: AnyShapeStyle { AnyShapeStyle(.hdrWhite(Self.textWhite(isActive: isActive))) }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            // The slot always has its width; the symbol is only made for the playing line.
            ZStack {
                if isActive {
                    Image(systemName: "speaker.wave.2.fill").hdrSymbol()
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hdr.color(.nowPlayingMarker))
                }
            }
            .frame(width: TranscriptPanelView.indicatorWidth)
            .accessibilityHidden(true)
            Text(TimeFormatting.clock(Self.shownTime(line, delay: delay, rate: rate)))
                .font(.system(size: 11, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.hdrSecondary)
                .frame(width: TranscriptPanelView.timeWidth, alignment: .trailing)
            rowText
                .font(.system(size: 13))
                .foregroundStyle(textColor)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(line.text)
            ZStack {
                if isSelected && a11y.differentiateWithoutColor {
                    Image(systemName: "checkmark").hdrSymbol()
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.hdrSecondary)
                }
            }
            .frame(width: 12)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .frame(height: TranscriptPanelView.rowHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(isSelected ? hdr.white(0.16) : (isActive ? hdr.color(.nowPlayingMarker).opacity(0.22) : Color.clear)).padding(.horizontal, 4))   // HDR-exempt: the selection and playing-line fills are backgrounds
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(line: line, total: total, isActive: isActive, delay: delay, rate: rate).label)
        .accessibilityValue(Self.spoken(line: line, total: total, isActive: isActive, delay: delay, rate: rate).value)
        .accessibilityHint("Press Return to jump to this line")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// When the line is shown on the video's clock (a cue stated at c shows at rate * c + delay), never before the start.
    static func shownTime(_ line: TranscriptLine, delay: Double, rate: Double) -> Double { max(0, line.start * (rate > 0 ? rate : 1) + delay) }

    /// What VoiceOver hears for a row: the time and the words, then the place in the whole list (and "playing").
    static func spoken(line: TranscriptLine, total: Int, isActive: Bool, delay: Double = 0, rate: Double = 1) -> (label: String, value: String) {
        var value = total > 0 ? "line \((line.id + 1).formatted(.number.locale(Locale(identifier: "en_US")))) of \(total.formatted(.number.locale(Locale(identifier: "en_US"))))" : ""
        if isActive { value += value.isEmpty ? "playing" : ", playing" }
        return ("\(TimeFormatting.spoken(shownTime(line, delay: delay, rate: rate))): \(line.text)", value)
    }

    /// A line with no match is plain text (the attributed form costs more to build and to lay out).
    @ViewBuilder private var rowText: some View {
        if isMatch { Text(highlighted) } else { Text(verbatim: line.text) }
    }

    /// The text with the search match tinted (every match of the query, the current one stronger).
    private var highlighted: AttributedString {
        var text = AttributedString(line.text)
        guard isMatch, let range = Transcript.highlight(of: query, in: line.text), let lower = AttributedString.Index(range.lowerBound, within: text),
              let upper = AttributedString.Index(range.upperBound, within: text) else { return text }
        text[lower..<upper].backgroundColor = hdr.color(red: 1, green: 0.82, blue: 0.2, opacity: isCurrentMatch ? 0.85 : 0.4)
        if isCurrentMatch { text[lower..<upper].foregroundColor = hdr.color(red: 0, green: 0, blue: 0) }
        return text
    }
}
