import AVFoundation
import CoreMedia
import Foundation

/// How one enqueue ended, as the feeder needs to know it.
enum EnqueueOutcome: Sendable {
    /// The renderer took the sample.
    case accepted
    /// A flush (or the feeder's own cancellation) discarded it; nothing is wrong.
    case cancelled
    /// The renderer cannot continue. The port has already reported it.
    case failed(Error)
}

/// What a feeder hands samples to: the receiver that `AVSampleBufferRenderSynchronizer.sampleBufferReceiver(adding:)` returns,
/// plus the bookkeeping the engine builds on top of it. `enqueue` suspends while the renderer is full, which is the
/// back-pressure the old `requestMediaDataWhenReady` callback provided.
protocol SampleSink: AnyObject, Sendable {
    func enqueue(_ buffer: CMSampleBuffer) async -> EnqueueOutcome
    /// Drops everything queued. Blocks briefly (the audio renderer takes tens of milliseconds).
    func flush()
}

/// Failure detection for a suspended `enqueue`. A renderer that fails while an enqueue is waiting for room never
/// finishes that enqueue, and the rendering-event stream only reports once no enqueue is in flight (measured: neither
/// path ever fires for a renderer given a format it cannot play), so a full, failed renderer looks exactly like a full,
/// paused one. Two things tell them apart: the clock, and the renderer's own state.
///
/// When one enqueue has waited `window` seconds of advancing clock (a healthy renderer frees room within a sample
/// or two of that), the monitor asks for a look at the renderer; `WatchedRenderer.enqueueWatched` takes it, on the enqueue's
/// own task. A healthy renderer is only asked to look at its queue again (see below): the same wait goes on, and the next look comes after
/// twice as long. A failed one gets the failure reported and the wait ended. A stopped clock (pause, a seek in progress, prebuffering) counts for nothing,
/// and neither does a jump of the clock (a frame step, a seek): only progress that matches the clock's rate over the wall
/// time since the last poll counts.
///
/// A wait that goes on although the time of its sample has passed means the renderer's "room again" call never came: everything
/// queued is older than that sample, so there has been room for a while. It happens (measured: once in about 50,000 pictures on a busy
/// Mac), so the monitor asks for a look as soon as the sample is a tenth of a second overdue, and the look makes the renderer call
/// (`askForRoom`). If even that brings no room, `roomWasForgotten` tells the port to end the wait itself.
///
/// The rule for the lock: nothing that is not the monitor's own runs while it is held. The main thread takes it on every play, pause
/// and speed change, so a call from under it into code with locks of its own can freeze the window (it did: the monitor used to cancel
/// the suspended enqueue from there). Closures are called, observers removed and captured objects released after it is let go. The
/// timer source is the one exception: suspending, resuming, scheduling and canceling it return at once and call nobody.
final class StallMonitor: @unchecked Sendable {
    /// Monitors alive right now (each owns a polling task); tests check that closing a file ends them all.
    static let live = LiveCounter()
    /// How often a playing renderer is looked at, and how often one that is paused with an enqueue still waiting (a safety net for a
    /// rate change nobody announced; `wake()` normally ends it at once).
    private static let fastInterval = 0.05
    private static let slowInterval = 0.5
    private static let longestWindow = 32.0
    private let clock: @Sendable () -> Double
    private let rate: @Sendable () -> Double
    private var baseWindow: Double
    private let lock = NSLock()
    private var window: Double
    /// Asks for a look at the renderer; there while an enqueue waits.
    private var look: (@Sendable () -> Void)?
    private var running = 0.0
    private var lastTime: Double?
    private var lastWall: Double?
    /// When the waiting sample is due on the clock.
    private var due = 0.0
    /// A sample due further ahead than this waits for room legitimately (a long audio delay schedules sound seconds
    /// ahead, and a renderer holds about a second); the wait only counts once the clock is this close to it.
    private static let ahead = 1.25
    /// A sample counts as left behind once the clock is this far past its time (compressed pictures arrive in decoding order, a
    /// few frames out of step), and its wait is given up after this much wall time of that.
    private static let behind = 0.25
    private static let longestBehind = 0.5
    /// A sample whose time has been past for this long (wall time) gets a look at once, whatever the back-off says; one for each wait.
    private static let longestOverdue = 0.1
    /// One poll counts for no more than this: after a hiccup of the whole Mac the renderer has not had its chance yet.
    private static let longestPoll = 0.1
    private var behindFor = 0.0
    private var overdueFor = 0.0
    private var askedOverdue = false
    /// A look was asked for and has not been answered yet.
    private var lookRequested = false
    /// This wait has been looked at: its end says nothing about how soon the next one should be.
    private var looked = false
    private var forgotten = false
    /// How the monitor is paced. While the clock runs it looks every 50 ms. Paused with nothing waiting there is nothing to watch, so
    /// the timer is suspended (no wake-ups at all) until the next enqueue begins or `wake()` says the rate changed; paused with an
    /// enqueue waiting it looks twice a second as a safety net.
    private enum Pace { case fast, slow, idle }
    private var pace = Pace.fast
    private var suspended = false
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var rateObserver: NSObjectProtocol?
    /// How many looks at the renderer the monitor has asked for (for diagnostics and tests).
    private(set) var probes = 0

