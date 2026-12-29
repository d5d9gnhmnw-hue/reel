import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane E2 (joined recordings): a pause is not a join, a growing recording does not hold the window, and a saved place survives.
enum E5 {
    /// Forgets every map, as quitting Reel does: the newest eight are held, so eight others push them out.
    static func forgetMaps() throws {
        let small = try Fixtures.make("e5-filler.ts", E1Joined.h264, seconds: 1)
        for i in 0..<8 {
            let copy = Fixtures.dir.appendingPathComponent("e5-filler-\(i).ts")
            if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: small, to: copy) }
            TimelineMap.shared(for: copy, kind: .transport)?.release()
        }
    }

    static func parts(_ url: URL) throws -> [TimelineMap.Stretch] {
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline(readingThrough: true)
        return try XCTUnwrap(demuxer.timeline).all
    }

    static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
    }

    /// One transport packet made by hand: `pcr` and `pts` in seconds.
    static func packet(pid: Int, counter: Int, pcr: Double? = nil, pts: Double? = nil) -> Data {
        var p = Data([0x47, UInt8(pid >> 8 & 0x1F) | (pts == nil ? 0 : 0x40), UInt8(pid & 0xFF), 0x10 | UInt8(counter & 15)])
        if let pcr {
            let t = UInt64(pcr * 90_000)
            p[3] |= 0x20
            p.append(contentsOf: [7, 0x10, UInt8(t >> 25 & 0xFF), UInt8(t >> 17 & 0xFF), UInt8(t >> 9 & 0xFF), UInt8(t >> 1 & 0xFF), UInt8(t & 1) << 7 | 0x7E, 0])
        }
        if let pts {
            let t = UInt64(pts * 90_000)
            p.append(contentsOf: [0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5, 0x21 | UInt8(t >> 30 & 7) << 1, UInt8(t >> 22 & 0xFF), 1 | UInt8(t >> 15 & 0x7F) << 1, UInt8(t >> 7 & 0xFF), 1 | UInt8(t & 0x7F) << 1])
        }
        p.append(Data(repeating: 0x55, count: 188 - p.count))
        return p
    }
    static let null: Data = { var p = Data(repeating: 0xFF, count: 188); p[0] = 0x47; p[1] = 0x1F; p[2] = 0xFF; p[3] = 0x10; return p }()
}

