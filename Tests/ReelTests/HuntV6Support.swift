import XCTest
@testable import Reel

/// Lane V6: streams a file the way the window does and reads what comes out with the ffmpeg command line.
class HuntV6Case: XCTestCase {
    var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        scratch = try X5.scratch("v6")
    }

    override func tearDownWithError() throws { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    /// A short video made from a lavfi source.
    func make(_ name: String, source: String, _ args: [String], seconds: Double = 2) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", source] + args + ["-t", "\(seconds)", "-y", url.path])
        // A file written a moment ago looks like a recording in progress.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    func stream(_ url: URL, receiver model: String? = nil, look: OutputPictureStage.Look = .init(), forceEncode: Bool = false) async throws -> (URL, StreamPlan) {
        let info = try MediaProbe.probe(url)
        let profile = model.flatMap { CastReceiverProfile.profile(model: $0) }
        let plan = StreamPlan.make(info: info, forceEncode: forceEncode, look: look, h264Only: profile?.assess(info).convertToH264 ?? false, receiver: profile)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(session.productionStats.finished, "the stream did not finish")
        XCTAssertNil(session.productionStats.failure)
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let out = scratch.appendingPathComponent("stream-\(UUID().uuidString.prefix(8)).mp4")
        try data.write(to: out)
        return (out, plan)
    }

    func convert(_ source: URL, _ preset: ConvertPreset, tweak: (inout ConvertRequest) -> Void = { _ in }) throws -> URL {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(8)).mp4"), preset: preset)
        request.container = .mp4
        tweak(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return try MediaConverter(request: request, info: info, plan: plan).run().url
    }

    func output(_ tool: String, _ args: [String], errors: Bool = false) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: tool))
        p.arguments = args
        let pipe = Pipe()
        if errors { p.standardError = pipe; p.standardOutput = FileHandle.nullDevice } else { p.standardOutput = pipe }
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
        return data
    }

    /// ffprobe's "key=value" lines of the first stream of the kind, frames counted.
    func facts(_ url: URL, _ kind: String = "v:0") throws -> [String: String] {
        let text = String(decoding: try output("ffprobe", ["-v", "error", "-count_frames", "-select_streams", kind, "-show_entries",
                                                           "stream=width,height,color_space,color_transfer,color_primaries,channels,nb_read_frames", "-of", "default=nw=1", url.path]), as: UTF8.self)
        var facts: [String: String] = [:]
        for line in text.split(separator: "\n") { let p = line.split(separator: "=", maxSplits: 1); if p.count == 2 { facts[String(p[0])] = String(p[1]) } }
        return facts
    }

    /// The Y, Cb and Cr codes in the middle of the first picture, as the file has them.
    func middle(_ url: URL) throws -> (Double, Double, Double) {
        let f = try facts(url)
        let width = Int(f["width"] ?? "") ?? 0, height = Int(f["height"] ?? "") ?? 0
        let data = [UInt8](try output("ffmpeg", ["-v", "error", "-i", url.path, "-frames:v", "1", "-pix_fmt", "yuv420p", "-f", "rawvideo", "-"]))
        let n = width * height, c = (width / 2) * (height / 2)
        guard data.count == n + 2 * c, n > 0 else { XCTFail("no picture in \(url.lastPathComponent)"); return (0, 0, 0) }
        let at = height / 4 * (width / 2) + width / 4
        return (Double(data[height / 2 * width + width / 2]), Double(data[n + at]), Double(data[n + c + at]))
    }
}
