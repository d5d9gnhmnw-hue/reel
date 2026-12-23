import XCTest
@testable import Reel

/// Recordings of a video with a long name keep their date, so each has a name of its own and Show Last Recording leads to the last one.
@MainActor
final class HuntP3NameTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("p3name") }

    override func tearDown() {
        ConversionQueue.shared.cancelAllAndWait()
        ConversionQueue.shared.clearFinished()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    func testTheDateStaysHoweverLongTheTitleIs() {
        let date = Date(timeIntervalSince1970: 1_798_000_000), later = date.addingTimeInterval(1)
        for length in [1, 40, 88, 89, 97, 98, 110, 119, 120, 121, 300] {
            for title in [String(repeating: "x", count: length), String(repeating: "Ab c/", count: length / 5 + 1)] {
                let base = ConvertNaming.recordingBase(title, date: date)
                XCTAssertNotNil(base.range(of: #" \d{4}-\d\d-\d\d at \d\d\.\d\d\.\d\d$"#, options: .regularExpression), base)
                XCTAssertEqual(ConvertNaming.sanitized(base), base, "\(title.count)")
                XCTAssertEqual(ConvertNaming.sanitized(base + " part 02"), base + " part 02", "\(title.count)")
                XCTAssertNotEqual(ConvertNaming.sanitized(base), ConvertNaming.sanitized(ConvertNaming.recordingBase(title, date: later)))
            }
        }
        XCTAssertTrue(ConvertNaming.recordingBase(String(repeating: "x", count: 88), date: date).hasPrefix(String(repeating: "x", count: 88) + " "))
    }

    /// The film twice, then one of its recordings.
    func testEveryRecordingOfAFilmWithALongNameIsTheLastOneAndCanBeRecordedItself() async throws {
        let registry = RecordingRegistry.shared
        let saved = registry.preferences
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        let target = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        preferences.chooseRecordingFolder(target)
        registry.preferences = preferences
        defer { registry.preferences = saved }
        let film = scratch.appendingPathComponent(String(repeating: "Long.Film.", count: 12) + "ab.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-y", film.path])
        var recorded: [URL] = []
        for round in 1...3 {
            let own = Preferences(defaults: MemoryDefaults())
            own.resumePlayback = false
            let model = PlayerModel(preferences: own)
            defer { model.shutdown() }
            model.volume = 0
            model.open(round == 3 ? try XCTUnwrap(recorded.first) : film)
            await wait(15) { model.status == .ready && model.isPlaying }
            registry.start(model)
            await wait(5) { registry.isRecording(model) }
            XCTAssertTrue(registry.isRecording(model), "round \(round)")
            await wait(1.5)
            model.shutdown()   // ends the recording like Stop, without the Conversions window
            let job = try XCTUnwrap(ConversionQueue.shared.jobs.max { $0.created < $1.created }, "round \(round)")
            await wait(20) { job.state.isFinal }
            XCTAssertEqual(job.state, .finished, "round \(round)")
            XCTAssertEqual(registry.lastRecording, job.outputURL, "round \(round): Show Last Recording leads to another file")
            XCTAssertFalse(recorded.contains(job.outputURL), "round \(round)")
            recorded.append(job.outputURL)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).filter { !$0.hasPrefix(".") }.count, 3)
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
