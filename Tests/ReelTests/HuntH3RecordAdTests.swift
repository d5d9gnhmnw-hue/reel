import XCTest
@testable import Reel

/// Hunt H3, after the check: a station that switches to an ad or a regional stretch on other track numbers (or another codec) and back.
final class HuntH3RecordAdTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("h3ad")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func stretch(_ name: String, seconds: Int, at offset: Int, audio: String = "aac", extra: [String] = []) throws -> Data {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds):sample_rate=48000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-pix_fmt", "yuv420p", "-c:a", audio, "-output_ts_offset", String(offset)] + extra + ["-f", "mpegts", "-y", url.path])
        return try Data(contentsOf: url)
    }

    /// 12 s of program, 8 s of something else, 12 s of program, one clock throughout.
    private func station(audio: String = "aac", movedTracks: Bool) throws -> URL {
        var all = try stretch("a.ts", seconds: 12, at: 0)
        all += try stretch("ad.ts", seconds: 8, at: 12, audio: audio, extra: movedTracks ? ["-mpegts_start_pid", "0x300", "-mpegts_pmt_start_pid", "0x1100"] : [])
        all += try stretch("b.ts", seconds: 12, at: 20)
        let url = scratch.appendingPathComponent("station.ts")
        try all.write(to: url)
        return url
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
    }

    private func pictures(_ url: URL) throws -> Int {
        let d = try Demuxer(url: url)
        let index = try XCTUnwrap(d.info.primaryVideo?.index)
        var n = 0
        while true {
            guard case .packet(let p) = d.readPacket() else { break }
            if p.streamIndex == index { n += 1 }
        }
        return n
    }

    private func record(_ source: URL, preRoll: Bool = false, label: String, expected: Int = 800) throws {
        let r = LiveRecorder(source: source, folder: folder, baseName: "rec")
        if preRoll { r.preRollSeconds = 30; r.beginAfterSourceSeconds = 17 }
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 40), "hang")
        guard case .success(let summary) = result else { return XCTFail("\(label): \(result)") }
        var total = 0
        var sound = 0.0
        for file in files {
            let n = try pictures(file)
            total += n
            let heard = try H3Media.soundSeconds(file, scratch: scratch)
            sound += heard
            let hole = try H3Media.longestPictureHole(file, scratch: scratch)
            print("H3 ad \(label): \(file.lastPathComponent) \(heard) s of sound, longest picture hole \(hole) s")
            XCTAssertLessThan(hole, 1, "\(label): \(file.lastPathComponent) has a gap in the picture")
            print("H3 ad \(label): \(file.lastPathComponent) \(n) pictures, \(try MediaProbe.probe(file).streams.map(\.codecName))")
        }
        print("H3 ad \(label): \(total) pictures of \(expected); \(summary.stoppedBecause ?? "no message")")
        XCTAssertGreaterThanOrEqual(total, expected - 10, "\(label): part of the broadcast was lost")
        XCTAssertGreaterThanOrEqual(sound, Double(expected) / 25 - 1, "\(label): sound was lost")
        XCTAssertEqual(summary.parts.count, files.count)
        XCTAssertTrue(summary.stoppedBecause?.contains("new part") == true, "\(label): \(summary.stoppedBecause ?? "nothing said")")
    }

    /// The same as an HLS playlist, one segment per stretch with a discontinuity between them; `clock` is where each segment's timestamps start.
    private func playlist(clocks: [Int]) throws -> URL {
        _ = try stretch("a.ts", seconds: 8, at: clocks[0])
        _ = try stretch("ad.ts", seconds: 8, at: clocks[1], extra: ["-mpegts_start_pid", "0x300", "-mpegts_pmt_start_pid", "0x1100"])
        _ = try stretch("b.ts", seconds: 8, at: clocks[2])
        let text = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:8\n"
            + ["a.ts", "ad.ts", "b.ts"].map { "#EXTINF:8.0,\n\($0)\n" }.joined(separator: "#EXT-X-DISCONTINUITY\n") + "#EXT-X-ENDLIST\n"
        let url = scratch.appendingPathComponent("station.m3u8")
        try Data(text.utf8).write(to: url)
        return url
    }

    func testAnAdOverHLSWithOneClockIsAllRecorded() throws { try record(try playlist(clocks: [0, 8, 16]), label: "hls", expected: 600) }
    func testAnAdOverHLSWithRestartedClocksIsAllRecorded() throws { try record(try playlist(clocks: [0, 0, 0]), label: "hls restarted", expected: 600) }

    /// Served once from an address that cannot be sought (so the extra track is only known when it starts), then held open.
    private func joinedByATrack(codec: String) throws {
        var all = try stretch("a.ts", seconds: 6, at: 0)
        let two = scratch.appendingPathComponent("two.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=6", "-f", "lavfi", "-i", "sine=d=6:sample_rate=48000", "-f", "lavfi", "-i", "sine=f=800:d=6:sample_rate=48000",
                       "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a:0", "aac", "-c:a:1", codec,
                       "-output_ts_offset", "6", "-f", "mpegts", "-y", two.path])
        all += try Data(contentsOf: two)
        let server = try StubServer()
        defer { server.stop() }
        let data = all
        let counter = StubServer.Counter()
        server.route("/joined.ts") { _, conn in
            if counter.next() == 1, conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") {
                var offset = 0
                while offset < data.count, conn.send(data[offset..<min(data.count, offset + 9400)]) { offset += 9400; Thread.sleep(forTimeInterval: 0.002) }
            }
            Thread.sleep(forTimeInterval: 8)
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/joined.ts"), folder: folder, baseName: "rec")
        r.start()
        Thread.sleep(forTimeInterval: 6)
        let result = try XCTUnwrap(r.stop(timeout: 12), "hang")
        guard case .success = result else { return XCTFail("\(codec): \(result)") }
        let n = try files.reduce(0) { $0 + (try pictures($1)) }
        print("H3 joined \(codec): \(files.count) files, \(n) pictures")
        for file in files { print("H3 joined \(codec) detail: \(file.lastPathComponent) \(try pictures(file)) pictures, \(try H3Media.soundSeconds(file, scratch: scratch)) s, \(try MediaProbe.probe(file).streams.map(\.codecName))") }
        print("H3 joined \(codec) detail: \(result)")
        XCTAssertEqual(files.count, 1, "\(codec): an extra track cut the recording into pieces")
        XCTAssertGreaterThanOrEqual(n, 290, codec)
        XCTAssertGreaterThanOrEqual(try H3Media.soundSeconds(try XCTUnwrap(files.first), scratch: scratch), 11, codec)
    }

    func testAnAC3TrackThatJoinsDoesNotCutTheRecording() throws { try joinedByATrack(codec: "ac3") }
    func testAnAACTrackThatJoinsDoesNotCutTheRecording() throws { try joinedByATrack(codec: "aac") }

    /// A second language joins at 8 s, an ad on other track numbers runs from 16 to 26 s, then the program returns with both languages.
    func testALanguageThatJoinedDoesNotGoIntoTheAdAndTheProgramKeepsItsSound() throws {
        func twoLanguages(_ name: String, seconds: Int, at offset: Int) throws -> Data {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds):sample_rate=48000",
                           "-f", "lavfi", "-i", "sine=f=800:d=\(seconds):sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-preset", "ultrafast",
                           "-g", "25", "-keyint_min", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-output_ts_offset", String(offset), "-f", "mpegts", "-y", url.path])
            return try Data(contentsOf: url)
        }
        let ad = scratch.appendingPathComponent("ad.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=10", "-f", "lavfi", "-i", "sine=f=2000:d=10:sample_rate=48000", "-c:v", "libx264",
                       "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-output_ts_offset", "16",
                       "-mpegts_start_pid", "0x300", "-mpegts_pmt_start_pid", "0x1100", "-f", "mpegts", "-y", ad.path])
        var all = try stretch("a.ts", seconds: 8, at: 0)
        all += try twoLanguages("two.ts", seconds: 8, at: 8)
        all += try Data(contentsOf: ad)
        all += try twoLanguages("back.ts", seconds: 12, at: 26)
        let server = try StubServer()
        defer { server.stop() }
        let data = all
        let counter = StubServer.Counter()
        server.route("/late.ts") { _, conn in
            if counter.next() == 1, conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") {
                var offset = 0
                while offset < data.count, conn.send(data[offset..<min(data.count, offset + 9400)]) { offset += 9400; Thread.sleep(forTimeInterval: 0.002) }
            }
            Thread.sleep(forTimeInterval: 8)
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/late.ts"), folder: folder, baseName: "rec")
        r.start()
        Thread.sleep(forTimeInterval: 6)
        let result = try XCTUnwrap(r.stop(timeout: 12), "hang")
        guard case .success(let summary) = result else { return XCTFail("\(result)") }
        for file in summary.parts {
            print("H3 late: \(file.lastPathComponent) \(try pictures(file)) pictures, \(try H3Media.soundSeconds(file, scratch: scratch)) s, \(Int(try H3Media.tone(file, track: 0, scratch: scratch))) Hz")
        }
        XCTAssertEqual(summary.parts.count, 3, "program, ad, program")
        guard summary.parts.count == 3 else { return }
        XCTAssertEqual(try H3Media.tone(summary.parts[1], track: 0, scratch: scratch), 2000, accuracy: 100, "the ad's part starts with the ad's own sound")
        let back = summary.parts[2]
        XCTAssertGreaterThanOrEqual(try H3Media.soundSeconds(back, scratch: scratch), 11, "the program's sound after the ad")
        let picture = try XCTUnwrap(H3Media.start(back, stream: "v:0", scratch: scratch))
        let sound = try XCTUnwrap(H3Media.start(back, stream: "a:0", scratch: scratch))
        XCTAssertLessThan(sound - picture, 0.5, "the sound is there from the start")
    }

    // MARK: A new part that cannot be started

    private func assertEndedCleanly(_ r: LiveRecorder, kept: URL, _ label: String) throws {
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 30), "hang")
        guard case .failure(let error) = result else { return XCTFail("\(label): \(result)") }
        print("H3 no new part \(label): \(error.localizedDescription)")
        XCTAssertTrue(error.localizedDescription.contains("saved"), "\(label): \(error.localizedDescription)")
        let left = try FileManager.default.contentsOfDirectory(atPath: kept.path).filter { !$0.hasPrefix(".") }
        XCTAssertEqual(left.count, 1, "\(label): \(left)")
        XCTAssertGreaterThanOrEqual(try pictures(kept.appendingPathComponent(try XCTUnwrap(left.first))), 150, label)
    }

    func testAnAdAfterTheFolderWasRenamedEndsTheRecordingWithoutACrash() throws {
        let a = try stretch("a.ts", seconds: 8, at: 0)
        let ad = try stretch("ad.ts", seconds: 8, at: 8, extra: ["-mpegts_start_pid", "0x300", "-mpegts_pmt_start_pid", "0x1100"])
        let server = try StubServer()
        defer { server.stop() }
        let from = folder!, to = scratch.appendingPathComponent("renamed", isDirectory: true)
        server.route("/ad.ts") { _, conn in
            if conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n"), conn.send(a[0..<a.count]) {
                Thread.sleep(forTimeInterval: 1.5)
                try? FileManager.default.moveItem(at: from, to: to)
                _ = conn.send(ad[0..<ad.count])
            }
            Thread.sleep(forTimeInterval: 5)
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/ad.ts"), folder: folder, baseName: "rec")
        r.start()
        try assertEndedCleanly(r, kept: to, "renamed folder")
    }

    func testAnAdWhoseFormatCannotBeStartedEndsTheRecordingWithoutACrash() throws {
        var all = try stretch("a.ts", seconds: 8, at: 0)
        all += try stretch("ad.ts", seconds: 8, at: 8, audio: "libopus")
        let url = scratch.appendingPathComponent("opus.ts")
        try all.write(to: url)
        let r = LiveRecorder(source: url, folder: folder, baseName: "rec")
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 30), "hang")
        print("H3 opus ad: \(result), \(files.map(\.lastPathComponent))")
        for file in files { XCTAssertGreaterThan(try pictures(file), 0, "an empty part was left: \(file.lastPathComponent)") }
        XCTAssertGreaterThanOrEqual(try files.reduce(0) { $0 + (try pictures($1)) }, 150)
        if case .failure(let error) = result { XCTAssertTrue(error.localizedDescription.contains("saved"), error.localizedDescription) }
    }

    func testAFolderThatIsMissingAtTheStartFailsWithoutACrash() throws {
        let url = scratch.appendingPathComponent("plain.ts")
        try stretch("a.ts", seconds: 2, at: 0).write(to: url)
        let r = LiveRecorder(source: url, folder: scratch.appendingPathComponent("not there", isDirectory: true), baseName: "rec")
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 20), "hang")
        guard case .failure = result else { return XCTFail("\(result)") }
    }

    func testAnAdOnOtherTrackNumbersAndBackIsAllRecorded() throws { try record(try station(movedTracks: true), label: "moved") }
    func testAnAdInAnotherSoundFormatAndBackIsAllRecorded() throws { try record(try station(audio: "ac3", movedTracks: false), label: "codec") }
    func testRecordFromEarlierPressedDuringAnAdOnOtherNumbersSavesWhatWasKept() throws { try record(try station(movedTracks: true), preRoll: true, label: "kept moved") }
    func testRecordFromEarlierPressedDuringAnAdInAnotherFormatSavesWhatWasKept() throws { try record(try station(audio: "ac3", movedTracks: false), preRoll: true, label: "kept codec") }
}
