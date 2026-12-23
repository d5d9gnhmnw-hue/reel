import AppKit
import Foundation
import Observation

/// The state of the transcript panel (View ▸ Show Transcript): the lines of the selected text subtitle track, the playing line, a selection,
/// a search and the follow state. One per player window. The arithmetic lives in `Transcript` and `TranscriptFollow`; this class only keeps
/// them current and answers the views.
@MainActor
@Observable
final class TranscriptPanel {
    var isShown = false
    /// The width the owner dragged the side panel to (shared with the playlist, so switching between them never resizes anything).
    var width: CGFloat = PlaylistPanel.width

    private(set) var transcript = Transcript()
    /// Why there is no list, or nil when there are lines.
    private(set) var reason: TranscriptEmptyReason? = .noVideo
    /// The line being spoken, and the last line that has started (kept in view between lines).
    private(set) var activeIndex: Int?
    private(set) var anchorIndex: Int?
    /// Selected lines (a click, arrow keys, shift-arrows for a range).
    var selection = Set<Int>()
    private(set) var selectionAnchor: Int?

    var query = "" { didSet { if query != oldValue { searchChanged() } } }
    private(set) var matches: [Int] = []
    /// Position in `matches` of the match last jumped to.
    private(set) var matchPosition: Int?

    var searchHasFocus = false
    var listHasFocus = false
    /// Goes up when Escape asks the search field to let go of the keyboard.
    private(set) var searchReleaseRequest = 0
    /// The first row in sight, reported by the list as it scrolls (so a change of the lines above it can keep the same lines in sight).
    @ObservationIgnored var visibleTop: Int?
    /// What the list reports as its first row in sight.
    func viewReportedTop(_ top: Int?) { visibleTop = top; pendingShiftRows = 0 }
    /// How many rows lines arriving above have asked the list to move since it last reported its top. Another batch can arrive before the list has moved;
    /// it is measured from where the lines will be, not from where the list still reports them.
    @ObservationIgnored private var pendingShiftRows = 0
    /// Set when lines arrived above the ones in sight: the list scrolls by this many rows so the same lines stay where they were.
    private(set) var lineShift: (serial: Int, rows: Int)?
    @ObservationIgnored private var shiftSerial = 0
    /// Goes up when something asks for the search field to take the keyboard (Find in Transcript).
    private(set) var searchFocusRequest = 0
    func requestSearchFocus() { searchFocusRequest += 1 }

    /// Time source for the follow pause; tests replace it.
    @ObservationIgnored var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored private(set) var follow = TranscriptFollow()
    /// Whether the Follow button is shown (the panel was scrolled by hand and has not caught up again).
    private(set) var isPausedByHand = false
    /// A request for the view to scroll to a line; the serial makes repeated requests for one line count.
    private(set) var scrollRequest: (index: Int, serial: Int)?
    @ObservationIgnored private var serial = 0

    /// Identity of the track the lines were read from, and its revision, so an unchanged track costs nothing to check.
    /// The track is held, not just its address: a freed track's address can come back for the next one.
    @ObservationIgnored private var source: (track: SubtitleTrack, revision: Int)?
    /// How many lines the last read produced, to keep the scroll position when only the end grew.
    @ObservationIgnored private(set) var reads = 0

    // MARK: Source

    /// Reads `track` again when it changed. Returns whether the list changed.
    @discardableResult
    func refresh(track: SubtitleTrack?, reason emptyReason: TranscriptEmptyReason?, time: Double?) -> Bool {
        guard let track else {
            let changed = source != nil || !transcript.isEmpty || reason != emptyReason
            source = nil
            if changed { replace(Transcript(), reason: emptyReason) }
            return changed
        }
        let key = (track, track.revision)
        if let source, source.track === key.0, source.revision == key.1 {
            // Nothing new to read, but the time may have moved (a subtitle delay change while paused).
            if let time { update(time: time) }
            return false
        }
        let sameTrack = source?.track === key.0
        source = key
        reads += 1
        let old = transcript
        let built = Transcript.build(from: track.all)
        let grew = sameTrack && old.isPrefix(of: built)
        if sameTrack, !grew, !old.isEmpty, !built.isEmpty {
            replaceKeepingLines(old: old, with: built)
        } else {
            if !sameTrack {
                // Another list altogether (another file, another language): it is followed from the start, whatever the last one was doing.
                follow.resume()
                isPausedByHand = false
            }
            replace(built, reason: built.isEmpty ? (emptyReason ?? .waiting) : nil, keepingPlace: grew)
        }
        if let time { update(time: time) }
        return true
    }

