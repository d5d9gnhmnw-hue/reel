import XCTest
@testable import Reel

/// Hunt H3, after the check: a read that fails part way is not the end of the file.
final class HuntH3ReadErrorTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer!

    override func setUpWithError() throws {
        scratch = try X5.scratch("h3read")
        server = try StubServer()
    }
    override func tearDownWithError() throws { server?.stop(); try? FileManager.default.removeItem(at: scratch) }

    /// Every connection is reset half way through.
    private func failingHalfway(_ file: URL) throws -> URL {
        let data = try Data(contentsOf: file)
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.dropAfter = data.count / 2
        behavior.dropConnections = 1000
        server.serve("/broken.ts", data: data, behavior)
        return server.base("/broken.ts")
    }

    func testACaptionExportThatCannotReadOnDoesNotSaveWhatItGot() throws {
        let file = scratch.appendingPathComponent("cc.ts")
        try X5.ffmpeg(["-stream_loop", "40", "-i", X5.fixture("cc-h264.ts").path, "-map", "0:v", "-c", "copy", "-y", file.path])
        let target = scratch.appendingPathComponent("out.srt")
        try Data("old".utf8).write(to: target)
        do {
            let n = try CaptionExport.export(url: try failingHalfway(file), source: .channel(.cc(1)), to: target)
            XCTFail("saved \(n) entries from half a file")
        } catch { print("H3 read error captions: \(error.localizedDescription)") }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    }

    func testAGifThatCannotReadOnIsNotSaved() throws {
        let file = scratch.appendingPathComponent("clip.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=12", "-c:v", "mpeg2video", "-g", "25", "-pix_fmt", "yuv420p", "-f", "mpegts", "-y", file.path])
        var options = GifExporter.Options()
        options.width = 320; options.start = 0; options.end = 12
        let target = scratch.appendingPathComponent("out.gif")
        do {
            let r = try GifExporter(source: try failingHalfway(file), destination: target, options: options).run()
            XCTFail("saved \(r.frames) pictures of 180 from half a file")
        } catch { print("H3 read error gif: \(error.localizedDescription)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
