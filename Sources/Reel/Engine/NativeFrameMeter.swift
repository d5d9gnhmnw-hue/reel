import AVFoundation
import Foundation
import IOSurface
import QuartzCore

/// Dropped and late pictures for the native engine.
///
/// The system gives AVPlayerLayer no counter for a local file: the item's access log is empty for files (measured), and the one real counter in the
/// SDK, `AVSampleBufferVideoRenderer.videoPerformanceMetrics`, belongs to the sample-buffer path the extended engine uses. So while somebody is
/// reading the statistics and the file is playing, the layer is asked every few milliseconds which picture it shows, and every new one is noted here.
/// (Nothing is added to the item then: adding an output to a playing item, and taking it away, each stopped the picture for about a tenth of a
/// second.) The layer says which picture it shows and not when it was due, so no picture is called late then; the time of a picture is taken from
/// the clock at the moment it came up. Only where the layer shows nothing for half a second (the picture is somewhere else, or the system no longer
/// answers while playing) is an `AVPlayerItemVideoOutput` added as before, which also says how late a picture was.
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
    /// For pictures seen on the layer (`noteShown`): where the count began, how many came up since, how far behind the clock they stood at the
    /// start, and the shortfall that is being watched.
    private var tally: (from: Double, last: Double, seen: Int, usual: Double, known: Bool, over: Int, excess: Double, blind: Double)?
    /// The first pictures of a count give the usual distance, and a shortfall that lasts this many pictures is real.
    static let proof = 8
    /// Without a shortfall the count begins anew, with the same usual distance, after this many pictures: the file is asked about short stretches only
    /// (`NativePictureTimes` answers nothing about more than 400 pictures).
    static let stretch = 64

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
        lock.lock(); previous = nil; runningSince = nil; leftovers = 2; tally = nil; lock.unlock()
    }

    /// A seek was asked for: pictures from the old place may still arrive until it lands, so nothing is compared until `endSeek`.
    func beginSeek() {
        lock.lock(); previous = nil; runningSince = nil; seeking = true; tally = nil; lock.unlock()
    }

    func endSeek() {
        lock.lock(); previous = nil; runningSince = nil; seeking = false; leftovers = 2; tally = nil; lock.unlock()
    }

    /// A new picture came up on the layer, which does not say which one it is: `clock` is the item time then, `into` how far behind it the picture
    /// is surely on screen. A few milliseconds decide which picture that was, and they cannot be had; so the pictures that came up are counted
    /// against the time that went by. A shortfall that stays, and that the file's own pictures bear out, is pictures that were not shown.
    func noteShown(clock: Double, into: Double, rate: Float, blind: Double) {
        guard clock.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        counts.frames += 1
        // At more than normal speed the player legitimately skips pictures.
        guard !seeking, rate > 0, rate <= 1.05, let length = nominal else { tally = nil; return }
        let fresh = (from: clock, last: clock, seen: 0, usual: 0.0, known: false, over: 0, excess: 0.0, blind: 0.0)
        // (A second without a picture is a still screen or a jump.)
        guard var t = tally, clock > t.last, clock - t.last <= Self.longestGap else { tally = fresh; return }
        t.last = clock
        t.seen += 1
        let behind = (clock - t.from) / length - Double(t.seen)
        // Goes on from here, and what is still missing stays missing: a usual distance found anew would take in what is being lost just now.
        func goOn(_ accounted: Int) { t = (clock, clock, 0, t.usual + Double(accounted) - behind, true, 0, 0, 0) }
        if !t.known {
            t.usual += behind / Double(Self.proof)
            t.known = t.seen >= Self.proof
        } else if behind - t.usual > 0.5 {
            t.over += 1
            t.excess += behind - t.usual
            t.blind = max(t.blind, blind)
            if t.over >= Self.proof {
                let short = Int((t.excess / Double(t.over)).rounded())
                // What the file holds over that many pictures' time: a picture the file itself leaves out is not one the player dropped.
                let start = t.from + into
                var missing = 0
                if short > 0, let between = times?.pictures(between: start, and: start + Double(t.seen + short) * length) {
                    missing = min(short, max(0, between.count + 1 - t.seen))
                    // Looked away for longer than a picture or two: they may have come and gone.
                    if t.blind > length * 1.5 { counts.unchecked += missing } else { counts.dropped = (counts.dropped ?? 0) + missing }
                }
                // A hole of the file's own (or no answer) is settled as a whole. Otherwise what went missing meanwhile is still to be counted.
                goOn(missing * 2 < short ? Int((behind - t.usual).rounded()) : short)
            }
        } else if behind - t.usual < -0.75 {
            tally = fresh
            return
        } else {
            t.over = 0; t.excess = 0; t.blind = 0
            if t.seen >= Self.stretch { goOn(0) }
        }
        tally = t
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

/// The timer that looks at the layer.
///
/// It runs only while somebody is looking: each read of the statistics keeps it for `lease` seconds (`keepAlive`), and it is let go at once when
/// the reader says it stopped (the panel closed, the window hidden), when playback pauses and when the engine goes away.
///
/// Everything here but the counter belongs to the main thread.
final class NativeFrameMeter: @unchecked Sendable {
    /// Longer than the panel's half-second reads by a wide margin, so a busy main thread does not drop the meter.
    static let lease: TimeInterval = 3

    let counter = FrameGapCounter()
    private weak var layer: AVPlayerLayer?
    private weak var item: AVPlayerItem?
    private var timer: DispatchSourceTimer?
    private var rate: Float = 0
    private var expires = 0.0
    private var lastPoll = 0.0
    private var blind = 0.0
    /// The picture last seen on the layer, and when the layer last showed one at all.
    private var shown: IOSurfaceID = 0
    private var lastShown = 0.0
    /// The output that stands in where the layer shows nothing.
    private var output: AVPlayerItemVideoOutput?
    /// That output was added to or taken off an item that was at this place, which throws the player to another one (see `NativeEngine.holdPlace`).
    var outputChanged: ((AVPlayerItem, CMTime) -> Void)?
    /// How long the layer may show nothing before the output is added.
    static let patience: TimeInterval = 0.5
    /// The pictures counted came from the layer, which does not say when they were due.
    private(set) var countsFromLayer = false
    /// A picture comes up within a few milliseconds of its time, early or late: this much after that moment it is the one on screen.
    private var intoPicture = 0.01
    /// The item whose picture times were asked for (read once, kept across pauses).
    private weak var timedItem: AVPlayerItem?
    private var timesTask: Task<Void, Never>?

    /// The layer is being looked at.
    var isAttached: Bool { layer != nil }
    /// The polling timer exists (tests: nothing polls unless somebody is looking).
    var isPolling: Bool { timer != nil }

    /// Somebody is looking: counts `item`'s pictures on `layer` from now on (a second call for the same item only renews the lease).
    @MainActor
    func attach(to item: AVPlayerItem, on layer: AVPlayerLayer, frameRate: Double) {
        readPictureTimes(of: item)
        expires = CACurrentMediaTime() + Self.lease
        guard self.item !== item || self.layer == nil else { return }
        detach()
        counter.setFrameRate(frameRate)
        countsFromLayer = false
        intoPicture = frameRate > 1 ? min(0.5 / frameRate, 0.021) : 0.01
        self.layer = layer
        self.item = item
        shown = 0
        lastPoll = CACurrentMediaTime()
        lastShown = lastPoll
        blind = 0
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 0.004, repeating: 0.004, leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        timer = source
        source.resume()
    }

    private func readPictureTimes(of item: AVPlayerItem) {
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

    func detach() {
        timer?.cancel()
        timer = nil
        let left = output == nil ? nil : item, place = left?.currentTime()
        if let output, let left { left.remove(output) }
        output = nil
        layer = nil
        item = nil
        counter.reset()
        if let left, let place { outputChanged?(left, place) }
    }

    func setRate(_ value: Float) {
        let changed = rate != value
        rate = value
        // The pictures around a change of speed are not compared with each other.
        if changed || value <= 0 { counter.reset() }
    }

    @MainActor
    private func poll() {
        let now = CACurrentMediaTime()
        // Nobody has read for a while: let go.
        guard now <= expires, let layer, let item else { return detach() }
        blind = max(blind, now - lastPoll)
        lastPoll = now
        if let output { return read(output, now: now) }
        // (The headers promise an answer only while paused; on macOS 27 the layer answers while playing too, and HuntSM210StatsTests says so if
        // that ends.)
        guard let id = layer.displayedReadOnlyPixelBuffer()?.withUnsafeBuffer({ picture in CVPixelBufferGetIOSurface(picture).map { IOSurfaceGetID($0.takeUnretainedValue()) } }) ?? nil else {
            if now - lastShown > Self.patience { addOutput(to: item) }
            return
        }
        lastShown = now
        guard id != shown else { return }
        shown = id
        countsFromLayer = true
        let clock = item.currentTime().seconds
        counter.noteShown(clock: clock, into: intoPicture, rate: rate, blind: blind)
        blind = 0
    }

    private func addOutput(to item: AVPlayerItem) {
        let made = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes(rawAttributes: [:]))
        made.suppressesPlayerRendering = false
        let place = item.currentTime()
        item.add(made)
        output = made
        countsFromLayer = false
        counter.reset()
        blind = 0
        outputChanged?(item, place)
    }

    private func read(_ output: AVPlayerItemVideoOutput, now: Double) {
        let time = output.itemTime(forHostTime: now)
        guard time.isValid, output.hasNewPixelBuffer(forItemTime: time) else { return }
        let result = output.pixelBufferAndDisplayTime(forItemTime: time)
        guard result.pixelBuffer != nil else { return }
        counter.note(display: result.itemTimeForDisplay.seconds, clock: time.seconds, rate: rate, blind: blind)
        blind = 0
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
