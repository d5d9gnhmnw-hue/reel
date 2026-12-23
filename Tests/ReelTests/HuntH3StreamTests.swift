import XCTest
@testable import Reel

/// Hunt H3: recording a live stream while the viewer has rewound, and what a recording holds after the server swaps its content.
@MainActor
final class HuntH3StreamTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer!
    private var folder: URL!
    private var savedPreRoll = 0.0

    override func setUpWithError() throws {
        scratch = try X5.scratch("h3stream")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = scratch.appendingPathComponent("shift", isDirectory: true)
        server = try StubServer()
    }

    override func tearDownWithError() throws {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        try? FileManager.default.removeItem(at: scratch)
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: A broadcast: every connection joins at the live position

    private func make(_ name: String, seconds: Int, audio: String = "aac", video: String = "libx264", extra: [String] = []) throws -> Data {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds):sample_rate=48000",
                       "-c:v", video, "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-pix_fmt", "yuv420p", "-c:a", audio] + extra + ["-f", "mpegts", "-y", url.path])
        return try Data(contentsOf: url)
    }

    private func broadcast(_ path: String, data: Data, seconds: Double) {
        let began = Date()
        let rate = Double(data.count) / seconds
        server.route(path) { _, conn in
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = Int(Date().timeIntervalSince(began) * rate) / 188 * 188
            while offset < data.count {
                // Never ahead of the broadcast clock.
                let due = Double(offset) / rate
                let wait = due - Date().timeIntervalSince(began)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                let end = min(data.count, offset + 1880)
                if !conn.send(data[offset..<end]) { break }
                offset = end
            }
            conn.close()
        }
    }

    private func videoSizes(_ url: URL) throws -> [Int] {
        let d = try Demuxer(url: url)
        let index = try XCTUnwrap(d.info.primaryVideo?.index)
        var sizes: [Int] = []
        while true {
            guard case .packet(let p) = d.readPacket() else { break }
            if p.streamIndex == index { sizes.append(Int(p.pointer.pointee.size)) }
        }
        return sizes
    }

    /// Where in the source (seconds) the recording's first pictures are.
    private func sourceStart(of recording: [Int], in source: [Int]) throws -> Double {
        let n = min(30, recording.count)
        var best = (errors: Int.max, at: 0)
        for k in 0...max(0, source.count - n) {
            var errors = 0
            for i in 0..<n where source[k + i] != recording[i] { errors += 1 }
            if errors < best.errors { best = (errors, k) }
        }
        XCTAssertLessThanOrEqual(best.errors, 3, "the recording's pictures are not from the source")
        return Double(best.at) / 25
    }

    private func openRewound() throws -> (model: PlayerModel, source: [Int], began: Date) {
        let data = try make("live.ts", seconds: 60)
        let sourceURL = scratch.appendingPathComponent("live.ts")
        let sizes = try videoSizes(sourceURL)
        let began = Date()
        broadcast("/live.ts", data: data, seconds: 60)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(server.base("/live.ts"), autoplay: true)
        spin(40) { model.status == .ready && model.displayTime > 11 }
        XCTAssertEqual(model.status, .ready)
        XCTAssertNotNil(model.liveTimeline)
        model.seek(to: 2)
        spin(5) { model.secondsBehindLive > 6 && model.displayTime < 6 }
        XCTAssertGreaterThan(model.secondsBehindLive, 6, "rewound")
        return (model, sizes, began)
    }

    func testRecordWhileRewoundRecordsTheLiveBroadcastAndSaysSo() throws {
        let (model, source, began) = try openRewound()
        defer { model.shutdown(); spin(0.5) }
        ExportPreferences.shared.chooseRecordingFolder(folder)
        let pressed = Date().timeIntervalSince(began)
        let registry = RecordingRegistry.shared
        registry.start(model)
        spin(8) { registry.isRecording(model) }
        let message = model.hud?.text ?? ""
        spin(4)
        XCTAssertTrue(registry.isRecording(model))
        XCTAssertEqual(registry.session(for: model)?.kind, .live, "a live stream is recorded as it arrives, not cut from the rewound position")
        registry.stop(model)
        spin(15) { !registry.isRecording(model) }
        let file = try XCTUnwrap(files.first)
        let sizes = try videoSizes(file)
        let start = try sourceStart(of: sizes, in: source)
        let length = Double(sizes.count) / 25
        print(String(format: "H3 rewound record: pressed at broadcast %.1f s, viewer at %.1f s, file starts at %.1f s, %.1f s long; message: %@", pressed, model.displayTime, start, length, message))
        XCTAssertEqual(start, pressed, accuracy: 2.5, "it starts at the live picture")
        XCTAssertEqual(length, 4, accuracy: 2.5)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("live"), "a viewer who has rewound must be told that the live picture is recorded, not the one on screen: \(message)")
    }

    func testLastThirtySecondsWhileRewoundHoldsTheLiveBroadcast() throws {
        let (model, source, began) = try openRewound()
        defer { model.shutdown() }
        let recordings = BackgroundRecordings()
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        let joined = Date().timeIntervalSince(began)
        let address = server.base("/live.ts")
        Task { let why = await recordings.keepLastSeconds(address); XCTAssertNil(why) }
        spin(5)
        XCTAssertTrue(recordings.recordKept())
        spin(2)
        recordings.stopAll()
        spin(20) { !recordings.isActive }
        let file = try XCTUnwrap(files.first)
        let sizes = try videoSizes(file)
        let start = try sourceStart(of: sizes, in: source)
        let length = Double(sizes.count) / 25
        print(String(format: "H3 last-30 while rewound: joined at %.1f s, file starts at %.1f s, %.1f s long", joined, start, length))
        XCTAssertEqual(start, joined, accuracy: 2.5)
        XCTAssertEqual(length, 7, accuracy: 2.5)
        XCTAssertGreaterThan(model.secondsBehindLive, 6, "recording did not move the viewer")
    }

    // MARK: A server that swaps its content

    /// Connection 1 drops half way through `a`; the second is `b` from its start and then stays open and quiet.
    private func swap(_ path: String, a: Data, b: Data) {
        let counter = StubServer.Counter()
        server.route(path) { _, conn in
            let number = counter.next()
            let data = number == 1 ? a : b
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = 0
            while number <= 2, offset < data.count {
                if number == 1, offset >= data.count / 2 { conn.drop(); return }
                let end = min(data.count, offset + 9400)
                if !conn.send(data[offset..<end]) { break }
                offset = end
                Thread.sleep(forTimeInterval: 0.002)
            }
            Thread.sleep(forTimeInterval: 8)
            conn.close()
        }
    }

    private func pictures(_ url: URL) throws -> (count: Int, errors: [Substring]) {
        let log = scratch.appendingPathComponent("decode.log")
        let count = scratch.appendingPathComponent("frames.log")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", file(url)]
        FileManager.default.createFile(atPath: log.path, contents: nil)
        FileManager.default.createFile(atPath: count.path, contents: nil)
        p.standardError = try FileHandle(forWritingTo: log)
        p.standardOutput = try FileHandle(forWritingTo: count)
        try p.run(); p.waitUntilExit()
        let errors = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
        let text = (try? String(contentsOf: count, encoding: .utf8)) ?? ""
        return (Int(text.prefix(while: \.isNumber)) ?? 0, errors)
    }

    private func file(_ url: URL) -> String { url.path }

    /// Records the swapping stream until the server goes quiet, stops, and checks what was left: the old program in the first file, the new
    /// one (in `codec`) in a second, and a message that says so. The first file must decode cleanly. The second may begin between two key
    /// pictures (the change is often seen a few pictures after the new program's first), so it is held to the pictures that can be shown:
    /// all but about a second of them.
    private func recordSwap(a: Data, b: Data, label: String, codec: String) throws {
        swap("/swap.ts", a: a, b: b)
        let r = LiveRecorder(source: server.base("/swap.ts"), folder: folder, baseName: "rec")
        r.start()
        spin(6)
        let result = try XCTUnwrap(r.stop(timeout: 12), "hang")
        var frames: [String: Int] = [:]
        var sound: [String: Double] = [:]
        for url in files {
            sound[url.lastPathComponent] = try H3Media.soundSeconds(url, scratch: scratch)
            let (count, errors) = try pictures(url)
            let info = try MediaProbe.probe(url)
            print("H3 swap \(label): \(url.lastPathComponent) streams \(info.streams.map(\.codecName)) duration \(info.duration) pictures \(count) decode errors \(errors.count) \(errors.prefix(3))")
            if url.lastPathComponent == "rec.ts" { XCTAssertLessThan(errors.count, 15, "\(label): the first file is broken") }
            frames[url.lastPathComponent] = count
        }
        print("H3 swap \(label): ended \(result)")
        switch result {
        case .failure(let e): XCTFail("\(label): \(e.localizedDescription)")
        case .success(let s):
            XCTAssertTrue(s.stoppedBecause?.contains("new part") == true, "\(label): \(s.stoppedBecause ?? "no message")")
            XCTAssertEqual(s.parts.count, files.count, label)
        }
        XCTAssertEqual(files.count, 2, label)
        let last = folder.appendingPathComponent("rec part 02.ts")
        XCTAssertTrue(try MediaProbe.probe(last).streams.map(\.codecName).contains(codec), "\(label): the new program is in the new part")
        // About 100 pictures of the first program and 200 of the second.
        XCTAssertGreaterThan(frames["rec.ts"] ?? 0, 85, "\(label): the first program was lost")
        XCTAssertGreaterThan(frames["rec part 02.ts"] ?? 0, 160, "\(label): the new program was lost")
        print("H3 swap \(label): sound \(sound)")
        XCTAssertGreaterThan(sound["rec.ts"] ?? 0, 3.3, "\(label): the first program's sound was lost")
        XCTAssertGreaterThan(sound["rec part 02.ts"] ?? 0, 7, "\(label): the new program's sound was lost")
    }

    func testASoundCodecSwapGoesOnInANewPart() throws {
        let a = try make("a.ts", seconds: 8), b = try make("b.ts", seconds: 8, audio: "ac3")
        try recordSwap(a: a, b: b, label: "sound", codec: "ac3")
    }

    func testAPictureCodecSwapGoesOnInANewPart() throws {
        let a = try make("a.ts", seconds: 8), b = try make("b.ts", seconds: 8, video: "libx265")
        try recordSwap(a: a, b: b, label: "picture", codec: "hevc")
    }

    func testTracksThatMoveToOtherNumbersAreRecordedInANewPart() throws {
        let a = try make("a.ts", seconds: 8), b = try make("b.ts", seconds: 8, extra: ["-mpegts_start_pid", "0x300", "-mpegts_pmt_start_pid", "0x1100"])
        try recordSwap(a: a, b: b, label: "pids", codec: "h264")
    }
}
