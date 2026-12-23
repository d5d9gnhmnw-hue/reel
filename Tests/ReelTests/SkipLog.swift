import Foundation
import XCTest

/// Every test that skips goes through these three helpers instead of XCTSkip / XCTSkipIf / XCTSkipUnless. A parallel
/// `swift test` run (test.sh's default) prints nothing about skipped tests, so when REEL_SKIP_LOG names a file each skip
/// appends one line to it ("File.swift<TAB>test<TAB>reason"); tools/ship.sh sets it and prints what it finds.
/// `SkipHelperTests` fails if a test file still calls the XCTest versions.
enum SkipLog {
    static func record(file: String, function: String, reason: String, to log: String? = ProcessInfo.processInfo.environment["REEL_SKIP_LOG"]) {
        guard let path = log, !path.isEmpty else { return }
        let name = (file as NSString).lastPathComponent
        let line = "\(name)\t\(function)\t\(reason.replacingOccurrences(of: "\n", with: " "))\n"
        guard let data = line.data(using: .utf8) else { return }
        // One write in append mode: parallel test processes can share the file without interleaving a line.
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { _ = write(fd, $0.baseAddress, data.count) }
        close(fd)
    }
}

/// `throw reelSkip("reason")`
func reelSkip(_ message: String = "", file: String = #fileID, function: String = #function) -> XCTSkip {
    if !SkipLogQuiet.on { SkipLog.record(file: file, function: function, reason: message) }
    return XCTSkip(message.isEmpty ? nil : message)
}

/// `try reelSkipUnless(condition, "reason")`
func reelSkipUnless(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: String = #fileID, function: String = #function) throws {
    if try !condition() { throw reelSkip(message(), file: file, function: function) }
}

/// `try reelSkipIf(condition, "reason")`
func reelSkipIf(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: String = #fileID, function: String = #function) throws {
    if try condition() { throw reelSkip(message(), file: file, function: function) }
}

/// The reason of a skip thrown by `reelSkip` and friends, or nil for any other error: tests that prove a stall turns into a skip catch it with this.
func reelSkipReason(_ error: Error) -> String? {
    guard let skip = error as? XCTSkip else { return nil }
    return skip.message ?? ""
}

/// While true, `RealServices` skips are not written to the skip log: the tests that prove a stall becomes a skip must not add fake entries to a ship report.
enum SkipLogQuiet {
    nonisolated(unsafe) static var on = false
}
