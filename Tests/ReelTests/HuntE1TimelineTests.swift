import CFFmpeg
import XCTest
@testable import Reel

// MARK: - The joined timeline below the player (audit ENGINES 1)

final class HuntE1TimelineTests: XCTestCase {
    private func need() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }

    /// Picture times in file order, offset applied.
    private func pictures(_ demuxer: Demuxer, limit: Int = .max, within seconds: Double = 20) -> [Double] {
        var times: [Double] = []
        let began = Date()
        while times.count < limit, Date().timeIntervalSince(began) < seconds {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard demuxer.codecParameters(p.streamIndex).pointee.codec_type == AVMEDIA_TYPE_VIDEO, p.dts != REEL_AV_NOPTS_VALUE else { continue }
                times.append(FFmpeg.seconds(p.dts, demuxer.timeBase(p.streamIndex))! - demuxer.startOffsetSeconds)
            case .endOfStream: return times
            case .failure(let code): if code != -EAGAIN { return times }
            }
        }
        return times
    }

    /// The time of the first picture a decoder could start from after a seek (the fixtures have one every second).
    private func firstKeyframe(_ demuxer: Demuxer) -> Double {
        while case .packet(let p) = demuxer.readPacket() {
            guard demuxer.codecParameters(p.streamIndex).pointee.codec_type == AVMEDIA_TYPE_VIDEO, p.isKeyframe, p.pts != REEL_AV_NOPTS_VALUE else { continue }
            return FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex))! - demuxer.startOffsetSeconds
        }
        return -100
    }

    private func steps(_ times: [Double]) -> (smallest: Double, largest: Double) {
        let d = zip(times.dropFirst(), times).map { $0 - $1 }
        return (d.min() ?? 0, d.max() ?? 0)
    }

    /// Read straight through, a joined file's picture times only go forward, frame by frame, to the sum of the parts.
    func testJoinedFilesReadAsOneRunningClock() throws {
        try need()
        for url in [try E1Joined.forward(), try E1Joined.backward(), try E1Joined.forward("mpg"), try E1Joined.backward("mpg"), try E1Joined.wrapping()] {
            let demuxer = try Demuxer(url: url)
            demuxer.joinTimeline()
            let times = pictures(demuxer)
            let step = steps(times)
            let name = url.lastPathComponent
            XCTAssertEqual(times.count, 240, accuracy: 4, name)
            XCTAssertGreaterThan(step.smallest, -0.001, "\(name) goes back")
            XCTAssertLessThan(step.largest, 0.25, "\(name) leaves a hole")
            XCTAssertEqual(times.last ?? 0, 8, accuracy: 0.3, name)
        }
    }

    /// An ordinary file, and a file only whose sound and picture are labeled, is left exactly as it was.
    func testAnOrdinaryFileIsNotTouched() throws {
        try need()
        for url in [try E1Joined.part("e1-plain.ts", E1Joined.h264, offset: 0, seconds: 8), try E1Joined.part("e1-plain.mpg", E1Joined.mpeg2, offset: 100, seconds: 8)] {
            func all(_ join: Bool) throws -> [Int64] {
                let demuxer = try Demuxer(url: url)
                if join { demuxer.joinTimeline() }
                var labels: [Int64] = []
                while case .packet(let p) = demuxer.readPacket() { labels += [p.pts, p.dts, Int64(p.streamIndex)] }
                try demuxer.seek(to: 5)
                for _ in 0..<20 { if case .packet(let p) = demuxer.readPacket() { labels += [p.pts, p.dts] } }
                return labels
            }
            XCTAssertEqual(try all(true), try all(false), url.lastPathComponent)
            let demuxer = try Demuxer(url: url)
            demuxer.joinTimeline()
            XCTAssertNil(demuxer.joinedDuration)
        }
    }

    /// A big file is read through on the side: the length arrives, and seeks into either part land.
    func testAFileReadThroughInTheBackground() throws {
        try need()
        let url = try E1Joined.backward()
        let copy = Fixtures.dir.appendingPathComponent("e1-background.ts")
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: url, to: copy)
        let saved = TimelineMap.synchronousLimit
        TimelineMap.synchronousLimit = 0
        defer { TimelineMap.synchronousLimit = saved }
        let demuxer = try Demuxer(url: copy)
        demuxer.joinTimeline()
        let end = Date().addingTimeInterval(10)
        while demuxer.timeline?.isFinished != true, Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(demuxer.joinedDuration ?? 0, 8, accuracy: 0.3)
        for target in [6.0, 1.0, 7.5] {
            try demuxer.seek(to: target)
            let first = firstKeyframe(demuxer)
            XCTAssertLessThanOrEqual(first, target + 0.001, "starts at or before \(target)")
            XCTAssertGreaterThan(first, target - 1.1, "and not far before it")
        }
    }

    /// Ads cut out of one recording: three stretches.
    func testSeveralCuts() throws {
        try need()
        let url = try E1Joined.join("e1-cuts.ts", [try E1Joined.part("e1-c1.ts", E1Joined.h264, offset: 0), try E1Joined.part("e1-c2.ts", E1Joined.h264, offset: 200),
                                                    try E1Joined.part("e1-c3.ts", E1Joined.h264, offset: 900)])
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        XCTAssertEqual(demuxer.timeline?.all.count, 3)
        XCTAssertEqual(demuxer.joinedDuration ?? 0, 12, accuracy: 0.4)
        for target in [10.0, 5.0, 2.0, 11.0] {
            try demuxer.seek(to: target)
            let first = firstKeyframe(demuxer)
            XCTAssertLessThanOrEqual(first, target + 0.001)
            XCTAssertGreaterThan(first, target - 1.1)
        }
    }
}