    init(window: Double, clock: @escaping @Sendable () -> Double, rate: @escaping @Sendable () -> Double = { 1 }) {
        baseWindow = window
        self.window = window
        self.clock = clock
        self.rate = rate
        Self.live.increment()
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "reel.stall-monitor", qos: .utility))
        source.schedule(deadline: .now() + Self.fastInterval, repeating: Self.fastInterval, leeway: .milliseconds(10))
        source.setEventHandler { [weak self] in self?.poll() }
        timer = source
        source.resume()
    }

    deinit { shutDown(); Self.live.decrement() }

    func stop() { shutDown() }

    private func shutDown() {
        var token: NSObjectProtocol?
        var released: (@Sendable () -> Void)?
        lock.lock()
        if !stopped, let source = timer {
            stopped = true
            (token, rateObserver) = (rateObserver, nil)
            (released, look) = (look, nil)
            if suspended { source.resume(); suspended = false }     // a suspended source cannot be released
            source.cancel()
            timer = nil
        }
        lock.unlock()
        if let token { NotificationCenter.default.removeObserver(token) }
        withExtendedLifetime(released) {}
    }

    /// The clock's rate changed (play, pause, a speed change) or something else makes the renderer worth looking at again: look at it
    /// every 50 ms from now on, until it is paused again with nothing waiting.
    func wake() {
        lock.lock(); defer { lock.unlock() }
        apply(.fast)
    }

    /// Wakes the monitor whenever the synchronizer's rate changes (play, pause, speed), so a paused renderer costs no wake-ups and playing
    /// again is noticed at once.
    func observeRateChanges(of synchronizer: AVSampleBufferRenderSynchronizer) {
        let token = NotificationCenter.default.addObserver(forName: .init("AVSampleBufferRenderSynchronizerRateDidChangeNotification"), object: synchronizer, queue: nil) { [weak self] _ in
            self?.wake()
        }
        lock.lock(); rateObserver = token; lock.unlock()
    }

    /// Whether the polling timer has been canceled and let go (tests: an exact, per-monitor answer; `live` counts the whole process).
    var hasReleasedItsTimer: Bool { lock.lock(); defer { lock.unlock() }; return timer == nil }

    /// Whether the timer is suspended (tests and the paused-energy check).
    var isIdle: Bool { lock.lock(); defer { lock.unlock() }; return pace == .idle }

    /// Changes the pace. The lock is held.
    private func apply(_ new: Pace) {
        guard !stopped, let source = timer, new != pace else { return }
        pace = new
        switch new {
        case .idle:
            if !suspended { source.suspend(); suspended = true }
        case .fast, .slow:
            let seconds = new == .fast ? Self.fastInterval : Self.slowInterval
            source.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(new == .fast ? 10 : 100))
            if suspended { source.resume(); suspended = false }
        }
    }

    func setBaseWindow(_ seconds: Double) {
        lock.lock(); baseWindow = seconds; window = seconds; lock.unlock()
    }

    var probeCount: Int { lock.lock(); defer { lock.unlock() }; return probes }

    /// An enqueue waits for room right now.
    var isWaiting: Bool { lock.lock(); defer { lock.unlock() }; return look != nil }

    /// The waiting sample's time passed a while ago and there is still no word of room (see above).
    var roomWasForgotten: Bool { lock.lock(); defer { lock.unlock() }; return look != nil && forgotten }

    /// An enqueue is about to wait. `look` is called on the monitor's queue, with no lock held, when the renderer should be looked at; the
    /// answer is `probeFoundHealthy()` or the end of the wait, and there is no second call before it.
    func begin(presentation: Double, look: @escaping @Sendable () -> Void) {
        lock.lock()
        let released = self.look
        self.look = look
        due = presentation
        running = 0
        behindFor = 0
        overdueFor = 0
        askedOverdue = false
        lastTime = nil
        lastWall = nil
        lookRequested = false
        looked = false
        forgotten = false
        apply(.fast)
        lock.unlock()
        withExtendedLifetime(released) {}
    }

    /// The enqueue ended. True when the monitor had asked for a look at it; an end without one resets the back-off.
    @discardableResult
    func end() -> Bool {
        lock.lock()
        let released = look
        look = nil
        if !looked { window = baseWindow }
        let answer = looked
        lock.unlock()
        withExtendedLifetime(released) {}
        return answer
    }

    /// The look found a healthy renderer, merely slow: the wait goes on, and the next look comes later.
    func probeFoundHealthy() {
        lock.lock(); defer { lock.unlock() }
        window = min(window * 2, Self.longestWindow)
        running = 0
        lookRequested = false
    }

    private func poll() {
        let now = clock()
        let wall = ProcessInfo.processInfo.systemUptime
        let rate = rate()
        lock.lock()
        let look = lookDue(now: now, wall: wall, rate: rate)
        lock.unlock()
        look?()
    }

    /// Counts the progress since the last poll, and answers with the closure to call when the renderer should be looked at now. The lock is held.
    private func lookDue(now: Double, wall: Double, rate: Double) -> (@Sendable () -> Void)? {
        guard !stopped else { return nil }
        guard let look, !lookRequested else {
            // Nothing waiting for room. A paused renderer needs no looking at until an enqueue begins or the rate changes.
            if look == nil, rate <= 0 { apply(.idle) }
            return nil
        }
        defer { lastTime = now; lastWall = wall }
        apply(rate > 0 ? .fast : .slow)
        // Progress of the clock since the last poll. It counts when it matches what the rate promises for the wall time
        // that passed (a slow rate such as 0.25x moves the clock only a few milliseconds per poll); a stopped clock, a
        // frame step or a seek (a jump, at any rate) does not.
        guard let last = lastTime, let lastWall, rate > 0, due - now <= Self.ahead else { running = 0; behindFor = 0; overdueFor = 0; return nil }
        let progress = now - last
        let expected = (wall - lastWall) * rate
        guard progress > 0.001, progress >= expected * 0.5, progress <= expected * 1.5 + 0.02 else { running = 0; behindFor = 0; overdueFor = 0; return nil }
        running += progress
        let step = min(wall - lastWall, Self.longestPoll)
        behindFor = now - due > Self.behind ? behindFor + step : 0
        forgotten = behindFor >= Self.longestBehind
        overdueFor = now > due ? overdueFor + step : 0
        let overdue = overdueFor >= Self.longestOverdue && !askedOverdue
        guard running >= window || forgotten || overdue else { return nil }
        if overdue { askedOverdue = true }
        lookRequested = true
        looked = true
        probes += 1
        return look
    }
}

