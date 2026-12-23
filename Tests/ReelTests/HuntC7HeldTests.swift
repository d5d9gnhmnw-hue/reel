import XCTest
@testable import Reel

/// Found when lane C7 was checked: a film that stood for its drive and then came to a picture the disc holds, and a broadcast from a server that is too slow.
@MainActor
final class HuntC7HeldTests: XCTestCase {
    private var engine: HybridEngine?
    private var server: C7.Server?
    private var scratch: URL?

    override func tearDown() {
        Demuxer.beforeRead = nil
        engine?.shutdown(); engine = nil
        server?.stop(); server = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
    }

    /// The twelve second disc, each of its three cells holding its last picture for `seconds` (255: until the viewer goes on). `short`: only the first
    /// half second of each cell is there, as in a slide show.
    private func slides(_ seconds: UInt8 = 255, short: Bool = false) throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = root.appendingPathComponent("Fixtures/disc/dvd-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: fixture.path), "the disc fixture is missing (tools/make-disc-fixtures.py)")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("reel-c7-\(UUID().uuidString)")
        scratch = copy
        try FileManager.default.copyItem(at: fixture, to: copy)
        var starts: [Int] = []
        for name in ["VTS_01_0.IFO", "VTS_01_0.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(name)")
            guard var bytes = try? [UInt8](Data(contentsOf: url)) else { continue }
            func long(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            let table = long(0xCC) * 2048, chain = table + long(table + 8 + 4)
            let cell = chain + (Int(bytes[chain + 0xE8]) << 8 | Int(bytes[chain + 0xE9]))
            for i in 0..<Int(bytes[chain + 3]) {
                XCTAssertEqual(bytes[cell + 24 * i + 2], 0)
                bytes[cell + 24 * i + 2] = seconds
                starts.append(long(cell + 24 * i + 8))
            }
            try Data(bytes).write(to: url)
        }
        if short {
            let film = copy.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB")
            var bytes = [UInt8](try Data(contentsOf: film))
            // The first unit of each cell says where the next one begins: nowhere.
            for at in Set(starts).map({ $0 * 2048 }) {
                XCTAssertEqual(Array(bytes[at + 0x400..<at + 0x404]), [0, 0, 1, 0xBF])
                bytes.replaceSubrange(at + 0x541..<at + 0x545, with: [0x3F, 0xFF, 0xFF, 0xFF])
            }
            try Data(bytes).write(to: film)
        }
        return DiscSelection.url(copy, choosing: 1)
    }

