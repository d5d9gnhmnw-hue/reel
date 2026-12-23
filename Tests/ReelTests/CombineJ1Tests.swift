import Foundation
import XCTest
@testable import Reel

/// Checks that only hold with both bug hunts together (X1: network, audio, subtitles, playlists; X2: convert, record, discs, stream, cast).
@MainActor
final class CombineJ1Tests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
    }

    // MARK: Debug flags

    /// Every flag that starts a headless run (a guard or if on the argument list) must be in StateIsolation, or that run reads the owner's REAL settings.
    func testEveryHeadlessFlagIsListedInStateIsolation() throws {
        let optionsOnly: Set<String> = ["--range", "--readback", "--tone-map", "--airplay-watch", "--open-picker", "--extended"]   // --extended only picks the engine inside --spatial-report, which is listed
        let pattern = try NSRegularExpression(pattern: #"(?:guard|if)\s+(?:let\s+\w+\s*=\s*)?args\.(?:firstIndex\(of:|contains\()\s*"(--[a-z0-9-]+)""#)
        let planOnly = try NSRegularExpression(pattern: #"let\s+planOnly\s*=\s*args\.firstIndex\(of:\s*"(--[a-z0-9-]+)""#)
        var found = Set<String>()
        let files = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for regex in [pattern, planOnly] {
                for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    if let r = Range(m.range(at: 1), in: text) { found.insert(String(text[r])) }
                }
            }
        }
        found.subtract(optionsOnly)
        XCTAssertGreaterThan(found.count, 20, "the scan itself must find the flags")
        let missing = found.subtracting(StateIsolation.debugFlags).sorted()
        XCTAssertEqual(missing, [], "these flags would run against the owner's real settings")
        for flag in ["--quit-test", "--network-report", "--stream-test", "--capture-test", "--sync-subtitles", "--disc-info", "--convert", "--export-gif", "--record"] {
            XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag)
            XCTAssertTrue(StateIsolation.isDebugRun([flag]))
        }
    }

    // MARK: Addresses never shown or logged

    private let secretURL = URL(string: "https://owner:SECRETPW@media.example.com/lib/Movie.mkv?X-Plex-Token=SECRETTOK&auth_token=SECRETAUTH&part=1")!

    func testNamesDerivedFromANetworkAddressCarryNoSecret() {
        let shown = [
            NetworkSource.redacted(secretURL),
            NetworkSource.displayName(secretURL),
            ConvertNaming.recordingBase(NetworkSource.displayName(secretURL)),
            ConvertNaming.sanitized(secretURL.deletingPathExtension().lastPathComponent),
            NetworkSource.redactLogLine("[http] Opening '\(secretURL.absoluteString)' for reading"),
            NetworkSource.redactLogLine("Server returned 403 for tcp://owner:SECRETPW@media.example.com:443/x?X-Plex-Token=SECRETTOK"),
        ]
        for text in shown {
            for secret in ["SECRETPW", "SECRETTOK", "SECRETAUTH"] { XCTAssertFalse(text.contains(secret), "\(secret) leaked in: \(text)") }
        }
    }

    /// A conversion of a network source that cannot be reached fails with a plain message, a title and a log that hold no token.
    func testAFailedConversionOfANetworkSourceLeaksNothing() throws {
        let address = URL(string: "http://owner:SECRETPW@127.0.0.1:1/Movie.mkv?X-Plex-Token=SECRETTOK")!
        let queue = ConversionQueue()
        let job = queue.enqueue(ConvertRequest(source: address, destination: scratch.appendingPathComponent("out.mp4"), preset: .keepQuality))
        let deadline = Date().addingTimeInterval(30)
        while !job.state.isFinal, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        guard case .failed(let message) = job.state else { return XCTFail("expected a failure, got \(job.state)") }
        for text in [message, job.title, job.outputURL.lastPathComponent] {
            XCTAssertFalse(text.contains("SECRET"), "leaked in: \(text)")
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        XCTAssertEqual(leftovers, [], "no partial file after a failed open")
    }

    /// The statistics rows of a running stream show the stream's own secret path part cut short, whatever the source was.
    func testStreamStatisticsMaskTheStreamTokenOnly() {
        let full = "http://192.168.1.5:8080/s/ABCDEFGHIJKLMNOP/index.m3u8"
        let masked = StreamWindowState.masked(full)
        XCTAssertFalse(masked.contains("ABCDEFGHIJKLMNOP"))
        XCTAssertTrue(masked.contains("ABCD"))
    }

    // MARK: Playlist saving obeys the same replace rules as the exporters

    func testSavingAPlaylistReplacesAtomicallyAndNeverLeavesAPartialFile() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let a = scratch.appendingPathComponent("a.mkv"), b = scratch.appendingPathComponent("b.mkv")
        for f in [a, b] { FileManager.default.createFile(atPath: f.path, contents: Data("x".utf8)) }
        model.playlist = .explicit([a, b])
        let out = scratch.appendingPathComponent("list.m3u8")
        try Data("old".utf8).write(to: out)
        try model.savePlaylist(as: .m3u8, to: out)
        XCTAssertNotEqual(try String(contentsOf: out, encoding: .utf8), "old")
        // A destination that cannot be written fails, and the list file beside it stays whole with no stray temporary file.
        let before = try Data(contentsOf: out)
        let bad = scratch.appendingPathComponent("no-such-folder/list.m3u8")
        XCTAssertThrowsError(try model.savePlaylist(as: .m3u8, to: bad))
        XCTAssertEqual(try Data(contentsOf: out), before)
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted()
        XCTAssertEqual(names, ["a.mkv", "b.mkv", "list.m3u8"])
    }

    func testSavingAPlaylistNeverOverwritesAFileTheListPlays() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let hls = scratch.appendingPathComponent("stream.m3u8")
        try Data("original".utf8).write(to: hls)
        model.playlist = .explicit([hls])
        XCTAssertThrowsError(try model.savePlaylist(as: .m3u8, to: hls))
        // A spelling of the same file (extra dot segment) is the same file.
        XCTAssertThrowsError(try model.savePlaylist(as: .m3u8, to: scratch.appendingPathComponent("./x/../stream.m3u8")))
        XCTAssertEqual(try String(contentsOf: hls, encoding: .utf8), "original")
    }
}
