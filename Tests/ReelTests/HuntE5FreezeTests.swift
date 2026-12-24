import CDisc
import CFFmpeg
import XCTest
@testable import Reel

/// Waits that froze the window or went on with memory that was gone: a connection, a share or a disc that does not answer is stood in for by a hook.
@MainActor
final class HuntE5FreezeTests: XCTestCase {
    private var server: StubServer?
    private var scratch: URL!

    /// Holds threads that come through until it is opened.
    final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var isOpen = false
        private var _held = 0
        var held: Int { condition.withLock { _held } }
        func pass() { condition.lock(); _held += 1; while !isOpen { condition.wait() }; _held -= 1; condition.unlock() }
        func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
    }
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _n = 0
        var count: Int { lock.withLock { _n } }
        var isSet: Bool { count > 0 }
        func set() { lock.withLock { _n += 1 } }
    }

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-e5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDown() {
        TimeShiftBuffer.beforeRead = nil
        Demuxer.beforeRead = nil
        server?.stop(); server = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: A live stream

    /// The pump of the rewind buffer sits in a read nothing ends (a name lookup that gets no answer) when the window closes: the window does not wait for it,
    /// and the connection it reads stays until it is back.
    func testClosingALiveStreamWhosePumpIsStuck() throws {
        let data = try Data(contentsOf: try Fixtures.make("e5-live.ts", E1Joined.h264, seconds: 20))
        let server = try StubServer()
        self.server = server
        let gone = Flag()
        server.route("/live.ts") { _, connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
            while true {
                for at in stride(from: 0, to: data.count, by: 9400) {
                    guard connection.send(data[at..<min(data.count, at + 9400)]) else { connection.close(); gone.set(); return }
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
        }
        let gate = Gate()
        var demuxer: Demuxer? = try Demuxer(url: server.base("/live.ts"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        XCTAssertNotNil(demuxer?.shift)
        TimeShiftBuffer.beforeRead = { gate.pass() }
        spin(10) { gate.held == 1 }
        XCTAssertEqual(gate.held, 1)
        let began = Date()
        demuxer?.shift?.stop()        // what closing the player does first
        demuxer = nil
        XCTAssertLessThan(Date().timeIntervalSince(began), 2.5, "the window waited")
        spin(1) { gone.isSet }
        XCTAssertFalse(gone.isSet, "the connection was closed under the thread that reads it")
        guard !gone.isSet else { return }     // going on would be the crash itself
        gate.open()
        spin(5) { gone.isSet }
        XCTAssertTrue(gone.isSet, "and it is closed once that thread is back")
    }

    // MARK: A file on a drive that does not answer

    /// Closing a window does not wait ten seconds for a read that hangs, and what the read needs lives until it is back.
    func testClosingAWindowWhoseDriveDoesNotAnswer() throws {
        let url = try Fixtures.make("e5-minute.mkv", E1Joined.h264, seconds: 60)
        var engine: HybridEngine? = try HybridEngine(url: url, options: EngineOptions())
        engine?.load()
        spin(5) { (engine?.diagnostics.videoFrames ?? 0) > 0 }
        engine?.play()
        let gate = Gate()
        // Only the thread that reads the film. The search for captions reads it too, on a demuxer of its own; on a busy Mac it was still at it, stood at the
        // gate instead of the reader, and the reader then ended with the window and let the file go, as it should.
        Demuxer.beforeRead = { if Thread.current.name == "reel.reader" { gate.pass() } }
        spin(10) { gate.held > 0 }
        XCTAssertGreaterThan(gate.held, 0)
        weak let demuxer = engine?.demuxer
        let began = Date()
        engine?.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(began), 2.5, "the window waited")
        engine = nil
        spin(1)
        XCTAssertNotNil(demuxer, "the stuck thread still has its file")
        Demuxer.beforeRead = nil
        gate.open()
        spin(5) { demuxer == nil }
        XCTAssertNil(demuxer, "and lets it go when it is back")
    }

    // MARK: A file that is still being written

    private func follower(_ bytes: Int = 200_000) throws -> (url: URL, follower: GrowthFollower) {
        let url = scratch.appendingPathComponent("growing-\(UUID().uuidString.prefix(6)).ts")
        try Data(repeating: 7, count: bytes).write(to: url)
        let follower = try XCTUnwrap(GrowthFollower(url: url, interrupt: IOInterruptToken()))
        follower.openFinished()
        follower.note(end: 10, start: 0, bytePosition: Int64(bytes))
        return (url, follower)
    }

    /// The clock asks for the length many times a second. It gets what is known; the look at the file is made on the side.
    func testTheLengthOfAGrowingFileIsNotLookedUpOnTheMainThread() throws {
        let (url, follower) = try follower()
        defer { follower.releaseAVIO() }
        let onMain = Flag(), aside = Flag()
        follower.source.lookAt = { fd, st in
            if Thread.isMainThread { onMain.set() } else { aside.set(); Thread.sleep(forTimeInterval: 0.4) }
            return fstat(fd, st)
        }
        var worst = 0.0
        func ask() -> LiveTimeline? {
            let began = Date()
            defer { worst = max(worst, Date().timeIntervalSince(began)) }
            return follower.timeline
        }
        XCTAssertNil(ask(), "it has not grown yet")
        try E5.append(Data(repeating: 7, count: 200_000), to: url)
        spin(3) { (ask()?.end ?? 0) > 19 }
        XCTAssertEqual(ask()?.end ?? 0, 20, accuracy: 0.5, "the length follows the file")
        XCTAssertEqual(onMain.count, 0)
        XCTAssertGreaterThan(aside.count, 0)
        XCTAssertLessThan(worst, 0.2, "the window waited for the share")
        XCTAssertLessThan(aside.count, 12, "looks do not pile up")
    }

    /// A jump past what is written so far (an index at the end of a download) is not a file that was cut shorter: it is followed on.
    func testAJumpPastTheEndDoesNotEndTheFile() throws {
        let (url, follower) = try follower(1000)
        defer { follower.releaseAVIO() }
        let source = follower.source
        source.quiet = 1
        var bytes = [UInt8](repeating: 0, count: 4096)
        func read() -> Int { bytes.withUnsafeMutableBufferPointer { source.read(into: $0.baseAddress!, capacity: $0.count) } }
        source.looksAhead = true
        XCTAssertEqual(source.seek(offset: 50_000, whence: SEEK_SET), 50_000)
        let began = Date()
        XCTAssertEqual(read(), 0)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "a jump does not wait for the writer")
        source.looksAhead = false
        XCTAssertEqual(source.ending, .none)
        XCTAssertEqual(source.seek(offset: 0, whence: SEEK_SET), 0)
        XCTAssertEqual(read(), 1000)
        // Reading on, a place a little past the end is waited for (a fragment whose sound stands behind its picture).
        XCTAssertEqual(source.seek(offset: 3000, whence: SEEK_SET), 3000)
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.3); try? E5.append(Data(repeating: 9, count: 3000), to: url) }
        XCTAssertEqual(read(), 1000)
        // Really cut shorter: that still ends it.
        XCTAssertEqual(truncate(url.path, 500), 0)
        XCTAssertEqual(read(), 0)
        XCTAssertEqual(source.ending, .truncated)
    }

    /// The whole of it: a Matroska film while it is copied. A jump asks for the index at its end, which is not there yet; the film plays on to its end.
    func testAFilmPlaysOnWhileItIsCopiedAfterAJump() throws {
        let saved = GrowthFollower.quietSeconds
        GrowthFollower.quietSeconds = 1.5
        defer { GrowthFollower.quietSeconds = saved }
        let film = try Data(contentsOf: try Fixtures.make("e5-copied.mkv", E1Joined.h264, seconds: 20))
        let url = scratch.appendingPathComponent("copied.mkv")
        let there = film.count / 2
        try film.prefix(there).write(to: url)
        let writer = Thread {
            let step = (film.count - there) / 60 + 1
            for at in stride(from: there, to: film.count, by: step) {
                Thread.sleep(forTimeInterval: 0.05)
                try? E5.append(film[at..<min(film.count, at + step)], to: url)
            }
        }
        writer.start()
        let demuxer = try Demuxer(url: url, follow: true)
        let growth = try XCTUnwrap(demuxer.growth)
        try demuxer.seek(to: 3)
        XCTAssertEqual(growth.source.ending, .none)
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var last = 0.0
        let done = expectation(description: "read")
        nonisolated(unsafe) let d = demuxer
        Thread.detachNewThread {
            while case .packet(let p) = d.readPacket() { if p.streamIndex == video, let t = FFmpeg.seconds(p.pts, d.timeBase(video)) { last = max(last, t) } }
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertGreaterThan(last, 19.5)
    }

    // MARK: A disc

    /// The generated disc with two angles written into its table of titles.
    private func twoAngles() throws -> URL {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/disc/dvd-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "the disc fixture is missing")
        let copy = scratch.appendingPathComponent("two-angles")
        try FileManager.default.copyItem(at: source, to: copy)
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(name)")
            guard var bytes = try? [UInt8](Data(contentsOf: url)) else { continue }
            let table = (Int(bytes[0xC4]) << 24 | Int(bytes[0xC5]) << 16 | Int(bytes[0xC6]) << 8 | Int(bytes[0xC7])) * 2048
            XCTAssertEqual(bytes[table + 9], 1, "one angle so far")
            bytes[table + 9] = 2
            try Data(bytes).write(to: url)
        }
        return copy
    }

    /// The menu bar asks for the angles whenever it is built. It must not wait for a read of a scratched disc.
    func testTheAnglesOfADiscAreKnownWithoutAskingTheDisc() throws {
        DiscGuard.helperExecutable = nil
        let stream = try DVDStream(source: try XCTUnwrap(DiscDetector.detect(try twoAngles())), mode: .title(1))
        defer { stream.close() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { buffer.deallocate() }
        func read() { for _ in 0..<4 { _ = stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()) } }
        read()
        XCTAssertEqual(stream.angles().total, 2)
        XCTAssertEqual(stream.angles().current, 1)
        XCTAssertTrue(stream.setAngle(2))
        XCTAssertEqual(stream.angles().current, 2)
        XCTAssertTrue(stream.seek(toSeconds: 1))
        read()
        XCTAssertEqual(stream.angles().current, 2)
        let gate = Gate()
        nonisolated(unsafe) let disc = stream
        Thread.detachNewThread { disc.holdingDisc { gate.pass() } }
        spin(5) { gate.held == 1 }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { gate.open() }
        let began = Date()
        XCTAssertEqual(stream.angles().total, 2)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.2, "the menu bar waited for the disc")
        spin(3) { gate.held == 0 }
    }

    // MARK: Numbers the window reads

    /// The timeline of a live stream is asked for on every tick of the clock, also while a slow disk takes the rewind buffer's packets.
    func testTheTimelineOfALiveStreamDoesNotWaitForTheDisk() throws {
        let gate = Gate()
        defer { gate.open() }
        var disk = ShiftDiskIO.real
        disk.create = { _ in 1_000_000 }
        disk.write = { _, _, _ in gate.pass(); return true }
        disk.close = { _ in }
        let store = TimeShiftStore(folder: scratch.appendingPathComponent("no-such-folder"), maxSeconds: 60, maxBytes: 1 << 30, hotSeconds: 1.5, io: disk)
        let add: @Sendable (Int) -> Void = { n in
            store.append(ShiftRecord(streamIndex: 0, pts: Int64(n), dts: Int64(n), duration: 1, flags: 1, payload: Data(repeating: 1, count: 100), time: Double(n), isAnchor: true))
        }
        add(0); add(1)
        XCTAssertEqual(store.readout().endTime, 1)
        XCTAssertEqual(store.readout().bytesHeld, 200)
        Thread.detachNewThread { add(2); add(3) }
        let deadline = Date().addingTimeInterval(3)
        while gate.held == 0, Date() < deadline { usleep(5_000) }
        XCTAssertEqual(gate.held, 1, "the disk is busy")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { gate.open() }
        let began = Date()
        let r = store.readout()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.2)
        XCTAssertGreaterThanOrEqual(r.endTime, 1)
        while store.readout().endTime < 3, Date() < deadline { usleep(5_000) }
        XCTAssertEqual(store.readout().endTime, 3)
        XCTAssertEqual(store.readout().bytesHeld, 400)
        store.close()
        XCTAssertEqual(store.readout().bytesHeld, 0)
    }

    /// The statistics panel shows how much of a Video CD was read, also while the drive is busy with a scratched part.
    func testTheNumbersOfAVideoCDDoNotWaitForTheDrive() throws {
        let file = scratch.appendingPathComponent("AVSEQ01.DAT")
        try VideoCDTests.sectors(Data(repeating: 7, count: 2324 * 40)).write(to: file)
        let source = try XCTUnwrap(VCDSectorSource(url: file, interrupt: IOInterruptToken()))
        let gate = Gate()
        defer { gate.open(); VCDSectorSource.beforeRead = nil }
        VCDSectorSource.beforeRead = { gate.pass() }
        let done = expectation(description: "read")
        Thread.detachNewThread {
            var bytes = [UInt8](repeating: 0, count: 4096)
            _ = source.read(into: &bytes, capacity: 4096)
            done.fulfill()
        }
        let deadline = Date().addingTimeInterval(3)
        while gate.held == 0, Date() < deadline { usleep(5_000) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { gate.open() }
        let began = Date()
        XCTAssertEqual(source.deliveredBytes, 0)
        XCTAssertEqual(source.damagedSectors, 0)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.2)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(source.deliveredBytes, 2324)
    }
}
