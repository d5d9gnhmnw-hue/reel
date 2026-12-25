import XCTest
@testable import Reel

/// A file stream whose file cannot be read, and the clock it is paced by.
@MainActor
final class HuntS14StreamTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("s14stream")
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func film(_ seconds: Int) throws -> URL {
        let file = scratch.appendingPathComponent("film-\(seconds).ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=duration=\(seconds)",
                       "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "2M", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", "-f", "mpegts", "-y", file.path])
        return file
    }

    private func producer(_ file: URL, paced: Bool = false) throws -> FileStreamProducer {
        let plan = StreamPlan.make(info: try MediaProbe.probe(file))
        XCTAssertTrue(plan.isCopy, "no encoder here")
        return FileStreamProducer(url: file, plan: plan, store: StreamStore(), paced: paced)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func next() -> Int { lock.withLock { n += 1; return n } }
    }

    private func finish(_ producer: FileStreamProducer) async {
        producer.start()
        let end = Date().addingTimeInterval(30)
        while !producer.stats.finished, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(producer.stats.finished)
    }

    func testAFileCutShortWhileItStreamsIsSaid() async throws {
        let file = try film(12)
        let size = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(size, 1_000_000)
        let p = try producer(file)
        let packets = Counter()
        p.beforeEachPacket = { if packets.next() == 40 { truncate(file.path, off_t(size * 4 / 10)) } }
        await finish(p)
        defer { p.stop() }
        XCTAssertEqual(p.stats.failure, SourceGuard.message)
    }

    func testOneFailedReadDoesNotEndTheStream() async throws {
        let p = try producer(try film(8))
        let reads = Counter()
        p.simulatedReadFailure = { reads.next() == 100 ? AVERROR_INVALIDDATA_S14 : nil }
        await finish(p)
        defer { p.stop() }
        XCTAssertNil(p.stats.failure)
        XCTAssertEqual(p.stats.producedSeconds, 8, accuracy: 0.6)
    }

    func testADriveThatIsGoneIsSaid() async throws {
        let p = try producer(try film(8))
        let reads = Counter()
        p.simulatedReadFailure = { reads.next() >= 100 ? -EIO : nil }
        await finish(p)
        defer { p.stop() }
        XCTAssertEqual(p.stats.failure, ResilienceWording.driveGone)
    }

    /// The clock stands still, as the uptime clock does while the Mac sleeps: nothing more than the lead is read.
    func testThePacingCountsByItsOwnClock() async throws {
        let p = try producer(try film(30), paced: true)
        p.clock = { 100 }
        p.start()
        defer { p.stop() }
        try await Task.sleep(for: .seconds(3))
        XCTAssertLessThan(p.stats.producedSeconds, FileStreamProducer.lead + 1)
        XCTAssertGreaterThan(p.stats.producedSeconds, FileStreamProducer.lead - 1)
    }

    func testNoWallClockInTheProducer() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Reel/Stream/FileStreamProducer.swift")
        XCTAssertFalse(try String(contentsOf: source, encoding: .utf8).contains("Date()"), "the wall clock counts the Mac's sleep")
    }
}

private let AVERROR_INVALIDDATA_S14: Int32 = -0x4144_4E49   // FFERRTAG('I','N','D','A')
