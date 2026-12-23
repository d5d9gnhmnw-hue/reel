import CoreMedia
import XCTest
@testable import Reel

/// Conversions, clips and recordings that crashed, scrambled the pictures, failed at the end or lost what had been kept.
final class HuntC5ConvertTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("c5convert")
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func out(_ name: String) -> URL { scratch.appendingPathComponent(name) }

    private func make(_ name: String, _ args: [String]) throws -> URL {
        let url = out(name)
        try X5.ffmpeg(args + ["-y", url.path])
        return url
    }

    @discardableResult
    private func convert(_ source: URL, _ name: String, _ preset: ConvertPreset, _ container: OutputContainer, from: Double? = nil, to: Double? = nil,
                         prepare: (MediaConverter) -> Void = { _ in }) throws -> URL {
        var request = ConvertRequest(source: source, destination: out(name), preset: preset)
        request.container = container
        request.from = from
        request.to = to
        request.isClip = from != nil || to != nil
        let info = try MediaProbe.probe(source, sharesNetworkSession: false)
        let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        prepare(converter)
        return try converter.run().url
    }

    /// One hash per decoded picture, in the order they are shown.
    private func pictures(_ url: URL) throws -> [String] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-i", url.path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framemd5", "-"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: ",").last.map(String.init) }
    }

    /// The time each picture says it is shown at, in the order a decoder hands the pictures out (which is the order they are shown in).
    private func times(_ url: URL) throws -> [Double] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        process.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time", "-of", "csv=p=0", url.path]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { $0.split(separator: ",").first.flatMap { Double($0) } }
    }

    private func oldAVI() throws -> URL {
        try make("old.avi", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=2", "-c:v", "mpeg4", "-bf", "2", "-g", "12"])
    }

    func testACopyOfAnOldAVIKeepsThePicturesInOrder() throws {
        let source = try oldAVI()
        let copy = try convert(source, "copy.mkv", .keepQuality, .matroska)
        let want = try pictures(source), got = try pictures(copy)
        XCTAssertGreaterThan(want.count, 45)
        XCTAssertEqual(got, want)
        let shown = try times(copy)
        XCTAssertEqual(shown, shown.sorted(), "players would show the pictures jumping back and forth")
    }

    func testAnOldAVIIsReencodedWithEveryPicture() throws {
        let source = try oldAVI()
        let made = try convert(source, "new.mp4", .appleH264, .mp4)
        XCTAssertEqual(try pictures(made).count, try pictures(source).count)
        XCTAssertEqual(try MediaProbe.probe(made).duration, 2, accuracy: 0.2)
        let cut = try convert(source, "cut.mp4", .appleH264, .mp4, from: 0.5, to: 1.5)
        XCTAssertEqual(try pictures(cut).count, 25, accuracy: 2)
    }

    func testAChainOfSongsCanBeCutAndCopiedWhole() throws {
        let one = try make("one.ogg", ["-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-c:a", "libopus"])
        let two = try make("two.ogg", ["-f", "lavfi", "-i", "sine=frequency=660:duration=3", "-c:a", "libopus"])
        let chain = out("chain.ogg")
        try (Data(contentsOf: one) + Data(contentsOf: two)).write(to: chain)
        let whole = try convert(chain, "whole.mka", .audioCopy, .mka)
        XCTAssertEqual(try MediaProbe.probe(whole).duration, 6, accuracy: 0.3, "the second song is squeezed")
        let cut = try convert(chain, "cut.mka", .audioCopy, .mka, from: 2, to: 5)
        XCTAssertEqual(try MediaProbe.probe(cut).duration, 3, accuracy: 0.4)
    }

    func testSoundThatChangesItsChannelsPartWayIsConverted() throws {
        var whole = Data()
        for (n, channels) in ["6", "2", "6", "2"].enumerated() {
            let part = try make("part\(n).ts", ["-f", "lavfi", "-i", "sine=duration=1.3:sample_rate=48000", "-ac", channels, "-c:a", "ac3", "-output_ts_offset", "\(Double(n) * 1.312)", "-f", "mpegts"])
            whole += try Data(contentsOf: part)
        }
        let source = out("switch.ts")
        try whole.write(to: source)
        let made = try convert(source, "switch.m4a", .audioAAC, .ipod)
        XCTAssertEqual(try MediaProbe.probe(made).duration, 5.2, accuracy: 0.6)
    }

    func testASongCanBeRecorded() throws {
        let source = try make("song.m4a", ["-f", "lavfi", "-i", "sine=duration=6", "-c:a", "aac"])
        let made = try convert(source, "rec.mkv", .keepQuality, .matroska, from: 1, to: 4)
        XCTAssertEqual(try MediaProbe.probe(made).duration, 3, accuracy: 0.4)
    }

    func testAShortClipOfAFilmWithFontsStopsWhereTheClipEnds() throws {
        let font = out("font.ttf")
        try Data(repeating: 1, count: 2000).write(to: font)
        let source = try make("fonts.mkv", ["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=25:duration=30", "-f", "lavfi", "-i", "sine=duration=30", "-attach", font.path,
                                            "-metadata:s:t", "mimetype=application/x-truetype-font", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-c:a", "aac"])
        XCTAssertNoThrow(try convert(source, "clip.mkv", .keepQuality, .matroska, from: 0, to: 2) { $0.simulatedReadFailureAfter = 900 }, "it read on to the end of the film")
    }

    /// An audio interface set to 96 kHz (a rate AAC does not have).
    func testAMicrophoneAbove48KilohertzIsRecorded() async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "fast", audioOnly: true)
        for i in 0..<100 {
            let sample = try XCTUnwrap(SyntheticMedia.audioSample(frames: 960, time: CMTime(value: CMTimeValue(i * 960), timescale: 96_000), rate: 96_000))
            recorder.liveSource(didOutputAudio: sample)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(300))
        let answered = expectation(description: "stop")
        nonisolated(unsafe) var made: URL?
        recorder.stop { if case .success(let summary) = $0 { made = summary.url }; answered.fulfill() }
        await fulfillment(of: [answered], timeout: 10)
        XCTAssertEqual(try MediaProbe.probe(try XCTUnwrap(made)).duration, 1, accuracy: 0.2)
    }

    func testRecordFromThirtySecondsAgoKeepsThemWhenNothingMoreArrives() throws {
        // FLV: no parser holds a last packet back that a Stop would flush out (live HLS between two pieces behaves the same).
        let file = try make("feed.flv", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=6", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-f", "flv"])
        let data = try Data(contentsOf: file)
        let server = try StubServer()
        defer { server.stop() }
        server.route("/live.flv") { _, conn in
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/x-flv\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            _ = conn.send(data)
            Thread.sleep(forTimeInterval: 15)   // the next piece does not come
            conn.close()
        }
        let folder = out("rec")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: server.base("/live.flv"), folder: folder, baseName: "kept")
        recorder.preRollSeconds = 30
        recorder.start()
        Thread.sleep(forTimeInterval: 3)
        recorder.beginRecording()
        Thread.sleep(forTimeInterval: 0.2)
        let result = try XCTUnwrap(recorder.stop(timeout: 10))
        let summary = try result.get()
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 3)
    }

    func testOneWildTimeDoesNotEmptyTheRewindBuffer() throws {
        let store = TimeShiftStore(folder: nil, maxSeconds: 60, maxBytes: 1 << 30)
        defer { store.close() }
        for n in 0..<250 { store.append(TimeShiftStoreTests.record(n)) }
        var wild = TimeShiftStoreTests.record(250)
        wild.isAnchor = false
        wild.time = 90_000
        store.append(wild)
        for n in 251..<500 { store.append(TimeShiftStoreTests.record(n)) }
        XCTAssertLessThan(store.readout().startTime, 1)
        XCTAssertEqual(store.readout().endTime, 19.96, accuracy: 0.1)
    }
}
