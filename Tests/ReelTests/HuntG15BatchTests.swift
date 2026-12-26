import XCTest
@testable import Reel

/// A batch whose files are still being read is work: Quit asks, the window says so, Cancel ends it.
@MainActor
final class HuntG15BatchTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        let open = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var token: IOInterruptToken?
        func keep(_ t: IOInterruptToken) { lock.lock(); token = t; lock.unlock() }
        var interrupt: IOInterruptToken? { lock.lock(); defer { lock.unlock() }; return token }
    }

    private func wait(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func start(_ queue: ConversionQueue, _ gate: Gate) {
        let source = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("g15-batch.mkv")
        let model = ConvertSheetModel(mode: .convert, source: source)
        model.batchSources = [source, source]
        ConvertSheetPresenter.startBatch(model: model, folder: source.deletingLastPathComponent(), queue: queue) { _, _, _, interrupt, progress in
            gate.keep(interrupt)
            progress(1)
            _ = gate.open.wait(timeout: .now() + 20)
            return ([], [(name: "g15", reason: "test")])
        }
    }

    func testABatchBeingReadCountsAsWork() async {
        let queue = ConversionQueue()
        let gate = Gate()
        start(queue, gate)
        XCTAssertTrue(queue.hasActive)
        await wait(5) { queue.preparing.first?.read == 1 }
        XCTAssertEqual(queue.preparing.first?.read, 1)
        XCTAssertEqual(queue.preparing.first?.total, 2)
        gate.open.signal()
        await wait(5) { queue.preparing.isEmpty }
        XCTAssertFalse(queue.hasActive)
        XCTAssertNotNil(queue.lastBatch, "the planned batch is queued")
    }

    func testCancelAllEndsTheReadingAndQueuesNothing() async {
        let queue = ConversionQueue()
        let gate = Gate()
        start(queue, gate)
        await wait(5) { gate.interrupt != nil }
        queue.cancelAll()
        XCTAssertFalse(queue.hasActive)
        XCTAssertEqual(gate.interrupt?.isCancelled, true)
        gate.open.signal()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(queue.lastBatch)
    }
}
