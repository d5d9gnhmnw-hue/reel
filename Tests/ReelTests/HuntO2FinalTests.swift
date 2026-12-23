import XCTest
@testable import Reel

/// From the final check of lane O2: program streams over minutes, starts near the end, long waits between key pictures, a sound track that is over.
@available(macOS, deprecated: 27.0)
extension HuntO2StreamTests {
    private static let mpeg2 = ["-c:v", "mpeg2video", "-b:v", "2M", "-bf", "2"]

    /// Two packets with one time are both sound: with one left out, all that follows comes 32 ms early, and it adds up.
    func testDolbyDigitalFromAProgramStreamStaysInStepToTheEnd() async throws {
        let url = try beepClip("disc30.vob", seconds: 30, gop: 15, video: Self.mpeg2, audio: ["-c:a", "ac3", "-b:a", "448k", "-f", "dvd"])
        let h = try await hear(try await produce(url).joined)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 28)
        XCTAssertLessThan(h.worstSync, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    func testARecordingCanBeStartedAfterItsLastKeyPicture() async throws {
        let copied = try beepClip("end.ts", seconds: 14, gop: 60)
        let converted = try beepClip("end2.ts", seconds: 14, gop: 60, video: Self.mpeg2, audio: ["-c:a", "ac3"])
        for (url, force) in [(copied, false), (copied, true), (converted, false)] {
            let r = try await produce(url, forceEncode: force, startAt: 13.5)
            let h = try await hear(r.joined, flashes: false)
            XCTAssertGreaterThan(h.videoFrames, 10, "\(url.lastPathComponent) \(r.plan.summary)")
        }
    }

    func testARecordingWithKeyPicturesFarApartStartsWhereItWasAskedTo() async throws {
        let url = try beepClip("far.ts", seconds: 30, gop: 600, extra: ["-sc_threshold", "0"])
        for start in [3.5, 23] {
            let h = try await hear(try await produce(url, forceEncode: true, startAt: start).joined)
            XCTAssertEqual(Double(h.videoFrames) / 30, 30 - start, accuracy: 0.3, "from \(start)")
            XCTAssertLessThan(h.worstSync, 0.06, "from \(start): flashes \(h.flashes) beeps \(h.beeps)")
        }
    }

    /// The second try (the copied sound was over): silence to the end, and no end mark in the playlist while pieces are still made.
    func testAStreamWhoseSoundIsOverIsSilentToTheEndAndNotMarkedAsEndedTooSoon() async throws {
        let url = try ffmpeg("over.mkv", ["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60", "-f", "lavfi", "-t", "4", "-i", Self.beep, "-t", "13", "-g", "30", "-c:v", "mpeg2video", "-b:v", "20M", "-c:a", "ac3"])
        let store = StreamStore()
        let producer = FileStreamProducer(url: url, plan: StreamPlan.make(info: try Demuxer(url: url).info), store: store, startAt: 5, paced: false)
        producer.start(); defer { producer.stop() }
        var marked: Int?
        let end = Date().addingTimeInterval(60)
        while Date() < end, !producer.stats.finished {
            if marked == nil, store.playlist()?.contains("ENDLIST") == true { marked = store.segmentCount }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(producer.stats.failure)
        XCTAssertGreaterThan(store.segmentCount, 2)
        XCTAssertEqual(marked ?? store.segmentCount, store.segmentCount, "the playlist said it had ended")
        let h = try await hear(try await produce(url, startAt: 5).joined, flashes: false)
        XCTAssertGreaterThan(h.audioEnd, 7, "silence to the end")
    }
}
