import AppKit
import MediaPlayer
import XCTest
@testable import Reel

/// Hunt ST210: every setting does what it says. The Settings window as the menu opens it, its real controls, and what is stored.
@MainActor
enum ST210 {
    nonisolated static func say(_ text: String) { print("ST210 " + text) }
    static func settle(_ seconds: Double = 0.3) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    /// Everything that the Settings window changes, back to the first start: the tests share one store in memory.
    static func firstStart() {
        let fresh = Preferences(defaults: MemoryDefaults()), p = Preferences.shared
        p.engineMode = fresh.engineMode; p.hardwareDecoding = fresh.hardwareDecoding; p.downmixToStereo = fresh.downmixToStereo; p.systemDolbyVision = fresh.systemDolbyVision
        p.nightMode = fresh.nightMode; p.dialogueBoost = fresh.dialogueBoost; p.skipInterval = fresh.skipInterval; p.controlsHideDelay = fresh.controlsHideDelay
        p.subtitleScale = fresh.subtitleScale; p.subtitleTextColor = fresh.subtitleTextColor; p.subtitleBackground = fresh.subtitleBackground; p.subtitleBottomMargin = fresh.subtitleBottomMargin
        p.captionOwnStyle = fresh.captionOwnStyle; p.captionsInStreams = fresh.captionsInStreams; p.autoLoadSubtitles = fresh.autoLoadSubtitles
        p.openMultipleAsPlaylist = fresh.openMultipleAsPlaylist; p.autoAdvance = fresh.autoAdvance; p.queueNextEpisodes = fresh.queueNextEpisodes; p.resumePlayback = fresh.resumePlayback
        p.discStartsAtMenu = fresh.discStartsAtMenu; p.skipIntrosAutomatically = fresh.skipIntrosAutomatically; p.skipCreditsAutomatically = fresh.skipCreditsAutomatically
        p.showContinueWatching = fresh.showContinueWatching; p.rememberTracks = fresh.rememberTracks; p.pictureForEveryVideo = fresh.pictureForEveryVideo; p.everyVideoPicture = fresh.everyVideoPicture
        p.carrySeriesChoices = fresh.carrySeriesChoices; p.carrySeriesSpeed = fresh.carrySeriesSpeed; p.carrySeriesTranslation = fresh.carrySeriesTranslation
        p.gestureSeek = fresh.gestureSeek; p.gestureVolume = fresh.gestureVolume; p.gesturePinchZoom = fresh.gesturePinchZoom; p.gestureSmartMagnify = fresh.gestureSmartMagnify
        p.gestureSwipePlaylist = fresh.gestureSwipePlaylist; p.rememberWindow = fresh.rememberWindow; p.preferredAudioLanguage = fresh.preferredAudioLanguage
        p.preferredSubtitleLanguage = fresh.preferredSubtitleLanguage; p.forcedSubtitleRule = fresh.forcedSubtitleRule; p.pauseWhenMinimized = fresh.pauseWhenMinimized
        p.pauseWhenScreenLocks = fresh.pauseWhenScreenLocks; p.floatOnTop = fresh.floatOnTop; p.showStatistics = fresh.showStatistics; p.interfaceHDR = fresh.interfaceHDR
        SecondSubtitleSettings.shared.reset()
        let m = MusicPreferences.shared, n = MusicPreferences(defaults: MemoryDefaults())
        m.gapless = n.gapless; m.crossfade = n.crossfade; m.showsLyrics = n.showsLyrics; m.shuffleByAlbum = n.shuffleByAlbum; m.remembersBookSpeed = n.remembersBookSpeed; m.replayGainMode = n.replayGainMode
        let e = ExportPreferences.shared, f = ExportPreferences(defaults: MemoryDefaults())
        e.liveContainer = f.liveContainer; e.recordStopMinutes = 0; e.recordStopMegabytes = 0; e.recordPartMinutes = 0; e.notifyWhenDone = f.notifyWhenDone; e.defaultQuality = f.defaultQuality
    }

    // MARK: The Settings window

    static func pane(_ pane: SettingsView.Pane) throws -> NSWindow {
        SettingsWindow.close()
        SettingsWindow.lastPane = pane
        SettingsWindow.show()
        settle(0.4)
        return try XCTUnwrap(SettingsWindow.window)
    }
    static func leaveSettings() { SettingsWindow.close(); SettingsWindow.lastPane = .playback }

    /// The tracks of the sliders in the pane, from the top down, in the window's points (SwiftUI draws them itself; each has a ring for the keyboard, 16 points high).
    static func tracks(in window: NSWindow) -> [CGRect] {
        var found: [CGRect] = []
        func walk(_ v: NSView) {
            if String(describing: type(of: v)).contains("FocusRingView") { let f = v.convert(v.bounds, to: nil); if abs(f.height - 16) < 2, f.width > 100 { found.append(f) } }
            v.subviews.forEach(walk)
        }
        if let content = window.contentView { walk(content) }
        return found.sorted { $0.midY > $1.midY }
    }
    static func send(_ type: NSEvent.EventType, _ at: CGPoint, to window: NSWindow) {
        guard let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else { return }
        window.sendEvent(event)
    }
    /// The knob taken and dragged past the left end, past the right end and back; every value on the way.
    static func drag(_ track: CGRect, from share: Double, in window: NSWindow, read: () -> Double) -> [Double] {
        var seen: [Double] = []
        let y = track.midY, start = track.minX + 8 + (track.width - 16) * share
        func at(_ x: CGFloat) { send(.leftMouseDragged, CGPoint(x: x, y: y), to: window); settle(0.006); let v = read(); if seen.last != v { seen.append(v) } }
        send(.leftMouseDown, CGPoint(x: start, y: y), to: window); settle(0.05)
        for x in stride(from: start, through: track.minX - 30, by: -6) { at(x) }
        for x in stride(from: track.minX - 30, through: track.maxX + 30, by: 2) { at(x) }
        for x in stride(from: track.maxX + 30, through: start, by: -3) { at(x) }; at(start)
        send(.leftMouseUp, CGPoint(x: start, y: y), to: window); settle(0.05)
        return seen
    }

}

/// What would reach the system's media card; nothing does.
@MainActor
final class ST210Card: NowPlayingPublishing, RemoteCommandSurface {
    var skips: [Double] = []
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) {}
    func clear() {}
    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {}
    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) { skips.append(skipInterval) }
}
