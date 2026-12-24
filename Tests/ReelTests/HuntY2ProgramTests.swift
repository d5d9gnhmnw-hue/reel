import CFFmpeg
import XCTest
@testable import Reel

/// One program of a broadcast, one quality of a list: what a recording, a conversion and a clip keep.
enum HuntY2Media {
    static let encode = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p"]

    private static func segments(_ dir: URL, _ name: String) -> [String] {
        ["-hls_time", "2", "-hls_list_size", "0", "-hls_playlist_type", "vod", "-hls_segment_filename", dir.appendingPathComponent("\(name)%d.ts").path, "-y", dir.appendingPathComponent("\(name).m3u8").path]
    }

    private static func picture(_ dir: URL, _ name: String, size: String, sound: Int?) throws {
        var args = ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=8"]
        if let sound { args += ["-f", "lavfi", "-i", "sine=f=\(sound):d=8", "-c:a", "aac"] }
        try X5.ffmpeg(args + encode + segments(dir, name))
    }

    private static func master(_ dir: URL, _ lines: [String]) throws {
        try (["#EXTM3U"] + lines).joined(separator: "\n").appending("\n").write(to: dir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
    }

    /// Two qualities with their sound inside, the small one listed first.
    static func twoQualities(in dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try picture(dir, "low", size: "320x180", sound: 300)
        try picture(dir, "high", size: "640x360", sound: 600)
        try master(dir, ["#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=320x180", "low.m3u8", "#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360", "high.m3u8"])
    }

    /// Two qualities and two languages as renditions of their own: one group for both qualities, or a group for each.
    static func renditions(in dir: URL, shared: Bool) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try picture(dir, "low", size: "320x180", sound: nil)
        try picture(dir, "high", size: "640x360", sound: nil)
        var lines: [String] = []
        for group in shared ? ["all"] : ["small", "big"] {
            for (language, pitch) in [("en", 300), ("fr", 600)] {
                let name = "\(group)-\(language)"
                try X5.ffmpeg(["-f", "lavfi", "-i", "sine=f=\(pitch):d=8", "-c:a", "aac"] + segments(dir, name))
                lines.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"\(group)\",NAME=\"\(language)\",LANGUAGE=\"\(language)\",DEFAULT=\(language == "en" ? "YES" : "NO"),URI=\"\(name).m3u8\"")
            }
        }
        lines += ["#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=320x180,AUDIO=\"\(shared ? "all" : "small")\"", "low.m3u8",
                  "#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,AUDIO=\"\(shared ? "all" : "big")\"", "high.m3u8"]
        try master(dir, lines)
    }

    /// A transport stream with two programs (320x180 and 640x360, 12 s each), the second on a clock of its own.
    static func twoPrograms(at url: URL) throws {
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-f", "lavfi", "-i", "sine=f=300:d=12",
                       "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=12", "-f", "lavfi", "-i", "sine=f=600:d=12",
                       "-filter_complex", "[2:v]setpts=PTS+5000/TB[v];[3:a]asetpts=PTS+5000/TB[a]", "-map", "0", "-map", "1", "-map", "[v]", "-map", "[a]"] + encode
                      + ["-c:a", "aac", "-program", "title=One:st=0:st=1", "-program", "title=Two:st=2:st=3", "-copyts", "-max_interleave_delta", "1", "-f", "mpegts", "-y", url.path])
    }
}

