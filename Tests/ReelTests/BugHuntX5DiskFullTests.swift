import XCTest
@testable import Reel

/// Hunt X5, part 3: real disk-full on a small disk image for Convert, a batch, Export Clip, GIF, Record and Record in Background. Each ends with a plain
/// sentence, no hang, no half-written hidden file, and the queue goes on.
@MainActor
final class BugHuntX5DiskFullTests: XCTestCase {
    private var scratch: URL!
    private var volume: X5SmallVolume!

    override func setUpWithError() throws {
        scratch = try X5.scratch("diskfull")
        let made = X5SmallVolume(megabytes: 64, in: scratch)
        try reelSkipUnless(made != nil, "hdiutil could not make or attach an image here")
        volume = made
        addTeardownBlock { [volume, scratch] in
            volume?.detach()
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
    }

    private func bigSource(seconds: Int = 8) throws -> URL {
        let url = scratch.appendingPathComponent("big.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    private func smallSource() throws -> URL {
        let url = scratch.appendingPathComponent("small.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    /// Noisy high-rate transport stream (about 25 MB) as the thing to record.
    private func heavyStream() throws -> URL {
        let url = scratch.appendingPathComponent("heavy.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=10", "-vf", "noise=alls=60:allf=t", "-c:v", "libx264", "-b:v", "20M", "-maxrate", "20M", "-bufsize", "20M", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    private func waitForQueue(_ queue: ConversionQueue, limit: Double = 90) {
        let end = Date().addingTimeInterval(limit)
        while queue.hasActive, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func request(_ source: URL, to destination: URL, preset: ConvertPreset, ext: String) -> ConvertRequest {
        var r = ConvertRequest(source: source, destination: destination, preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { r.container = c }
        return r
    }

    // MARK: Convert, batch and Export Clip

    /// The first job fills the disk, the second goes to another folder: the queue goes on, the first says why in a sentence, nothing is left behind.
    func testABatchWhereOneJobRunsOutOfSpaceFailsPlainlyAndTheRestFinish() throws {
        let big = try bigSource(), small = try smallSource()
        volume.fill(leaving: 24_000_000)
        let queue = ConversionQueue()
        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let items: [(request: ConvertRequest, title: String)] = [
            (request(big, to: volume.mount.appendingPathComponent("full.mov"), preset: .editing, ext: "mov"), "fills the disk"),
            (request(small, to: elsewhere.appendingPathComponent("fine.mp4"), preset: .keepQuality, ext: "mp4"), "fine"),
            (request(big, to: volume.mount.appendingPathComponent("full2.mov"), preset: .editing, ext: "mov"), "fills the disk again"),
        ]
        let before = X5.openDescriptors()
        let batch = queue.enqueueBatch(items)
        waitForQueue(queue)
        XCTAssertFalse(queue.hasActive, "the queue never finished")
        let states = batch.jobs.map(\.state)
        print("X5-DISKFULL batch states: \(states)")
        XCTAssertEqual(states.count, 3)
        for index in [0, 2] {
            guard case .failed(let why) = batch.jobs[index].state else { XCTFail("job \(index): \(batch.jobs[index].state)"); continue }
            print("X5-DISKFULL message: \(why)")
            XCTAssertTrue(why.lowercased().contains("space") || why.lowercased().contains("full"), why)
            XCTAssertFalse(why.contains("Error Domain") || why.contains("-28") , why)
        }
        XCTAssertEqual(batch.jobs[1].state, .finished, "the queue continued")
        XCTAssertEqual(volume.visibleFiles, [], "no partial file on the full disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("fine.mp4").path))
        XCTAssertLessThanOrEqual(X5.openDescriptors(), before + 3, "descriptors leaked")
    }

    func testExportClipRunningOutOfSpaceLeavesNothing() throws {
        let big = try bigSource()
        volume.fill(leaving: 24_000_000)
        var r = request(big, to: volume.mount.appendingPathComponent("clip.mov"), preset: .editing, ext: "mov")
        r.from = 1; r.to = 7; r.isClip = true
        let queue = ConversionQueue()
        let job = queue.enqueue(r)
        waitForQueue(queue)
        guard case .failed(let why) = job.state else { return XCTFail("\(job.state)") }
        print("X5-DISKFULL clip message: \(why)")
        XCTAssertTrue(why.lowercased().contains("space") || why.lowercased().contains("full"), why)
        XCTAssertEqual(volume.visibleFiles, [])
    }

    // MARK: GIF

    func testAGifThatRunsOutOfSpaceFailsPlainlyAndLeavesNothing() throws {
        let source = scratch.appendingPathComponent("gifsource.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=20", "-vf", "noise=alls=40:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", source.path])
        volume.fill(leaving: 1_500_000)
        var options = GifExporter.Options()
        options.width = 640; options.frameRate = 24; options.start = 0; options.end = 20
        let exporter = GifExporter(source: source, destination: volume.mount.appendingPathComponent("loop.gif"), options: options)
        let started = Date()
        do {
            let result = try exporter.run()
            XCTFail("a \(result.bytes)-byte GIF fit into \(volume.freeBytes) free bytes; the fixture is too small")
        } catch {
            print("X5-DISKFULL gif message: \(error.localizedDescription) after \(Date().timeIntervalSince(started)) s")
            let text = error.localizedDescription.lowercased()
            XCTAssertTrue(text.contains("the disk is full"), "the same plain wording as Convert and Record: \(error.localizedDescription)")
        }
        XCTAssertEqual(volume.visibleFiles, [], "no partial GIF")
    }

    // MARK: Record

    func testARecordingThatRunsOutOfSpaceEndsWithAPlainSentenceAndKeepsAPlayableFile() throws {
        let stream = try heavyStream()
        volume.fill(leaving: 4_000_000)
        let recorder = LiveRecorder(source: stream, folder: volume.mount, baseName: "rec")
        recorder.start()
        let outcome = recorder.waitUntilFinished(timeout: 40)
        let result = try XCTUnwrap(outcome, "the recording hung")
        guard case .failure(let error) = result else { return XCTFail("a 25 MB recording fit into 4 MB: \(result)") }
        print("X5-DISKFULL record message: \(error.localizedDescription)")
        XCTAssertTrue(error.localizedDescription.contains("the disk is full"), error.localizedDescription)
        // What arrived before is saved, by design; it must open.
        let files = volume.visibleFiles
        XCTAssertEqual(files.count, 1, "\(files)")
        if let name = files.first, let info = try? MediaProbe.probe(volume.mount.appendingPathComponent(name)) {
            print("X5-DISKFULL record kept \(name): \(info.duration) s")
            XCTAssertGreaterThan(info.duration, 0)
        } else { XCTFail("the saved part does not open: \(files)") }
    }

    func testRecordingInTheBackgroundOntoAFullDiskSaysSoAndFinishes() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.serve("/heavy.ts", data: try Data(contentsOf: try heavyStream()))
        volume.fill(leaving: 4_000_000)
        let recordings = BackgroundRecordings()
        let prefs = ExportPreferences(defaults: MemoryDefaults())
        prefs.chooseRecordingFolder(volume.mount)
        recordings.preferences = prefs
        let why = await recordings.start(server.base("/heavy.ts"))
        XCTAssertNil(why)
        let end = Date().addingTimeInterval(40)
        while recordings.isActive, Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(recordings.isActive, "the background recording never ended")
        let message = try XCTUnwrap(recordings.message)
        print("X5-DISKFULL background message: \(message)")
        XCTAssertTrue(message.contains("disk is full"), message)
    }
}
