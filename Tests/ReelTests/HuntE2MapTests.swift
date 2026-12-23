import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane E1: the joined timeline's map must never be read on the player's path, and a slow drive must not freeze the window.
/// A slow drive is a read hook that sleeps; who reads on the main thread is counted by it too.
enum E2 {
    static let big = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
                      "-b:v", "10M", "-minrate", "10M", "-maxrate", "10M", "-bufsize", "5M", "-x264-params", "nal-hrd=cbr", "-c:a", "aac"]

    /// Ten seconds (over the 8 MB read at open), then the same again with a clock 500 s later.
    static func bigJoined(_ name: String = "e2-big-joined.ts") throws -> URL {
        try E1Joined.join(name, [try E1Joined.part("e2-big-a.ts", big, offset: 0, seconds: 10), try E1Joined.part("e2-big-b.ts", big, offset: 500, seconds: 10)])
    }

    /// A path of its own, so the shared map starts empty.
    static func fresh(_ url: URL) throws -> URL {
        let copy = Fixtures.dir.appendingPathComponent("e2-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        try FileManager.default.copyItem(at: url, to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: copy.path)
        return copy
    }

    /// The reads of the map: how many in all, how many on the main thread, and when.
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var _times: [Date] = []
        private var _onMain = 0
        var times: [Date] { lock.withLock { _times } }
        var count: Int { times.count }
        var onMain: Int { lock.withLock { _onMain } }
        static func watch(delay: TimeInterval = 0) -> Reads {
            let reads = Reads()
            TimelineMap.beforeRead = {
                reads.lock.withLock { reads._times.append(Date()); if Thread.isMainThread { reads._onMain += 1 } }
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            }
            return reads
        }
    }
}

@MainActor
final class HuntE2MapTests: XCTestCase {
    private var copies: [URL] = []

    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }
    override func tearDown() {
        TimelineMap.beforeRead = nil
        copies.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func fresh(_ url: URL) throws -> URL { let copy = try E2.fresh(url); copies.append(copy); return copy }
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func engine(_ url: URL) throws -> HybridEngine {
        let opened = try MediaProbe.open(url)
        return HybridEngine(demuxer: opened.demuxer, options: EngineOptions(), info: opened.info)
    }

    /// Jumping in a big recording before it has been read through: the main thread reads none of it.
    func testASeekInABigFileReadsNoMapOnTheMainThread() throws {
        let url = try fresh(try E2.bigJoined())
        let reads = E2.Reads.watch(delay: 0.3)
        let player = try engine(url)
        defer { player.shutdown() }
        player.load()
        let began = Date()
        player.seek(to: 505)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "the seek waited for the drive")
        spin(1.5)
        XCTAssertEqual(reads.onMain, 0)
    }

    /// The length is asked for at every clock tick; it must not wait for the pass's read.
    func testTheLengthDoesNotWaitForTheDrive() throws {
        let url = try fresh(try E2.bigJoined())
        _ = E2.Reads.watch(delay: 0.5)
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        var worst = 0.0
        let end = Date().addingTimeInterval(1.5)
        while Date() < end {
            let began = Date()
            _ = demuxer.joinedDuration
            worst = max(worst, Date().timeIntervalSince(began))
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertLessThan(worst, 0.1)
    }

    func testAFileOverEightMegabytesIsNotReadWhereItIsOpened() throws {
        let url = try fresh(try E2.bigJoined())
        let reads = E2.Reads.watch(delay: 0.2)
        let demuxer = try Demuxer(url: url)
        let began = Date()
        demuxer.joinTimeline()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.3)
        XCTAssertEqual(reads.onMain, 0)
    }

    /// Small files are read through at open, on the thread that opens, never on the main one.
    func testOpeningASmallRecordingReadsNothingOnTheMainThread() throws {
        let url = try fresh(try E1Joined.forward())
        let reads = E2.Reads.watch()
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        model.open(url)
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertGreaterThan(reads.count, 0, "the file was not read at all")
        XCTAssertEqual(reads.onMain, 0)
        XCTAssertEqual(model.duration, 8, accuracy: 0.6)
    }

    /// Until the file is read through, the length is the container's own; a sum of what has been read so far would hold seeks inside it.
    func testNoPartialLengthWhileTheFileIsBeingRead() throws {
        let url = try fresh(try E1Joined.join("e2-three.ts", [try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10), try E1Joined.part("e2-big-b.ts", E2.big, offset: 500, seconds: 10)]))
        _ = E2.Reads.watch(delay: 0.1)
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        let map = try XCTUnwrap(demuxer.timeline)
        var partial: [Double] = []
        let end = Date().addingTimeInterval(20)
        while !map.isFinished, Date() < end {
            if let length = demuxer.joinedDuration, !map.isFinished { partial.append(length) }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(partial, [])
        XCTAssertEqual(demuxer.joinedDuration ?? 0, 20, accuracy: 0.6)
    }

    /// The player used the file's own times while the pass ran; when it ends, the same picture goes on at its joined time.
    func testPlayingGoesOnAtTheJoinedTimeWhenThePassEnds() throws {
        let url = try fresh(try E2.bigJoined())
        _ = E2.Reads.watch(delay: 0.15)
        let player = try engine(url)
        defer { player.shutdown() }
        player.load()
        player.seek(to: 505)          // the second part, by the file's own clock
        spin(1) { player.lastSeekFirstFrameMs != nil }
        XCTAssertEqual(player.currentTime, 505, accuracy: 1, "not yet read through")
        spin(20) { player.hasJoinedTimeline && player.currentTime < 100 }
        XCTAssertEqual(player.duration, 20, accuracy: 0.6)
        XCTAssertEqual(player.currentTime, 15, accuracy: 1.5, "5 s into the second part")
    }

    /// A reader that reaches the end before the background pass still tells whoever waits.
    func testTheCallbackComesWhenAnotherReaderFinishesTheFile() throws {
        let saved = TimelineMap.synchronousLimit; TimelineMap.synchronousLimit = 0
        defer { TimelineMap.synchronousLimit = saved }
        let source = try E2.bigJoined()
        var came = 0
        for _ in 0..<5 {
            let url = try fresh(source)
            _ = E2.Reads.watch(delay: 0.02)
            let demuxer = try Demuxer(url: url)
            demuxer.joinTimeline()
            let done = expectation(description: "known"); done.assertForOverFulfill = false
            let known = demuxer.timeline!.isFinished
            demuxer.whenTimelineKnown { done.fulfill() }
            demuxer.timeline!.scan(upTo: .max)
            if known || XCTWaiter.wait(for: [done], timeout: 2) == .completed { came += 1 }
        }
        XCTAssertEqual(came, 5)
    }

    /// The pass leaves the drive alone for about as long as each read took, so playback is not starved.
    func testTheBackgroundPassRestsBetweenReads() throws {
        let url = try fresh(try E2.bigJoined())
        let reads = E2.Reads.watch(delay: 0.4)
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        spin(30) { reads.count >= 7 }
        let times = reads.times
        XCTAssertGreaterThanOrEqual(times.count, 7)
        // A read takes 0.4 s here: without a rest the next one starts right away, with it about twice as late.
        let gaps = zip(times.dropFirst(), times).map { $0.timeIntervalSince($1) }.prefix(6).sorted()
        XCTAssertGreaterThan(gaps[gaps.count / 2], 0.65, "read without a pause: \(gaps)")
        _ = demuxer
    }

    /// Closing the window lets an export or transcript waiting for the whole file go at once.
    func testCancelStopsAReaderWaitingForTheWholeFile() throws {
        let url = try fresh(try E2.bigJoined())
        _ = E2.Reads.watch(delay: 0.3)
        let demuxer = try Demuxer(url: url)
        let done = expectation(description: "joined")
        nonisolated(unsafe) let d = demuxer
        Thread.detachNewThread { d.joinTimeline(readingThrough: true); done.fulfill() }
        Thread.sleep(forTimeInterval: 0.6)
        let asked = Date()
        demuxer.interrupt.cancel()
        wait(for: [done], timeout: 30)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1.2)
    }
}

