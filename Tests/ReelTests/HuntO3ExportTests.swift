import XCTest
@testable import Reel

/// Lane O3, audit findings 11, 12 and 17: batch deinterlacing, cut times with fractions, and the end of a clip copied without re-encoding.
@MainActor
final class HuntO3ExportTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("o3export") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    // MARK: 11

    private func interlaced(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try FileManager.default.copyItem(at: X5.fixture("interlaced-mpeg2-tff.ts"), to: url)
        return url
    }

    func testABatchFromTheSheetDeinterlacesEveryFile() async throws {
        let sources = [try interlaced("one.ts"), try interlaced("two.ts"), try interlaced("three.ts")]
        let model = ConvertSheetModel(mode: .convert, source: sources[0], defaults: ExportPreferences(defaults: MemoryDefaults()))
        model.preset = .appleHEVC
        await model.probe()
        let template = model.request(destination: scratch.appendingPathComponent("x.mp4"))
        XCTAssertTrue(template.deinterlaceAutomatic)
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let made = ConvertBatchPlanner.requests(template: template, sources: sources, folder: out)
        XCTAssertEqual(made.items.count, 3, "\(made.skipped)")
        for item in made.items {
            let plan = ConvertPlanner.plan(info: try MediaProbe.probe(item.request.source), request: item.request, sourceBytes: nil)
            XCTAssertEqual(plan.videoEncode?.deinterlace, true, "\(item.title) keeps its combing: \(plan.notes)")
        }
    }

    func testTheDetectorKeepsTheAnswerItHasJustFound() throws {
        for n in 0..<70 {
            let url = try interlaced("copy\(n).ts")
            let info = try MediaProbe.probe(url)
            let video = try XCTUnwrap(info.primaryVideo)
            XCTAssertNotNil(InterlaceDetector.detect(video: video, url: url))
            XCTAssertNotNil(InterlaceDetector.cachedVerdict(video: video, url: url), "file \(n + 1): the answer was thrown away as it was stored")
        }
    }

    // MARK: 12

    private func sheet(_ context: ConvertSheetModel.Context) -> ConvertSheetModel {
        ConvertSheetModel(mode: .clip, source: scratch.appendingPathComponent("film.mp4"), context: context, defaults: ExportPreferences(defaults: MemoryDefaults()))
    }

    func testACutFromBookmarksKeepsTheFractionsOfASecond() throws {
        var context = ConvertSheetModel.Context()
        context.clipStart = 83.7; context.clipEnd = 95.4
        let r = sheet(context).request(destination: scratch.appendingPathComponent("out.mp4"))
        XCTAssertEqual(try XCTUnwrap(r.from), 83.7, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(r.to), 95.4, accuracy: 0.001)
    }

    func testALoopWithinOneSecondCanBeExported() throws {
        var context = ConvertSheetModel.Context()
        context.loopStart = 3723.2; context.loopEnd = 3723.9
        let model = sheet(context)
        model.useLoopRange()
        let r = model.request(destination: scratch.appendingPathComponent("out.mp4"))
        XCTAssertEqual(try XCTUnwrap(r.from), 3723.2, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(r.to), 3723.9, accuracy: 0.001)
    }

    func testWholeSecondsStayShortAndTheFileNameKeepsWholeSeconds() {
        XCTAssertEqual(ConvertSheetModel.timeText(83), "1:23")
        var context = ConvertSheetModel.Context()
        context.clipStart = 83.7; context.clipEnd = 95.4
        let model = sheet(context)
        var plan = ConvertPlan(container: .mp4, tracks: [], notes: [], estimatedBytes: 0, duration: 0, blocker: nil, trimStart: nil, trimEnd: nil)
        plan.duration = 1
        XCTAssertEqual(model.suggestedName(for: plan), "film clip 1.23-1.35.mp4")
    }

    // MARK: 17

    private func frames(_ url: URL) throws -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-v", "error", "-nostdin", "-i", url.path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framemd5", "-"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { String($0.split(separator: ",").last!).trimmingCharacters(in: .whitespaces) }
    }

    /// Copies `from`..`to` of the source without re-encoding and holds every picture of the clip against the source's own pictures.
    private func checkClip(_ source: URL, from: Double?, to: Double, keyInterval: Double, label: String) throws {
        let out = scratch.appendingPathComponent("\(label).\(source.pathExtension)")
        var r = ConvertRequest(source: source, destination: out, preset: .keepQuality)
        r.container = source.pathExtension == "mkv" ? .matroska : .mp4
        r.from = from; r.to = to; r.isClip = true
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        let result = try MediaConverter(request: r, info: info, plan: plan).run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds).filter { !$0.passed }
        XCTAssertEqual(failed.map { "\($0.name): \($0.detail)" }, [], label)
        let all = try frames(source), clip = try frames(out)
        // The clip starts at the key picture at or before the chosen time (25 pictures a second).
        let first = Int((((from ?? 0) / keyInterval).rounded(.down) * keyInterval * 25).rounded())
        let wanted = Int((to * 25).rounded(.up))
        let broken = clip.filter { !all.contains($0) }.count
        let position = clip.first.flatMap { all.firstIndex(of: $0) }
        print("O3 clip \(label): \(clip.count) pictures from source picture \(position.map(String.init) ?? "?"), \(broken) of them not as in the source; wanted \(first)..<\(wanted)")
        XCTAssertEqual(broken, 0, "\(label): broken pictures in the clip")
        XCTAssertEqual(position, first, "\(label): first picture")
        // Every wanted picture, in order, and at most the few pictures the last of them are built on.
        XCTAssertEqual(Array(clip.prefix(wanted - first)), Array(all[first..<wanted]), "\(label): pictures are missing or out of order")
        XCTAssertLessThanOrEqual(clip.count - (wanted - first), 4, "\(label): much more than was asked for")
    }

    private func video(_ name: String, codec: [String]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-f", "lavfi", "-i", "sine=d=12", "-pix_fmt", "yuv420p", "-c:a", "aac"] + codec + ["-y", url.path])
        return url
    }

    private let x264 = ["-c:v", "libx264", "-bf", "3", "-x264-params", "b-adapt=0:keyint=50:min-keyint=50:scenecut=0"]

    func testTheEndOfAClipWithBFramesDecodes() throws {
        for ext in ["mp4", "mkv"] {
            let source = try video("b.\(ext)", codec: x264)
            for (n, to) in [3.02, 3.07, 3.11, 5.5].enumerated() { try checkClip(source, from: nil, to: to, keyInterval: 2, label: "b\(ext)\(n)") }
        }
    }

    func testAClipFromAFileWithOpenGroupsDecodesAtBothEnds() throws {
        for ext in ["mp4", "mkv"] {
            let source = try video("open.\(ext)", codec: ["-c:v", "libx264", "-bf", "3", "-x264-params", "b-adapt=0:keyint=50:min-keyint=50:scenecut=0:open-gop=1"])
            try checkClip(source, from: 4.5, to: 7.07, keyInterval: 2, label: "open\(ext)a")
            try checkClip(source, from: nil, to: 4.02, keyInterval: 2, label: "open\(ext)b")
        }
    }

    func testTheEndOfAnHEVCClipDecodes() throws {
        let source = try video("h.mp4", codec: ["-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1", "-x265-params", "bframes=3:b-adapt=0:keyint=50:min-keyint=50:scenecut=0:open-gop=1:log-level=error"])
        for (n, to) in [3.02, 3.11].enumerated() { try checkClip(source, from: 2.5, to: to, keyInterval: 2, label: "hevc\(n)") }
    }
}