// MARK: - A live stream whose clock jumps

final class HuntE1LiveJumpTests: XCTestCase {
    private var server: StubServer!

    override func tearDown() { server?.stop(); server = nil; super.tearDown() }

    private func serveJumping() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let data = try Data(contentsOf: try E1Joined.forward())
        server = try StubServer()
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.unknownLength = true
        behavior.chunk = 9400
        behavior.pace = 9400 / (Double(data.count) / 8 * 3)
        server.serve("/live.ts", data: data, behavior)
        return server.base("/live.ts")
    }

    private func check(_ demuxer: Demuxer) {
        var times: [Double] = []
        let began = Date()
        while times.count < 200, Date().timeIntervalSince(began) < 20 {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard demuxer.codecParameters(p.streamIndex).pointee.codec_type == AVMEDIA_TYPE_VIDEO, p.dts != REEL_AV_NOPTS_VALUE else { continue }
                times.append(FFmpeg.seconds(p.dts, demuxer.timeBase(p.streamIndex))!)
            case .endOfStream: XCTFail("ended after \(times.count)"); return
            case .failure(let code): if code != -EAGAIN { XCTFail("read failed \(code)"); return }
            }
        }
        XCTAssertEqual(times.count, 200)
        let d = zip(times.dropFirst(), times).map { $0 - $1 }
        XCTAssertLessThan(d.max() ?? 999, 1, "the jump of 496 s is taken out")
        XCTAssertGreaterThan(d.min() ?? -999, -0.001)
    }

    /// Without a rewind buffer (Settings Off).
    func testPlayingAtTheLiveEdgeGoesOn() throws {
        let demuxer = try Demuxer(url: try serveJumping())
        demuxer.joinTimeline()
        check(demuxer)
    }

    /// With the buffer: the stream stays one timeline and the history before the splice is kept.
    func testTheRewindBufferKeepsOneTimeline() throws {
        let demuxer = try Demuxer(url: try serveJumping(), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        demuxer.joinTimeline()
        check(demuxer)
        XCTAssertEqual(shift.store.readout().epochs, 0)
        let timeline = try XCTUnwrap(demuxer.liveTimeline)
        XCTAssertLessThan(timeline.start, 1, "what came before the splice is still there")
        XCTAssertGreaterThan(timeline.end, 5)
    }
}
