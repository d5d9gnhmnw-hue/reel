import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Lane DL: what a waiting enqueue does when the stall monitor asks for a look at its renderer (`WatchedRenderer.enqueueWatched`), on a renderer
/// that fails, drains slowly or forgets its "room again" call as the test says.
@MainActor
final class HuntDLEnqueueTests: XCTestCase {
    /// A clock that runs at wall speed times `rate`, from zero.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var base = 0.0, since = ProcessInfo.processInfo.systemUptime, speed: Double
        init(_ rate: Double = 1) { speed = rate }
        var now: Double { lock.withLock { base + (ProcessInfo.processInfo.systemUptime - since) * speed } }
        var rate: Double {
            get { lock.withLock { speed } }
            set { lock.withLock { let t = ProcessInfo.processInfo.systemUptime; base += (t - since) * speed; since = t; speed = newValue } }
        }
    }

    private struct Broken: Error {}

    /// A renderer without room whose waits end the way the system's do: with room (`makeRoom`) or with a flush. It counts what is done to it.
    private final class Scripted: WatchedRenderer, @unchecked Sendable {
        let stalls: StallMonitor
        private let lock = NSLock()
        private var waiting: CheckedContinuation<EnqueueOutcome, Never>?
        private var _state = RendererLook.healthy
        private var _asked: [Double] = [], _callsWhenAsked = false
        private var _looks: [Double] = [], _drops: [Double] = [], _cancels = 0, _taken = 0, _failures = 0, _restarts = 0, _resumed = 0
        let clock: Clock
        init(clock: Clock, window: Double) {
            self.clock = clock
            stalls = StallMonitor(window: window, clock: { clock.now }, rate: { clock.rate })
        }

        var state: RendererLook { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }
        var looks: [Double] { lock.withLock { _looks } }
        var drops: Int { lock.withLock { _drops.count } }
        /// When it was asked to look at its queue again, on the clock.
        var asked: [Double] { lock.withLock { _asked } }
        /// Its "room again" call was lost: it has room, and says so when it is asked.
        var callsWhenAsked: Bool { get { lock.withLock { _callsWhenAsked } } set { lock.withLock { _callsWhenAsked = newValue } } }
        /// When, on the clock.
        var lastDrop: Double? { lock.withLock { _drops.last } }
        /// How often a task waiting for room was canceled: never, that is the rule.
        var cancels: Int { lock.withLock { _cancels } }
        /// Samples that went in.
        var taken: Int { lock.withLock { _taken } }
        var failures: Int { lock.withLock { _failures } }
        var restarts: Int { lock.withLock { _restarts } }
        var resumed: Int { lock.withLock { _resumed } }
        var isWaiting: Bool { lock.withLock { waiting != nil } }

        func makeRoom() {
            let waiter = lock.withLock { () -> CheckedContinuation<EnqueueOutcome, Never>? in
                if waiting != nil { _taken += 1 }
                defer { waiting = nil }
                return waiting
            }
            waiter?.resume(returning: .accepted)
        }

        func enqueueWaiting(_ sample: UncheckedSendable<CMSampleBuffer>) async -> EnqueueOutcome {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in lock.withLock { waiting = continuation } }
            } onCancel: { lock.withLock { _cancels += 1 } }
        }
        func look() -> RendererLook { lock.withLock { _looks.append(clock.now); return _state } }
        func askForRoom(like sample: UncheckedSendable<CMSampleBuffer>) {
            if lock.withLock({ _asked.append(clock.now); return _callsWhenAsked }) { makeRoom() }
        }
        func dropQueue() {
            let waiter = lock.withLock { () -> CheckedContinuation<EnqueueOutcome, Never>? in _drops.append(clock.now); defer { waiting = nil }; return waiting }
            waiter?.resume(returning: .cancelled)
        }
        func failed(_ error: Error) -> EnqueueOutcome { lock.withLock { _failures += 1 }; return .failed(error) }
        func restartAfterFlush() -> EnqueueOutcome { lock.withLock { _restarts += 1 }; return .cancelled }
        func resume(with sample: UncheckedSendable<CMSampleBuffer>) -> EnqueueOutcome { lock.withLock { _resumed += 1; _taken += 1 }; return .accepted }
    }

    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: EnqueueOutcome?
        func set(_ outcome: EnqueueOutcome) { lock.withLock { value = outcome } }
        var outcome: EnqueueOutcome? { lock.withLock { value } }
        var name: String {
            switch outcome { case .accepted: "accepted"; case .cancelled: "canceled"; case .failed: "failed"; case nil: "still waiting" }
        }
    }

    private func start(_ renderer: Scripted, due: Double) -> (Answer, Task<Void, Never>) {
        let answer = Answer()
        let sample = UncheckedSendable(HuntDLSamples.frame(at: due))
        return (answer, Task.detached { answer.set(await renderer.enqueueWatched(sample.value)) })
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private var watchdog: HangWatchdog?
    override func setUp() async throws { watchdog = HangWatchdog(name, limit: 60) }
    override func tearDown() async throws { watchdog?.disarm(); watchdog = nil }

    func testAFailedRendererEndsTheWaitWithItsErrorAndNobodyIsCanceled() async {
        let renderer = Scripted(clock: Clock(), window: 0.2)
        renderer.state = .failed(Broken())
        let started = Date()
        let (answer, _) = start(renderer, due: 0.5)
        await wait(3) { answer.outcome != nil }
        guard case .failed(let error) = answer.outcome else { return XCTFail("\(answer.name)") }
        XCTAssertTrue(error is Broken)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the early fallback of a rejected sound format depends on this")
        XCTAssertEqual(renderer.drops, 1, "a flush is what ends the wait")
        XCTAssertEqual(renderer.failures, 1)
        XCTAssertEqual(renderer.cancels, 0, "a task waiting in the system's enqueue was canceled")
        XCTAssertEqual(renderer.taken, 0)
        renderer.stalls.stop()
    }

    func testARendererThatLostItsPlaceIsFlushedAndTheRunStartsAgain() async {
        let renderer = Scripted(clock: Clock(), window: 0.2)
        renderer.state = .needsFlush
        let (answer, _) = start(renderer, due: 0.5)
        await wait(3) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "canceled")
        XCTAssertEqual(renderer.drops, 1)
        XCTAssertEqual(renderer.restarts, 1)
        XCTAssertEqual(renderer.cancels, 0)
        renderer.stalls.stop()
    }

    /// The same wait goes on through every look, each after twice as long as the one before; nothing is pushed over the renderer's depth or twice.
    func testAHealthySlowRendererIsLeftAloneAndLookedAtLessAndLess() async {
        let renderer = Scripted(clock: Clock(), window: 0.2)
        let (answer, _) = start(renderer, due: 1000)   // far ahead: no look at all
        await wait(0.8)
        XCTAssertEqual(renderer.looks.count, 0)
        XCTAssertEqual(answer.name, "still waiting")
        renderer.makeRoom()
        await wait(2) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "accepted")

        let begun = renderer.clock.now
        let (second, _) = start(renderer, due: begun + 3.2)   // within 1.25 s of its time after 1.95 s
        await wait(5) { renderer.looks.count >= 2 }
        let looks = renderer.looks
        guard looks.count == 2 else { return XCTFail("\(looks)") }
        XCTAssertGreaterThan(looks[0], begun + 1.95, "not before the sample is near its time")
        XCTAssertGreaterThan(looks[1] - looks[0], 0.38, "the second look comes after twice as long")
        XCTAssertEqual(second.name, "still waiting")
        XCTAssertEqual(renderer.drops, 0)
        XCTAssertEqual(renderer.stalls.probeCount, 2)
        renderer.makeRoom()
        await wait(2) { second.outcome != nil }
        XCTAssertEqual(second.name, "accepted")
        XCTAssertEqual(renderer.taken, 2, "each sample went in once")
        XCTAssertEqual(renderer.resumed, 0)
        XCTAssertEqual(renderer.cancels, 0)
        renderer.stalls.stop()
    }

    /// The system's "room again" call never comes. Everything queued is older than the waiting sample, so once that one's time is well past
    /// the queue is dropped (nothing in it could be shown or heard any more) and playback goes on, however long the back-off has become.
    func testAForgottenRoomAgainCallHoldsPlaybackUpForAMomentOnly() async {
        let renderer = Scripted(clock: Clock(), window: 30)   // the back-off alone would look after half a minute
        let (answer, _) = start(renderer, due: 0.5)
        await wait(6) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "accepted")
        let dropped = renderer.lastDrop ?? .infinity
        XCTAssertGreaterThan(dropped, 0.5 + 0.7, "given up too early: a renderer that is only late gets three quarters of a second")
        XCTAssertLessThan(dropped, 0.5 + 2.5, "the picture stood still for longer than it has to")
        XCTAssertEqual(renderer.drops, 1)
        XCTAssertEqual(renderer.resumed, 1)
        XCTAssertEqual(renderer.taken, 1)
        XCTAssertEqual(renderer.cancels, 0)
        renderer.stalls.stop()
    }

    /// The usual way a "room again" call gets lost: the renderer has room and says so when it is asked. Asked as soon as the sample is overdue,
    /// however long the back-off has become, and nothing is dropped or handed over twice.
    func testALostRoomAgainCallIsAskedForAsSoonAsTheSampleIsOverdue() async {
        let renderer = Scripted(clock: Clock(), window: 30)
        renderer.callsWhenAsked = true
        let (answer, _) = start(renderer, due: 0.5)
        await wait(6) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "accepted")
        XCTAssertEqual(renderer.asked.count, 1)
        XCTAssertGreaterThan(renderer.asked.first ?? 0, 0.5, "asked before the sample was overdue")
        XCTAssertLessThan(renderer.asked.first ?? .infinity, 0.5 + 0.6, "the picture stood still for longer than it has to")
        XCTAssertEqual(renderer.taken, 1)
        XCTAssertEqual(renderer.drops + renderer.resumed + renderer.cancels, 0)
        renderer.stalls.stop()
    }

    func testAPausedOrSteppedClockNeverGivesAWaitUp() async {
        let clock = Clock(0)
        let renderer = Scripted(clock: clock, window: 0.2)
        let (answer, _) = start(renderer, due: -10)   // long past, and paused
        await wait(1.5)
        XCTAssertEqual(renderer.looks.count, 0)
        XCTAssertEqual(renderer.drops, 0)
        XCTAssertEqual(answer.name, "still waiting")
        renderer.makeRoom()
        await wait(2) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "accepted")
        renderer.stalls.stop()
    }

    /// Stopping a feeder: its task is canceled, the wait goes on until the flush, and no look interferes.
    func testCancelingTheFeederLeavesTheWaitToTheFlush() async {
        let renderer = Scripted(clock: Clock(), window: 0.3)
        renderer.state = .failed(Broken())
        let (answer, task) = start(renderer, due: 0)
        await wait(2) { renderer.isWaiting }
        task.cancel()
        await wait(1.5)   // the monitor asks for a look meanwhile
        XCTAssertEqual(renderer.cancels, 0, "canceling the feeder reached the task that waits in the system's enqueue")
        XCTAssertEqual(renderer.drops, 0)
        XCTAssertEqual(answer.name, "still waiting")
        renderer.dropQueue()   // what Feeder.stop does
        await wait(2) { answer.outcome != nil }
        XCTAssertEqual(answer.name, "canceled")
        XCTAssertEqual(renderer.failures, 0)
        renderer.stalls.stop()
    }

    /// Room that comes while the monitor asks: thousands of enqueues, none hangs, none is lost, none goes in twice.
    func testRoomAndLooksAtTheSameMoment() async {
        let clock = Clock()
        let renderers = (0..<24).map { _ in Scripted(clock: clock, window: 0.001) }
        let over = AtomicFlag()
        let rounds = 40
        let done = await withTaskGroup(of: Int.self) { group in
            for (i, renderer) in renderers.enumerated() {
                group.addTask {
                    var accepted = 0
                    for n in 0..<rounds {
                        renderer.stalls.setBaseWindow(0.001)
                        let freeing = Task.detached {
                            // The look comes at the monitor's second poll, 50 to 100 ms after the wait began: room comes around then, a little later each time.
                            try? await Task.sleep(for: .microseconds(60_000 + (n * 1601 + i * 137) % 50_000))
                            while !renderer.isWaiting, !over.isSet { await Task.yield() }
                            renderer.makeRoom()
                        }
                        if case .accepted = await renderer.enqueueWatched(HuntDLSamples.frame(at: clock.now + 0.5)) { accepted += 1 }
                        await freeing.value
                    }
                    return accepted
                }
            }
            return await group.reduce(0, +)
        }
        over.set()
        XCTAssertEqual(done, renderers.count * rounds)
        XCTAssertEqual(renderers.reduce(0) { $0 + $1.taken }, renderers.count * rounds, "a sample was lost or went in twice")
        XCTAssertEqual(renderers.reduce(0) { $0 + $1.cancels + $1.drops }, 0)
        print("DLFACT room and looks together: \(renderers.reduce(0) { $0 + $1.stalls.probeCount }) looks at \(done) enqueues")
        XCTAssertGreaterThan(renderers.reduce(0) { $0 + $1.stalls.probeCount }, renderers.count * rounds / 4, "hardly any look came: this proves nothing")
        renderers.forEach { $0.stalls.stop() }
    }

    /// The next enqueue starts with the short window again when nothing had to be looked at, and with the long one when it had.
    func testTheBackOffOutlivesAWaitThatWasLookedAt() async {
        let clock = Clock()
        let monitor = StallMonitor(window: 0.2, clock: { clock.now }, rate: { clock.rate })
        let asked = LiveCounter()
        monitor.begin(presentation: 0) { asked.increment() }
        await wait(2) { asked.value == 1 }
        for _ in 0..<3 { monitor.probeFoundHealthy() }   // 1.6 s from now on
        XCTAssertTrue(monitor.end())
        var begun = clock.now
        monitor.begin(presentation: begun + 2) { asked.increment() }
        await wait(6) { asked.value == 2 }
        XCTAssertGreaterThan(clock.now - begun, 1.5, "the back-off was forgotten")
        XCTAssertTrue(monitor.end())
        monitor.begin(presentation: clock.now) {}
        XCTAssertFalse(monitor.end(), "an end nobody had to look at")
        begun = clock.now
        monitor.begin(presentation: begun + 1.2) { asked.increment() }   // not overdue before 1.3 s: an earlier look is the short window's
        await wait(6) { asked.value == 3 }
        XCTAssertLessThan(clock.now - begun, 1.1, "a normal end resets the back-off")
        monitor.stop()
    }

    /// The renderer's state is read by name; a system that no longer has the names must show here first.
    func testTheRenderersStillSayHowTheyAre() {
        let sound = AVSampleBufferAudioRenderer(), picture = AVSampleBufferDisplayLayer().sampleBufferRenderer
        for renderer in [sound, picture] as [NSObject] {
            let status: Int? = VideoPort.property("status", of: renderer)
            XCTAssertNotNil(status, "\(type(of: renderer)) no longer answers `status`")
            XCTAssertNotEqual(status, 2)
            XCTAssertTrue(renderer.responds(to: Selector(("error"))))
            XCTAssertNil(VideoPort.failure(of: renderer))
        }
        XCTAssertEqual(VideoPort.property("requiresFlushToResumeDecoding", of: picture), false)
        XCTAssertNil(VideoPort.property("noSuchThing", of: picture) as Int?)
    }
}