/// What a look at a renderer finds.
enum RendererLook: Sendable {
    /// Nothing is wrong: it is full, or slow.
    case healthy
    /// It has lost its place in the compressed stream and takes nothing more until it is flushed.
    case needsFlush
    /// It cannot continue.
    case failed(Error)
}

/// A renderer whose waiting enqueues the stall monitor watches: what the ports add to the system's receiver. (Tests script one that fails,
/// drains slowly or never says that there is room again.)
///
/// A task suspended in the system's `receiver.enqueue` must never be canceled, by anyone. Canceling runs the framework's own
/// cancellation handler while the task's status lock is held, and that handler takes the receiver's lock; the renderer's "room again"
/// notification holds the receiver's lock while it resumes the same task, which takes the task's status lock. Two threads each
/// waiting for the other's lock froze the window inside a seek once (0.1.15) and at a probe later (1.0.2). A wait ends in two
/// ways only: the renderer has room, or somebody flushes it.
protocol WatchedRenderer: AnyObject, Sendable {
    var stalls: StallMonitor { get }
    /// Waits for room, then hands the sample over (the system's `enqueue`).
    func enqueueWaiting(_ sample: UncheckedSendable<CMSampleBuffer>) async -> EnqueueOutcome
    /// The renderer's own state. Puts nothing into it.
    func look() -> RendererLook
    /// Makes a healthy renderer look at its queue again and call if there is room after all. Shows, plays and drops nothing.
    func askForRoom(like sample: UncheckedSendable<CMSampleBuffer>)
    /// Drops what the renderer has queued, which ends a waiting enqueue.
    func dropQueue()
    /// Reports a failure and says how the enqueue ended.
    func failed(_ error: Error) -> EnqueueOutcome
    /// The renderer asked for a flush and got it: the engine starts the run again at the clock.
    func restartAfterFlush() -> EnqueueOutcome
    /// Goes on with a sample whose wait was given up; the queue has just been dropped.
    func resume(with sample: UncheckedSendable<CMSampleBuffer>) -> EnqueueOutcome
}

