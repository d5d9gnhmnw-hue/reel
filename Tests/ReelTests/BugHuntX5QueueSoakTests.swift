import XCTest
@testable import Reel

/// Hunt X5, part 3c: 200 tiny conversions with random pause, resume and cancel. Every job ends in exactly one final state, a file exists exactly for the
/// finished ones, no hidden working file is left, and the process's descriptors return to where they were.
@MainActor
final class BugHuntX5QueueSoakTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("queuesoak") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    struct RNG: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }

    func testTwoHundredTinyJobsWithRandomPauseResumeAndCancel() throws {
        let sources = try (0..<3).map { n -> URL in
            let url = scratch.appendingPathComponent("tiny\(n).mp4")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=0.\(3 + n)", "-f", "lavfi", "-i", "sine=d=0.\(3 + n)", "-c:v", "libx264", "-c:a", "aac", "-shortest", "-y", url.path])
            return url
        }
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let queue = ConversionQueue()
        // Warm up once so lazily opened system descriptors are in the baseline.
        let warm = queue.enqueue({ var r = ConvertRequest(source: sources[0], destination: out.appendingPathComponent("warm.mp4"), preset: .keepQuality); r.container = .mp4; return r }())
        spin(30) { warm.state.isFinal }
        queue.remove(warm)
        try? FileManager.default.removeItem(at: out.appendingPathComponent("warm.mp4"))
        let baseline = X5.openDescriptors()

        var items: [(request: ConvertRequest, title: String)] = []
        for n in 0..<200 {
            var r = ConvertRequest(source: sources[n % 3], destination: out.appendingPathComponent("job\(n).\(n % 4 == 3 ? "mkv" : "mp4")"), preset: n % 7 == 0 ? .appleH264 : .keepQuality)
            r.container = n % 4 == 3 ? .matroska : .mp4
            items.append((r, "job \(n)"))
        }
        let batch = queue.enqueueBatch(items)
        var g = RNG(s: 5300)
        let started = Date()
        var operations = 0
        while queue.hasActive, Date().timeIntervalSince(started) < 150 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            guard let job = batch.jobs.randomElement(using: &g) else { continue }
            switch Int.random(in: 0..<10, using: &g) {
            case 0, 1, 2: queue.pause(job); operations += 1
            case 3, 4, 5, 6: queue.resume(job); operations += 1
            case 7: queue.cancel(job); operations += 1
            default: break
            }
            // Never leave the whole queue held: when every active job is paused, release one.
            if queue.active.allSatisfy(\.isPaused), let first = queue.active.last { queue.resume(first) }
        }
        // Whatever is still held at the deadline is released, then everything must end.
        for job in batch.jobs where job.isPaused { queue.resume(job) }
        spin(60) { !queue.hasActive }
        XCTAssertFalse(queue.hasActive, "jobs still active: \(queue.active.count)")
        var tally: [String: Int] = [:]
        for (n, job) in batch.jobs.enumerated() {
            let name = job.request.destination.lastPathComponent
            let exists = FileManager.default.fileExists(atPath: job.request.destination.path)
            switch job.state {
            case .finished:
                tally["finished", default: 0] += 1
                XCTAssertTrue(exists, "job \(n) finished without a file")
                XCTAssertGreaterThan((try? FileManager.default.attributesOfItem(atPath: job.request.destination.path)[.size] as? Int) ?? 0, 0, name)
            case .cancelled:
                tally["cancelled", default: 0] += 1
                XCTAssertFalse(exists, "job \(n) was cancelled but \(name) exists")
            case .failed(let why):
                tally["failed", default: 0] += 1
                XCTAssertFalse(exists, "job \(n) failed (\(why)) but \(name) exists")
            case .waiting, .running:
                XCTFail("job \(n) is still \(job.state)")
            }
        }
        let all = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
        XCTAssertFalse(all.contains { $0.contains("reel-partial") }, "hidden working files left: \(all.filter { $0.contains("reel-partial") })")
        let finishedNames = Set(batch.jobs.filter { $0.state == .finished }.map { $0.request.destination.lastPathComponent })
        XCTAssertEqual(Set(all.filter { $0.hasPrefix("job") }), finishedNames, "a file without a finished job (or the other way round)")
        XCTAssertEqual(tally.values.reduce(0, +), 200)
        spin(1, until: { false })
        let after = X5.openDescriptors()
        print("X5-QUEUE 200 jobs, \(operations) random operations, \(tally), \(String(format: "%.1f", Date().timeIntervalSince(started))) s, descriptors \(baseline) → \(after)")
        XCTAssertLessThanOrEqual(after, baseline + 4, "descriptors did not return to the baseline")
        XCTAssertTrue(batch.isFinished)
        XCTAssertGreaterThan(tally["finished", default: 0], 20, "the soak proved little: almost everything was cancelled")
    }

    private func spin(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
}
