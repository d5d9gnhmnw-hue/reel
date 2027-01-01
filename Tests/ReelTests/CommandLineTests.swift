import XCTest
@testable import Reel

final class LaunchParserTests: XCTestCase {
    private func parse(_ args: [String], exists: @escaping (String) -> Bool = { _ in true }) throws -> LaunchOptions {
        guard case .launch(let options) = try LaunchParser.parse(args, workingDirectory: "/work", exists: exists) else { XCTFail("not a launch"); return LaunchOptions() }
        return options
    }
    private func message(_ args: [String], exists: @escaping (String) -> Bool = { _ in true }) -> String? {
        do { _ = try LaunchParser.parse(args, workingDirectory: "/work", exists: exists); return nil } catch { return (error as? LaunchOptionError)?.message }
    }

    func testEveryOption() throws {
        let o = try parse(["--start-time", "1:30", "--stop-time=2:00", "--fullscreen", "--volume", "150", "--rate", "1.5", "--audio-track", "2", "--subtitle-track", "de",
                           "--subtitle-file", "a.srt", "--loop", "--repeat", "--shuffle", "--play-and-exit", "--paused", "--no-resume", "--always-on-top",
                           "--window-size", "800x450", "--new-window", "movie.mkv"])
        XCTAssertEqual(o.startTime, 90); XCTAssertEqual(o.stopTime, 120)
        XCTAssertTrue(o.fullscreen && o.loop && o.repeatAll && o.shuffle && o.playAndExit && o.paused && o.noResume && o.alwaysOnTop && o.newWindow)
        XCTAssertEqual(o.volume, 150); XCTAssertEqual(o.rate, 1.5)
        XCTAssertEqual(o.audioTrack, .number(2)); XCTAssertEqual(o.subtitleTrack, .language("de"))
        XCTAssertEqual(o.subtitleFiles, ["/work/a.srt"]); XCTAssertEqual(o.windowSize, CGSize(width: 800, height: 450))
        XCTAssertEqual(o.inputs, ["/work/movie.mkv"])
    }

    func testSubtitleOffAndAudioOff() throws {
        XCTAssertEqual(try parse(["--subtitle-track", "off", "x.mkv"]).subtitleTrack, .off)
        XCTAssertNotNil(message(["--audio-track", "off", "x.mkv"]))
    }

    func testHelpVersionAndPlainFiles() throws {
        XCTAssertEqual(try LaunchParser.parse(["--help"]), .help)
        XCTAssertEqual(try LaunchParser.parse(["--version"]), .version)
        XCTAssertFalse(try parse(["a.mkv", "b.mkv"]).hasPlaybackOptions)
        XCTAssertTrue(try parse(["--loop", "a.mkv"]).hasPlaybackOptions)
        XCTAssertTrue(LaunchHelp.text.contains("--start-time"))
    }

    func testExactErrors() {
        XCTAssertEqual(message(["--volume", "300", "a"]), "--volume: 300 is outside 0 to 200 percent.")
        XCTAssertEqual(message(["--foo"]), "Unknown option \"--foo\". Run Reel --help to see the options.")
        XCTAssertEqual(message(["x.mkv"], exists: { _ in false }), "No file or folder at \"x.mkv\".")
        XCTAssertEqual(message(["--stop-time", "5", "--start-time", "10", "a"]), "--stop-time: 5 s is not after --start-time 10 s.")
        XCTAssertNotNil(message(["--enqueue", "--new-window", "a"]))
        XCTAssertNotNil(message(["--enqueue"]))
        XCTAssertEqual(message(["--loop=1", "a"]), "--loop does not take a value.")
        XCTAssertEqual(message(["--rate"]), "--rate needs a value.")
        XCTAssertNotNil(message(["--rate", "9", "a"]))
        XCTAssertNotNil(message(["--window-size", "big", "a"]))
        XCTAssertNotNil(message(["--subtitle-file", "a.pdf", "a"]))
        XCTAssertNil(message(["--subtitle-file", "a.txt", "a"]), "some subtitles come as .txt")
    }

    func testDoubleDashAndSystemArguments() throws {
        XCTAssertEqual(try parse(["--", "--odd.mkv"]).inputs, ["/work/--odd.mkv"])
        XCTAssertEqual(LaunchParser.meaningfulArguments(["-psn_0_123", "-NSDocumentRevisionsDebugMode", "YES", "-AppleLanguages", "(de)", "a.mkv"]), ["a.mkv"])
    }

    func testWebAddressesAreKeptAsGiven() throws {
        XCTAssertEqual(try parse(["https://example.com/a.mp4"], exists: { _ in false }).inputs, ["https://example.com/a.mp4"])
    }

