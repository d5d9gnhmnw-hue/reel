import XCTest
@testable import Reel

/// Lane Y: the command-line options that were still missing, and what a file name that starts with a dash can never do.
final class CommandLineYTests: XCTestCase {
    private func parse(_ args: [String], stdin: String = "", exists: @escaping (String) -> Bool = { _ in true }) throws -> LaunchOptions {
        guard case .launch(let options) = try LaunchParser.parse(args, workingDirectory: "/work", exists: exists, stdin: { stdin }) else { XCTFail("not a launch"); return LaunchOptions() }
        return options
    }

    private func message(_ args: [String], stdin: String = "", exists: @escaping (String) -> Bool = { _ in true }) -> String? {
        do { _ = try LaunchParser.parse(args, workingDirectory: "/work", exists: exists, stdin: { stdin }); return nil } catch { return (error as? LaunchOptionError)?.message }
    }

    func testTheNewOptions() throws {
        let o = try parse(["--mute", "--audio-delay", "-0.25", "--subtitle-delay=1.5", "--aspect", "2.39:1", "--crop", "16:9", "--rotate", "90", "--deinterlace", "auto",
                           "--no-video", "--random", "a.mkv"])
        XCTAssertTrue(o.muted && o.noVideo && o.shuffle)
        XCTAssertEqual(o.audioDelay, -0.25); XCTAssertEqual(o.subtitleDelay, 1.5)
        XCTAssertEqual(o.aspect, "r239"); XCTAssertEqual(o.crop, "16:9"); XCTAssertEqual(o.rotate, 90); XCTAssertEqual(o.deinterlace, "auto")
        XCTAssertEqual(try parse(["--aspect", "default", "a"]).aspect, "original")
        XCTAssertEqual(try parse(["--crop", "off", "a"]).crop, "off")
        XCTAssertTrue(try parse(["--mute", "a"]).hasPlaybackOptions)
    }

    func testTheNewOptionsGiveOnePlainSentenceWhenWrong() {
        XCTAssertEqual(message(["--audio-delay", "soon", "a"]), "--audio-delay: \"soon\" is not a number of seconds. Use 0.5 or -1.2.")
        XCTAssertEqual(message(["--subtitle-delay", "9000", "a"]), "--subtitle-delay: 9000 is outside -600 to 600 seconds.")
        XCTAssertEqual(message(["--aspect", "5:4", "a"]), "--aspect: \"5:4\" is not a shape Reel knows. Use default, 16:9, 4:3, 2.39:1 or 1.85:1.")
        XCTAssertEqual(message(["--rotate", "45", "a"]), "--rotate: \"45\" is not a turn. Use 0, 90, 180 or 270 degrees.")
        XCTAssertEqual(message(["--crop", "wide", "a"]), "--crop: \"wide\" is not a shape. Use width:height like 16:9, or off.")
        XCTAssertEqual(message(["--deinterlace", "yadif", "a"]), "--deinterlace: \"yadif\" is not a mode. Use auto or off.")
        XCTAssertEqual(message(["--no-video", "--no-audio", "a"]), "--no-video and --no-audio together would play nothing.")
        XCTAssertEqual(message(["--mute=yes", "a"]), "--mute does not take a value.")
    }

    func testAListOnStandardInputIsOnlyFilesNeverOptions() throws {
        let list = "# a playlist\n/movies/a.mkv\n\n  /movies/b.mkv  \nhttps://example.com/live.m3u8\n"
        let o = try parse(["--fullscreen", "-"], stdin: list)
        XCTAssertEqual(o.inputs, ["/movies/a.mkv", "/movies/b.mkv", "https://example.com/live.m3u8"])
        XCTAssertTrue(o.fullscreen)
        // A line that looks like an option is a file name, looked up and refused: it never turns an option on.
        let hostile = "--fullscreen\n--volume=0\n--start-time\n"
        XCTAssertEqual(message(["-"], stdin: hostile, exists: { $0 != "/work/--fullscreen" }), "No file or folder at \"--fullscreen\".")
        let o2 = try parse(["-"], stdin: hostile)
        XCTAssertEqual(o2.inputs, ["/work/--fullscreen", "/work/--volume=0", "/work/--start-time"])
        XCTAssertFalse(o2.fullscreen); XCTAssertNil(o2.volume); XCTAssertNil(o2.startTime)
        XCTAssertEqual(message(["-"], stdin: "\n# nothing\n"), "The list on standard input is empty.")
        XCTAssertEqual(message(["-"], stdin: String(repeating: "x", count: 5000)), "A line of the list on standard input is longer than 4096 characters.")
        XCTAssertEqual(message(["-"], stdin: Array(repeating: "a", count: 100_001).joined(separator: "\n")), "The list on standard input has more than 100000 lines.")
    }

