import Darwin
import XCTest
@testable import Reel

/// Several soaks run at the same time; only one of them may use the hardware video encoder.
@MainActor final class StressEncoderTurnTests: XCTestCase {
    func testOnlyOneRunGetsTheVideoEncoder() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reel-turn-\(UUID().uuidString).lock").path
        defer { EncoderTurn.giveBack(); unlink(file) }
        let other = open(file, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(other, 0)
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0)
        XCTAssertFalse(EncoderTurn.take(file), "another run has it")
        close(other)
        XCTAssertTrue(EncoderTurn.take(file), "free again")
        XCTAssertTrue(EncoderTurn.take(file), "it keeps its turn")
        let late = open(file, O_RDWR)
        XCTAssertNotEqual(flock(late, LOCK_EX | LOCK_NB), 0, "nobody else gets it meanwhile")
        close(late)
    }

    func testTheSoakAndTheTestScriptUseTheSameLock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("test.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("/private/tmp/reel-encoder-turn-$(id -u).lock"))
        XCTAssertEqual(EncoderTurn.path, "/private/tmp/reel-encoder-turn-\(getuid()).lock")
    }
}
