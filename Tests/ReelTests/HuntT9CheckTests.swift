import XCTest
@testable import Reel

/// What the check of lane T9 found.
final class HuntT9OvertakenTests: XCTestCase {
    /// The window's look at a file that is being written asks for its size; before the answer is taken in, the writer adds something and the reader reads it.
    /// That was called a cut: a recording ended where it was, its place was forgotten and the next film opened. (On a busy Mac GrowingFileTests met it by itself.)
    func testALookThatTheReaderOvertookIsNoCut() throws {
        let folder = try X5.scratch("t9-overtaken")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("a.bin")
        try Data(repeating: 1, count: 1000).write(to: url)
        let source = try XCTUnwrap(GrowingFileSource(path: url.path, interrupt: IOInterruptToken(), quietSeconds: 2))
        var buffer = [UInt8](repeating: 0, count: 4096)
        XCTAssertEqual(source.read(into: &buffer, capacity: 4096), 1000)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        nonisolated(unsafe) var first = true
        source.lookAt = { [unowned source] fd, st in
            let answer = fstat(fd, st)
            if first {
                first = false
                try? file.write(contentsOf: Data(repeating: 2, count: 500))
                var other = [UInt8](repeating: 0, count: 4096)
                XCTAssertEqual(source.read(into: &other, capacity: 4096), 500)
            }
            return answer
        }
        source.refresh()
        XCTAssertFalse(first)
        XCTAssertEqual(source.ending, .none, "nothing was cut")
        source.refresh()
        XCTAssertEqual(source.size, 1500)
        XCTAssertEqual(truncate(url.path, 700), 0)
        source.refresh()
        XCTAssertEqual(source.ending, .truncated, "a real cut is still one")
    }
}

/// A download that stopped coming, with an A–B loop, and with the sleep timer and a second window.
@MainActor
final class HuntT9StandsTests: XCTestCase {
    private var folder: URL?
    private let targets = SleepTimer.shared.targets

    override func tearDown() async throws {
        SleepTimer.shared.start(nil)
        SleepTimer.shared.targets = targets
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// A film half downloaded, whose writer has written a little more and stopped; playing is four seconds before the edge.
    private func stalled(_ name: String) async throws -> (model: PlayerModel, url: URL, whole: URL, rest: () throws -> Void) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch(name)
        self.folder = folder
        let whole = try Fixtures.make("ma-stall.mkv", P8.film, seconds: 60)
        let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("film.mkv"), next = folder.appendingPathComponent("next.mkv")
        try FileManager.default.copyItem(at: whole, to: next)
        let half = data.count / 2, stop = half + data.count / 20
        try data.prefix(half).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        let writer = Task.detached {
            var at = half
            while at < stop {
                let end = min(stop, at + data.count / 600)
                try? file.write(contentsOf: data[at..<end])
                at = end
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let model = P8.model()
        await P8.open(url, in: model, playlist: Playlist.explicit([url, next]))
        XCTAssertEqual(model.engineKind, .extended)
        await writer.value
        await P8.wait(3) { model.duration < 45 }
        model.seek(to: model.duration - 4)
        await P8.wait(5) { model.currentTime > 25 }
        XCTAssertGreaterThan(model.currentTime, 25)
        return (model, url, next, { try file.write(contentsOf: data[stop...]) })
    }

    /// A loop whose B is set where the film stands goes on wrapping there, as it did.
    func testALoopAtTheEdgeOfAStalledDownloadGoesOn() async throws {
        let (model, url, _, _) = try await stalled("t9-loop")
        defer { model.shutdown() }
        model.setLoopStart()
        let a = try XCTUnwrap(model.abLoop.a)
        await P8.wait(20) { !model.playIsWanted }
        XCTAssertFalse(model.playIsWanted, "it stands")
        model.setLoopEnd()
        XCTAssertEqual(model.abLoop.b ?? 0, model.duration, accuracy: 0.5)
        model.seek(to: a)
        model.play()
        await P8.wait(5) { model.isPlaying && model.currentTime > a + 1 }
        var wraps = 0, last = model.currentTime
        await P8.wait(25) {
            if model.currentTime < last - 1 { wraps += 1 }
            last = model.currentTime
            return wraps == 2 || !model.playIsWanted
        }
        XCTAssertEqual(wraps, 2, "at \(model.currentTime), \(model.hud?.text ?? "no message")")
        XCTAssertEqual(model.url, url)
    }

    /// The timer stops every window there, no volume stays down, and it still acts at the real end once the rest has come.
    func testTheSleepTimerStopsEveryWindowAndWaitsForTheRealEnd() async throws {
        let (model, url, whole, rest) = try await stalled("t9-windows")
        let other = P8.model()
        defer { model.shutdown(); other.shutdown() }
        await P8.open(whole, in: other)
        await P8.wait(5) { other.isPlaying }
        XCTAssertTrue(other.isPlaying)
        SleepTimer.shared.targets = { [weak model, weak other] in [model, other].compactMap { $0 } }
        SleepTimer.shared.start(.endOfVideo, in: model)
        await P8.wait(20) { !model.playIsWanted }
        await P8.wait(3) { !other.isPlaying && other.sleepFade == 1 }
        XCTAssertFalse(other.isPlaying, "the other window plays on")
        XCTAssertEqual(other.sleepFade, 1, "its sound stays down")
        XCTAssertEqual(model.sleepFade, 1)
        XCTAssertTrue(SleepTimer.shared.isEndOfVideo)
        let stood = model.currentTime
        try rest()
        await P8.wait(1) { false }
        model.play()
        await P8.wait(8) { model.currentTime > stood + 1 && model.duration > 59 }
        XCTAssertGreaterThan(model.currentTime, stood + 1)
        XCTAssertEqual(model.sleepFade, 1)
        model.seek(to: 57)
        await P8.wait(15) { !model.playIsWanted || model.url != url }
        XCTAssertEqual(model.url, url, "the next film was opened")
        XCTAssertTrue(model.reachedEnd)
        XCTAssertFalse(SleepTimer.shared.isRunning)
    }
}