/// What a waiting enqueue hears: a look is due, or it has ended.
private enum EnqueueNews: Sendable { case look, ended(EnqueueOutcome) }

extension WatchedRenderer {
    /// One enqueue, from the wait for room to its end, with the stall monitor watching.
    func enqueueWatched(_ buffer: CMSampleBuffer) async -> EnqueueOutcome {
        let sample = UncheckedSendable(buffer)
        let (news, mail) = AsyncStream.makeStream(of: EnqueueNews.self)
        let stalls = stalls
        stalls.begin(presentation: buffer.presentationTimeStamp.seconds) { mail.yield(.look) }
        // A task of its own, which nobody cancels (see above). The caller's cancellation does not reach it.
        let attempt = Task.detached { () -> EnqueueOutcome in
            let outcome = await self.enqueueWaiting(sample)
            stalls.end()
            mail.yield(.ended(outcome))
            return outcome
        }
        // The looks are taken here and not on the monitor's queue: the feeder waits for this function to return before it starts
        // the next run, so nothing a look does can reach the samples of that run.
        for await item in news {
            switch item {
            case .ended(let outcome):
                return outcome
            case .look:
                guard stalls.isWaiting, !Task.isCancelled else { continue }
                switch look() {
                case .healthy where stalls.roomWasForgotten:
                    NSLog("%@", "Reel: a renderer never said it had room again; what it had queued (all past its time) is dropped")
                    dropQueue()
                    let outcome = await attempt.value
                    // Room came at the last moment, or the renderer turned out to have failed: that answer stands.
                    guard case .cancelled = outcome, !Task.isCancelled else { return outcome }
                    return resume(with: sample)
                case .healthy:
                    stalls.probeFoundHealthy()
                    askForRoom(like: sample)
                case .needsFlush:
                    dropQueue()
                    _ = await attempt.value
                    return restartAfterFlush()
                case .failed(let error):
                    // Nothing it has queued will ever be shown or heard: dropping it is how the wait ends.
                    dropQueue()
                    _ = await attempt.value
                    return failed(error)
                }
            }
        }
        // The feeder's task was canceled, which ends the loop but not the wait: the feeder flushes the renderer until it does (Feeder.stop).
        return await attempt.value
    }

