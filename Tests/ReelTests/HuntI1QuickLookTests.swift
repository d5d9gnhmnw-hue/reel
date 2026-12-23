import XCTest
@testable import QuickLookPoster

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ s: String) { lock.lock(); entries.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}

/// Audit finding 20: the Quick Look extension's time-limit flag, and what it parses before refusing.
final class HuntI1QuickLookTests: XCTestCase {
    func testTheFlagIsNotFreedWhileTheTimerIsStillWritingIt() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("i1-poster.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"])
        let log = Log()
        let fired = DispatchSemaphore(value: 0), freed = DispatchSemaphore(value: 0)
        PosterExtractor.hooks = PosterExtractor.Hooks(
            // The write follows this: "wrote" is the last thing before it.
            timerFired: { fired.signal(); Thread.sleep(forTimeInterval: 0.5); log.add("wrote") },
            // The work ends exactly when the time limit's handler is running.
            beforeReturn: { _ = fired.wait(timeout: .now() + 20) },
            flagFreed: { log.add("freed"); freed.signal() })
        defer { PosterExtractor.hooks = nil }
        _ = try PosterExtractor.poster(for: url, timeLimit: 3)
        XCTAssertEqual(freed.wait(timeout: .now() + 10), .success)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(log.all, ["wrote", "freed"])
    }

    func testAListRenamedAsAVideoIsRefusedBeforeItIsParsed() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = try Fixtures.make("i1-listed.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"])
        let list = video.deletingLastPathComponent().appendingPathComponent("i1-list.mkv")
        try Data("ffconcat version 1.0\nfile i1-listed.mp4\n".utf8).write(to: list)
        XCTAssertThrowsError(try PosterExtractor.poster(for: list)) {
            // "Not allowed container" names the reader that had already opened and read the list; a refusal up front cannot.
            XCTAssertEqual($0 as? PosterExtractor.Failure, .openFailed, "\($0)")
        }
    }
}
