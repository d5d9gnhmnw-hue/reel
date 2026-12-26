import AppKit
import Foundation
import Observation

/// What the sleep timer needs from a player window: whether it is playing, the place in its video, and ways to fade, pause and talk to the viewer.
/// `PlayerModel` is the real one; tests use stand-ins so several windows can be driven without any media.
@MainActor
protocol SleepTimerTarget: AnyObject {
    var sleepIsPlaying: Bool { get }
    /// Seconds of the video that are left (nil when the length is not known).
    var sleepSecondsLeft: Double? { get }
    /// Changes whenever another video is loaded into the window (so "this video" can be told from the next one).
    var sleepVideoToken: Int { get }
    /// 0...1: how much of the viewer's volume is audible right now (1 = all of it).
    func sleepSetFade(_ factor: Double)
    func sleepPause()
    /// Told in place of the pause when nothing plays: what would begin by itself later (a film whose drive comes back) must not.
    func sleepStaysPaused()
    func sleepShow(symbol: String, text: String, duration: TimeInterval)
    func sleepSetOffer(_ visible: Bool)
}

extension SleepTimerTarget {
    func sleepStaysPaused() {}
}

/// The sleep timer (Playback ▸ Sleep Timer): after 15 to 90 minutes, or at the end of the current video, every window fades out over 10 seconds,
/// pauses (nothing closes) and gets its volume setting back. One for the whole app; never saved, so a relaunch starts with it off.
///
/// The clock is injected (`now`) and `tick()` does all the work, so tests step time by hand. The real app calls `tick()` once a second, and ten
/// times a second near the end, from a timer that only exists while a countdown is running.
@MainActor
@Observable
final class SleepTimer {
    static let shared = SleepTimer(targets: { WindowManager.shared.controllers.map { $0.model } })

    enum Choice: Hashable {
        case minutes(Int)
        case endOfVideo
    }

    static let minuteChoices = [15, 30, 45, 60, 90]
    /// The volume is faded over this long before the pause.
    nonisolated static let fadeSeconds = 10.0
    /// The warning, and the chance to keep watching, come this long before it.
    nonisolated static let warningSeconds = 60.0

    /// Volume factor for `remaining` seconds to go: 1 up to `fadeSeconds` away, then the square of the share left, so the loudness falls evenly to the
    /// ear instead of dropping off at the end.
    nonisolated static func fadeFactor(secondsLeft remaining: Double) -> Double {
        guard remaining.isFinite else { return 1 }
        let share = min(1, max(0, remaining / fadeSeconds))
        return share * share
    }

    // MARK: State

    /// What is running; nil = Off.
    private(set) var choice: Choice?
    /// Seconds left, once a second, for the menu (nil = off, or an end-of-video timer that does not know the length).
    private(set) var secondsLeft: Int?
    /// The last minute: a key or click has asked whether to keep watching.
    private(set) var isOffering = false

    @ObservationIgnored var now: () -> Date
    @ObservationIgnored var targets: () -> [any SleepTimerTarget]
    @ObservationIgnored private let drivesItself: Bool
    @ObservationIgnored private var deadline: Date?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var eventMonitor: Any?
    @ObservationIgnored private var warned = false
    @ObservationIgnored private var interacted = false
    /// The fade factor each window has been given (it comes back up over a second after "Keep Watching", it never jumps).
    @ObservationIgnored private var appliedFade = 1.0
    @ObservationIgnored private var lastTickTime: Date?
    /// End of Current Video: the window it belongs to, and the video in it that will stop playback (nil: the next one).
    @ObservationIgnored private weak var endTarget: (any SleepTimerTarget)?
    @ObservationIgnored private var endToken: Int?
    /// That video stands where its download stopped (`videoStandsStill`): nothing is faded until it goes on.
    @ObservationIgnored private var standsStill = false
    @ObservationIgnored private(set) var firedCount = 0
    /// How often the running timer wakes the app, nil when there is none (tests).
    var tickerInterval: TimeInterval? { ticker?.timeInterval }

    init(now: @escaping () -> Date = Date.init, targets: @escaping () -> [any SleepTimerTarget] = { [] }, drivesItself: Bool = true) {
        self.now = now
        self.targets = targets
        self.drivesItself = drivesItself
    }

    var minutes: Int? { if case .minutes(let m) = choice { m } else { nil } }
    var isEndOfVideo: Bool { choice == .endOfVideo }
    var isRunning: Bool { choice != nil }

    // MARK: Choosing