    /// Reads one of the renderer's own properties. `status`, `error` and `requiresFlushToResumeDecoding` are what the receiver itself reads
    /// before it takes a sample, so they give the answer `enqueueImmediately` would, without a sample. The SDK marks them deprecated for
    /// Swift code only (the receiver's results replace them), but no receiver call answers while an enqueue waits; they are read by name.
    /// Nil when a future system does not have the property: a failure is then found by the "room was forgotten" rule instead, later.
    static func property<Value>(_ name: String, of renderer: NSObject) -> Value? {
        guard renderer.responds(to: Selector(name)) else { return nil }
        return renderer.value(forKey: name) as? Value
    }

    /// The failure a renderer is in, nil while it works.
    static func failure(of renderer: NSObject) -> Error? {
        guard let status: Int = property("status", of: renderer), status == 2 else { return nil }   // AVQueuedSampleBufferRenderingStatusFailed
        return property("error", of: renderer) ?? NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue)
    }
}

/// Where a renderer stands, for `--decode-test` and the info sheet. The old `status` / `error` properties are
/// deprecated; enqueue results and rendering events carry the same facts, and this keeps the latest.
final class RendererHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: String?
    private var rendering = false

    var description: String {
        lock.lock(); defer { lock.unlock() }
        if let failure { return "failed: \(failure)" }
        return rendering ? "rendering" : "idle"
    }

    func noteRendering() { lock.lock(); rendering = true; lock.unlock() }

    /// True the first time a failure is recorded; the enqueue result and the event stream can both report one.
    func noteFailed(_ error: Error) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if failure != nil { return false }
        failure = error.localizedDescription
        return true
    }

    /// A flush clears a failure and the "has rendered" state, like the old status did.
    func reset() { lock.lock(); failure = nil; rendering = false; lock.unlock() }
}

/// Remembers which samples a renderer already reported a decode failure for, so a failure that arrives through both the
/// enqueue result and the event stream is passed on once. Errors with no presentation time are always passed on.
final class DecodeFailureLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = Set<String>()
    private static let capacity = 2048

    func fresh(_ errors: [Error]) -> [Error] {
        lock.lock(); defer { lock.unlock() }
        return errors.filter { error in
            guard let key = Self.key(error) else { return true }
            if seen.count >= Self.capacity { seen.removeAll() }
            return seen.insert(key).inserted
        }
    }

    func reset() { lock.lock(); seen.removeAll(); lock.unlock() }

    private static func key(_ error: Error) -> String? {
        guard let value = (error as NSError).userInfo[AVErrorPresentationTimeStampKey] as? NSValue else { return nil }
        let time = value.timeValue
        guard time.isValid else { return nil }
        return "\(time.value)/\(time.timescale)"
    }
}

/// The receiver of one renderer. A receiver is created once per renderer, shared by every session of the engine,
/// and is safe to flush from another thread while an enqueue is suspended (that enqueue then ends as cancelled).
/// `AVSampleBufferVideoRenderer.Receiver` and its audio twin are not `Sendable`; the port owns the only reference.
final class VideoPort: SampleSink, WatchedRenderer, @unchecked Sendable {
    let health = RendererHealth()
    var stallProbes: Int { stalls.probeCount }
    /// Test hook: how long a frame may wait for room, in seconds of running clock, before the monitor looks at the renderer.
    func setStallWindow(_ seconds: Double) { stalls.setBaseWindow(seconds) }
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    /// Only its state is read (`look()`); everything else goes through the receiver.
    private let renderer: AVSampleBufferVideoRenderer
    private let onFailure: @Sendable (Error) -> Void
    /// Decode failures the system reported for compressed samples (the Dolby Vision path); set once before enqueueing starts.
    var onDecodeFailure: (@Sendable ([Error]) -> Void)?
    /// The renderer cannot decode further until it is flushed (it lost its place in the stream: a display change, a
    /// decoder reset by the system). Not a failure: the engine restarts the run at the clock. Set once before enqueueing starts.
    var onRequiresFlush: (@Sendable () -> Void)?
    private var events: Task<Void, Never>?
    let stalls: StallMonitor
    private let failures = DecodeFailureLedger()