    func testTimeFormats() {
        XCTAssertEqual(LaunchParser.parseTime("90"), 90)
        XCTAssertEqual(LaunchParser.parseTime("1:30"), 90)
        XCTAssertEqual(LaunchParser.parseTime("1:02:03"), 3723)
        XCTAssertEqual(LaunchParser.parseTime("12.5"), 12.5)
        XCTAssertNil(LaunchParser.parseTime("abc"))
        XCTAssertNil(LaunchParser.parseTime("-3"))
    }
}

@MainActor
final class LaunchSessionTests: XCTestCase {
    func testResumeRules() {
        var o = LaunchOptions()
        XCTAssertEqual(LaunchSession(o).resumePosition(saved: 40), 40)
        o.noResume = true
        XCTAssertNil(LaunchSession(o).resumePosition(saved: 40))
        o = LaunchOptions(); o.startTime = 10
        XCTAssertNil(LaunchSession(o).resumePosition(saved: 40))
    }

    func testTrackPicks() {
        let tracks = [TrackOption(id: "a", title: "One", language: "en"), TrackOption(id: "b", title: "Two", language: "de")]
        XCTAssertEqual(LaunchSession.trackID(for: .number(2), in: tracks), "b")
        XCTAssertNil(LaunchSession.trackID(for: .number(3), in: tracks))
        XCTAssertEqual(LaunchSession.trackID(for: .language("de"), in: tracks), "b")
        XCTAssertEqual(LaunchSession.trackID(for: .language("deu"), in: tracks), "b")
        XCTAssertNil(LaunchSession.trackID(for: .language("fr"), in: tracks))
        XCTAssertNil(LaunchSession.trackID(for: .off, in: tracks))
    }

    func testWindowSizeKeepsPictureShape() {
        let size = LaunchSession.contentSize(requested: CGSize(width: 800, height: 800), picture: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(size.width, 800); XCTAssertEqual(size.height, 450)
        XCTAssertEqual(LaunchSession.contentSize(requested: CGSize(width: 500, height: 300), picture: .zero), NSSize(width: 500, height: 300))
    }

    func testStopTimeEndsPlaybackAndExits() throws {
        var o = LaunchOptions(); o.stopTime = 5; o.playAndExit = true
        let session = LaunchSession(o)
        var exited = 0
        session.exitHandler = { exited += 1 }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertFalse(session.timeDidChange(4.9, in: model))
        session.playbackDidFinish(in: model)
        XCTAssertEqual(exited, 1)
    }
}

@MainActor
final class LaunchHandoffTests: XCTestCase {
    private func directory() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-handoff-test-\(UUID().uuidString)", isDirectory: true)
        ScratchFiles.removeAtExit(url)
        return url
    }

    func testRequestRoundTripAndPermissions() throws {
        let dir = directory()
        var o = LaunchOptions(); o.loop = true; o.inputs = ["/a/b.mkv"]
        let id = UUID().uuidString
        let file = try LaunchHandoff.writeRequest(o, id: id, in: dir)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int), 0o700)
        XCTAssertEqual(LaunchHandoff.takeRequest(id: id, in: dir), o)
        XCTAssertNil(LaunchHandoff.takeRequest(id: id, in: dir), "a request is read once")
    }

    func testBadRequestsAreRefused() throws {
        let dir = directory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertNil(LaunchHandoff.takeRequest(id: "../../etc/passwd", in: dir))
        let id = UUID().uuidString
        try Data(repeating: 65, count: LaunchHandoff.maximumRequestBytes + 1).write(to: dir.appendingPathComponent(id + ".json"))
        XCTAssertNil(LaunchHandoff.takeRequest(id: id, in: dir))
        let id2 = UUID().uuidString
        try Data("not json".utf8).write(to: dir.appendingPathComponent(id2 + ".json"))
        XCTAssertNil(LaunchHandoff.takeRequest(id: id2, in: dir))
        // A link is not a regular file.
        let target = dir.appendingPathComponent("target.json")
        try JSONEncoder().encode(LaunchOptions()).write(to: target)
        let id3 = UUID().uuidString
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(id3 + ".json"), withDestinationURL: target)
        XCTAssertNil(LaunchHandoff.takeRequest(id: id3, in: dir))
    }

    func testNobodyAnswersMeansNotForwarded() {
        let dir = directory()
        let started = Date()
        XCTAssertFalse(LaunchHandoff.forward(LaunchOptions(), channel: "test-\(UUID().uuidString)", directory: dir, timeout: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count ?? 0, 0, "an unanswered request leaves no file")
    }

    func testCommandLineFilesAreNotOpenedTwice() {
        XCTAssertEqual(CommandLineEntry.withoutCommandLineFiles([URL(fileURLWithPath: "/x/y.mkv")]).count, 1)
    }

    func testInstallCommandOnlyOffersALinkInHome() {
        let text = CommandLineTool.installCommand(script: "/Applications/Reel.app/Contents/Resources/reel")
        XCTAssertTrue(text.contains("~/.local/bin"))
        XCTAssertFalse(text.contains("sudo"))
    }
}
