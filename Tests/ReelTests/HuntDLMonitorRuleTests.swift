import Foundation
import XCTest
@testable import Reel

/// Lane DL: nothing that is not the stall monitor's own runs while its lock is held.
///
/// The main thread takes that lock on every play, pause and speed change. Whatever the monitor calls from under it can wait for a lock of its own, and
/// the window freezes: that was the second half of the deadlock in 1.0.2. Each test asks for the lock from another thread at the moment the monitor
/// is outside: it must be free.
@MainActor
final class HuntDLMonitorRuleTests: XCTestCase {
    /// Runs at wall speed.
    private nonisolated static let clock: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }

    /// Whether another thread gets the monitor's lock now. A held lock shows as a wait that does not end; it is given up after a second.
    private nonisolated static func lockIsFree(_ monitor: StallMonitor) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { _ = monitor.probeCount; done.signal() }
        return done.wait(timeout: .now() + 1) == .success
    }

    private final class Findings: @unchecked Sendable {
        private let lock = NSLock()
        private var free = 0, held = 0
        weak var monitor: StallMonitor?
        func ask() {
            guard let monitor else { return }
            let answer = HuntDLMonitorRuleTests.lockIsFree(monitor)
            lock.lock(); if answer { free += 1 } else { held += 1 }; lock.unlock()
        }
        var counts: (free: Int, held: Int) { lock.lock(); defer { lock.unlock() }; return (free, held) }
    }

    /// Asks when it is let go: a closure's captured objects are released by whoever drops the closure.
    private final class AsksOnRelease: Sendable {
        let findings: Findings
        init(_ findings: Findings) { self.findings = findings }
        deinit { findings.ask() }
    }

    private func wait(_ seconds: Double, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testTheLockIsFreeWhenTheMonitorAsksForALook() {
        let watchdog = HangWatchdog(name, limit: 30); defer { watchdog.disarm() }
        let findings = Findings()
        let monitor = StallMonitor(window: 0.1, clock: Self.clock)
        findings.monitor = monitor
        monitor.begin(presentation: -1000) { findings.ask() }
        wait(5) { findings.counts.free + findings.counts.held > 0 }
        monitor.stop()
        XCTAssertEqual(findings.counts.held, 0, "the monitor called out with its lock held")
        XCTAssertGreaterThan(findings.counts.free, 0, "the monitor never asked for a look")
    }

    func testTheLockIsFreeWhenTheMonitorReadsTheClockAndTheRate() {
        let watchdog = HangWatchdog(name, limit: 30); defer { watchdog.disarm() }
        let findings = Findings()
        let monitor = StallMonitor(window: 0.1, clock: { findings.ask(); return Self.clock() }, rate: { findings.ask(); return 1 })
        findings.monitor = monitor
        monitor.begin(presentation: -1000) {}
        wait(5) { findings.counts.free + findings.counts.held > 6 }
        monitor.stop()
        XCTAssertEqual(findings.counts.held, 0)
        XCTAssertGreaterThan(findings.counts.free, 6)
    }

    func testTheLockIsFreeWhenAClosureIsLetGo() {
        let watchdog = HangWatchdog(name, limit: 30); defer { watchdog.disarm() }
        func check(_ what: String, _ drop: (StallMonitor) -> Void) {
            let findings = Findings()
            let monitor = StallMonitor(window: 1000, clock: Self.clock)
            findings.monitor = monitor
            do {
                let asks = AsksOnRelease(findings)
                monitor.begin(presentation: 0) { _ = asks }
            }
            XCTAssertEqual(findings.counts.free + findings.counts.held, 0, "\(what): let go too early, the check proves nothing")
            drop(monitor)
            monitor.stop()
            XCTAssertEqual(findings.counts.held, 0, "\(what) released what the closure holds with the lock held")
            XCTAssertEqual(findings.counts.free, 1, what)
        }
        check("the end of an enqueue") { _ = $0.end() }
        check("the next enqueue") { $0.begin(presentation: 0) {} }
        check("closing the port") { $0.stop(); _ = $0.end() }
    }
}