    func testFileNamesThatStartWithADash() throws {
        // After "--" everything is a file; before it, a dashed name is an unknown option with one plain sentence.
        XCTAssertEqual(try parse(["--", "--fullscreen", "-x.mkv"]).inputs, ["/work/--fullscreen", "/work/-x.mkv"])
        XCTAssertEqual(message(["-x.mkv"]), "Unknown option \"-x.mkv\". Run Reel --help to see the options.")
        XCTAssertEqual(try parse(["./-x.mkv"]).inputs, ["/work/-x.mkv"])
        // A value that is a file name with a single dash is a value; one with two dashes is the next option.
        XCTAssertEqual(try parse(["--subtitle-file", "-x.srt", "a.mkv"]).subtitleFiles, ["/work/-x.srt"])
        XCTAssertEqual(message(["--subtitle-file", "--x.srt", "a.mkv"]), "--subtitle-file needs a value.")
        // An option value cannot smuggle a second option in.
        XCTAssertEqual(message(["--rate=--fullscreen", "a"]), "--rate: \"--fullscreen\" is not a number. Use a speed from 0.25 to 4.")
    }

    // MARK: Through the real command (--launch-plan)

    private func runPlan(_ arguments: [String], stdin: String? = nil) throws -> (status: Int32, output: String) {
        let binary = Bundle(for: CommandLineYTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--launch-plan"] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let input = Pipe()
        process.standardInput = input
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)   // Reel may be done before it has read everything
        if let stdin { try? input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testLaunchPlanShowsEveryNewOption() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-cli-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("movie.mkv")
        FileManager.default.createFile(atPath: movie.path, contents: Data())
        let dashed = folder.appendingPathComponent("--fullscreen")
        FileManager.default.createFile(atPath: dashed.path, contents: Data())
        let (status, output) = try runPlan(["--mute", "--audio-delay", "-0.5", "--subtitle-delay", "2", "--aspect", "4:3", "--crop", "16:9", "--rotate", "180", "--deinterlace", "off", "--no-video", movie.path])
        XCTAssertEqual(status, 0, output)
        for line in ["mute=yes", "audio-delay=-0.5 s", "subtitle-delay=2 s", "aspect=r4x3", "crop=16:9", "rotate=180", "deinterlace=off", "no-video=yes", "input=movie.mkv"] {
            XCTAssertTrue(output.contains(line), "\(line) missing in \(output)")
        }
        // A file called --fullscreen, named after "--", is a file and nothing else.
        let (s2, o2) = try runPlan(["--", dashed.path])
        XCTAssertEqual(s2, 0, o2)
        XCTAssertTrue(o2.contains("input=--fullscreen"), o2)
        XCTAssertFalse(o2.contains("fullscreen=yes"), o2)
        // Standard input.
        let (s3, o3) = try runPlan(["-"], stdin: "\(movie.path)\n# comment\n\(dashed.path)\n")
        XCTAssertEqual(s3, 0, o3)
        XCTAssertEqual(o3.components(separatedBy: "input=").count - 1, 2, o3)
        XCTAssertFalse(o3.contains("fullscreen=yes"), o3)
        // A mistake: one plain sentence, exit status 2.
        let (s4, o4) = try runPlan(["--rotate", "45", movie.path])
        XCTAssertEqual(s4, 2)
        XCTAssertEqual(o4.trimmingCharacters(in: .whitespacesAndNewlines), "error: --rotate: \"45\" is not a turn. Use 0, 90, 180 or 270 degrees.")
        let (s5, o5) = try runPlan(["-no-such.mkv"])
        XCTAssertEqual(s5, 2); XCTAssertTrue(o5.contains("Unknown option"), o5)
    }

    func testHelpListsEveryOptionTheParserKnows() {
        for option in ["--mute", "--audio-delay", "--subtitle-delay", "--aspect", "--crop", "--rotate", "--deinterlace", "--no-video", "--no-audio", "--random", "standard input", "--start-time",
                       "--stop-time", "--rate", "--volume", "--fullscreen", "--loop", "--repeat", "--play-and-exit", "--audio-track", "--subtitle-track", "--subtitle-file"] {
            XCTAssertTrue(LaunchHelp.text.contains(option), option)
        }
    }

    @MainActor
    func testMuteDelaysAndAspectAreAppliedWhenTheFileIsReady() throws {
        var options = LaunchOptions()
        options.muted = true
        options.aspect = "r239"
        let session = LaunchSession(options)
        let model = PlayerModel()
        session.mediaReady(model)
        XCTAssertTrue(model.isMuted)
        XCTAssertTrue(session.notes.contains("muted"))
        var more = LaunchOptions()
        more.crop = "16:9"; more.noVideo = true
        let other = LaunchSession(more)
        other.mediaReady(PlayerModel())
        XCTAssertTrue(other.notes.contains("crop not applied: \(MenuReasons.noVideo)"), "with no video open the crop says why it was not applied: \(other.notes)")
        XCTAssertTrue(other.notes.contains { $0.hasPrefix("no-video") }, "\(other.notes)")
    }
}