@MainActor
final class HuntE5MapTests: XCTestCase {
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
    /// Off the main thread, as the player's reader is.
    private func aside(_ seconds: Double = 30, _ body: @escaping () -> Void) {
        let done = expectation(description: "read")
        nonisolated(unsafe) let work = body
        Thread.detachNewThread { work(); done.fulfill() }
        wait(for: [done], timeout: seconds)
    }
    private func written(_ name: String, _ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        copies.append(url)
        return url
    }
    private func model() -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        preferences.resumePlayback = true
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        return model
    }

    // MARK: A pause is not a join

    /// The picture stands still for longer than the clock may step: FFmpeg writes the clock with the pictures only.
    func testAPauseInThePictureIsNotAJoin() throws {
        let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-fps_mode", "passthrough", "-c:a", "aac"]
        // A picture after 20 seconds, then every 5: the step after a pause is an ordinary one.
        let slides = "eq(n,0)+eq(n,600)+eq(n,750)+eq(n,900)+eq(n,1500)+eq(n,1650)+gte(n,1790)"
        func made(_ name: String, _ select: String, _ more: [String] = [], seconds: Double = 44) throws -> URL {
            try Fixtures.make(name, ["-vf", "select='\(select)'"] + x264 + more, seconds: seconds)
        }
        let files = [try made("e5-gap12.ts", "not(between(t,4,16))"), try made("e5-gap30.ts", "not(between(t,4,34))"),
                     try made("e5-gap30-silent.ts", "not(between(t,4,34))", ["-an"]), try made("e5-slides.ts", slides, ["-g", "1"], seconds: 60),
                     try made("e5-slides-silent.ts", slides, ["-g", "1", "-an"], seconds: 60)]
        for url in files { XCTAssertEqual(try E5.parts(url).count, 1, url.lastPathComponent) }
    }

    /// A busy Mac's FFmpeg writes several pictures after the pause and only then the sound of the pause (54 of 920 films made for the test above, Dec 26 2026).
    func testSoundThatComesAfterThePicturesOfAPauseIsNotAJoin() throws {
        let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "1", "-fps_mode", "passthrough", "-c:a", "aac"]
        let whole = try E5Order(Data(contentsOf: Fixtures.make("e5-late.ts", ["-vf", "select='eq(n,0)+eq(n,600)+eq(n,750)+eq(n,900)+eq(n,1500)+eq(n,1650)+gte(n,1790)'"] + x264, seconds: 60)))
        for end in [1.41, 1.7, 2.4, 3.3, 9.0, 17.0] {
            for pictures in [22.0, 27.0, 32.0] {
                let url = try written("e5-late-\(end)-\(pictures).ts", whole.holdingSound(from: end, untilPicturesUpTo: pictures))
                let parts = try E5.parts(url)
                XCTAssertEqual(parts.count, 1, "sound held from \(end) s until the picture at \(pictures) s")
                XCTAssertEqual(parts.last?.length ?? 0, 60, accuracy: 0.3)
            }
        }
    }

    private func slides(_ name: String, at times: [Double], seconds: Double) throws -> E5Order {
        let select = times.map { "eq(n,\(Int($0 * 30)))" }.joined(separator: "+")
        return try E5Order(Data(contentsOf: Fixtures.make(name, ["-vf", "trim=duration=\(seconds),select='\(select)'", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "1", "-fps_mode", "passthrough", "-c:a", "aac"], seconds: seconds)))
    }

    /// The last picture stands to the end, and all of its sound comes after it: no clock follows that could end the wait. And two pauses before the sound of the first.
    func testLateSoundBehindTheLastPictureAndTwoPausesAreNoJoin() throws {
        let last = try written("e5-last.ts", slides("e5-last-made.ts", at: [0, 1, 2, 20, 25], seconds: 90).holdingSound(from: 4, untilPicturesUpTo: 27))
        var parts = try E5.parts(last)
        XCTAssertEqual(parts.count, 1, "the last picture stands")
        XCTAssertEqual(parts.last?.length ?? 0, 90, accuracy: 0.5)
        let twice = try written("e5-twice.ts", slides("e5-twice-made.ts", at: [0, 1, 2, 13, 16, 27, 30, 34, 38], seconds: 40).holdingSound(from: 4, untilPicturesUpTo: 32))
        parts = try E5.parts(twice)
        XCTAssertEqual(parts.count, 1, "two pauses")
        XCTAssertEqual(parts.last?.length ?? 0, 40, accuracy: 0.5)
    }

    /// The sound ends for good before the first of two pauses. Whatever that is taken for, the time never runs back.
    func testTwoPausesAfterTheEndOfTheSoundKeepTheirOrder() throws {
        let order = try slides("e5-ends-made.ts", at: [0, 1, 2, 17, 22, 37, 42, 47], seconds: 48)
        let url = try written("e5-ends.ts", order.holdingSound(from: 4, untilPicturesUpTo: .infinity, thenIt: false))
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline(readingThrough: true)
        let parts = try XCTUnwrap(demuxer.timeline).all
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.last?.length ?? 0, 30, accuracy: 0.3, "from the picture at 17 s to the one at 47 s")
        let picture = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var last = -1.0
        while case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == picture, let time = FFmpeg.seconds(packet.pts, demuxer.timeBase(picture)) else { continue }
            XCTAssertGreaterThan(time, last, "the time runs back")
            last = time
        }
        XCTAssertGreaterThan(last, 25)
    }

    /// The same order in a file that really is cut stays a join, at the same place and as long as with the sound in time. So does a file whose sound never comes back.
    func testACutWhoseSoundComesLateIsAJoin() throws {
        let first = try E1Joined.part("e1-first.ts", E1Joined.h264, offset: 0), later = try E1Joined.part("e5-at16.ts", E1Joined.h264, offset: 16)
        let plain = try E5.parts(try E1Joined.join("e5-cut-plain.ts", [first, later]))
        XCTAssertEqual(plain.count, 2)
        let order = try E5Order(Data(contentsOf: later))
        for pictures in [17.6, 18.5, 19.5] {
            let late = try written("e5-later-\(pictures).ts", order.holdingSound(from: 0, untilPicturesUpTo: pictures))
            let parts = try E5.parts(try E1Joined.join("e5-cut-late-\(pictures).ts", [first, late]))
            XCTAssertEqual(parts.count, 2, "\(pictures)")
            XCTAssertEqual(parts.last?.start ?? 0, plain[1].start, accuracy: 0.001)
            XCTAssertEqual(parts.last?.length ?? 0, plain[1].length, accuracy: 0.05)
        }
        let silent = try written("e5-later-silent.ts", order.holdingSound(from: 0, untilPicturesUpTo: .infinity, thenIt: false))
        let parts = try E5.parts(try E1Joined.join("e5-cut-silent.ts", [first, silent]))
        XCTAssertEqual(parts.count, 2, "no sound after the cut")
        XCTAssertEqual(parts.last?.start ?? 0, plain[1].start, accuracy: 0.001)
    }

    /// The other side of it: twelve seconds cut out are a join.
    func testACutOfTwelveSecondsIsAJoin() throws {
        for ext in ["ts", "mpg"] {
            let codecs = ext == "mpg" ? E1Joined.mpeg2 : E1Joined.h264
            let url = try E1Joined.join("e5-cut12.\(ext)", [try E1Joined.part("e1-first.\(ext)", codecs, offset: 0), try E1Joined.part("e5-at16.\(ext)", codecs, offset: 16)])
            let parts = try E5.parts(url)
            XCTAssertEqual(parts.count, 2, ext)
            XCTAssertEqual((parts.last?.start ?? 0) + (parts.last?.length ?? 0), 8, accuracy: 0.4, ext)
        }
    }

    /// The picture ends long before the sound does: the next part follows the sound, it is not laid over it.
    func testAPartThatEndsInSoundOnlyKeepsItsLength() throws {
        let first = try Fixtures.make("e5-long-sound.ts", ["-vf", "trim=0:4"] + E1Joined.h264, seconds: 20)
        let url = try E1Joined.join("e5-sound-then.ts", [first, try E1Joined.part("e1-later.ts", E1Joined.h264, offset: 500)])
        let parts = try E5.parts(url)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.last?.start ?? 0, 20, accuracy: 0.4)
    }

    // MARK: A recording that is still being written

    /// Opened at 12 MB, as long again when the person jumps to its end: the window must not read the new half.
    func testAJumpInAGrownRecordingReadsNothingOnTheMainThread() throws {
        let url = try fresh(try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10))
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline(readingThrough: true)
        try E5.append(try Data(contentsOf: try E1Joined.part("e2-big-b.ts", E2.big, offset: 500, seconds: 10)), to: url)
        let reads = E2.Reads.watch(delay: 0.1)
        let began = Date()
        try demuxer.seek(to: 505)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.6, "the jump waited for the drive")
        XCTAssertEqual(reads.onMain, 0)
        // The rest is read on the side meanwhile. Times never change in the middle of a run.
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        aside {
            while case .packet(let p) = demuxer.readPacket() {
                guard p.streamIndex == video, let t = FFmpeg.seconds(p.dts, demuxer.timeBase(video)) else { continue }
                times.append(t - demuxer.startOffsetSeconds)
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        XCTAssertGreaterThan(times.count, 100)
        XCTAssertGreaterThan(times.min() ?? 0, 495)
        XCTAssertLessThan(times.max() ?? 999, 512)
        // From the next jump on it is one timeline.
        spin(10) { demuxer.timeline?.isFinished == true && demuxer.timeline?.isJoined == true }
        XCTAssertEqual(demuxer.joinedDuration ?? 0, 20, accuracy: 0.6)
        TimelineMap.beforeRead = nil
        try demuxer.seek(to: 15)
        var first = -1.0
        while case .packet(let p) = demuxer.readPacket() {
            if p.streamIndex == video, p.isKeyframe, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(video)) { first = t - demuxer.startOffsetSeconds; break }
        }
        XCTAssertLessThanOrEqual(first, 15.001)
        XCTAssertGreaterThan(first, 13.8)
    }

    /// While it plays, the map follows the writer: a clock that jumps in what was written later still runs on.
    func testAJumpWrittenWhileItPlaysIsJoined() throws {
        let url = try fresh(try E1Joined.part("e1-first.ts", E1Joined.h264, offset: 0))
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline(readingThrough: true)
        try E5.append(try Data(contentsOf: try E1Joined.part("e1-later.ts", E1Joined.h264, offset: 500)), to: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        aside {
            while case .packet(let p) = demuxer.readPacket() {
                if p.streamIndex == video, let t = FFmpeg.seconds(p.dts, demuxer.timeBase(video)) { times.append(t - demuxer.startOffsetSeconds) }
            }
        }
        XCTAssertEqual(times.count, 240, accuracy: 4)
        XCTAssertEqual(times.last ?? 0, 8, accuracy: 0.3)
        XCTAssertLessThan(zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 9, 0.25)
    }

    /// A jump to the end of a joined recording in progress looks at what is written; it does not wait for the writer's next key picture.
    func testAJumpToTheEndOfAJoinedRecordingDoesNotWaitForTheWriter() throws {
        let saved = GrowthFollower.quietSeconds
        GrowthFollower.quietSeconds = 4
        defer { GrowthFollower.quietSeconds = saved }
        let whole = try Data(contentsOf: try E1Joined.forward())
        let there = whole.count * 80 / 100 / 188 * 188
        let url = try written("e5-growing.ts", whole.prefix(there))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        let writer = Thread {
            for i in 0..<30 {
                try? E5.append(whole.subdata(in: there + i * 1880..<there + (i + 1) * 1880), to: url)
                Thread.sleep(forTimeInterval: 0.04)
            }
        }
        writer.start()
        let demuxer = try Demuxer(url: url, follow: true)
        XCTAssertNotNil(demuxer.growth, "it is followed")
        while !writer.isFinished { Thread.sleep(forTimeInterval: 0.02) }
        demuxer.joinTimeline()
        XCTAssertEqual(demuxer.timeline?.all.count, 2)
        let length = try XCTUnwrap(demuxer.joinedDuration)
        let began = Date()
        try demuxer.seek(to: length - 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
    }

    // MARK: Opening it again

    /// Reel is quit and started again: the length and the saved place of a joined recording hold at once, without reading it through again.
    func testTheSavedPlaceOfAJoinedRecordingHoldsAfterARestart() throws {
        let url = try fresh(try E1Joined.join("e5-three.ts", [try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10), try E1Joined.part("e2-big-b.ts", E2.big, offset: 500, seconds: 10),
                                                               try E1Joined.part("e5-big-c.ts", E2.big, offset: 900, seconds: 10)]))
        XCTAssertEqual(try E5.parts(url).count, 3)
        try E5.forgetMaps()
        _ = E2.Reads.watch(delay: 0.4)
        let model = model()
        defer { model.shutdown() }
        model.preferences.savePosition(15, for: url, duration: 30)
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.duration, 30, accuracy: 0.6)
        spin(2)
        XCTAssertEqual(model.currentTime, 15, accuracy: 0.6)
        XCTAssertEqual((model.engine as? HybridEngine)?.currentTime ?? 0, 15, accuracy: 0.6)
    }

    /// What is kept says nothing about the file but its number and size, and it is used only while the file is the same.
    func testWhatIsKeptOfAJoinedRecording() throws {
        let url = try fresh(try E1Joined.forward())
        XCTAssertEqual(try E5.parts(url).count, 2)
        let kept = try XCTUnwrap(StateIsolation.defaults.data(forKey: "joinedFiles3"))
        let text = String(decoding: kept, as: UTF8.self)
        XCTAssertFalse(text.contains(url.deletingPathExtension().lastPathComponent))
        XCTAssertFalse(text.contains("e1-forward"))
        try E5.append(try Data(contentsOf: try E1Joined.part("e1-first.ts", E1Joined.h264, offset: 0)), to: url)
        try E5.forgetMaps()
        XCTAssertEqual(try E5.parts(url).count, 3, "the file has changed")
        // It was written a moment ago, so it is kept when it is closed.
        spin(5) { StateIsolation.defaults.data(forKey: "joinedFiles3") != kept }
        try E5.forgetMaps()
        let reads = E2.Reads.watch()
        XCTAssertEqual(try E5.parts(url).count, 3)
        XCTAssertEqual(reads.count, 0, "it was read through again")
        // An ordinary recording is not kept.
        let before = StateIsolation.defaults.data(forKey: "joinedFiles3")
        XCTAssertEqual(try E5.parts(try fresh(try E1Joined.part("e1-first.ts", E1Joined.h264, offset: 0))).count, 1)
        XCTAssertEqual(StateIsolation.defaults.data(forKey: "joinedFiles3"), before)
    }

    /// Before the recording has been read through its length is the container's own, here half of it: that is no reason to forget the place.
    func testASavedPlaceIsNotForgottenBeforeTheLengthIsKnown() throws {
        let part = try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10)
        let url = try fresh(try E1Joined.join("e5-twice.ts", [part, part]))
        _ = E2.Reads.watch(delay: 0.5)
        let model = model()
        defer { if !model.hasShutDown { model.shutdown() } }
        model.preferences.savePosition(15, for: url, duration: 20)
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertLessThan(model.duration, 12, "not read through yet")
        XCTAssertEqual(model.preferences.savedPosition(for: url), 15)
        // Nor is closing the window.
        model.shutdown()
        XCTAssertEqual(model.preferences.savedPosition(for: url), 15)
    }

    /// A stream to the network starts where the person stands, in a recording whose clock starts over soon after its beginning too.
    func testAStreamOfARecordingWhoseClockWrapsStartsAtTheShownTime() throws {
        let url = try E1Joined.wrapping()
        let store = StreamStore()
        let producer = FileStreamProducer(url: url, plan: StreamPlan.make(info: try Demuxer(url: url).info), store: store, startAt: 2, paced: false)
        producer.start(); defer { producer.stop() }
        XCTAssertTrue(producer.waitUntilFinished(timeout: 60))
        XCTAssertNil(producer.stats.failure)
        // From the key picture at 2 s to the end at 8 s.
        XCTAssertEqual(producer.stats.producedSeconds, 6, accuracy: 1.1)
    }

    /// Whoever asks to be told after the file has been read through is told at once.
    func testAskingAfterTheFileIsReadIsAnsweredAtOnce() throws {
        let demuxer = try Demuxer(url: try E1Joined.forward())
        demuxer.joinTimeline(readingThrough: true)
        let told = expectation(description: "told")
        demuxer.whenTimelineKnown { told.fulfill() }
        wait(for: [told], timeout: 1)
    }

    // MARK: Several clocks

    /// Two channels in one recording; the first goes off the air. The other one's clock has nothing to do with it.
    func testAChannelThatGoesOffTheAirIsNotAJoin() throws {
        func program(_ i: Int, _ codecs: [String], _ offset: Double) throws -> Data {
            try Data(contentsOf: try Fixtures.make("e5-mux\(i).ts", codecs + ["-output_ts_offset", "\(offset)", "-mpegts_service_id", "\(i + 1)", "-mpegts_start_pid", "\(256 + 16 * i)", "-mpegts_pmt_start_pid", "\(4096 + i)"], seconds: 10))
        }
        let both = E2Mux.combine([try program(0, E2.big, 0), try program(1, E2.big, 5000)])
        var data = Data(capacity: both.count)
        for i in 0..<both.count / 188 {
            let p = both[i * 188..<(i + 1) * 188]
            let pid = Int(p[p.startIndex + 1] & 0x1F) << 8 | Int(p[p.startIndex + 2])
            if i > both.count / 188 / 3, (256..<272).contains(pid) { continue }
            data.append(p)
        }
        XCTAssertEqual(try E5.parts(try written("e5-off-air.ts", data)).count, 1)
    }

    /// Recordings of two channels joined: the second has other numbers for its streams, so its clock is another one from its first byte on.
    func testRecordingsOfTwoChannelsJoined() throws {
        let pids = ["-mpegts_start_pid", "512", "-mpegts_pmt_start_pid", "4112"]
        let other = try Fixtures.make("e5-other-channel.ts", E2.big + ["-output_ts_offset", "300"] + pids, seconds: 10)
        let url = try E1Joined.join("e5-channels.ts", [try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10), other])
        let parts = try E5.parts(url)
        XCTAssertEqual(parts.count, 2)
        let length = try Data(contentsOf: try E1Joined.part("e2-big-a.ts", E2.big, offset: 0, seconds: 10)).count
        XCTAssertEqual(Double(parts.last?.byte ?? 0), Double(length), accuracy: 200_000, "the second part starts where the second file does")
        XCTAssertEqual(parts.last?.start ?? 0, 10, accuracy: 0.3)
        // Where to read from for a time is found in either part.
        let map = try XCTUnwrap(TimelineMap.shared(for: url, kind: .transport))
        defer { map.release() }
        for (i, part) in parts.enumerated() {
            let byte = map.byte(before: part.raw + 8, in: i)
            XCTAssertGreaterThan(byte - part.byte, 7_000_000, "part \(i)")
        }
    }

    /// A 4K recording can go for more than a quarter of a megabyte without a clock reference.
    func testPlacesAreFoundWhereTheClockIsRare() throws {
        var data = Data()
        let gap = Data((0..<2400).flatMap { _ in E5.null })
        for i in 0..<30 {
            data.append(E5.packet(pid: 256, counter: i, pcr: 10 + Double(i) * 0.1, pts: 10.5 + Double(i) * 0.1))
            data.append(gap)
        }
        let url = try written("e5-rare-clock.ts", data)
        let map = TimelineMap(path: url.path, kind: .transport, size: Int64(data.count))
        map.scan(upTo: .max)
        XCTAssertEqual(map.all.count, 1)
        let byte = map.byte(before: 12, in: 0)
        XCTAssertGreaterThan(byte, 7_000_000)
        XCTAssertLessThanOrEqual(byte, 20 * 2401 * 188)
    }

    /// Looking for a place on a slow drive holds nobody else up.
    func testLookingForAPlaceDoesNotHoldOtherReaders() throws {
        let url = try fresh(try E2.bigJoined())
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline(readingThrough: true)
        let map = try XCTUnwrap(demuxer.timeline)
        _ = E2.Reads.watch(delay: 0.3)
        let looker = Thread { _ = map.byte(before: map.all[0].raw + 5, in: 0) }
        looker.start()
        var worst = 0.0
        let end = Date().addingTimeInterval(1)
        while Date() < end {
            let began = Date()
            _ = map.isJoined
            worst = max(worst, Date().timeIntervalSince(began))
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertLessThan(worst, 0.1)
        TimelineMap.beforeRead = nil
        while !looker.isFinished { Thread.sleep(forTimeInterval: 0.02) }
    }
}