    /// The same track with lines added above or in the middle (a generation or translation works from the playhead outward): the selection,
    /// the search position and the playing line stay on their own lines, and the list is told how far they moved.
    private func replaceKeepingLines(old: Transcript, with new: Transcript) {
        func mapped(_ index: Int?) -> Int? {
            guard let index, old.lines.indices.contains(index) else { return nil }
            return new.index(of: old.lines[index])
        }
        let currentMatchLine = matchPosition.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        let newSelection = Set(selection.compactMap { mapped($0) })
        let newAnchor = mapped(selectionAnchor)
        let newFocused = mapped(focusedIndex)
        let newActive = mapped(activeIndex)
        let newPlace = mapped(anchorIndex)
        let newMatch = mapped(currentMatchLine)
        let top = visibleTop ?? 0
        if let moved = mapped(top), moved != top {
            shiftSerial += 1
            pendingShiftRows += moved - top
            lineShift = (shiftSerial, pendingShiftRows)
            visibleTop = moved
        }
        transcript = new
        reason = nil
        selection = newSelection
        selectionAnchor = newAnchor
        focusedIndex = newFocused
        activeIndex = newActive
        anchorIndex = newPlace
        recomputeMatches(keepPosition: false)
        matchPosition = newMatch.flatMap { matches.firstIndex(of: $0) }
    }

    private func replace(_ new: Transcript, reason newReason: TranscriptEmptyReason?, keepingPlace: Bool = false) {
        transcript = new
        reason = newReason
        if !keepingPlace {
            selection = []
            selectionAnchor = nil
            matchPosition = nil
            activeIndex = nil
            anchorIndex = nil
        } else {
            selection = selection.filter { $0 < new.count }
        }
        recomputeMatches(keepPosition: keepingPlace)
    }

    // MARK: Playing line

    /// `time` is the video clock minus the subtitle delay. Asks the view to scroll when the line changed and the panel is following.
    func update(time: Double) {
        let active = transcript.activeIndex(at: time)
        let anchor = transcript.lastStartedIndex(at: time)
        if active != activeIndex { activeIndex = active }
        let moved = anchor != anchorIndex
        if moved { anchorIndex = anchor }
        let stillPaused = follow.isPaused(at: now())
        if isPausedByHand != stillPaused { isPausedByHand = stillPaused }
        if moved, let anchor, follow.isFollowing(at: now()) { requestScroll(to: anchor) }
    }

    func requestScroll(to index: Int) {
        serial += 1
        scrollRequest = (index, serial)
    }

    /// The viewer scrolled by hand: the panel stops following for a few seconds.
    func userScrolled() {
        follow.userScrolled(at: now())
        isPausedByHand = true
    }

    /// The Follow button: follows again and jumps to the playing line.
    func resumeFollowing(scrolling: Bool = true) {
        follow.resume()
        isPausedByHand = false
        if scrolling, let anchor = anchorIndex { requestScroll(to: anchor) }
    }

    /// Called by the view's clock tick so a pause that has run out turns the Follow button off even when no line changes.
    func tick() {
        let paused = follow.isPaused(at: now())
        if paused != isPausedByHand {
            isPausedByHand = paused
            if !paused, let anchor = anchorIndex { requestScroll(to: anchor) }
        }
    }

    // MARK: Selection