    init(synchronizer: AVSampleBufferRenderSynchronizer, renderer: AVSampleBufferVideoRenderer,
         onFailure: @escaping @Sendable (Error) -> Void) {
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
        self.renderer = renderer
        self.onFailure = onFailure
        // A frame waits for room for a few frame durations of running clock at most; this leaves room for a slow Mac.
        stalls = StallMonitor(window: 0.5, clock: { synchronizer.currentTime().seconds }, rate: { Double(synchronizer.rate) })
        stalls.observeRateChanges(of: synchronizer)
        events = Task.detached { [weak self, receiver = UncheckedSendable(receiver)] in
            for await event in receiver.value.renderingEventsAfterFinishedEnqueuing {
                guard let self else { return }
                switch event {
                case .failed(let error): self.report(error)
                // The frames are decoded pixel buffers, so there is no compressed stream to lose its place.
                case .didFailToDecode(let errors):
                    NSLog("%@", "Reel: video renderer failed to decode: \(errors.map(\.localizedDescription))")
                    self.noteDecodeFailures(errors)
                case .requiresFlushToResumeDecoding(let error):
                    NSLog("%@", "Reel: video renderer needs a flush: \(error.localizedDescription)")
                    self.onRequiresFlush?()
                @unknown default: break
                }
            }
        }
    }

    private func report(_ error: Error) {
        if health.noteFailed(error) { onFailure(error) }
    }

    /// Hands decode failures to the engine. Measured on damaged Dolby Vision files: every failure in an enqueue result is
    /// also delivered through the event stream, so the engine would count it twice. They are told apart by the sample's
    /// presentation time the system puts in the error.
    func noteDecodeFailures(_ errors: [Error]) {
        let fresh = failures.fresh(errors)
        if !fresh.isEmpty { onDecodeFailure?(fresh) }
    }

    func enqueue(_ buffer: CMSampleBuffer) async -> EnqueueOutcome { await enqueueWatched(buffer) }

    func enqueueWaiting(_ sample: UncheckedSendable<CMSampleBuffer>) async -> EnqueueOutcome {
        do { return outcome(try await receiver.enqueue(CMReadySampleBuffer(unsafeBuffer: sample.value))) }
        catch { return failed(error) }
    }

    func look() -> RendererLook {
        if Self.property("requiresFlushToResumeDecoding", of: renderer) == true { return .needsFlush }
        return Self.failure(of: renderer).map(RendererLook.failed) ?? .healthy
    }