    /// The reads of the reading thread; holds the one with the number `silentAt`, and takes a `moment` after every held picture.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock(), gate = K6.Gate(limit: 20)
        private var n = 0, last = Date()
        let silentAt: Int, moment: Double
        init(silentAt: Int = .max, moment: Double = 0) { self.silentAt = silentAt; self.moment = moment }
        var count: Int { lock.withLock { n } }
        func next() {
            let (silent, back) = lock.withLock { n += 1; return (n == silentAt, Date().timeIntervalSince(last) > 3) }
            if silent { gate.pass() }
            if back { Thread.sleep(forTimeInterval: moment) }
            lock.withLock { last = Date() }
        }
        func answer() { gate.open() }
    }

    private func start(_ url: URL, _ reads: Reads) throws -> HybridEngine {
        engine?.shutdown()
        Demuxer.beforeRead = { if Thread.current.name == "reel.reader" { reads.next() } }
        let e = try HybridEngine(url: url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.load(); e.play()
        return e
    }

    /// The drive falls silent for a while shortly before the held picture. The disc has nothing more to give then, so the second of film that a stand asks for
    /// never comes: the film stood for ever, and the picture was never shown.
    func testAStandEndsAtAPictureTheDiscHolds() throws {
        let disc = try slides(), all = Reads()
        var e = try start(disc, all)
        C7.spin(10) { (e.demuxer.disc as? DVDStream)?.menuState.still == true && all.count > 100 }
        C7.spin(0.3)
        XCTAssertGreaterThan(all.count, 150, "four seconds of picture and sound")
        let reads = Reads(silentAt: all.count * 9 / 10)
        e = try start(disc, reads)
        defer { reads.answer() }
        C7.spin(10) { e.isWaitingForSource }
        XCTAssertTrue(e.isWaitingForSource)
        let place = e.currentTime
        XCTAssertLessThan(C7.Meter.ends(e).picture, 3.8, "the last picture is still to come")
        reads.answer()
        C7.spin(4) { !e.isWaitingForSource && C7.Meter.ends(e).picture > 3.8 }
        C7.say(String(format: "held picture: stood at %.2f, now at %.2f, pictures to %.2f, stands %@", place, e.currentTime, C7.Meter.ends(e).picture, e.isWaitingForSource ? "yes" : "no"))
        XCTAssertEqual((e.demuxer.disc as? DVDStream)?.menuState.still, true)
        XCTAssertFalse(e.isWaitingForSource, "stands at \(e.currentTime) for a picture that is held")
        XCTAssertGreaterThan(C7.Meter.ends(e).picture, 3.8, "the held picture was not shown")
        C7.spin(1)
        XCTAssertGreaterThan(e.currentTime, place + 0.5)
        XCTAssertEqual(e.secondsWaitingForPlace, 0, "the window still says that it waits")
    }

    /// A slide show from a drive that takes an eighth of a second to come to the next slide. The clock ran on while the first one was held, so it is past all of the
    /// second one's pictures: the film stood over them, and the slide never came.
    func testEverySlideShowsWhenTheDriveNeedsAMoment() throws {
        let e = try start(try slides(7, short: true), Reads(moment: 0.12))
        var held = 0, was = false
        func look() -> Bool {
            let holds = (e.demuxer.disc as? DVDStream)?.menuState.still == true
            if holds, !was { held += 1 }
            was = holds
            return held == 2
        }
        C7.spin(12, look)
        XCTAssertEqual(held, 2, "the second slide")
        XCTAssertGreaterThan(e.sourceWaits.count, 0, "the drive was not waited for: this test shows nothing")
        XCTAssertGreaterThan(e.currentTime, 3.5, "the clock is not ahead of the disc: this test shows nothing")
        C7.spin(1.5) { !e.isWaitingForSource && C7.Meter.ends(e).picture > 4.1 }
        C7.say(String(format: "slide 2: at %.2f, pictures to %.2f, stands %@, waits %d", e.currentTime, C7.Meter.ends(e).picture, e.isWaitingForSource ? "yes" : "no", e.sourceWaits.count))
        XCTAssertFalse(e.isWaitingForSource, "stands over a slide")
        XCTAssertGreaterThan(C7.Meter.ends(e).picture, 4.1, "the second slide was not shown")
    }

    /// The sound of a broadcast lies seconds behind its picture in the file. The picture queue was full long before that sound came, so the film went on for a third of a
    /// second and stood again, about once a second.
    func testABroadcastFromASlowServerMakesFewStops() throws {
        let s = try C7.Server(try C7.broadcast(late: 2.5), seconds: 60, allowed: 5, contentType: "video/mp2t")
        server = s
        let e = try HybridEngine(url: s.url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.load(); e.play()
        C7.spin(12) { e.clockRate > 0 && e.currentTime > 0.3 }
        let m = C7.Meter(e), began = Date()
        C7.spin(20) { m.look(); s.allowed = 5 + Date().timeIntervalSince(began) * 0.5; return false }
        C7.say("broadcast, server at half the speed: \(m.line), stops at \(m.stoodAt)")
        XCTAssertGreaterThan(e.sourceWaits.count, 1)
        XCTAssertLessThanOrEqual(e.sourceWaits.count, 7)
        for (a, b) in zip(m.stoodAt, m.stoodAt.dropFirst()) { XCTAssertGreaterThan(b - a, 1, "it went on for a moment only: \(m.stoodAt)") }
        XCTAssertLessThan(m.lostSound, 0.1)
        XCTAssertLessThan(m.lostPicture, 0.1)
    }

    /// Sound that lies further on than the reader ever goes: it has no more to ask, so the film goes on with what there is.
    func testAStandEndsWhenTheSoundLiesTooFarAway() throws {
        let drive = C7.Drive()
        drive.attach()
        defer { drive.wake() }
        let e = try HybridEngine(url: try C7.broadcast(late: 4.9), options: EngineOptions())
        engine = e
        e.volume = 0
        e.load(); e.play()
        C7.spin(12) { e.clockRate > 0 && e.currentTime > 2 }
        for round in 1...3 {
            drive.fallSilent()
            C7.spin(12) { e.isWaitingForSource }
            XCTAssertTrue(e.isWaitingForSource)
            let place = e.currentTime
            drive.wake()
            let answered = Date()
            C7.spin(5) { e.currentTime > place + 0.3 }
            C7.say(String(format: "sound 4.9 s behind, round %d: stood at %.2f, went on after %.2f s", round, place, Date().timeIntervalSince(answered)))
            XCTAssertGreaterThan(e.currentTime, place + 0.3, "stands for sound that is not read")
        }
    }
}