    func select(_ index: Int, extending: Bool = false) {
        guard transcript.lines.indices.contains(index) else { return }
        if extending, let anchor = selectionAnchor {
            selection = Set(min(anchor, index)...max(anchor, index))
        } else {
            selection = [index]
            selectionAnchor = index
        }
        focusedIndex = index
    }

    /// Command-A: every line, built or not.
    func selectAll() {
        guard !transcript.isEmpty else { return }
        selection = Set(0..<transcript.count)
        selectionAnchor = 0
        focusedIndex = transcript.count - 1
    }

    /// The line the keyboard moves from.
    private(set) var focusedIndex: Int?

    func moveSelection(by delta: Int, extending: Bool = false) {
        guard !transcript.isEmpty else { return }
        let from = focusedIndex ?? anchorIndex ?? (delta > 0 ? -1 : transcript.count)
        let target = min(max(0, from + delta), transcript.count - 1)
        select(target, extending: extending)
        requestScroll(to: target)
        userScrolled()
    }

    // MARK: Search

    private func searchChanged() {
        recomputeMatches(keepPosition: false)
    }

    private func recomputeMatches(keepPosition: Bool) {
        let old = matchPosition.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        matches = transcript.matches(for: query)
        if keepPosition, let old, let position = matches.firstIndex(of: old) { matchPosition = position } else { matchPosition = nil }
    }

    /// "12 of 87", "87 matches", "1 match", "No matches", or "" with an empty query.
    var matchSummary: String {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return "" }
        if matches.isEmpty { return "No matches" }
        if let matchPosition { return "\(matchPosition + 1) of \(matches.count)" }
        return matches.count == 1 ? "1 match" : "\(matches.count) matches"
    }

    /// The line to seek to for the next or previous match, selecting it and bringing it into view. Nil when nothing matches.
    @discardableResult
    func goToMatch(forward: Bool) -> Int? {
        let current = matchPosition.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        let anchor = anchorIndex ?? 0
        guard let target = Transcript.nextMatch(in: matches, after: current, anchor: anchor, forward: forward) else { return nil }
        matchPosition = matches.firstIndex(of: target)
        select(target)
        requestScroll(to: target)
        userScrolled()
        return target
    }

    func clearSearch() { query = "" }

    /// Escape, one layer at a time: it clears the search, then lets the search field go. False when there is nothing of that left (the panel closes).
    func escape() -> Bool {
        if !query.isEmpty { clearSearch(); return true }
        if searchHasFocus { searchReleaseRequest += 1; return true }
        return false
    }

    // MARK: Copy

    /// The selected lines' text, one per line, in time order.
    var selectedText: String {
        selection.sorted().compactMap { transcript.lines.indices.contains($0) ? transcript.lines[$0].text : nil }.joined(separator: "\n")
    }

    func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copySelection() { copy(selectedText) }
    func copyLine(_ index: Int) { if transcript.lines.indices.contains(index) { copy(transcript.lines[index].text) } }
    func copyTranscript(delay: Double = 0, rate: Double = 1) { copy(transcript.plainText(withTimes: true, delay: delay, rate: rate)) }
}

extension PlayerModel {
    var showsTranscript: Bool {
        get { transcript.isShown }
        set {
            guard newValue != transcript.isShown else { return }
            DebugWatchdog.breadcrumb("showsTranscript = \(newValue): start (playlist shown \(listPanel.isShown), lines \(transcript.transcript.count), query \"\(transcript.query)\")")
            transcript.isShown = newValue
            DebugWatchdog.breadcrumb("showsTranscript: flag set")
            if newValue { if listPanel.isShown { sidePanelClosed() }; listPanel.isShown = false } else { sidePanelClosed() }
            DebugWatchdog.breadcrumb("showsTranscript: slot handed over")
            transcriptShownChanged()
            DebugWatchdog.breadcrumb("showsTranscript = \(newValue): done")
        }
    }

