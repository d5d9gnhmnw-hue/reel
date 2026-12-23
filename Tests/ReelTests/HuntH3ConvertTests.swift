import XCTest
@testable import Reel

/// Hunt H3: a conversion must not replace a file nobody agreed to replace.
@MainActor
final class HuntH3ConvertTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("h3convert") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func source() throws -> URL {
        let url = scratch.appendingPathComponent("in.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    private func request(_ source: URL, _ name: String) -> ConvertRequest {
        var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent(name), preset: .keepQuality)
        r.container = .matroska
        return r
    }

    private func finish(_ job: ConversionJob) async throws {
        let end = Date().addingTimeInterval(30)
        while job.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(job.state, .finished)
    }

    /// The name was free when the job was queued; the owner put a file there while the job waited.
    func testAFileThatAppearsWhileAJobWaitsIsNotReplaced() async throws {
        let src = try source()
        let queue = ConversionQueue()
        let job = queue.enqueue(request(src, "out.mkv"))
        queue.pause(job)
        let target = scratch.appendingPathComponent("out.mkv")
        try Data("mine".utf8).write(to: target)
        queue.resume(job)
        try await finish(job)
        XCTAssertEqual(try? Data(contentsOf: target), Data("mine".utf8), "the owner's file was replaced")
        XCTAssertNotEqual(job.outputURL.path, target.path, "Reveal must show the new file, not the owner's")
        XCTAssertNotNil(try? MediaProbe.probe(job.outputURL), "the new file is saved under another name")
    }

    func testAWaitingBatchJobDoesNotReplaceAFileThatAppeared() async throws {
        let src = try source()
        let queue = ConversionQueue()
        let first = queue.enqueue(request(src, "first.mkv"))
        queue.pause(first)
        let batch = queue.enqueueBatch([(request(src, "second.mkv"), "second")])
        let target = scratch.appendingPathComponent("second.mkv")
        try Data("mine".utf8).write(to: target)
        queue.resume(first)
        try await finish(try XCTUnwrap(batch.jobs.first))
        XCTAssertEqual(try? Data(contentsOf: target), Data("mine".utf8), "the owner's file was replaced")
    }

    func testAFileThatAppearsDuringARunIsNotReplaced() throws {
        let src = try source()
        let r = request(src, "mid.mkv")
        let info = try MediaProbe.probe(src)
        let converter = MediaConverter(request: r, info: info, plan: ConvertPlanner.plan(info: info, request: r, sourceBytes: nil))
        let target = r.destination
        converter.stageHook = { if $0 == .firstPacket { try? Data("mine".utf8).write(to: target) } }
        let result = try converter.run()
        XCTAssertEqual(try? Data(contentsOf: target), Data("mine".utf8), "the owner's file was replaced")
        XCTAssertNotEqual(result.url.path, target.path)
    }

    /// The save panel's Replace still replaces.
    func testAFileTheOwnerAgreedToReplaceIsReplaced() async throws {
        let src = try source()
        let target = scratch.appendingPathComponent("old.mkv")
        try Data("old".utf8).write(to: target)
        let queue = ConversionQueue()
        let job = queue.enqueue(request(src, "old.mkv"))
        try await finish(job)
        XCTAssertEqual(job.outputURL.path, target.path)
        XCTAssertNotNil(try? MediaProbe.probe(target))
    }

    /// The picture runs 6 s, the sound only the first 2: a range after that holds no sound at all.
    func testExtractingSoundFromAStretchWithoutAnySavesNothingAndSaysSo() throws {
        let src = scratch.appendingPathComponent("short-sound.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6", "-f", "lavfi", "-i", "sine=d=2", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", src.path])
        let info = try MediaProbe.probe(src)
        for preset in [ConvertPreset.audioAAC, .audioCopy, .audioALAC] {
            var r = ConvertRequest(source: src, destination: scratch.appendingPathComponent("empty-\(preset.cliName).m4a"), preset: preset)
            r.from = 3
            r.to = 5
            let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
            XCTAssertNil(plan.blocker)
            XCTAssertThrowsError(try MediaConverter(request: r, info: info, plan: plan).run(), preset.cliName) {
                XCTAssertTrue($0.localizedDescription.contains("nothing"), $0.localizedDescription)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: r.destination.path), "an empty file was left (\(preset.cliName))")
        }
        // A range that does have sound still works.
        var r = ConvertRequest(source: src, destination: scratch.appendingPathComponent("some.m4a"), preset: .audioAAC)
        r.from = 1
        r.to = 3
        _ = try MediaConverter(request: r, info: info, plan: ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)).run()
    }

    // MARK: After the check: what may be replaced is one exact file

    private let mine = Data("mine".utf8)

    /// A batch picks free names before it queues them (and the command-line batch before it runs any).
    func testAFileThatAppearsBetweenABatchsChoiceOfNameAndItsStartIsNotReplaced() async throws {
        let src = try source()
        var template = request(src, "x")
        template.preset = .keepQuality
        let planned = ConvertBatchPlanner.requests(template: template, sources: [src], folder: scratch)
        let item = try XCTUnwrap(planned.items.first)
        try mine.write(to: item.request.destination)
        let queue = ConversionQueue()
        let batch = queue.enqueueBatch([item])
        try await finish(try XCTUnwrap(batch.jobs.first))
        XCTAssertEqual(try Data(contentsOf: item.request.destination), mine, "queued batch")
        // The command line runs the planned request itself.
        let info = try MediaProbe.probe(src)
        let result = try MediaConverter(request: item.request, info: info, plan: ConvertPlanner.plan(info: info, request: item.request, sourceBytes: nil)).run()
        XCTAssertEqual(try Data(contentsOf: item.request.destination), mine, "command-line batch")
        XCTAssertNotEqual(result.url.path, item.request.destination.path)
    }

    func testAnotherFilePutInPlaceOfTheOneAgreedToIsNotReplaced() async throws {
        let src = try source()
        let target = scratch.appendingPathComponent("agreed.mkv")
        try Data("old".utf8).write(to: target)
        let queue = ConversionQueue()
        let job = queue.enqueue(request(src, "agreed.mkv"))
        queue.pause(job)
        try FileManager.default.removeItem(at: target)
        try mine.write(to: target)
        queue.resume(job)
        try await finish(job)
        XCTAssertEqual(try Data(contentsOf: target), mine)
    }

    /// Try Again while another job holds the name: the yes given for "again.mkv" must not move to "again 2.mkv".
    func testTryAgainUnderAnotherNameDoesNotCarryThePermissionAlong() async throws {
        let src = try source()
        let target = scratch.appendingPathComponent("again.mkv")
        try Data("old".utf8).write(to: target)
        let queue = ConversionQueue()
        let blocker = queue.enqueue(request(src, "blocker.mkv"))
        queue.pause(blocker)
        let first = queue.enqueue(request(src, "again.mkv"))
        queue.cancel(first)
        let holder = queue.enqueue(request(src, "again.mkv"))
        queue.pause(holder)
        queue.retry(first)
        let second = scratch.appendingPathComponent("again 2.mkv")
        try mine.write(to: second)
        queue.cancel(holder)
        queue.resume(blocker)
        let end = Date().addingTimeInterval(30)
        while queue.hasActive, Date() < end { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(queue.hasActive)
        XCTAssertEqual(try Data(contentsOf: second), mine)
    }
}
