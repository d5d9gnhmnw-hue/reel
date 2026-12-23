import XCTest
@testable import Reel

/// Hunt H1: a signal that interrupts a read of a growing file is not the end of the file.
final class HuntH1GrowthTests: XCTestCase {
    func testAnInterruptedReadIsRetriedNotTakenForTheEnd() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("h1-growth-\(UUID().uuidString.prefix(8)).bin")
        try Data("twelve bytes".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try XCTUnwrap(GrowingFileSource(path: url.path, interrupt: IOInterruptToken(), quietSeconds: 0.2))
        var calls = 0
        source.readBytes = { fd, buffer, count, offset in
            calls += 1
            if calls == 1 { errno = EINTR; return -1 }
            return pread(fd, buffer, count, offset)
        }
        var bytes = [UInt8](repeating: 0, count: 64)
        let n = bytes.withUnsafeMutableBufferPointer { source.read(into: $0.baseAddress!, capacity: $0.count) }
        XCTAssertEqual(n, 12, "0 would tell the demuxer that the file ended")
        XCTAssertEqual(calls, 2)
    }
}