final class HuntY2ProgramTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y2programs")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func record(_ source: URL, shown: ShownProgram? = nil) throws -> (summary: LiveRecorder.Summary, info: MediaInfo) {
        let recorder = LiveRecorder(source: source, folder: folder, baseName: "rec")
        recorder.shownProgram = shown
        recorder.start()
        let summary = try XCTUnwrap(recorder.waitUntilFinished(timeout: 120) ?? recorder.stop(timeout: 30), "hang").get()
        return (summary, try MediaProbe.forConverting(summary.url))
    }

    private func served(_ dir: URL) throws -> StubServer {
        let server = try StubServer()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            server.serve("/hls/\(name)", data: try Data(contentsOf: dir.appendingPathComponent(name)))
        }
        return server
    }

    // MARK: Record

    func testARecordingOfAListWithTwoQualitiesKeepsTheBestOnly() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        let server = try served(dir)
        defer { server.stop() }
        let (summary, info) = try record(server.base("/hls/master.m3u8"))
        XCTAssertEqual(info.videoStreams.map(\.width), [640])
        XCTAssertEqual(info.audioStreams.count, 1)
        XCTAssertEqual(info.duration, 8, accuracy: 0.6)
        XCTAssertEqual(summary.discontinuities, 0)
        XCTAssertFalse(server.requests.contains { $0.path == "/hls/low3.ts" }, "the quality left out is not downloaded to its end")
    }

    func testARecordingKeepsTheQualityTheWindowShows() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        let (_, info) = try record(dir.appendingPathComponent("master.m3u8"), shown: ShownProgram(bandwidth: 200_000, width: 320, height: 180))
        XCTAssertEqual(info.videoStreams.map(\.width), [320])
        XCTAssertEqual(info.audioStreams.count, 1)
    }

    func testLanguagesSharedByTheQualitiesStayInARecording() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.renditions(in: dir, shared: true)
        let (_, info) = try record(dir.appendingPathComponent("master.m3u8"))
        XCTAssertEqual(info.videoStreams.map(\.width), [640])
        XCTAssertEqual(info.audioStreams.count, 2)
    }

    func testLanguagesOfTheChosenQualityOnlyStayInARecording() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.renditions(in: dir, shared: false)
        let (_, info) = try record(dir.appendingPathComponent("master.m3u8"))
        XCTAssertEqual(info.videoStreams.map(\.width), [640])
        XCTAssertEqual(info.audioStreams.count, 2, "English and French of the group of this quality")
    }

    func testARecordingOfABroadcastWithTwoProgramsKeepsTheOneWatched() throws {
        let file = scratch.appendingPathComponent("two.ts")
        try HuntY2Media.twoPrograms(at: file)
        let (first, info) = try record(file)
        XCTAssertEqual(info.videoStreams.map(\.width), [320], "the program a player starts in, not the larger picture")
        XCTAssertEqual(info.audioStreams.count, 1)
        XCTAssertEqual(first.discontinuities, 0)
        XCTAssertEqual(info.duration, 12, accuracy: 0.6)
        let number = try XCTUnwrap(try MediaProbe.forConverting(file).programs.last?.number)
        let (second, other) = try record(file, shown: ShownProgram(program: number))
        XCTAssertEqual(other.videoStreams.map(\.width), [640])
        XCTAssertEqual(other.audioStreams.count, 1)
        XCTAssertEqual(second.discontinuities, 0)
        XCTAssertEqual(other.duration, 12, accuracy: 0.6)
    }

    // MARK: Convert and Export Clip

    private func convert(_ source: URL, program: ShownProgram? = nil, from: Double? = nil, to: Double? = nil) throws -> MediaInfo {
        var request = ConvertRequest(source: source, destination: folder.appendingPathComponent("\(UUID().uuidString.prefix(6)).mkv"), preset: .keepQuality)
        request.container = .matroska
        request.program = program
        request.from = from
        request.to = to
        let info = try MediaProbe.forConverting(source)
        let plan = ConvertPlanner.plan(info: info, request: request)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan, interrupt: IOInterruptToken()).run()
        XCTAssertEqual(ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds).filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [])
        return try MediaProbe.forConverting(result.url)
    }

    func testConvertingAListWithTwoQualitiesKeepsOneSound() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        let info = try convert(dir.appendingPathComponent("master.m3u8"))
        XCTAssertEqual(info.videoStreams.map(\.width), [640])
        XCTAssertEqual(info.audioStreams.count, 1)
        let low = try convert(dir.appendingPathComponent("master.m3u8"), program: ShownProgram(bandwidth: 200_000, width: 320, height: 180))
        XCTAssertEqual(low.videoStreams.map(\.width), [320])
        XCTAssertEqual(low.audioStreams.count, 1)
    }

    func testConvertingAndCuttingABroadcastWithTwoProgramsKeepsOneProgram() throws {
        let file = scratch.appendingPathComponent("two.ts")
        try HuntY2Media.twoPrograms(at: file)
        let whole = try convert(file)
        XCTAssertEqual(whole.videoStreams.map(\.width), [320])
        XCTAssertEqual(whole.audioStreams.count, 1)
        XCTAssertEqual(whole.duration, 12, accuracy: 0.6)
        let clip = try convert(file, from: 2, to: 8)
        XCTAssertEqual(clip.audioStreams.count, 1)
        XCTAssertEqual(clip.duration, 6, accuracy: 1.5)
    }

    @MainActor
    func testTheConvertSheetOffersTheTracksOfTheProgramTheWindowShows() async throws {
        let file = scratch.appendingPathComponent("two.ts")
        try HuntY2Media.twoPrograms(at: file)
        let number = try XCTUnwrap(try MediaProbe.forConverting(file).programs.last?.number)
        var context = ConvertSheetModel.Context()
        context.program = ShownProgram(program: number)
        let sheet = ConvertSheetModel(mode: .convert, source: file, context: context, defaults: ExportPreferences(defaults: MemoryDefaults()))
        await sheet.probe()
        XCTAssertEqual(sheet.info?.videoStreams.map(\.index), [2], "the second picture of the file, that of the program shown")
        XCTAssertEqual(sheet.info?.audioStreams.count, 1)
        XCTAssertEqual(sheet.request(destination: folder.appendingPathComponent("x.mkv")).program, context.program)
    }

    // MARK: The rule

    func testNothingIsLeftOutWhenNothingTellsTheProgramsApart() throws {
        func video(_ index: Int) -> StreamInfo { StreamInfo(index: index, kind: .video, codecName: "h264") }
        var info = MediaInfo(url: URL(fileURLWithPath: "/dev/null"), container: "hls", containerLongName: "", duration: 0, bitRate: 0, streams: [video(0), video(1)], chapters: [])
        XCTAssertEqual(info.streamsOfOtherPrograms(nil), [])
        info.variantGroups = [VariantGroup(bandwidth: 5, streamIndexes: [0, 1])]
        XCTAssertEqual(info.streamsOfOtherPrograms(nil), [], "a list of one quality")
        info.variantGroups = [VariantGroup(bandwidth: 5, streamIndexes: [0]), VariantGroup(bandwidth: 9, streamIndexes: [1])]
        XCTAssertEqual(info.streamsOfOtherPrograms(nil), [0])
        XCTAssertEqual(info.streamsOfOtherPrograms(ShownProgram(bandwidth: 7)), [0], "a quality this list does not have: the best")
        XCTAssertEqual(info.streamsOfOtherPrograms(ShownProgram(bandwidth: 5)), [1])
    }
}

