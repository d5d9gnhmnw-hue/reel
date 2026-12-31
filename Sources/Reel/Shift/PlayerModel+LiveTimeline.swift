import Foundation

@MainActor
extension PlayerModel {
    /// Called from the engine's time tick: keeps `liveTimeline` and `duration` current (a quarter of a second apart at most).
    func refreshLiveTimeline(from engine: PlaybackEngine) {
        let now = ProcessInfo.processInfo.systemUptime
        guard liveTimeline != nil || engine.liveTimeline != nil, now - lastTimelineRefresh >= 0.25 else { return }
        lastTimelineRefresh = now
        let timeline = engine.liveTimeline
        if timeline != liveTimeline { liveTimeline = timeline }
        if let timeline, abs(duration - timeline.end) > 0.001 { duration = timeline.end }
        // Faster than it is made, a broadcast has nothing more to give at its edge: from there on it plays as it comes. (A broadcast that has ended, and a file
        // that is still being written, keep the speed.)
        if rate > 1, let timeline, timeline.kind == .timeShift, !timeline.isFinished, timeline.behind(engine.currentTime) < Self.caughtUp {
            rate = 1
            flash(symbol: "dot.radiowaves.left.and.right", text: "Live")
        }
    }

    /// This close to the newest picture a faster speed has caught up.
    static var caughtUp: Double { 1.2 }

    /// The Go to Live / Go to End item and the Live button: only while there is a timeline that moves.
    var canGoToLive: Bool { liveTimeline != nil && engine != nil && status == .ready }

    /// "Go to Live" for a buffered stream, "Go to End" for a file still being written.
    var goToLiveTitle: String { liveTimeline?.kind == .growingFile ? "Go to End" : "Go to Live" }

    var goToLiveReason: String? {
        guard hasMedia else { return MenuReasons.noVideo }
        guard let timeline = liveTimeline else { return "This is not a live stream with a rewind buffer or a file still being written" }
        if timeline.isFinished { return timeline.kind == .growingFile ? "This file has stopped growing" : "This stream has ended" }
        return nil
    }

    func goToLive() {
        guard canGoToLive, let engine else { return }
        callOffTheQuestion()
        reachedEnd = false
        pausedByViewer = false   // Go to Live plays
        engine.goToLiveEdge()
        flash(symbol: "dot.radiowaves.left.and.right", text: liveTimeline?.kind == .growingFile ? "End of the file" : "Live")
    }

    /// True while playback sits at the newest picture (the Live button shows red).
    var isAtLiveEdge: Bool { liveTimeline?.isAtEdge(displayTime) ?? false }

    /// Seconds behind the newest picture.
    var secondsBehindLive: Double { liveTimeline?.behind(displayTime) ?? 0 }
}
