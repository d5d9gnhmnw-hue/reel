import Foundation

/// Skip Intro / Skip Recap / Skip Credits: the chapters that are named like one (see Models/SkipMarkers.swift), the pill, the Playback menu
/// item and the optional automatic skip.
extension PlayerModel {
    /// Chapter index to marker for the chapters now loaded (kept until the list or the length changes).
    var skipMarkers: [Int: SkipMarker] {
        if let cache = skipMarkerCache, cache.chapters == chapters, cache.duration == duration { return cache.markers }
        let markers = isAudioOnly ? [:] : SkipMarker.markers(in: chapters, duration: duration)
        skipMarkerCache = (chapters, duration, markers)
        return markers
    }

    /// The marker chapters as time ranges (the timeline tints them).
    var skipMarkerRanges: [(range: ClosedRange<Double>, kind: SkipMarker)] {
        skipMarkers.keys.sorted().compactMap { index in
            guard chapters.indices.contains(index), chapters[index].end > chapters[index].start else { return nil }
            return (chapters[index].start...chapters[index].end, skipMarkers[index]!)
        }
    }

    /// Whether the control bar is on screen (the pill follows its fade rules).
    var skipControlsShown: Bool { hasMedia && (controlsVisible || !isPlaying) }

    func resetSkipMarkers() {
        skipTracker.reset()
        skipMarkerCache = nil
        skipRefreshTimer?.invalidate()
        skipRefreshTimer = nil
        if skipPill != nil { skipPill = nil }
        if skipOffer != nil { skipOffer = nil }
    }

    /// Looks at the playhead: updates the pill, the menu's offer and carries out an automatic skip.
    func refreshSkipMarkers() {
        guard hasMedia, !chapters.isEmpty, !skipMarkers.isEmpty else {
            if skipTracker.visitIndex != nil || skipTracker.undo != nil { skipTracker.reset() }
            if skipPill != nil { skipPill = nil }
            if skipOffer != nil { skipOffer = nil }
            return
        }
        let now = skipClock()
        let step = skipTracker.update(time: displayTime, chapters: chapters, markers: skipMarkers, duration: duration, hasNext: canOpenNext, loopActive: abLoop.isActive,
                                      playing: isPlaying && !isScrubbing, autoIntros: preferences.skipIntrosAutomatically,
                                      autoCredits: preferences.skipCreditsAutomatically && !SleepTimer.shared.isEndOfVideo, now: now)
        if step.offer != skipOffer { skipOffer = step.offer }
        if let auto = step.autoSkip { carryOut(auto, automatic: true) }
        let pill = skipTracker.pill(for: step.offer, controlsShown: skipControlsShown, now: now)
        if pill != skipPill {
            skipPill = pill
            if let pill, !pill.isUndo { Announcer.post("\(pill.label) available") }
        }
        scheduleSkipRefresh(now: now)
    }

    /// The pill's own timing (the first seconds end, the undo ends) needs a look even when the playhead is not moving (paused).
    private func scheduleSkipRefresh(now: Date) {
        skipRefreshTimer?.invalidate()
        skipRefreshTimer = nil
        guard let next = skipTracker.nextChange(now: now) else { return }
        skipRefreshTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, next.timeIntervalSince(now) + 0.05), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSkipMarkers() }
        }
    }

    /// The pill's button, the menu item and the accessibility action: skip, or go back after an automatic skip.
    func performSkipPill() {
        let now = skipClock()
        if let undo = skipTracker.undo, now < undo.expires {
            if let target = skipTracker.performUndo(now: now) {
                seek(to: Self.chapterPlace(target))
                flash(symbol: "backward.end.fill", text: "Back to \(undo.kind.spokenTarget)")
            }
            refreshSkipMarkers()
            return
        }
        skipMarkerFromMenu()
    }

    /// Playback ▸ Skip Intro, Recap or Credits: the skip on offer for the chapter playing now.
    func skipMarkerFromMenu() {
        guard let offer = skipOffer else { return }
        carryOut(offer, automatic: false)
        refreshSkipMarkers()
    }

    private func carryOut(_ offer: SkipOffer, automatic: Bool) {
        switch offer.action {
        case .seek(let target):
            seek(to: Self.chapterPlace(target))
            flash(symbol: "forward.end.fill", text: offer.kind.skippedText)
        case .nextEpisode:
            // Not by itself while a Chromecast or TV plays this file: a new file would end its stream.
            if automatic, receiverName != nil { return }
            if automatic { openingByItself { openNext() } } else { openNext() }
        }
    }
}
