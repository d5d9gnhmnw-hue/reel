import AppKit
import XCTest
@testable import Reel

/// A canceled conversion that never returns (a video encoder that stopped answering is imitated by a runner that just sits), and what a disc menu is converted as.
@MainActor
final class HuntC5QueueTests: XCTestCase {
    private var scratch: URL!
    private let gate = DispatchSemaphore(value: 0)

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ s: String) { lock.lock(); list.append(s); lock.unlock() }
        var names: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }
    private let ran = Seen()

    override func setUpWithError() throws {
        _ = NSApplication.shared
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("c5queue")
    }

    override func tearDown() {
        for _ in 0..<4 { gate.signal() }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A job whose output name starts with "stuck" sits in the runner until the test lets it go, whatever is canceled.
    private func queue() -> ConversionQueue {
        let q = ConversionQueue()
        q.stuckAfter = 0.5
        let gate = gate, ran = ran
        q.runner = { snapshot, _ in
            let name = snapshot.request.destination.lastPathComponent
            ran.add(name)
            if name.hasPrefix("stuck") { _ = gate.wait(timeout: .now() + 30); throw ConvertError.cancelled }
            return ConvertResult(url: snapshot.request.destination, wallSeconds: 0, mediaSeconds: 0, bytes: 0)
        }
        return q
    }

    private func request(_ name: String, _ preset: ConvertPreset) throws -> ConvertRequest {
        let source = try Fixtures.make("c5-src.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent(name), preset: preset)
        r.container = preset == .keepQuality ? .matroska : .mp4
        return r
    }

    func testAJobThatNeverAnswersIsGivenUpAndTheCopiesGoOn() throws {
        let q = queue()
        let stuck = q.enqueue(try request("stuck.mp4", .appleHEVC))
        spin(20) { ran.names.contains("stuck.mp4") && stuck.plan != nil }
        let copy = q.enqueue(try request("copy.mkv", .keepQuality))
        let other = q.enqueue(try request("other.mp4", .appleHEVC))
        q.cancel(stuck)
        spin(10) { copy.state.isFinal && other.state.isFinal }
        XCTAssertEqual(stuck.state, .failed(ConversionQueue.encoderStuckMessage))
        XCTAssertEqual(copy.state, .finished, "a copy needs no encoder")
        XCTAssertEqual(other.state, .failed(ConversionQueue.encoderStuckMessage), "a second encode must not be started against it")
        XCTAssertFalse(ran.names.contains("other.mp4"))
        XCTAssertNil(q.runningJob)
        gate.signal()
        spin(5) { !q.encoderNotAnswering }
        XCTAssertFalse(q.encoderNotAnswering, "it came back")
        let after = q.enqueue(try request("after.mp4", .appleHEVC))
        spin(10) { after.state.isFinal }
        XCTAssertEqual(after.state, .finished)
    }

    func testQuitBehindAStuckConversionStillSavesTheRecording() throws {
        let q = queue()
        let stuck = q.enqueue(try request("stuck.mp4", .appleHEVC))
        spin(20) { ran.names.contains("stuck.mp4") && stuck.plan != nil }
        let copy = q.enqueue(try request("recording.mkv", .keepQuality))
        var replies: [Bool] = []
        let saved = QuitSaving.shared.reply
        defer { QuitSaving.shared.reply = saved }
        QuitSaving.shared.reply = { replies.append($0) }
        q.cancel(stuck)
        QuitSaving.shared.wait(for: [copy], givenUp: [])
        spin(10) { !replies.isEmpty }
        XCTAssertEqual(replies, [true], "Quit waited for a copy that could never start")
        XCTAssertEqual(copy.state, .finished)
        if QuitSaving.shared.isWaiting { QuitSaving.shared.quitNow() }
    }

    func testADiscMenuIsConvertedAsTheDiscsFilm() throws {
        let disc = scratch.appendingPathComponent("disc.iso")
        let menu = DiscSelection.menuURL(disc, .root)
        XCTAssertEqual(ConvertSheetModel(mode: .convert, source: menu).source.fragment, "title=main")
        let title = DiscSelection.url(disc, choosing: 3)
        XCTAssertEqual(ConvertSheetModel(mode: .convert, source: title).source.fragment, "title=3")
        let q = queue()
        var r = ConvertRequest(source: menu, destination: scratch.appendingPathComponent("disc.mkv"), preset: .keepQuality)
        r.container = .matroska
        XCTAssertEqual(q.enqueue(r).request.source.fragment, "title=main")
    }

    /// Settings > Open a DVD at: Disc Menu. The window shows the menu and its address has no #menu.
    func testADiscThatOpensAtItsMenuBecauseOfTheSettingIsConvertedAsItsFilm() throws {
        DiscGuard.helperExecutable = nil
        DiscSelection.clearAll()
        let key = "discStartsAtMenu"
        let old = UserDefaults.standard.object(forKey: key)
        defer { if let old { UserDefaults.standard.set(old, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set(true, forKey: key)
        let disc = X5.fixture("disc/dvd-menu")
        for url in [disc, DiscSelection.menuURL(disc, .root)] {
            let sheet = ConvertSheetModel(mode: .convert, source: url)
            let stream = try XCTUnwrap(DiscRouter.openStream(for: sheet.source, interrupt: IOInterruptToken()) as? DVDStream)
            XCTAssertNotEqual(stream.titleNumber, 0, "the conversion reads the menu, which never ends (\(url.fragment ?? "no fragment"))")
            stream.close()
        }
        XCTAssertEqual(ConvertSheetPresenter.batchSources([disc]).first?.fragment, "title=main")
        let plain = scratch.appendingPathComponent("film.mp4")
        XCTAssertEqual(ConvertSheetModel.withoutDiscMenu(plain), plain)
    }

    /// The source does not answer while it is being looked at: no encoder has been opened.
    func testASourceThatDoesNotAnswerIsNotBlamedOnTheEncoder() throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/film.mp4") { _, conn in Thread.sleep(forTimeInterval: 8); conn.close() }
        let q = queue()
        q.stuckAfter = 1
        var slow = ConvertRequest(source: server.base("/film.mp4"), destination: scratch.appendingPathComponent("slow.mp4"), preset: .appleHEVC)
        slow.container = .mp4
        let job = q.enqueue(slow)
        let behind = q.enqueue(try request("behind.mp4", .appleHEVC))
        spin(1)
        q.cancel(job)
        spin(6) { job.state.isFinal && behind.state.isFinal }
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertEqual(behind.state, .finished, "another file's conversion was refused")
    }
}
