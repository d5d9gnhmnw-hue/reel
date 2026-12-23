import XCTest
@testable import Reel

/// Convert: the sound language choice, several files with one set of choices through the queue, pause and resume per job, a failed job that does not
/// stop the others, and the summary at the end.
@MainActor
final class ConvertBatchTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        p.standardError = Pipe(); p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
    }

    /// A short movie with English and German sound tracks (a different tone each).
    private func twoLanguages(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? scratch).appendingPathComponent(name)
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
                    "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac",
                    "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu", "-t", "2", url.path])
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "could not make the fixture")
        return url
    }

    // MARK: Sound language

    func testASoundLanguageKeepsOnlyThatTrackAndTheNoteSaysSo() throws {
        let source = try twoLanguages("two.mkv")
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("de.mkv"), preset: .keepQuality)
        request.container = .matroska
        request.audioLanguage = "de"
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        XCTAssertTrue(plan.notes.contains("Only the German sound is kept."), "\(plan.notes)")
        _ = try MediaConverter(request: request, info: info, plan: plan).run()
        let out = try MediaProbe.probe(request.destination)
        XCTAssertEqual(out.audioStreams.count, 1)
        XCTAssertEqual(LanguageCodes.normalize(out.audioStreams.first?.language), "de")
        // Spelled the other way, and a language the file lacks (the default track stays, and it says so).
        request.audioLanguage = "ger"
        XCTAssertEqual(ConvertPlanner.chosenAudio(info: info, request: request).count, 1)
        request.audioLanguage = "ja"
        let fallback = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertTrue(fallback.notes.contains { $0.contains("no Japanese sound") }, "\(fallback.notes)")
        XCTAssertEqual(ConvertPlanner.chosenAudio(info: info, request: request).count, 1)
        // Tracks chosen by number win over a language.
        request.audioStreams = [info.audioStreams[0].index, info.audioStreams[1].index]
        XCTAssertEqual(ConvertPlanner.chosenAudio(info: info, request: request).count, 2)
    }

    func testTheSheetModelOffersTheFilesLanguagesAndTicksTheMatchingTracks() async throws {
        let source = try twoLanguages("sheet.mkv")
        let model = ConvertSheetModel(mode: .convert, source: source, defaults: ExportPreferences(defaults: MemoryDefaults()))
        await model.probe()
        XCTAssertEqual(model.languageChoices.map(\.code), ["en", "de"])
        XCTAssertEqual(model.languageChoices.map(\.name), ["English", "German"])
        model.selectAudioLanguage("de")
        let german = try XCTUnwrap(model.info?.audioStreams.first { LanguageCodes.normalize($0.language) == "de" }).index
        XCTAssertEqual(model.audioSelection, [german])
        XCTAssertEqual(model.request(destination: scratch.appendingPathComponent("x.mp4")).audioLanguage, "de")
        model.selectAudioLanguage(nil)
        XCTAssertNil(model.request(destination: scratch.appendingPathComponent("x.mp4")).audioLanguage)
    }

    // MARK: Batch planning

    func testABatchGetsOneRequestPerFileWithOwnNamesAndSkipsWhatCannotBeDone() throws {
        let a = try twoLanguages("holiday.mkv")
        let sub = scratch.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let b = try twoLanguages("holiday.mkv", in: sub)          // the same name in another folder
        let audioOnly = fixture("tone.flac")
        var template = ConvertRequest(source: a, destination: scratch.appendingPathComponent("x"), preset: .appleH264)
        template.audioStreams = [99]; template.from = 1; template.to = 2; template.burnSubtitle = 4      // one file's own choices must not carry over
        template.audioLanguage = "de"
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let planned = ConvertBatchPlanner.requests(template: template, sources: [a, b, audioOnly], folder: out)
        XCTAssertEqual(planned.items.count, 2)
        XCTAssertEqual(planned.skipped.count, 1)
        XCTAssertEqual(planned.skipped.first?.name, "tone")
        XCTAssertEqual(Set(planned.items.map(\.request.destination)).count, 2, "two files named holiday do not overwrite each other")
        for item in planned.items {
            XCTAssertNil(item.request.audioStreams)
            XCTAssertNil(item.request.from); XCTAssertNil(item.request.to); XCTAssertNil(item.request.burnSubtitle)
            XCTAssertEqual(item.request.audioLanguage, "de")
            XCTAssertEqual(item.request.preset, .appleH264)
            XCTAssertEqual(item.request.destination.deletingLastPathComponent().standardizedFileURL, out.standardizedFileURL)
        }
    }

    // MARK: Queue: batch, failure, pause

    func testABatchRunsAFailedFileDoesNotStopTheRestAndTheSummaryTellsAll() async throws {
        let a = try twoLanguages("one.mkv"), b = try twoLanguages("two.mkv"), c = try twoLanguages("three.mkv")
        let queue = ConversionQueue()
        queue.runner = { snapshot, converter in
            if snapshot.request.source.lastPathComponent == "two.mkv" { throw ConvertError.failed("the disk was full") }
            return try converter.run()
        }
        var template = ConvertRequest(source: a, destination: scratch.appendingPathComponent("x"), preset: .keepQuality)
        template.container = .matroska
        let out = scratch.appendingPathComponent("batch-out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let planned = ConvertBatchPlanner.requests(template: template, sources: [a, b, c], folder: out)
        let batch = queue.enqueueBatch(planned.items, skipped: planned.skipped)
        let end = Date().addingTimeInterval(60)
        while !batch.isFinished, Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(batch.isFinished)
        XCTAssertEqual(batch.finishedCount, 2, "the file behind the failed one was still converted")
        XCTAssertEqual(batch.failures.map(\.name), ["two"])
        XCTAssertEqual(batch.summaryText, "2 of 3 converted · 1 failed (two: the disk was full)")
        XCTAssertEqual(queue.lastBatch?.id, batch.id)
        XCTAssertEqual(batch.progressFraction, 1, accuracy: 0.0001)
        queue.clearFinished()
        XCTAssertNil(queue.lastBatch)
    }

    func testAHeldWaitingJobLetsTheOnesBehindItGoFirstAndRunsAfterResume() async throws {
        let queue = ConversionQueue()
        let block = DispatchSemaphore(value: 0)
        final class Order: @unchecked Sendable { var names: [String] = []; let lock = NSLock() }
        let log = Order()
        queue.runner = { snapshot, _ in
            log.lock.withLock { log.names.append(snapshot.request.destination.lastPathComponent) }
            if snapshot.request.destination.lastPathComponent == "first.mkv" { _ = block.wait(timeout: .now() + 5) }
            throw ConvertError.failed("stub")
        }
        let source = fixture("pattern-h264-aac.mp4")
        func request(_ name: String) -> ConvertRequest { ConvertRequest(source: source, destination: scratch.appendingPathComponent(name), preset: .keepQuality) }
        let first = queue.enqueue(request("first.mkv"))
        let held = queue.enqueue(request("held.mkv"))
        let third = queue.enqueue(request("third.mkv"))
        queue.pause(held)
        XCTAssertTrue(held.isPaused)
        block.signal()
        let end = Date().addingTimeInterval(20)
        while third.state.isActive || first.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(held.state, .waiting, "held back while the one behind it ran")
        XCTAssertEqual(log.lock.withLock { log.names }, ["first.mkv", "third.mkv"])
        queue.resume(held)
        XCTAssertFalse(held.isPaused)
        while held.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(log.lock.withLock { log.names }, ["first.mkv", "third.mkv", "held.mkv"])
    }

    func testARunningConversionStopsWhereItIsWhenPausedAndGoesOnAfterResume() async throws {
        let source = try twoLanguages("pause.mkv")
        let queue = ConversionQueue()
        var seconds: Double { queue.runningJob?.progress.seconds ?? -1 }
        queue.runner = { snapshot, converter in
            converter.stageHook = { stage in if stage == .firstPacket { converter.pauseGate?.pause() } }
            return try converter.run()
        }
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("paused.mkv"), preset: .keepQuality)
        request.container = .matroska
        let job = queue.enqueue(request)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(job.state, .running, "waiting at the gate, not finished")
        XCTAssertTrue(job.pauseGate.isPaused)
        let held = seconds
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(seconds, held, accuracy: 0.0001, "no progress while paused")
        queue.resume(job)   // job.isPaused was never set by the queue here (the hook paused the gate itself), so resume the gate directly too
        job.pauseGate.resume()
        let end = Date().addingTimeInterval(30)
        while job.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(job.state, .finished)
        XCTAssertTrue(job.pauseGate.pausedSeconds >= 1.0, "the speed left the paused time out: \(job.pauseGate.pausedSeconds)")
    }

    func testCancellingAPausedRunningJobEndsIt() async throws {
        let source = try twoLanguages("pause-cancel.mkv")
        let queue = ConversionQueue()
        queue.runner = { _, converter in
            converter.stageHook = { stage in if stage == .firstPacket { converter.pauseGate?.pause() } }
            return try converter.run()
        }
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("pc.mkv"), preset: .keepQuality)
        request.container = .matroska
        let job = queue.enqueue(request)
        try await Task.sleep(for: .milliseconds(600))
        queue.cancel(job)
        let end = Date().addingTimeInterval(10)
        while job.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(job.state, .cancelled, "a paused job still listens to Cancel")
    }

    func testThePauseGateBlocksUntilResumeOrCancel() {
        let gate = PauseGate()
        gate.waitWhilePaused { false }          // not paused: returns at once
        gate.pause()
        XCTAssertTrue(gate.isPaused)
        let done = expectation(description: "released")
        DispatchQueue.global().async { gate.waitWhilePaused { false }; done.fulfill() }
        usleep(300_000)
        gate.resume()
        wait(for: [done], timeout: 3)
        XCTAssertGreaterThan(gate.pausedSeconds, 0.25)
        gate.pause()
        let flag = ManagedAtomicCounter()
        let cancelled = expectation(description: "cancelled")
        DispatchQueue.global().async { gate.waitWhilePaused { flag.value > 0 }; cancelled.fulfill() }
        usleep(300_000)
        flag.add(1)
        wait(for: [cancelled], timeout: 3)
    }
}