/// The window hands its quality to the recorder, and a change while it records does not change that recording.
@MainActor
final class HuntY2WindowRecordTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer!
    private var saved: ExportPreferences!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y2window")
        saved = RecordingRegistry.shared.preferences
        server = try StubServer()
    }
    override func tearDown() {
        if let saved { RecordingRegistry.shared.preferences = saved }
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func wait(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testTheRecordingFollowsTheQualityChosenWhenRecordWasPressed() async throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        // No end mark: a broadcast that goes on.
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            var data = try Data(contentsOf: dir.appendingPathComponent(name))
            if name.hasSuffix(".m3u8") {
                data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "#EXT-X-ENDLIST\n", with: "").replacingOccurrences(of: "#EXT-X-PLAYLIST-TYPE:VOD\n", with: "").utf8)
            }
            server.serve("/live/\(name)", data: data)
        }
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        RecordingRegistry.shared.preferences = preferences
        let player = Preferences(defaults: MemoryDefaults())
        player.resumePlayback = false
        let model = PlayerModel(preferences: player)
        model.volume = 0
        defer { model.shutdown() }
        model.open(server.base("/live/master.m3u8"), autoplay: false)
        await wait(60) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let low = try XCTUnwrap(model.videoVariants.first)
        model.selectVideoVariant(low.index)
        XCTAssertEqual(model.shownProgram?.width, 320)
        let before = server.requests.count
        RecordingRegistry.shared.start(model)
        await wait(60) { RecordingRegistry.shared.isRecording(model) }
        XCTAssertTrue(RecordingRegistry.shared.isRecording(model))
        model.selectVideoVariant(nil)
        await wait(60) { server.requests.dropFirst(before).contains { $0.path.hasSuffix("low3.ts") } }
        RecordingRegistry.shared.stop(model)
        await wait(60) { !RecordingRegistry.shared.isRecording(model) }
        let file = try XCTUnwrap(RecordingRegistry.shared.lastRecording)
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "rec")
        XCTAssertEqual(try MediaProbe.forConverting(file).videoStreams.map(\.width), [320])
    }
}
