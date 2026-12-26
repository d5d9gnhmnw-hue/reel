import Foundation

/// What the app-wide sleep timer (Services/SleepTimer.swift) asks of a player window.
extension PlayerModel: SleepTimerTarget {
    /// Playing now, or stopped by the Mac's own sleep and about to carry on when it wakes (the timer that ran out meanwhile must pause that).
    var sleepIsPlaying: Bool { playIsWanted || engine?.willPlayAfterWake == true }
    /// Wall-clock seconds left in the video (the media time that is left, over the playback speed).
    var sleepSecondsLeft: Double? {
        guard hasMedia, duration > 0 else { return nil }
        // With an A–B loop running, the video ends where the loop would start over.
        let end = (abLoop.isActive ? abLoop.b : nil).map { $0 > currentTime ? min($0, duration) : duration } ?? duration
        return max(0, end - currentTime) / Double(max(rate, 0.1))
    }
    var sleepVideoToken: Int { loadGeneration }
    func sleepSetFade(_ factor: Double) { sleepFade = min(1, max(0, factor.isFinite ? factor : 1)) }
    func sleepPause() { pauseForSleep() }
    func sleepStaysPaused() { keepLostFilmStanding() }
    func sleepShow(symbol: String, text: String, duration: TimeInterval) {
        guard hasMedia else { return }
        flash(symbol: symbol, text: text, duration: duration)
    }
    func sleepSetOffer(_ visible: Bool) { if sleepOfferVisible != visible { sleepOfferVisible = visible } }
}