    /// The renderer keeps a note of being full. When its queue drains just while a picture goes in, the old note can be written over the new
    /// one after the "room again" call was made, and no other call follows. Every sample it is given makes it read its queue again, and it
    /// calls when the note was wrong. One without a picture is enough, but it needs a format description: without one it is dropped unread.
    func askForRoom(like sample: UncheckedSendable<CMSampleBuffer>) {
        var marker: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: CMSampleBufferGetFormatDescription(sample.value), sampleCount: 0, sampleTimingEntryCount: 0,
                             sampleTimingArray: nil, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &marker)
        if let marker { _ = receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: marker)) }
    }

    func dropQueue() { receiver.flush() }

    func restartAfterFlush() -> EnqueueOutcome {
        NSLog("%@", "Reel: video renderer needs a flush")
        onRequiresFlush?()
        return .cancelled
    }

    func resume(with sample: UncheckedSendable<CMSampleBuffer>) -> EnqueueOutcome {
        // A decoded picture stands alone. A compressed one needs the pictures before it, which are gone: start again at the clock.
        if CMSampleBufferGetImageBuffer(sample.value) == nil { return restartAfterFlush() }
        return outcome(receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample.value)))
    }

    func outcome(_ result: AVSampleBufferVideoRenderer.Receiver.EnqueueResult) -> EnqueueOutcome {
        switch result {
        case .enqueued:
            health.noteRendering()
            return .accepted
        case .enqueuedWithDecodeFailures(let errors):
            health.noteRendering()
            NSLog("%@", "Reel: video renderer failed to decode (enqueue result): \(errors.map(\.localizedDescription))")
            // The system reports them here as well as through the event stream; each failure is counted once.
            noteDecodeFailures(errors)
            return .accepted
        case .cancelledDueToFlush:
            return .cancelled
        case .cancelledDueToFlushRequiredToResume(let error):
            // Recoverable: the renderer wants a flush, then a keyframe. The engine restarts the run at the clock.
            NSLog("%@", "Reel: video renderer needs a flush: \(error.localizedDescription)")
            onRequiresFlush?()
            return .cancelled
        case .cancelledDueToError(let error):
            return failed(error)
        @unknown default:
            return .accepted
        }
    }

    func failed(_ error: Error) -> EnqueueOutcome {
        // A cancelled enqueue can throw instead of answering `cancelledDueToFlush`.
        if error is CancellationError { return .cancelled }
        report(error)
        return .failed(error)
    }

    func flush() {
        receiver.flush()
        health.reset()
        failures.reset()
    }

    /// Flushes without clearing the picture on screen (a still frame that must not flicker).
    func flush(removingDisplayedImage: Bool) async {
        await receiver.flush(removingDisplayedImage: removingDisplayedImage)
        health.reset()
        failures.reset()
    }

    /// Removes the renderer from the synchronizer. The receiver is consumed, so the port is finished after this.
    func detach(from synchronizer: AVSampleBufferRenderSynchronizer) async {
        events?.cancel()
        stalls.stop()
        _ = await synchronizer.removeReceiver(receiver, at: .invalid)
    }
}

final class AudioPort: SampleSink, WatchedRenderer, @unchecked Sendable {
    let health = RendererHealth()
    var stallProbes: Int { stalls.probeCount }
    /// A renderer plays PCM from a queue that frees room in chunks (waits of 0.25 s are normal), so a stalled enqueue is
    /// only suspicious after much longer. The system Dolby decoder is the path a renderer actually rejects, and the
    /// fallback to PCM should not wait: it is looked at early.
    static let pcmWindow = 0.75
    static let compressedWindow = 0.2
    func expectCompressedAudio(_ compressed: Bool) { stalls.setBaseWindow(compressed ? Self.compressedWindow : Self.pcmWindow) }
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    /// Only its state is read (`look()`); everything else goes through the receiver.
    private let renderer: AVSampleBufferAudioRenderer
    private let onFailure: @Sendable (Error) -> Void
    private let onAutomaticFlush: @Sendable () -> Void
    /// The output hardware changed format or route under the renderer; what is queued should be re-sent from the clock.
    /// Set once before enqueueing starts.
    var onOutputConfigurationChange: (@Sendable () -> Void)?
    private var events: Task<Void, Never>?
    let stalls: StallMonitor

