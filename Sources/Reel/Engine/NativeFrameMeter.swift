import AVFoundation
import Foundation
import QuartzCore

/// Dropped and late pictures for the native engine.
///
/// The system gives AVPlayerLayer no counter for a local file: the item's access log is empty for files (measured), and the one real counter in the
/// SDK, `AVSampleBufferVideoRenderer.videoPerformanceMetrics`, belongs to the sample-buffer path the extended engine uses. So while somebody is
/// reading the statistics and the file is playing, an `AVPlayerItemVideoOutput` is added to the item (no pixel format requested, so the hardware
/// decoder's own format is kept and nothing is converted or copied) and every new picture it announces is noted here.
///
/// A picture is "dropped" only when the file itself has it: its time is read from the file's sample table (`NativePictureTimes`) and it was never
/// announced. A long gap between two pictures of a variable frame rate file is therefore nothing. Without the file's times (a stream, a track that
/// gives no sample cursor, more than 100 pictures a second) there is no dropped figure at all rather than a guessed one.
final class FrameGapCounter: @unchecked Sendable {
    struct Readout: Equatable {
        /// Pictures seen.
        var frames = 0
        /// Pictures the file holds that the player never produced; nil while the file's picture times are not known.
        var dropped: Int? = nil
        /// Pictures the file holds that may or may not have been shown: they came and went while the output was not looked at.
        var unchecked = 0
        /// Pictures noticed more than half a picture (and the polling delay) after their time.
        var late = 0
    }

    /// Media-clock seconds of steady playback before anything counts as late (the first pictures after a start or a seek).
    static let grace = 0.25
    /// A jump bigger than this is a seek or a chapter change, not lost pictures.
    static let longestGap = 1.0
    /// The output is looked at every few milliseconds; a picture noticed that much (real time) later than its time is not late for the viewer.
    static let pollSlack = 0.010
    /// A picture this far from the clock is left over from another place (or is about to be), not the one that follows the last.
    static let farFromClock = 0.5

    private let lock = NSLock()
    private var counts = Readout()
    private var previous: Double?
    private var runningSince: Double?
    private var nominal: Double?
    private var smallestGap: Double?
    private var times: (any PictureTimes)?
    private var seeking = false
    /// Pictures that may still be left over from before the last jump.
    private var leftovers = 2

    var readout: Readout { lock.lock(); defer { lock.unlock() }; return counts }

    /// The length of one picture from the file's frame rate, for "late"; without one the smallest gap seen stands in.
    func setFrameRate(_ fps: Double) {
        lock.lock(); defer { lock.unlock() }
        nominal = fps.isFinite && fps > 1 ? 1 / fps : nil
    }

    /// The file's own picture times. Until they are given, nothing is called dropped and there is no figure.
    func setPictureTimes(_ source: (any PictureTimes)?) {
        lock.lock(); defer { lock.unlock() }
        times = source
        previous = nil
        leftovers = 2
        if source != nil, counts.dropped == nil { counts.dropped = 0 }
    }

    /// A pause, a restart, a jump: the next picture does not follow the last one.
    func reset() {
        lock.lock(); previous = nil; runningSince = nil; leftovers = 2; lock.unlock()
    }

    /// A seek was asked for: pictures from the old place may still arrive until it lands, so nothing is compared until `endSeek`.
    func beginSeek() {
        lock.lock(); previous = nil; runningSince = nil; seeking = true; lock.unlock()
    }

    func endSeek() {
        lock.lock(); previous = nil; runningSince = nil; seeking = false; leftovers = 2; lock.unlock()
    }

    /// A new picture: `display` is its time in the item, `clock` the item time when it was noticed, `rate` the player's rate, `blind` the longest
    /// real time (seconds) the output went unwatched since the last picture (a delayed timer): a picture that short-lived cannot be called lost.
    func note(display: Double, clock: Double, rate: Float, blind: Double = 0) {
        guard display.isFinite, clock.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        counts.frames += 1
        if seeking { return }
        if rate <= 0 { previous = display; runningSince = nil; return }
        let speed = max(1, Double(rate))
        // Just after a jump, a picture far from the clock is the old place's: it neither follows the last one nor may the next be compared with it.
        // Only the first two are passed over, so a player that really falls far behind is still counted.
        if previous == nil, leftovers > 0, abs(clock - display) > Self.farFromClock + blind * speed { leftovers -= 1; return }
        if runningSince == nil || clock < runningSince! { runningSince = clock }
        let gap = previous.map { display - $0 }
        if let gap, gap > 0.0005 {
            if smallestGap == nil || gap < smallestGap! { smallestGap = gap }
            // At more than normal speed the player legitimately skips pictures.
            if rate <= 1.05, gap <= Self.longestGap, let previous, let missed = times?.pictures(between: previous, and: display), !missed.isEmpty {
                for (index, time) in missed.enumerated() {
                    let next = index + 1 < missed.count ? missed[index + 1] : display
                    if next - time > blind * speed * 1.5 { counts.dropped = (counts.dropped ?? 0) + 1 } else { counts.unchecked += 1 }
                }
            }
        }
        previous = display
        if let since = runningSince, clock - since >= Self.grace {
            let length = nominal ?? smallestGap ?? 1.0 / 24
            // The polling delay is real time: at a higher speed it covers more of the file.
            if clock - display > max(length / 2, max(Self.pollSlack, blind) * speed) { counts.late += 1 }
        }
    }
}

