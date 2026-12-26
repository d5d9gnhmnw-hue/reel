import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation

/// Playback ▸ At End of Playlist: what Reel does by itself when the last video of a playlist (or a single video) has played to its end:
/// nothing (the default), sleep the Mac, or quit Reel.
///
/// Never without the owner's choice: the choice is made in the menu, is not saved (a relaunch starts with "Do Nothing"), and applies once. A
/// 30-second notice with a Cancel button comes first; pressing play in the window, or Cancel, ends it and nothing happens. The Mac is put to sleep
/// through IOKit's documented IOPMSleepSystem; nothing is run and no other program is started.
@MainActor
@Observable
final class EndOfPlaylistAction {
    static let shared = EndOfPlaylistAction()

    enum Action: String, CaseIterable, Sendable {
        case nothing, sleepMac, quitReel

        var title: String {
            switch self {
            case .nothing: "Do Nothing"
            case .sleepMac: "Sleep the Mac"
            case .quitReel: "Quit Reel"
            }
        }

        /// "Sleeping the Mac in", "Quitting Reel in".
        var noticeStart: String {
            switch self {
            case .nothing: ""
            case .sleepMac: "Sleeping the Mac in"
            case .quitReel: "Quitting Reel in"
            }
        }
    }

    /// The notice lasts this long before the action runs.
    nonisolated static let noticeSeconds = 30.0

    /// The owner's choice (never saved).
    private(set) var action = Action.nothing
    /// Seconds left of the notice (nil: no notice is showing).
    private(set) var secondsLeft: Int?
    private(set) var firedCount = 0

    @ObservationIgnored var now: () -> Date
    /// What actually happens when the notice runs out; tests replace it.
    @ObservationIgnored var perform: @MainActor (Action) -> Void
    /// Whether a window is playing (or about to), and whether something is being recorded: nothing happens while either is.
    @ObservationIgnored var isPlaying: @MainActor () -> Bool
    @ObservationIgnored var isRecording: @MainActor () -> Bool
    @ObservationIgnored var isConverting: @MainActor () -> Bool
    @ObservationIgnored private let drivesItself: Bool
    @ObservationIgnored private var deadline: Date?
    @ObservationIgnored private weak var window: (any SleepTimerTarget)?
    @ObservationIgnored private var ticker: Timer?
    /// The window whose playlist ended while something was being recorded: it is asked about again when the recording is done.
    @ObservationIgnored private weak var held: (any SleepTimerTarget)?

    init(now: @escaping () -> Date = Date.init, drivesItself: Bool = true, perform: @escaping @MainActor (Action) -> Void = EndOfPlaylistAction.reallyPerform,
         isPlaying: @escaping @MainActor () -> Bool = EndOfPlaylistAction.appIsPlaying,
         isRecording: @escaping @MainActor () -> Bool = EndOfPlaylistAction.appIsRecording,
         isConverting: @escaping @MainActor () -> Bool = EndOfPlaylistAction.appIsConverting) {
        self.now = now
        self.drivesItself = drivesItself
        self.perform = perform
        self.isPlaying = isPlaying
        self.isRecording = isRecording
        self.isConverting = isConverting
    }

    var isCounting: Bool { deadline != nil }
    var isChosen: Bool { action != .nothing }

    /// The menu's choice. Choosing "Do Nothing" also ends a notice that is showing.
    func choose(_ new: Action) {
        action = new
        if new == .nothing { cancel(quietly: true); release() }
    }

    /// The last video of the playlist ended in `window`. With a real choice made, the 30-second notice starts.
    func playlistDidEnd(in window: any SleepTimerTarget) {
        guard action != .nothing, deadline == nil else { return }
        // While another window plays, nothing starts and the choice stays: that window's own end asks.
        guard !isPlaying() else { release(); return }
        // A recording has no end of its own to ask at, so this ending is held until it is done.
        guard !isRecording() else { hold(window, for: "recording"); return }
        guard !isConverting() else { hold(window, for: "conversion"); return }
        release()
        self.window = window
        deadline = now().addingTimeInterval(Self.noticeSeconds)
        secondsLeft = Int(Self.noticeSeconds)
        window.sleepSetOffer(true)
        window.sleepShow(symbol: "moon.zzz", text: "\(action.noticeStart) 30 seconds. Cancel to stay.", duration: 3)
        startTicker(every: 0.25)
    }