/// The packets of a transport stream of FFmpeg's, put into another order. Each stream keeps its own, so its count runs on.
struct E5Order {
    private struct Piece { var pid: Int; var pts: Double?; var bytes: Data }
    private var pieces: [Piece] = []
    private let picture = 0x100, sound = 0x101

    init(_ data: Data) throws {
        let b = [UInt8](data)
        var times: [Int: Double] = [:]
        for i in stride(from: 0, to: b.count - 187, by: 188) {
            guard b[i] == 0x47 else { throw PlainFailure("not a plain transport stream") }
            let pid = Int(b[i + 1] & 0x1F) << 8 | Int(b[i + 2])
            let p = i + 4 + (b[i + 3] & 0x20 != 0 ? 1 + Int(b[i + 4]) : 0)
            if b[i + 1] & 0x40 != 0, p + 14 <= i + 188, b[p] == 0, b[p + 1] == 0, b[p + 2] == 1, b[p + 7] & 0x80 != 0 {
                let t = UInt64(b[p + 9] >> 1 & 7) << 30 | UInt64(b[p + 10]) << 22 | UInt64(b[p + 11] >> 1) << 15 | UInt64(b[p + 12]) << 7 | UInt64(b[p + 13] >> 1)
                times[pid] = Double(t) / 90_000
            }
            pieces.append(Piece(pid: pid, pts: times[pid], bytes: data.subdata(in: data.startIndex + i..<data.startIndex + i + 188)))
        }
        // FFmpeg's own order depends on how busy the Mac is: picture and sound by time, tables where they stood and counted anew.
        var time = -Double.infinity, keyed: [(time: Double, index: Int)] = []
        for (index, piece) in pieces.enumerated() {
            if piece.pid == picture || piece.pid == sound { time = piece.pts ?? time }
            keyed.append((time, index))
        }
        pieces = keyed.sorted { ($0.time, $0.index) < ($1.time, $1.index) }.map { pieces[$0.index] }
        var counts: [Int: UInt8] = [:]
        for i in pieces.indices where pieces[i].pid != picture && pieces[i].pid != sound {
            let pid = pieces[i].pid, at = pieces[i].bytes.startIndex + 3
            pieces[i].bytes[at] = pieces[i].bytes[at] & 0xF0 | counts[pid, default: 0]
            counts[pid] = (counts[pid, default: 0] + 1) & 0x0F
        }
    }

    /// Sound later than `start` waits until every picture up to `end` is written.
    func holdingSound(from start: Double, untilPicturesUpTo end: Double, thenIt comes: Bool = true) -> Data {
        var out = Data(), held: [Data] = []
        let last = pieces.lastIndex { $0.pid == picture && ($0.pts ?? 0) <= end } ?? 0
        // (Pictures that stood behind sound of the pause come forward: everything up to the last of them that is not sound is written first.)
        for (i, piece) in pieces.enumerated() {
            if piece.pid == sound, (piece.pts ?? 0) > start, i <= last { held.append(piece.bytes); continue }
            if i == last + 1 { if comes { held.forEach { out.append($0) } }; held = [] }
            if piece.pid == sound, !comes, (piece.pts ?? 0) > start { continue }
            out.append(piece.bytes)
        }
        if comes { held.forEach { out.append($0) } }
        return out
    }
}
