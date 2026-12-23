import XCTest
@testable import Reel

/// Hunt X5, part 5: Convert for AirPlay when the task is cancelled midway and when the source changes during the conversion.
@MainActor
final class BugHuntX5AirPlayTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("airplay") }
    override func tearDownWithError() throws { ConversionQueue.shared.cancelAllAndWait(); ConversionQueue.shared.clearFinished(); try? FileManager.default.removeItem(at: scratch) }

    private func makeSource(_ name: String = "Clip.mp4", seconds: Int = 90) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    func testCancellingTheWaitingTaskMidwayEndsTheJobAndLeavesNoFile() async throws {
        let src = try makeSource()
        let queue = ConversionQueue.shared
        queue.cancelAllAndWait()
        let before = X5.openDescriptors()
        let jobsBefore = queue.jobs.count
        let task = Task { try await ConversionQueueAirPlayConverter.shared.prepareAirPlayCopy(of: src) { _ in } }
        for _ in 0..<200 where !(queue.jobs.count > jobsBefore && queue.jobs.last?.state == .running) { try await Task.sleep(for: .milliseconds(25)) }
        let job = try XCTUnwrap(queue.jobs.last)
        try await Task.sleep(for: .milliseconds(400))
        queue.pause(job); try await Task.sleep(for: .milliseconds(200)); queue.resume(job)
        task.cancel()
        do { _ = try await task.value; XCTFail("a cancelled copy must not come back") } catch is CancellationError {} catch { XCTFail("\(error)") }
        for _ in 0..<200 where !job.state.isFinal { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(job.state, .cancelled)
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted()
        XCTAssertEqual(names, ["Clip.mp4"], "partial or finished file left: \(names)")
        XCTAssertLessThanOrEqual(X5.openDescriptors(), before + 2, "descriptors")
        XCTAssertNil(ConversionQueueAirPlayConverter.shared.unavailableReason, "the menu is free again")
    }

    func testASourceThatIsReplacedDuringTheCopyIsFlaggedNotTrusted() async throws {
        let src = try makeSource("Clip2.mp4", seconds: 30)
        let queue = ConversionQueue.shared
        queue.cancelAllAndWait()
        let jobsBefore = queue.jobs.count
        let task = Task { try? await ConversionQueueAirPlayConverter.shared.prepareAirPlayCopy(of: src) { _ in } }
        for _ in 0..<200 where !(queue.jobs.count > jobsBefore && queue.jobs.last?.state == .running) { try await Task.sleep(for: .milliseconds(25)) }
        let job = try XCTUnwrap(queue.jobs.last)
        // Another program appends to the file while it is read.
        let handle = try FileHandle(forWritingTo: src)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(repeating: 0, count: 1000)); try handle.close()
        _ = await task.value
        for _ in 0..<200 where !job.state.isFinal { try await Task.sleep(for: .milliseconds(50)) }
        print("X5-AIRPLAY source changed during the copy: state \(job.state), failed checks: \(job.failedChecks.map(\.name))")
        if job.state == .finished {
            XCTAssertTrue(job.failedChecks.contains { $0.name.contains("Original unchanged") }, "a changed source went unflagged")
        }
    }
}
