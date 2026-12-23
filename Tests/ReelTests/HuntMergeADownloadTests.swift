import CFFmpeg
import XCTest
@testable import Reel

/// The last check of 1.0.8: a film that is still being downloaded, when its download stands still and goes on.
@MainActor
final class HuntMergeADownloadTests: XCTestCase {
    private var folder: URL?

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Writes `data` from `from` to `to`, `perSecond` bytes a second, and stops there.
    private func write(_ data: Data, to url: URL, from: Int, to end: Int, perSecond: Int) throws -> Task<Void, Never> {
        if from == 0 || !FileManager.default.fileExists(atPath: url.path) { try data.prefix(from).write(to: url) }
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        return Task.detached {
            var at = from
            while at < end, !Task.isCancelled {
                let next = min(end, at + max(1, perSecond / 10))
                try? file.write(contentsOf: data[at..<next])
                at = next
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? file.close()
        }
    }

    /// The download stops for longer than the five seconds after which its writer counts as finished, while playing is at its edge. That is not the end of the film:
    /// its place stays, the next file does not open, and Play goes on from there once more has come.
    func testADownloadThatStandsStillIsNotTheEndOfTheFilm() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("ma-stall")
        self.folder = folder
        for (ext, atOnce) in [("mp4", false), ("mp4", true), ("mkv", true)] {
            let whole = try Fixtures.make("ma-stall.\(ext)", P8.film + (ext == "mp4" ? ["-movflags", "+faststart"] : []), seconds: 60)
            let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("film-\(atOnce).\(ext)"), next = folder.appendingPathComponent("next-\(atOnce).\(ext)")
            try FileManager.default.copyItem(at: whole, to: next)
            let half = data.count / 2, stop = half + data.count / 20
            let first = try write(data, to: url, from: half, to: stop, perSecond: data.count / 60)
            let model = P8.model()
            defer { model.shutdown() }
            await P8.open(url, in: model, playlist: Playlist.explicit([url, next]))
            XCTAssertEqual(model.engineKind, .extended, ext)
            await first.value
            await P8.wait(3) { model.duration < 45 }
            model.seek(to: model.duration - 4)
            await P8.wait(5) { model.currentTime > 25 }
            let from = model.currentTime
            XCTAssertGreaterThan(from, 25, ext)
            await P8.wait(20) { !model.playIsWanted || model.url != url }
            XCTAssertEqual(model.url, url, "\(ext): the next film was opened")
            XCTAssertFalse(model.isPlaying, "\(ext): at \(model.currentTime) of \(model.duration)")
            XCTAssertFalse(model.reachedEnd, ext)
            let stood = model.currentTime
            XCTAssertGreaterThan(model.preferences.savedPosition(for: url) ?? 0, from - 1, "\(ext): its place, at \(stood) of \(model.duration)")
            // Play while nothing has come: it stays where it is.
            model.togglePlayPause()
            await P8.wait(8) { !model.playIsWanted && !model.isPlaying }
            XCTAssertEqual(model.currentTime, stood, accuracy: 1.5, "\(ext): Play with nothing new")
            XCTAssertEqual(model.url, url)
            // More comes.
            let second = try write(data, to: url, from: stop, to: data.count, perSecond: atOnce ? data.count * 10 : data.count / 20)
            defer { second.cancel() }
            await P8.wait(1.5) { false }
            let pictures = model.engine?.statistics().framesDelivered ?? 0
            model.togglePlayPause()
            await P8.wait(8) { model.currentTime > stood + 3 }
            XCTAssertGreaterThan(model.currentTime, stood + 3, "\(ext): it goes on")
            XCTAssertLessThan(model.currentTime, stood + 6, "\(ext): from where it stood")
            XCTAssertGreaterThan(model.engine?.statistics().framesDelivered ?? 0, pictures + 30, "\(ext): with pictures")
            await second.value
            await P8.wait(3) { model.duration > 59 }
            model.seek(to: 56)
            // The whole film is there now, so its end is the end: the next one opens.
            await P8.wait(15) { model.url == next }
            XCTAssertEqual(model.url, next, "\(ext): at \(model.currentTime) of \(model.duration)")
            XCTAssertNil(model.preferences.savedPosition(for: url), ext)
        }
    }

