import AVFoundation
import XCTest
@testable import Reel

/// Lane O3, audit finding 4: a recording of a file is not lost when the video ends and the next one opens, when another file is opened, when the
/// window closes or when Reel quits.
@MainActor
final class HuntO3ClipRecordingTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!
    private var first: URL!
    private var second: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("o3clip")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        first = scratch.appendingPathComponent("episode1.mp4")
        second = scratch.appendingPathComponent("episode2.mp4")
        try make(first, seconds: 12)
        try make(second, seconds: 30)
        ExportPreferences.shared.chooseRecordingFolder(folder)
    }

    override func tearDownWithError() throws {
        ConversionQueue.shared.cancelAllAndWait()
        ConversionQueue.shared.clearFinished()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func make(_ url: URL, seconds: Int) throws {
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Opens `first` at about `start`, presses Record and lets about two seconds play.
    private func recordingModel(start: Double = 4, playFor: Double = 2.5) throws -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        var list = Playlist()
        list.items = [first, second]
        list.isExplicit = true
        model.open(first, playlist: list)
        spin(15) { model.status == .ready && model.isPlaying }
        model.seek(to: start)
        spin(5) { model.currentTime >= start && model.isPlaying }
        RecordingRegistry.shared.start(model)
        spin(5) { RecordingRegistry.shared.isRecording(model) }
        XCTAssertTrue(RecordingRegistry.shared.isRecording(model))
        spin(playFor)
        return model
    }

    private func savedSeconds(_ label: String) throws -> Double {
        spin(30) { !ConversionQueue.shared.hasActive && !self.files.isEmpty }
        XCTAssertEqual(files.count, 1, "\(label): \(files.map(\.lastPathComponent)) \(ConversionQueue.shared.jobs.map(\.state))")
        let file = try XCTUnwrap(files.first, "\(label): nothing was saved")
        return try MediaProbe.probe(file).duration
    }

    func testOpeningAnotherFileSavesWhatWasPlayed() throws {
        let model = try recordingModel()
        defer { model.shutdown() }
        model.open(second)
        XCTAssertEqual(try savedSeconds("open"), 2.5, accuracy: 1.2)
    }

    func testTheVideoEndingAndTheNextOneOpeningSavesUpToTheEnd() throws {
        let model = try recordingModel(start: 8, playFor: 0)
        defer { model.shutdown() }
        spin(20) { model.url == self.second && model.status == .ready && model.currentTime > 1 }
        XCTAssertEqual(model.url, second, "the next episode must have opened")
        XCTAssertEqual(try savedSeconds("end"), 4, accuracy: 1)
    }

    func testClosingTheWindowSavesWhatWasPlayed() throws {
        let model = try recordingModel()
        model.shutdown()
        XCTAssertEqual(try savedSeconds("close"), 2.5, accuracy: 1.2)
    }

    func testQuittingSavesWhatWasPlayedBeforeReelLeaves() throws {
        let model = try recordingModel()
        defer { model.shutdown() }
        RecordingRegistry.shared.stopAllForQuit()
        ConversionQueue.shared.cancelAllAndWait()
        // Nothing may still be on its way: the process exits now.
        XCTAssertEqual(files.count, 1, "\(files.map(\.lastPathComponent))")
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(try MediaProbe.probe(file).duration, 2.5, accuracy: 1.2)
    }

    func testQuittingJustAfterTheWindowClosedStillSavesIt() throws {
        let model = try recordingModel()
        model.shutdown()
        RecordingRegistry.shared.stopAllForQuit()
        ConversionQueue.shared.cancelAllAndWait()
        XCTAssertEqual(files.count, 1, "\(files.map(\.lastPathComponent))")
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(try MediaProbe.probe(file).duration, 2.5, accuracy: 1.2)
    }
}
