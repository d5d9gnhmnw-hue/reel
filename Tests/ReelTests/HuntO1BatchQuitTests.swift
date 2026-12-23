import XCTest
@testable import Reel

/// Quitting, or closing the sheet, while a batch writes: no hidden copy stays beside the original and the original is not replaced.
final class HuntO1BatchQuitTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-o1-batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(".reel-edit-") }
    }

    private func movie(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=2", "-c:a", "aac", url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return url
    }

    @MainActor
    func testQuittingDuringABatchRemovesTheHiddenCopy() throws {
        let urls = [try movie("a.m4a"), try movie("b.m4a")]
        let before = try urls.map { try Data(contentsOf: $0) }
        let written = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        let request = BatchEditing.Request(changes: [("title", "New")])
        DispatchQueue.global().async {
            _ = BatchEditing.run(urls: urls, request: request, afterWriting: { _ in
                written.signal()
                Thread.sleep(forTimeInterval: 0.5)   // the copy exists; the check has not run yet
            })
            ended.signal()
        }
        XCTAssertEqual(written.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(try copies().count, 1)
        QuitCleanup.run()
        // Everything is over by the time the quit goes on.
        XCTAssertEqual(try copies(), [])
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before)
        XCTAssertEqual(ended.wait(timeout: .now() + 30), .success)
    }

    func testAStoppedBatchLeavesTheCurrentFileAndTheRestAlone() throws {
        let urls = [try movie("a.m4a"), try movie("b.m4a")]
        let before = try urls.map { try Data(contentsOf: $0) }
        let token = IOInterruptToken()
        let results = BatchEditing.run(urls: urls, request: .init(changes: [("title", "New")]), interrupt: token, afterWriting: { _ in token.cancel() })
        XCTAssertEqual(results.map(\.outcome.isFailure), [true, true])
        XCTAssertEqual(try copies(), [])
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, before)
    }
}