    init(synchronizer: AVSampleBufferRenderSynchronizer, renderer: AVSampleBufferAudioRenderer,
         onFailure: @escaping @Sendable (Error) -> Void, onAutomaticFlush: @escaping @Sendable () -> Void) {
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
        self.renderer = renderer
        self.onFailure = onFailure
        self.onAutomaticFlush = onAutomaticFlush
        // The buffers are tens of milliseconds long: a fifth of a second of running clock without room for one is odd.
        stalls = StallMonitor(window: AudioPort.pcmWindow, clock: { synchronizer.currentTime().seconds }, rate: { Double(synchronizer.rate) })
        stalls.observeRateChanges(of: synchronizer)
        events = Task.detached { [weak self, receiver = UncheckedSendable(receiver)] in
            for await event in receiver.value.renderingEventsAfterFinishedEnqueuing {
                guard let self else { return }
                switch event {
                case .failed(let error): self.report(error)
                case .wasFlushedAutomatically: self.onAutomaticFlush()
                case .outputConfigurationChanged: self.onOutputConfigurationChange?()
                @unknown default: break
                }
            }
        }
    }

    private func report(_ error: Error) {
        if health.noteFailed(error) { onFailure(error) }
    }

    func enqueue(_ buffer: CMSampleBuffer) async -> EnqueueOutcome { await enqueueWatched(buffer) }

    func enqueueWaiting(_ sample: UncheckedSendable<CMSampleBuffer>) async -> EnqueueOutcome {
        do { return outcome(try await receiver.enqueue(CMReadySampleBuffer(unsafeBuffer: sample.value))) }
        catch { return failed(error) }
    }

    func look() -> RendererLook { Self.failure(of: renderer).map(RendererLook.failed) ?? .healthy }

    /// Nothing to ask: this renderer reads its queue afresh every time and was never seen to lose a call.
    func askForRoom(like sample: UncheckedSendable<CMSampleBuffer>) {}

    func dropQueue() { receiver.flush() }

    func restartAfterFlush() -> EnqueueOutcome { .cancelled }

    func resume(with sample: UncheckedSendable<CMSampleBuffer>) -> EnqueueOutcome {
        outcome(receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample.value)))
    }

    private func outcome(_ result: AVSampleBufferAudioRenderer.Receiver.EnqueueResult) -> EnqueueOutcome {
        switch result {
        case .enqueued:
            health.noteRendering()
            return .accepted
        case .enqueuedWithSuggestedFlush(let reasons):
            health.noteRendering()
            for reason in reasons {
                switch reason {
                case .wasFlushedAutomatically: onAutomaticFlush()
                case .outputConfigurationChanged: onOutputConfigurationChange?()
                @unknown default: break
                }
            }
            return .accepted
        case .cancelledDueToFlush:
            return .cancelled
        case .cancelledDueToError(let error):
            return failed(error)
        @unknown default:
            return .accepted
        }
    }

    func failed(_ error: Error) -> EnqueueOutcome {
        // A cancelled enqueue can throw instead of answering `cancelledDueToFlush`.
        if error is CancellationError { return .cancelled }
        report(error)
        return .failed(error)
    }

    /// Tests only: an audio output that answers a flush slowly (a sleeping Bluetooth or AirPlay speaker), in seconds.
    nonisolated(unsafe) static var simulatedFlushSeconds = 0.0

    func flush() {
        if Self.simulatedFlushSeconds > 0 { Thread.sleep(forTimeInterval: Self.simulatedFlushSeconds) }
        receiver.flush()
        health.reset()
    }

    func detach(from synchronizer: AVSampleBufferRenderSynchronizer) async {
        events?.cancel()
        stalls.stop()
        _ = await synchronizer.removeReceiver(receiver, at: .invalid)
    }

    /// The end of a port. The flush waits for the output (a sleeping speaker for seconds), so this is never called on the main thread.
    func close(from synchronizer: AVSampleBufferRenderSynchronizer) async {
        if synchronizer.rate != 0 { synchronizer.rate = 0 }   // still running only when the last run has not ended in time
        flush()
        await detach(from: synchronizer)
    }
}

/// Carries a non-Sendable reference into a detached task whose only use of it is the one thing it was made for.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// A count of live instances, for leak checks.
final class LiveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    func decrement() { lock.lock(); count -= 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