/// Every program of a multiplex has a clock of its own.
final class HuntE2MultiplexTests: XCTestCase {
    private var server: StubServer!
    override func tearDown() { server?.stop(); server = nil }

    func testALiveMultiplexIsNotTakenForJumps() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let parts = try [0.0, 5000, 50000].enumerated().map { i, offset -> URL in
            try Fixtures.make("e2-mux\(i).ts", E1Joined.h264 + ["-output_ts_offset", "\(offset)", "-mpegts_service_id", "\(i + 1)", "-mpegts_start_pid", "\(256 + 16 * i)", "-mpegts_pmt_start_pid", "\(4096 + i)"], seconds: 12)
        }
        let mux = E2Mux.combine(try parts.map { try Data(contentsOf: $0) })
        server = try StubServer()
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.unknownLength = true
        behavior.chunk = 9400
        behavior.pace = 9400 / (Double(mux.count) / 12 * 2)
        server.serve("/live.ts", data: mux, behavior)
        let demuxer = try Demuxer(url: server.base("/live.ts"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        defer { demuxer.shift?.stop() }
        demuxer.joinTimeline()
        XCTAssertEqual(demuxer.info.programs.count, 3)
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        let began = Date()
        loop: while times.count < 200, Date().timeIntervalSince(began) < 20 {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == video, p.dts != REEL_AV_NOPTS_VALUE { times.append(FFmpeg.seconds(p.dts, demuxer.timeBase(video))!) }
            case .endOfStream: break loop
            case .failure(let code): if code != -EAGAIN { break loop }
            }
        }
        XCTAssertEqual(times.count, 200)
        let steps = zip(times.dropFirst(), times).map { $0 - $1 }
        XCTAssertLessThan(steps.max() ?? 9, 0.1)
        XCTAssertGreaterThan(steps.min() ?? -9, 0)
    }
}

/// Single-program streams woven into one, packet by packet; each keeps the PIDs of its tables, and one PAT lists all.
enum E2Mux {
    static func combine(_ parts: [Data]) -> Data {
        var pat = Data([0x00, 0xB0, UInt8(9 + 4 * parts.count), 0x00, 0x01, 0xC1, 0x00, 0x00])
        for i in 0..<parts.count { pat.append(contentsOf: [0, UInt8(i + 1), 0xE0 | UInt8((4096 + i) >> 8), UInt8((4096 + i) & 0xFF)]) }
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in pat { crc ^= UInt32(byte) << 24; for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 } }
        pat.append(contentsOf: [UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF)])
        func patPacket(_ n: Int) -> Data {
            var p = Data([0x47, 0x40, 0x00, 0x10 | UInt8(n & 15), 0x00]); p.append(pat); p.append(Data(repeating: 0xFF, count: 188 - p.count)); return p
        }
        var out = Data(), pats = 0
        let counts = parts.map { $0.count / 188 }
        let steps = counts.max()!
        for s in 0..<steps {
            if s % 200 == 0 { out.append(patPacket(pats)); pats += 1 }
            for (i, d) in parts.enumerated() {
                for k in (s * counts[i] / steps)..<((s + 1) * counts[i] / steps) {
                    let packet = d.subdata(in: k * 188..<(k + 1) * 188)
                    if packet[1] & 0x1F == 0, packet[2] == 0 { continue }   // its own PAT
                    out.append(packet)
                }
            }
        }
        return out
    }
}
