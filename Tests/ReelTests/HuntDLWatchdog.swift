import Darwin
import Foundation
import Synchronization

/// Ends the whole test process, with a clear message, when a test sits still.
///
/// The deadlock of 1.0.2 held the main thread too, so the time limit written in the test itself was never reached and a full run sat there for
/// 54 minutes at no load. This one is a plain thread that takes no lock, asks the main thread for nothing and touches neither the stall
/// monitor nor AVFoundation: it only looks at the time (and at counters a test bumps, when it is told to). It leaves with `_exit`, so no
/// `atexit` handler can hang in its turn, and a run that ends this way counts as failed: SwiftPM reports the exit code.
final class HangWatchdog: Sendable {
    /// The exit code of a process ended this way.
    static let exitCode: Int32 = 86
    private let disarmed = Atomic<Bool>(false)
    private let lastSign: Atomic<UInt64>

    /// `limit` seconds without a `sign()` (or since the start) end the process. `details` runs on the watchdog's thread: it may read atomics
    /// only, never anything with a lock.
    init(_ what: String, limit: Double, details: @escaping @Sendable () -> String = { "" }) {
        lastSign = Atomic(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        let thread = Thread { [self] in
            while !disarmed.load(ordering: .acquiring) {
                usleep(50_000)
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), last = lastSign.load(ordering: .acquiring)
                guard now > last, Double(now - last) / 1e9 > limit, !disarmed.load(ordering: .acquiring) else { continue }
                Self.leave("\(what): nothing has moved for \(Int(limit)) s, a deadlock. \(details())")
            }
        }
        thread.name = "test-hang-watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Something moved.
    func sign() { lastSign.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .releasing) }
    /// The test is over.
    func disarm() { disarmed.store(true, ordering: .releasing) }

    static func leave(_ message: String) -> Never {
        let text = "\nHANG WATCHDOG: \(message)\nHANG WATCHDOG: the test process ends itself (exit code \(exitCode)); see Tests/ReelTests/HuntDLWatchdog.swift\n"
        _ = text.withCString { write(STDERR_FILENO, $0, strlen($0)) }
        // REEL_HANG_SAMPLE=<file>: the stacks of every thread go there first.
        if let file = ProcessInfo.processInfo.environment["REEL_HANG_SAMPLE"] {
            let sampler = Process()
            sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sampler.arguments = ["\(getpid())", "1", "-file", file]
            sampler.standardOutput = FileHandle.nullDevice
            if (try? sampler.run()) != nil { sampler.waitUntilExit() }
        }
        _exit(exitCode)
    }
}

/// A flag any thread may read without a lock.
final class AtomicFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}