    /// Off (nil), a number of minutes, or the end of the video playing in `window`.
    func start(_ new: Choice?, in window: (any SleepTimerTarget)? = nil) {
        cancelQuietly()
        guard let new else { return }
        switch new {
        case .minutes(let m):
            guard m > 0 else { return }
            choice = new
            deadline = now().addingTimeInterval(Double(m) * 60)
            announce("moon.zzz", "Sleep timer: \(m) minutes")
        case .endOfVideo:
            guard let window else { return }
            choice = new
            endTarget = window
            endToken = window.sleepVideoToken
            announce("moon.zzz", "Sleep timer: end of this video")
        }
        warned = false
        interacted = false
        appliedFade = 1
        lastTickTime = now()
        refreshSecondsLeft()
        startDriving()
    }

    func cancel() {
        guard choice != nil else { return }
        cancelQuietly()
        announce("moon.zzz", "Sleep timer off")
    }

    private func cancelQuietly(restore: Bool = true) {
        let wasRunning = choice != nil
        choice = nil
        deadline = nil
        endTarget = nil
        endToken = nil
        standsStill = false
        secondsLeft = nil
        isOffering = false
        warned = false
        interacted = false
        stopDriving()
        if restore, wasRunning || appliedFade != 1 { restoreWindows() }
        appliedFade = 1
    }

    // MARK: Time

    /// Seconds until the pause, or nil when that is not known.
    func remaining() -> Double? {
        switch choice {
        case .none: return nil
        case .minutes: return deadline.map { $0.timeIntervalSince(now()) }
        case .endOfVideo:
            guard let target = endTarget, endToken == target.sleepVideoToken else { return nil }
            return target.sleepSecondsLeft
        }
    }

    /// One step of the countdown: the warning, the fade, the offer, and the pause itself.
    func tick() {
        guard choice != nil else { return }
        if case .endOfVideo = choice, endTarget == nil { cancelQuietly(); return }
        let left = remaining()
        refreshSecondsLeft(left)
        guard let left else { fadeTowards(1); retune(); return }

        if case .minutes = choice, left <= 0 { fire(); return }

        if left <= Self.warningSeconds, !warned {
            warned = true
            announce("moon.zzz", "Pausing in 1 minute")
            if drivesItself { watchForInteraction() }
        }
        if left <= Self.warningSeconds, interacted, !isOffering {
            isOffering = true
            targets().forEach { $0.sleepSetOffer(true) }
        }
        if standsStill, endTarget?.sleepIsPlaying == true { standsStill = false }
        fadeTowards(standsStill ? 1 : Self.fadeFactor(secondsLeft: left))
        retune()
    }

    /// A key or a click: in the last minute, that is when "Keep Watching" is offered.
    func noteInteraction() {
        guard choice != nil, let left = remaining(), left <= Self.warningSeconds else { return }
        interacted = true
        if !isOffering {
            isOffering = true
            targets().forEach { $0.sleepSetOffer(true) }
        }
    }

    /// "Keep Watching": the countdown goes on by the same amount (minutes), or the stop moves to the end of the next video (end of video).
    func keepWatching() {
        // Only in the last minute (a second press of the pill, or a stale one, must not add the time twice).
        guard let choice, isOffering || (remaining() ?? .infinity) <= Self.warningSeconds else { return }
        switch choice {
        case .minutes(let m):
            deadline = deadline?.addingTimeInterval(Double(m) * 60)
        case .endOfVideo:
            // This video is allowed to end and the next one in the window is the one that stops playback.
            endToken = nil
        }
        warned = false
        interacted = false
        isOffering = false
        targets().forEach { $0.sleepSetOffer(false) }
        unwatchInteraction()
        announce("moon.zzz", minutesText(choice))
        refreshSecondsLeft()
        retune()
    }

    private func minutesText(_ choice: Choice) -> String {
        switch choice {
        case .minutes(let m): "Sleep timer: \(m) more minutes"
        case .endOfVideo: "Sleep timer: end of the next video"
        }
    }

    // MARK: Video ends

    /// True when the end of the video now in `window` is where an End of Current Video timer stops.
    func waitsForEnd(of window: any SleepTimerTarget) -> Bool {
        guard case .endOfVideo = choice, let target = endTarget, target === window else { return false }
        return endToken == window.sleepVideoToken
    }

    /// A window reached the end of its video. True: the sleep timer takes it from here (no loop, no next video).
    func videoDidEnd(in window: any SleepTimerTarget) -> Bool {
        guard case .endOfVideo = choice, let target = endTarget, target === window, let token = endToken, token == window.sleepVideoToken else { return false }
        fire()
        return true
    }

