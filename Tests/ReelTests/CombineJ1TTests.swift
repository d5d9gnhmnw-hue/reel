import Foundation
import XCTest
@testable import Reel

/// Checks that only hold with lane T (convert/record/stream/audio/disc features) folded into X1 + X2.
@MainActor
final class CombineJ1TTests: XCTestCase {
    private var scratch: URL!
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j1t-\(UUID().uuidString)", isDirectory: true)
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

    private func longClip(_ name: String, seconds: Int = 120) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", url.path])
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "could not make the fixture")
        return url
    }

    // MARK: Redaction (X1) x address list and Keychain tokens (T)

    /// Every name X1 hides on screen is also put in the Keychain by the address list, so the entry opens again with its real value.
    func testEverySecretNameTheScreenHidesIsKeptInTheKeychainAndComesBack() {
        for name in ["X-Plex-Token", "auth_token", "api-key", "client_secret", "jwt", "hdnts", "token", "sig"] {
            let store = MemoryTokenStore()
            let history = StreamHistory(defaults: MemoryDefaults(), secrets: store)
            let address = URL(string: "https://cdn.test/live/index.m3u8?\(name)=s3cr3t%2B1&quality=hd")!
            history.note(address)
            let entry = history.entries[0]
            XCTAssertFalse(entry.contains("s3cr3t"), "\(name): the list shows the secret")
            XCTAssertEqual(store.count, 1, "\(name): the secret was not kept in the Keychain")
            XCTAssertEqual(history.resolved(entry), address.absoluteString, "\(name): the entry did not come back whole")
        }
    }

    func testVariantAndStatisticsTextCarriesNoAddress() throws {
        // The quality row is built from sizes and rates only, never from an address.
        let text = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Player/PlayerModel+Variants.swift"), encoding: .utf8)
        XCTAssertFalse(text.contains("absoluteString"), "a variant label must not be built from an address")
        let secretLooking = URL(string: "https://owner:SECRETPW@cdn.test/hls/master.m3u8?X-Plex-Token=SECRETTOK")!
        let line = NetworkSource.redactLogLine("[hls] Opening 'https://owner:SECRETPW@cdn.test/hls/v1/index.m3u8?X-Plex-Token=SECRETTOK' for reading from \(secretLooking.absoluteString)")
        XCTAssertFalse(line.contains("SECRET"), line)
    }

    // MARK: X2 queue rules x T batch, pause

    func testABatchWithClashingDestinationsGetsNumberedNames() throws {
        let queue = ConversionQueue()
        let a = scratch.appendingPathComponent("a.mp4"), b = scratch.appendingPathComponent("b.mp4")
        let out = scratch.appendingPathComponent("same.mp4")
        let batch = queue.enqueueBatch([
            (ConvertRequest(source: a, destination: out, preset: .keepQuality), "a"),
            (ConvertRequest(source: b, destination: out, preset: .keepQuality), "b"),
            (ConvertRequest(source: scratch.appendingPathComponent("c.mp4"), destination: a, preset: .keepQuality), "c"),   // would replace a source still to be read
        ])
        let dests = batch.jobs.map { $0.request.destination.lastPathComponent }
        XCTAssertEqual(Set(dests).count, 3, "\(dests)")
        XCTAssertFalse(dests.contains("a.mp4"), "a source still waiting to be read must not be a destination: \(dests)")
        queue.cancelAll()
    }

    /// Quit while a batch is running, one job paused and the rest waiting: everything ends, nothing is left on disk.
    func testQuitCancelsAPausedRunningJobAndTheRestOfTheBatch() async throws {
        let long = try longClip("long.mp4")
        let queue = ConversionQueue()
        var first = ConvertRequest(source: long, destination: scratch.appendingPathComponent("o1.mp4"), preset: .appleHEVC); first.container = .mp4
        var second = ConvertRequest(source: long, destination: scratch.appendingPathComponent("o2.mp4"), preset: .appleHEVC); second.container = .mp4
        let batch = queue.enqueueBatch([(first, "one"), (second, "two")])
        let running = try XCTUnwrap(batch.jobs.first)
        let end = Date().addingTimeInterval(30)
        while running.progress.seconds < 1, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(running.state, .running)
        queue.pause(running)
        XCTAssertTrue(running.isPaused)
        XCTAssertTrue(queue.cancelAllAndWait(), "a paused job must still end at quit")
        let settle = Date().addingTimeInterval(10)
        while batch.jobs.contains(where: { !$0.state.isFinal }), Date() < settle { try await Task.sleep(for: .milliseconds(20)) }   // the job's last state change is delivered on the main actor
        for job in batch.jobs { XCTAssertEqual(job.state, .cancelled); XCTAssertFalse(job.isPaused) }
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted()
        XCTAssertEqual(names, ["long.mp4"], "partial or output files left: \(names)")
    }

    // MARK: Recording: quit closes Record in Background and the pre-roll listener

    func testQuitClosesBackgroundRecordingsAndLeavesNoFileForAListener() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.serve("/show.ts", data: try Data(contentsOf: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")))
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recordings = BackgroundRecordings()
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        let listening = await recordings.keepLastSeconds(server.base("/show.ts"))
        XCTAssertNil(listening)
        recordings.stopAllForQuit(timeout: 8)
        XCTAssertFalse(recordings.isActive)
        let afterListener = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(afterListener, [], "a listener that never started recording writes nothing: \(afterListener)")
        // A writing one: stopped at quit, the file is closed and opens.
        let writing = await recordings.start(server.base("/show.ts"))
        XCTAssertNil(writing)
        try await Task.sleep(for: .milliseconds(800))
        recordings.stopAllForQuit(timeout: 8)
        XCTAssertFalse(recordings.isActive)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.contains { $0.lastPathComponent.hasPrefix(".") }, "hidden partial file left: \(files)")
        if let file = files.first { XCTAssertNoThrow(try MediaProbe.probe(file)) }
    }

    // MARK: Debug flags of T

    func testTheNewDebugFlagsOfLaneTAreListed() {
        for flag in ["--record", "--convert", "--convert-report", "--export-gif", "--stream-test"] {
            XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag)
        }
    }
}