    /// The pointer entered or left the open side panel (the playlist or the transcript): gestures and the bar's hiding step aside while it is over it.
    func panelHoverChanged(_ hovering: Bool) {
        sidePanelHovered = hovering
        isHoveringControls = hovering
    }

    /// The panel went away under the pointer, so nothing will report that the pointer left: do it for it. A pointer on the control bar is left alone.
    func sidePanelClosed() {
        guard sidePanelHovered else { return }
        sidePanelHovered = false
        isHoveringControls = false
        scheduleHide()
    }

    func toggleTranscript() { showsTranscript.toggle() }

    /// Edit ▸ Find ▸ Find in Transcript…: opens the panel and puts the keyboard in its search field.
    func findInTranscript() {
        if !transcript.isShown { showsTranscript = true }
        transcript.requestSearchFocus()
    }

    /// The playlist or the transcript is open: the trailing slot is taken.
    var showsSidePanel: Bool { listPanel.isShown || transcript.isShown }

    /// What the layout asks of the slot (width, and whether it yields in a small window).
    var panelSpec: PlayerLayout.PanelSpec {
        transcript.isShown ? .transcript(width: transcript.width) : PlayerLayout.PanelSpec(preferredWidth: transcript.width)
    }

    func transcriptShownChanged() {
        preferences.transcriptShown = transcript.isShown
        if transcript.isShown { refreshTranscript() } else { transcript.searchHasFocus = false; transcript.listHasFocus = false }
    }

    func setTranscriptWidth(_ width: CGFloat) {
        let clamped = min(max(width, PlayerLayout.panelWidthRange.lowerBound), PlayerLayout.panelWidthRange.upperBound).rounded()
        guard clamped != transcript.width else { return }
        transcript.width = clamped
        preferences.transcriptWidth = Double(clamped)
    }

    /// Which track the transcript lists, or why none.
    var transcriptSource: (track: SubtitleTrack?, reason: TranscriptEmptyReason?) {
        guard hasMedia else { return (nil, .noVideo) }
        if let id = activeExternalSubtitleID, let external = externalSubtitles.first(where: { $0.id == id }) { return (external.track, .waiting) }
        if let id = selectedEmbeddedSubtitleID {
            if embeddedSubtitleTracks.first(where: { $0.id == id })?.isBitmapSubtitle == true { return (nil, .pictures) }
            if let track = engine?.embeddedSubtitles {
                // The first cue tells a picture track from a text one when the engine did not.
                if let first = track.all.first(where: { !$0.isClear }), first.isBitmap { return (nil, .pictures) }
                return (track, .waiting)
            }
            return (nil, .notReadable)
        }
        return (nil, subtitleTracks.isEmpty ? .noSubtitles : .noneSelected)
    }

    /// Reads the track now (when the panel is open) and moves the playing line.
    func refreshTranscript() {
        guard transcript.isShown else { return }
        let source = transcriptSource
        transcript.refresh(track: source.track, reason: source.reason, time: subtitleClock(displayTime))
    }

    /// The same, from the panel's clock; also lets a finished pause turn the Follow button off.
    func tickTranscript() {
        guard transcript.isShown else { return }
        refreshTranscript()
        transcript.tick()
    }

    /// Seeks to the start of a line (the subtitle delay respected) without touching play or pause.
    func seekToTranscriptLine(_ index: Int) {
        guard let time = transcript.transcript.seekTime(for: index, delay: subtitleShownDelay, rate: subtitleRate) else { return }
        transcript.select(index)
        seek(to: time)
        transcript.resumeFollowing(scrolling: false)
        transcript.update(time: subtitleClock(time))
    }

    func seekToNextTranscriptMatch(forward: Bool = true) {
        if !transcript.isShown { showsTranscript = true }
        if let index = transcript.goToMatch(forward: forward) {
            seekToTranscriptLine(index)
            // A match past the end of the video cannot be played to; it still has to be on screen.
            transcript.requestScroll(to: index)
        }
    }
}