    /// The video in `window` stands because the rest of its download has not come. For someone who sleeps that is the end, so the other windows stop as well and
    /// every volume is back. The timer waits on for the real end.
    func videoStandsStill(in window: any SleepTimerTarget) {
        guard waitsForEnd(of: window) else { return }
        standsStill = true
        for other in targets() where other !== window {
            guard other.sleepIsPlaying else { other.sleepStaysPaused(); continue }
            other.sleepPause()
            other.sleepShow(symbol: "moon.zzz", text: "Sleep timer: paused", duration: 4)
        }
    }

    /// A window loaded another video (the next of a playlist, or a different file). An end-of-video timer follows its window: it now waits
    /// for the end of that video.
    func videoDidLoad(in window: any SleepTimerTarget) {
        guard case .endOfVideo = choice, let target = endTarget, target === window else { return }
        endToken = window.sleepVideoToken
        standsStill = false
        warned = false
        interacted = false
        if isOffering { isOffering = false; targets().forEach { $0.sleepSetOffer(false) } }
    }

    /// A window closed: a timer that belonged to it has nothing left to wait for.
    func windowDidClose(_ window: any SleepTimerTarget) {
        guard case .endOfVideo = choice, endTarget === window else { return }
        cancelQuietly()
    }

    // MARK: The pause

    private func fire() {
        firedCount += 1
        let wasEndMode = choice == .endOfVideo
        cancelQuietly(restore: false)
        for window in targets() {
            let wasPlaying = window.sleepIsPlaying
            if wasPlaying { window.sleepPause() } else { window.sleepStaysPaused() }
            window.sleepSetFade(1)       // the volume setting is back before anyone presses play again
            window.sleepSetOffer(false)
            if wasPlaying { window.sleepShow(symbol: "moon.zzz", text: wasEndMode ? "Sleep timer: stopped after this video" : "Sleep timer: paused", duration: 4) }
        }
        appliedFade = 1
    }

    private func restoreWindows() {
        targets().forEach { $0.sleepSetFade(1); $0.sleepSetOffer(false) }
    }

    /// Moves every window's fade toward `target`: down as fast as the curve says, up no faster than 30 % per tick-second (a second to come all the way back).
    private func fadeTowards(_ target: Double) {
        let time = now()
        let elapsed = lastTickTime.map { max(0, time.timeIntervalSince($0)) } ?? 0
        lastTickTime = time
        var next = target
        if target > appliedFade { next = min(target, appliedFade + max(elapsed, 0.05) * 1.0) }
        guard abs(next - appliedFade) > 0.0005 || next == 1 && appliedFade != 1 else { return }
        appliedFade = next
        targets().forEach { $0.sleepSetFade(next) }
    }

    private func announce(_ symbol: String, _ text: String) {
        for window in targets() { window.sleepShow(symbol: symbol, text: text, duration: 2.5) }
    }

    private func refreshSecondsLeft(_ value: Double?? = nil) {
        let left: Double? = value ?? remaining()
        let rounded = left.map { max(0, Int($0.rounded(.up))) }
        if rounded != secondsLeft { secondsLeft = rounded }
    }

    // MARK: Driving

    /// Once a second is enough for the menu's countdown; the warning, the offer and the fade need ten.
    private var wantedInterval: TimeInterval {
        if appliedFade != 1 { return 0.1 }
        guard let left = remaining() else { return 1 }
        return left > Self.warningSeconds + 2 ? 1 : 0.1
    }

    private func startDriving() {
        guard drivesItself, ticker == nil else { return }
        let interval = wantedInterval
        ticker = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        ticker?.tolerance = interval < 1 ? 0.02 : 0.1
    }

    /// Swaps the timer when the countdown has moved between the slow and the fast part.
    private func retune() {
        guard choice != nil, let ticker, ticker.timeInterval != wantedInterval else { return }
        ticker.invalidate()
        self.ticker = nil
        startDriving()
    }

    private func stopDriving() {
        ticker?.invalidate()
        ticker = nil
        unwatchInteraction()
    }

    /// Any key or click in the last minute counts (the events are only watched, never taken).
    private func watchForInteraction() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.noteInteraction() }
            return event
        }
    }

    private func unwatchInteraction() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }

    // MARK: Text for the menu

    /// "24:31" / "1:04:09"; nil while there is nothing to show.
    nonisolated static func clockText(_ seconds: Int?) -> String? {
        guard let seconds else { return nil }
        let s = max(0, seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