    /// Only an MKV that was whole once says where it ends; one that is being recorded does not, whatever length it was meant to have.
    func testAnMKVThatIsRecordedIsNoDownload() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("ma-head")
        self.folder = folder
        let whole = try Fixtures.make("ma-stall.mkv", P8.film, seconds: 60), size = try Data(contentsOf: whole).count
        func end(_ url: URL) throws -> Int64? { try XCTUnwrap(GrowingFileSource(path: url.path, interrupt: IOInterruptToken(), quietSeconds: 1)).statedMatroskaEnd() }
        XCTAssertEqual(try end(whole), Int64(size))
        let live = folder.appendingPathComponent("live.mkv")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        // (Written to a pipe it stays as a recorder leaves it that never came to its end.)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-i", whole.path, "-c", "copy", "-t", "20", "-f", "matroska", "pipe:1"]
        FileManager.default.createFile(atPath: live.path, contents: nil)
        p.standardOutput = try FileHandle(forWritingTo: live); p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertNil(try end(live))
        for junk in [Data(), Data([0x1A, 0x45, 0xDF, 0xA3]), Data([0x1A, 0x45, 0xDF, 0xA3, 0x00, 1, 2, 3, 4, 5]), Data([0x1A, 0x45, 0xDF, 0xA3, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 1, 2]), Data(repeating: 0xFF, count: 300)] {
            try junk.write(to: live)
            XCTAssertNil(try end(live))
        }
    }

    /// A writer that pauses for longer than that and then goes on is one that writes again: what it adds is waited for as before.
    func testAWriterThatGoesOnIsWaitedForAgain() throws {
        let folder = try X5.scratch("ma-writer")
        self.folder = folder
        let url = folder.appendingPathComponent("a.bin")
        try Data(repeating: 1, count: 100).write(to: url)
        let source = try XCTUnwrap(GrowingFileSource(path: url.path, interrupt: IOInterruptToken(), quietSeconds: 0.3))
        var buffer = [UInt8](repeating: 0, count: 64)
        while source.read(into: &buffer, capacity: 64) > 0 {}
        XCTAssertEqual(source.ending, .quiet)
        // Back a little (a jump), then the writer goes on, and the reader comes past its old end.
        _ = source.seek(offset: 40, whence: SEEK_SET)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data(repeating: 2, count: 50))
        XCTAssertEqual(source.read(into: &buffer, capacity: 30), 30)
        XCTAssertEqual(source.ending, .quiet, "nothing new was read yet")
        XCTAssertGreaterThan(source.read(into: &buffer, capacity: 64), 0)
        _ = source.read(into: &buffer, capacity: 64)
        XCTAssertEqual(source.ending, .none, "it writes again")
        // And its next bytes are waited for.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { try? file.write(contentsOf: Data(repeating: 3, count: 10)); try? file.close() }
        XCTAssertEqual(source.read(into: &buffer, capacity: 64), 10)
        XCTAssertEqual(source.read(into: &buffer, capacity: 64), 0, "and it can be over again")
        XCTAssertEqual(source.ending, .quiet)
    }

    /// An MKV that is being downloaded opens at once, not when the rest has arrived (its index lies at the end; the look at the first picture's colors asked for it).
    func testAnMKVOpensWhileItIsDownloaded() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("ma-mkv")
        self.folder = folder
        let whole = try Fixtures.make("ma-stall.mkv", P8.film, seconds: 60)
        let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("film.mkv")
        let growing = try write(data, to: url, from: data.count / 2, to: data.count, perSecond: data.count / 60)
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        model.preferences.savePosition(15, for: url, duration: 60)
        let asked = Date()
        await P8.open(url, in: model)
        XCTAssertEqual(model.status, .ready)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 5)
        await P8.wait(4) { model.currentTime > 16 }
        XCTAssertGreaterThan(model.currentTime, 16)
        model.seek(to: 5)
        await P8.wait(4) { model.currentTime > 6 && model.currentTime < 10 }
        XCTAssertEqual(model.currentTime, 6.5, accuracy: 2, "a jump finds its place")
    }
}