    private func startTicker(every seconds: Double) {
        ticker?.invalidate()
        ticker = nil
        guard drivesItself else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    private func hold(_ window: any SleepTimerTarget, for job: String) {
        held = window
        window.sleepShow(symbol: "moon.zzz", text: "\(action.title) waits until the \(job) is done", duration: 4)
        startTicker(every: 1)   // only while an ending is waiting
    }

    private func release() {
        held = nil
        if deadline == nil { ticker?.invalidate(); ticker = nil }
    }

    /// The Cancel button.
    func cancel(quietly: Bool = false) {
        guard deadline != nil else { return }
        let w = window
        reset()
        w?.sleepSetOffer(false)
        if !quietly { w?.sleepShow(symbol: "xmark.circle", text: "Canceled: nothing will happen", duration: 2.5) }
        // The choice is spent: asking again is the owner's call.
        action = .nothing
    }

    /// One step: asks about a held ending, ends the notice when the window plays again, runs the action when the time is up.
    func tick() {
        guard let deadline else {
            // A window that is gone or plays again has no ending to ask about, and once anything plays, that one's end counts.
            guard let waiting = held, !waiting.sleepIsPlaying, !isPlaying() else { release(); return }
            if !isRecording(), !isConverting() { playlistDidEnd(in: waiting) }
            return
        }
        // The window that showed the notice (and its Cancel button) is gone or plays again.
        guard let shownIn = window, !shownIn.sleepIsPlaying else { cancel(quietly: true); return }
        // Another window plays: the notice goes, the choice stays, and that window's end asks.
        guard !isPlaying() else {
            reset()
            shownIn.sleepSetOffer(false)
            return
        }
        // A recording has started: the notice goes and comes back when the recording is done.
        guard !isRecording() else {
            reset()
            shownIn.sleepSetOffer(false)
            hold(shownIn, for: "recording")
            return
        }
        // So has a conversion.
        guard !isConverting() else {
            reset()
            shownIn.sleepSetOffer(false)
            hold(shownIn, for: "conversion")
            return
        }
        let left = deadline.timeIntervalSince(now())
        let rounded = max(0, Int(left.rounded(.up)))
        if rounded != secondsLeft { secondsLeft = rounded }
        guard left <= 0 else { return }
        // The time ran out unseen (the Mac slept through the notice, or its clock was set on): nothing is done hours later.
        guard left > -5 else { cancel(quietly: true); return }
        let what = action
        let w = window
        reset()
        w?.sleepSetOffer(false)
        action = .nothing
        firedCount += 1
        perform(what)
    }

    private func reset() {
        deadline = nil
        secondsLeft = nil
        ticker?.invalidate()
        ticker = nil
        window = nil
    }

    static func appIsBusy() -> Bool { appIsPlaying() || appIsRecording() || appIsConverting() }

    /// A window that is playing (or will carry on after the Mac wakes), still opening what it is about to play, or sending to a Chromecast or TV that
    /// is playing (that window waits at the end of its file). A stream nobody watches does not count.
    static func appIsPlaying() -> Bool {
        WindowManager.shared.controllers.contains { $0.model.sleepIsPlaying || $0.model.status == .loading || $0.model.streamState.receiverIsInTheStream }
    }

    /// A live source being recorded, in the background or in a window (Playback ▸ Recording ▸ Start Recording goes on while its window is paused).
    static func appIsRecording() -> Bool {
        BackgroundRecordings.shared.isActive || RecordingRegistry.shared.sessions.values.contains { $0.kind == .live }
    }

    /// A conversion that is running or waiting its turn: the Mac must not sleep or Reel quit under it. A paused one never ends by itself,
    /// and the ones waiting behind a conversion paused in the middle do not start.
    static func appIsConverting() -> Bool {
        if ConversionQueue.shared.runningJob?.isPaused == true { return false }
        return !ConversionQueue.shared.preparing.isEmpty || ConversionQueue.shared.jobs.contains { $0.state.isActive && !$0.isPaused }
    }

    /// A window opened something else: an ending that was waiting to be asked about again is forgotten.
    func windowMovedOn(_ window: any SleepTimerTarget) {
        if held === window { release() }
        tick()
    }

    /// A window closed: a notice that was showing in it goes with it.
    func windowDidClose(_ window: any SleepTimerTarget) {
        if self.window === window { cancel(quietly: true) }
        windowMovedOn(window)
    }

    /// The real thing: the documented sleep call, or the normal way to quit.
    static func reallyPerform(_ action: Action) {
        switch action {
        case .nothing: break
        case .quitReel: NSApp.terminate(nil)
        case .sleepMac:
            let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
            guard port != 0 else { return }
            _ = IOPMSleepSystem(port)
            IOServiceClose(port)
        }
    }
}