/// The output and the timer that reads it.
///
/// It runs only while somebody is looking: each read of the statistics keeps it for `lease` seconds (`keepAlive`), and it is let go at once when
/// the reader says it stopped (the panel closed, the window hidden), when playback pauses and when the engine goes away.
final class NativeFrameMeter: @unchecked Sendable {
    /// Longer than the panel's half-second reads by a wide margin, so a busy main thread does not drop the meter.
    static let lease: TimeInterval = 3

    let counter = FrameGapCounter()
    private let lock = NSLock()
    private var output: AVPlayerItemVideoOutput?
    private weak var item: AVPlayerItem?
    private var timer: DispatchSourceTimer?
    private var rate: Float = 0
    private var expires = 0.0
    private var lastPoll = 0.0
    private var blind = 0.0
    /// The item whose picture times were asked for (read once, kept across pauses).
    private weak var timedItem: AVPlayerItem?
    private var timesTask: Task<Void, Never>?

    /// An output is on the item.
    var isAttached: Bool { lock.lock(); defer { lock.unlock() }; return output != nil }
    /// The polling timer exists (tests: nothing polls unless somebody is looking).
    var isPolling: Bool { lock.lock(); defer { lock.unlock() }; return timer != nil }

    /// Somebody is looking: counts `item`'s pictures from now on (a second call for the same item only renews the lease).
    func attach(to item: AVPlayerItem, frameRate: Double) {
        readPictureTimes(of: item)
        lock.lock(); defer { lock.unlock() }
        expires = CACurrentMediaTime() + Self.lease
        guard self.item !== item || output == nil else { return }
        detachLocked()
        counter.setFrameRate(frameRate)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes(rawAttributes: [:]))
        out.suppressesPlayerRendering = false
        item.add(out)
        output = out
        self.item = item
        lastPoll = CACurrentMediaTime()
        blind = 0
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "reel.frame-meter", qos: .userInteractive))
        source.schedule(deadline: .now() + 0.004, repeating: 0.004, leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in self?.poll() }
        timer = source
        source.resume()
    }

    private func readPictureTimes(of item: AVPlayerItem) {
        lock.lock(); defer { lock.unlock() }
        guard timedItem !== item else { return }
        timedItem = item
        timesTask?.cancel()
        let asset = item.asset
        timesTask = Task { [weak self] in
            let times = await NativePictureTimes.load(asset)
            guard !Task.isCancelled else { return }
            self?.counter.setPictureTimes(times)
        }
    }

    func detach() { lock.lock(); detachLocked(); lock.unlock() }

    private func detachIfExpired() {
        lock.lock(); defer { lock.unlock() }
        if CACurrentMediaTime() > expires { detachLocked() }
    }

    private func detachLocked() {
        timer?.cancel()
        timer = nil
        if let out = output, let item { item.remove(out) }
        output = nil
        item = nil
        counter.reset()
    }

    func setRate(_ value: Float) {
        lock.lock()
        let changed = rate != value
        rate = value
        lock.unlock()
        // The pictures around a change of speed are not compared with each other.
        if changed || value <= 0 { counter.reset() }
    }

    private func poll() {
        lock.lock()
        let now = CACurrentMediaTime()
        // Nobody has read for a while: let go, on the main thread, where the item's outputs are added and removed.
        if now > expires {
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.detachIfExpired() }
            return
        }
        let out = output
        let current = rate
        blind = max(blind, now - lastPoll)
        let unwatched = blind
        lastPoll = now
        lock.unlock()
        guard let out else { return }
        let time = out.itemTime(forHostTime: now)
        guard time.isValid, out.hasNewPixelBuffer(forItemTime: time) else { return }
        let result = out.pixelBufferAndDisplayTime(forItemTime: time)
        guard result.pixelBuffer != nil else { return }
        lock.lock(); blind = 0; lock.unlock()
        counter.note(display: result.itemTimeForDisplay.seconds, clock: time.seconds, rate: current, blind: unwatched)
    }
}

extension PlayerModel {
    /// For the commands that measure with no statistics panel open: they are the ones looking, so they read the native engine's figures every
    /// second for as long as the task runs (the frame meter lets go of a file nobody reads).
    func keepNativeStatisticsRead() -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                _ = (self?.engine as? NativeEngine)?.statistics()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
