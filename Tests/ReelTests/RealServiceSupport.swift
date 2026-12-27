import XCTest
@testable import Reel

/// The real Translation and Speech services, behind the same limits the app uses but tighter, so a service that stops answering is a named
/// failure within seconds and never a hang (the 0.1.40 ship sat 49 minutes in one such call).
enum RealServices {
    /// The test that runs now ("Class/test"). At the end of a skip's reason it asks tools/again-alone.sh for one more try, when no other test is running.
    nonisolated(unsafe) static var running: String?
    static var onceMore: String { running.map { " [once more alone: \($0)]" } ?? "" }

    static func translator() -> GuardedSubtitleTranslator {
        GuardedSubtitleTranslator(SystemSubtitleTranslator(), limits: .init(listing: 20, status: 20, batch: 60))
    }

    static func speech() -> GuardedSpeechTranscriber {
        GuardedSpeechTranscriber(SystemSpeechTranscriber(), limits: .init(listing: 20, format: 20, downloadIdle: 30, transcribeIdle: 60))
    }

    /// Fails the test, naming what stalled, when the guarded service gave up on anything.
    static func failOnStall(_ translator: GuardedSubtitleTranslator, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(translator.stalls.all.isEmpty, "STALL in the real translation service: \(translator.stalls.all)", file: file, line: line)
    }

    static func failOnStall(_ speech: GuardedSpeechTranscriber, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(speech.stalls.all.isEmpty, "STALL in the real speech service: \(speech.stalls.all)", file: file, line: line)
    }

    /// The value of a task, or a named failure after `seconds` (the task is cancelled).
    static func value<T: Sendable>(of task: Task<T, Error>, within seconds: Double, _ name: String) async throws -> T {
        do {
            return try await TimeLimit.run(name, seconds: seconds) { try await task.value }
        } catch let expired as TimeLimitExpired {
            task.cancel()
            throw StallFailure(name: expired.what, seconds: expired.seconds)
        }
    }

    /// The system translation service is shared with every other app and test run on this Mac, so a busy Mac can make it answer minutes late.
    /// A test that is about something else (cancelling, sharing, text handling) treats a stall as a SKIP with a plain reason: never a failure
    /// and never a hang. The tests that are about the stall limits themselves (StallGuardTests) still fail on a stall.
    static func skipIfStalled(_ translator: GuardedSubtitleTranslator) throws {
        let stalls = translator.stalls.all
        if !stalls.isEmpty { throw reelSkip("the system translation service did not answer in time (busy with other work): \(stalls.joined(separator: "; "))\(onceMore)") }
    }

    /// `value(of:within:)` where the service not answering skips the test instead of failing it, whether it shows as the wait running out or as
    /// the guarded translator giving up inside the run.
    static func valueOrSkip<T: Sendable>(of task: Task<T, Error>, within seconds: Double, _ name: String, translator: GuardedSubtitleTranslator) async throws -> T {
        do {
            return try await value(of: task, within: seconds, name)
        } catch let stall as StallFailure {
            try skipIfStalled(translator)
            throw reelSkip("the system translation service did not answer in time (busy with other work): \(stall.description)\(onceMore)")
        } catch {
            try skipIfStalled(translator)
            throw error
        }
    }

    /// Runs `body`; if it throws while the translator has recorded a stall, the test is skipped.
    static func skippingOnStall<T>(_ translator: GuardedSubtitleTranslator, _ body: () async throws -> T) async throws -> T {
        do {
            let result = try await body()
            try skipIfStalled(translator)
            return result
        } catch {
            try skipIfStalled(translator)
            throw error
        }
    }

    struct StallFailure: Error, CustomStringConvertible {
        var name: String
        var seconds: Double
        var description: String { "STALL: \(name) did not finish in \(Int(seconds)) s" }
    }
}

/// The system translation and speech services are shared by every process on the Mac, and `swift test --parallel` runs each test in its own
/// process: four tests that each translate hundreds of cues at once queued behind one another for minutes (a real batch then stalled past
/// 180 s, in every parallel run, never when run alone). Tests that use a real service take this lock, so only one runs at a time.
class RealServiceTestCase: XCTestCase {
    private var lockDescriptor: Int32 = -1

    override func setUpWithError() throws {
        try super.setUpWithError()
        // "-[ReelTests.Class test]"
        let words = name.split { !($0.isLetter || $0.isNumber || $0 == "_") }
        RealServices.running = words.count == 3 ? "\(words[1])/\(words[2])" : nil
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("reel-real-services.lock")
        lockDescriptor = open(path, O_CREAT | O_RDWR, 0o600)
        guard lockDescriptor >= 0 else { return }
        let deadline = Date().addingTimeInterval(1200)
        while flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0 {
            if Date() > deadline { break }   // give up waiting rather than hang: the test then runs unserialized
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    override func tearDownWithError() throws {
        RealServices.running = nil
        if lockDescriptor >= 0 { flock(lockDescriptor, LOCK_UN); close(lockDescriptor); lockDescriptor = -1 }
        try super.tearDownWithError()
    }
}
