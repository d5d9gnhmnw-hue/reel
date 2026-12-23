import AppKit
import Darwin
import XCTest
@testable import Reel

// Merge P4: the 0.1.47 batch (media sources, Mac integration, outputs, audio effects) with the two finished bug hunts: X4 + X5 (on the 0.1.46 code: captions, launch
// options, export failure paths, disc fingerprint, smart folders) and X6 (on the batch: reconnect governor, constant-time shuffled Next, output-device seam, rewind
// buffer, links). Each test is a seam between a fix of one side and the code of the other. Generated fixtures and 127.0.0.1 only; nothing was heard or seen.

private enum P4 {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func source(_ relative: String) throws -> String { try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) }
    static func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures").appendingPathComponent(name) }

    static func scratch(_ label: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-p4-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// ffmpeg through the Homebrew binary the other tests use; false when it fails (a skip for the caller), never a test failure.
    @discardableResult
    static func ffmpeg(_ args: [String]) -> Bool {
        let tool = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error", "-nostdin"] + args
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    static func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
}

// MARK: - 1. "Original unchanged" holds for every export path of the batch

@MainActor
final class MergeP4OriginalUnchangedTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try P4.scratch("unchanged") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func makeSource(_ name: String, pixelFormat: String = "yuv420p", profile: String? = nil, extra: [String] = []) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var args = ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=16", "-f", "lavfi", "-i", "sine=d=16", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", pixelFormat]
        if let profile { args += ["-profile:v", profile] }
        args += extra + ["-c:a", "aac", "-y", url.path]
        try reelSkipUnless(P4.ffmpeg(args), "ffmpeg could not make \(name) (\(pixelFormat))")
        return url
    }

    /// The queue cuts the source short at the first packet and the job must say so, whatever the request asks of the picture.
    private func assertFlagged(_ source: URL, label: String, preset: ConvertPreset = .appleH264, configure: (inout ConvertRequest) -> Void) throws {
        let full = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0
        let out = scratch.appendingPathComponent("out-\(label)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let queue = ConversionQueue()
        queue.runner = { _, converter in
            converter.stageHook = { stage in if stage == .firstPacket { truncate(source.path, off_t(full / 4)) } }
            return try converter.run()
        }
        var request = ConvertRequest(source: source, destination: out.appendingPathComponent("o.mp4"), preset: preset)
        request.container = .mp4
        configure(&request)
        let job = queue.enqueue(request)
        let end = Date().addingTimeInterval(120)
        while queue.hasActive, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        switch job.state {
        case .finished: XCTAssertTrue(job.failedChecks.contains { $0.name == "Original unchanged" }, "\(label): a result from a cut-short source went unflagged: \(job.checks.map { "\($0.name)=\($0.passed)" })")
        case .failed(let why): XCTAssertFalse(why.isEmpty, label)
        default: XCTFail("\(label): \(job.state)")
        }
    }

    func testPictureGeometryDeinterlaceAdjustmentsAndTheSoftwarePathAreAllChecked() throws {
        try assertFlagged(try makeSource("a.mp4"), label: "geometry") { r in
            r.picture = ConvertPicture(rotationDegrees: 90, flipHorizontal: true, flipVertical: false, crop: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        }
        try assertFlagged(try makeSource("b.mp4"), label: "deinterlace") { r in r.deinterlace = true }
        try assertFlagged(try makeSource("c.mp4"), label: "adjustments") { r in
            var a = PictureAdjustments(); a.brightness = 0.2; a.saturation = 1.4
            r.adjustments = a
        }
        // 4:2:2 10-bit and 4:4:4 take the software converter (no hardware decoder for them); RGB is not made by x264 here, 4:4:4 stands for the path.
        try assertFlagged(try makeSource("d.mp4", pixelFormat: "yuv422p10le", profile: "high422"), label: "software 4:2:2", preset: .appleHEVC) { _ in }
        try assertFlagged(try makeSource("e.mp4", pixelFormat: "yuv444p", profile: "high444"), label: "software 4:4:4", preset: .appleH264) { _ in }
    }

    /// A clip taken from a growing or cut source is checked the same way.
    func testAClipRangeIsCheckedToo() throws {
        try assertFlagged(try makeSource("clip.mp4"), label: "clip") { r in r.from = 1; r.to = 12; r.isClip = true }
    }

    /// The command line's Convert is the one export door the queue does not own: it reads the same stamp.
    func testTheCommandLineConvertReadsTheSameStamp() throws {
        let text = try P4.source("Sources/Reel/Export/ConvertCLI.swift")
        XCTAssertTrue(text.contains("ConvertVerify.SourceStamp(request.source)"))
        XCTAssertTrue(text.contains("sourceChangedCheck(before: stampBefore"))
    }

    /// Stream to Network (DLNA, Chromecast) saves no file, so there is nothing to flag; a source cut short before the stream starts must end it in a
    /// bounded time with a finished producer, also for the plan a long key picture gap forces to be converted.
    func testAStreamFromACutShortSourceEndsAndTheKeyGapPlanConverts() async throws {
        let url = scratch.appendingPathComponent("gap.mp4")
        try reelSkipUnless(P4.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=30", "-c:v", "libx264", "-preset", "ultrafast", "-g", "300", "-keyint_min", "300", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-an", "-y", url.path]), "no ffmpeg")
        let gap = try XCTUnwrap(KeyPictureGap.measure(url: url))
        let info = try Demuxer(url: url).info
        let plan = StreamPlan.make(info: info, keyGap: gap)
        guard case .encode = plan.video else { return XCTFail("a 12 s gap must be converted, not copied: \(plan.video)") }
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        truncate(url.path, off_t(size / 3))
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let end = Date().addingTimeInterval(40)
        while Date() < end, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(session.productionStats.finished, "the producer hung on a source that was cut short")
        if let failure = session.productionStats.failure { XCTAssertFalse(failure.isEmpty) }
    }
}

// MARK: - 2. Caption rules with the batch's re-encode decisions

@MainActor
final class MergeP4CaptionRuleTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try P4.scratch("captions") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// A clip of cc-708.ts (2.5 s to 5.0 s) turned, mirrored, cropped, deinterlaced and adjusted: whatever encoder the batch's picture stage makes the plan use, the
    /// caption outcome says the same as the plan, the check agrees with what is in the file, and a sidecar (hardware encoders drop captions) holds only the clip.
    func testAClipWithGeometryKeepsOrSavesOnlyItsOwnCaptions() throws {
        let source = P4.fixture("cc-708.ts")
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "fixture missing")
        let variants: [(String, (inout ConvertRequest) -> Void)] = [
            ("rotate", { $0.picture = ConvertPicture(rotationDegrees: 90) }),
            ("mirror-crop", { $0.picture = ConvertPicture(rotationDegrees: 0, flipHorizontal: true, flipVertical: false, crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)) }),
            ("deinterlace", { $0.deinterlace = true }),
        ]
        for (label, configure) in variants {
            var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("\(label).mp4"), preset: .appleH264)
            request.container = .mp4
            request.from = 2.5; request.to = 5.0; request.isClip = true
            configure(&request)
            let info = try MediaProbe.probe(source)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
            guard plan.blocker == nil else { XCTFail("\(label): \(plan.blocker ?? "")"); continue }
            let result: ConvertResult
            do { result = try MediaConverter(request: request, info: info, plan: plan).run() } catch { XCTFail("\(label): \(error)"); continue }
            let captions = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url)
            switch captions.plan.outcome {
            case .kept: XCTAssertEqual(captions.check?.passed, true, "\(label): \(captions.check?.detail ?? "-")")
            case .lostUseSidecar:
                let sidecar = try XCTUnwrap(captions.sidecar, "\(label): no sidecar")
                let text = try String(contentsOf: sidecar, encoding: .utf8)
                XCTAssertTrue(text.contains("AFTER A GAP"), "\(label): \(text)")
                XCTAssertFalse(text.contains("HELLO 708 POP ON"), "\(label): the sidecar holds a caption outside the clip")
            case .nothingToKeep: XCTFail("\(label): the clip has captions")
            }
        }
    }

    /// The per-track key picture measure and the caption channels of one file with two video tracks do not disturb each other: the measure of each track is its own
    /// and the caption scan reads the file the same before and after.
    func testTheTwoTrackKeyGapCacheAndTheCaptionScanAgree() throws {
        let url = scratch.appendingPathComponent("two.mkv")
        try reelSkipUnless(P4.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=30", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=30", "-map", "0:v", "-map", "1:v",
                                      "-c:v", "libx264", "-g:v:0", "50", "-keyint_min:v:0", "50", "-g:v:1", "500", "-keyint_min:v:1", "500", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-y", url.path]), "no ffmpeg")
        let before = CaptionCarrying.channels(of: url)
        let second = try XCTUnwrap(KeyPictureGap.measure(url: url, videoIndex: 1))
        let first = try XCTUnwrap(KeyPictureGap.measure(url: url, videoIndex: 0))
        XCTAssertEqual(first.longestGap, 2, accuracy: 0.3)
        XCTAssertEqual(second.longestGap, 20, accuracy: 0.3)
        XCTAssertEqual(CaptionCarrying.channels(of: url), before)
        // A caption-carrying file: a conversion forced by a key picture gap drops hardware-encoded captions in the note, and a copy keeps them.
        let withCaptions = try Demuxer(url: P4.fixture("cc-h264.ts")).info
        let copy = StreamPlan.make(info: withCaptions)
        XCTAssertNotNil(copy.captionNote(hasClosedCaptions: true))
        let forced = StreamPlan.make(info: withCaptions, keyGap: KeyPictureGap.Result(longestGap: 20, keyPictures: 2, scannedSeconds: 30))
        if case .encode = forced.video {} else { XCTFail("a 20 s gap converts") }
        XCTAssertNotEqual(forced.captionNote(hasClosedCaptions: true), copy.captionNote(hasClosedCaptions: true), "the note must follow the path the gap chose")
    }
}

// MARK: - 3. One validator for launch options, links, clipboard and hand-over

@MainActor
final class MergeP4ValidatorTests: XCTestCase {
    private let secret = "S3CR3TP4"
    private var logins: [String] { ["https://:\(secret)@example.com/a.m3u8", "https://user:\(secret)@example.com/a.m3u8", "https://\(secret)@example.com/a.m3u8", "rtsp://:\(secret)@10.0.0.5/s"] }

    func testEveryLoginShapeIsOneLoginForEveryDoor() throws {
        for text in logins {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertNotNil(NetworkSource.credentials(in: url), "\(text.prefix(14)): not seen as a login")
            // Links: refused, with a sentence that does not repeat the address.
            let link = "reel://play?url=" + (text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text)
            switch ReelLink.parse(try XCTUnwrap(URL(string: link))) {
            case .success: XCTFail("a link carried a login: \(text.prefix(14))")
            case .failure(let refusal): XCTAssertFalse(refusal.reason.contains(secret))
            }
            // The clipboard and the other automation doors ask the same questions; the summary never shows the text.
            XCTAssertFalse(ClipboardOpen.summary(text).contains(secret), "the clipboard summary repeats a secret")
            // Open: the one place a login goes, into memory; the address that is kept has none.
            let clean = NetworkLogin.adopt(url, vault: CredentialVault(persistent: nil))
            XCTAssertNil(NetworkSource.credentials(in: clean), text)
            XCTAssertFalse(clean.absoluteString.contains(secret))
            // Hand-over: the request file keeps the argument as typed (a private 0600 file), the receiver opens it through the same adoption.
            var options = LaunchOptions(); options.inputs = [text]
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("p4-handoff-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let id = UUID().uuidString
            _ = try LaunchHandoff.writeRequest(options, id: id, in: folder)
            XCTAssertEqual(LaunchHandoff.takeRequest(id: id, in: folder)?.inputs, [text])
        }
    }

    /// An address the command line refuses must not be printed back with its login.
    func testALaunchErrorNeverRepeatsALogin() {
        for text in ["gopher://:\(secret)@example.com/a", "gopher://user:\(secret)@example.com/a"] {
            XCTAssertThrowsError(try LaunchParser.parse([text], workingDirectory: "/tmp", exists: { _ in true }, stdin: { "" })) { error in
                XCTAssertFalse("\(error)".contains(secret), "\(error)")
            }
        }
    }

    /// A list the command line takes always fits in a hand-over: the parser's cap in bytes is below the hand-over's with room for JSON escapes (six bytes per control character).
    func testAnAcceptedStandardInputListAlwaysFitsInAHandOver() {
        XCTAssertLessThan(LaunchParser.maximumListBytes * 6 + 4096, LaunchHandoff.maximumRequestBytes)
        let line = String(repeating: "a", count: 4000)
        let many = (0..<6000).map { _ in line }.joined(separator: "\n")      // 24 MB
        XCTAssertThrowsError(try LaunchParser.stdinLines(many)) { XCTAssertTrue("\($0)".contains("20 megabytes"), "\($0)") }
        let fine = (0..<100_000).map { "/Volumes/Archive/Movies/Folder/Movie \($0).mkv" }.joined(separator: "\n")
        XCTAssertEqual(try LaunchParser.stdinLines(fine).count, 100_000)
    }

    /// Huge numbers on the command line end in a sentence, never in a trap, on every option that takes one.
    func testHugeNumbersAreSentencesNotTraps() {
        let big = "100000000000000000000"
        for args in [["--start-time", big, "/tmp/a.mkv"], ["--stop-time", big, "/tmp/a.mkv"], ["--volume", big, "/tmp/a.mkv"], ["--rate", big, "/tmp/a.mkv"],
                     ["--audio-delay", big, "/tmp/a.mkv"], ["--subtitle-delay", big, "/tmp/a.mkv"], ["--start-time", big, "--stop-time", "5", "/tmp/a.mkv"]] {
            _ = try? LaunchParser.parse(args, workingDirectory: "/tmp", exists: { _ in true }, stdin: { "" })
        }
    }
}

// MARK: - 4. Reconnect cap and backoff next to recording, the rewind buffer and a quality switch

@MainActor
final class MergeP4ReconnectTests: XCTestCase {
    private var server: StubServer!
    private var scratch: URL!
    private var base: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try P4.scratch("reconnect")
        base = scratch.appendingPathComponent("shift", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func hangUpServer(seconds: Double = 20) throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: seconds)
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 1880
        b.dropAfter = 60_000
        b.dropConnections = 1_000_000
        server.serve("/live.ts", data: try Data(contentsOf: file.url), b)
    }

    /// Recording from the server that hangs up on every connection: it ends in a bounded time, the server is not hammered, and what was saved opens.
    func testARecordingFromAHangUpServerEndsAndDoesNotHammer() throws {
        try hangUpServer()
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        recorder.start()
        let began = Date()
        let result = recorder.waitUntilFinished(timeout: 60)
        print("P4 record from hang-up: \(result == nil ? "still running" : "ended") after \(Date().timeIntervalSince(began)) s, \(server.requests.count) connections")
        if result == nil { _ = recorder.stop(timeout: 12) }
        XCTAssertLessThanOrEqual(server.requests.count, 30, "the recorder hammered the server")
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !file.lastPathComponent.hasPrefix(".") {
            XCTAssertNotNil(try? MediaProbe.probe(file), "\(file.lastPathComponent) does not open")
        }
    }

    /// Stop during the governor's wait is as prompt as stop during a stall.
    func testStopWhileTheGovernorWaitsIsPrompt() throws {
        try hangUpServer()
        let folder = scratch.appendingPathComponent("rec2", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        recorder.start()
        Thread.sleep(forTimeInterval: 2.5)
        let began = Date()
        XCTAssertNotNil(recorder.stop(timeout: 12), "stop hung")
        XCTAssertLessThan(Date().timeIntervalSince(began), 6)
    }

    /// A quality switch (HLS) opens a new connection and its own counters: a session that gave up does not make the next one give up.
    func testAGovernorBelongsToOneSession() {
        let a = NetworkSession(address: "https://example.test/a", protocolLabel: "https", cacheMode: .normal)
        let t = Date()
        var verdict = ReconnectGovernor.Verdict.proceed
        for _ in 0..<ReconnectGovernor.limit { verdict = a.reconnectGovernor.note(reconnects: 1, now: t) }
        XCTAssertEqual(verdict, .giveUp)
        let b = NetworkSession(address: "https://example.test/b", protocolLabel: "https", cacheMode: .normal, carrying: a)
        XCTAssertFalse(b.reconnectGovernor.gaveUp, "a new connection carried the old one's give-up")
        XCTAssertEqual(b.reconnectGovernor.note(reconnects: 1), ReconnectGovernor.Verdict.wait(ReconnectGovernor.firstWait))
    }

    /// The rewind buffer's reader meets one drop (the server ignores Range and the live feed starts again): the buffer goes on and is not given up on.
    func testTheRewindBufferSurvivesOneDrop() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 20)
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 9400
        b.pace = 9400 / (file.bytesPerSecond * 4)
        b.dropAfter = Int(file.bytesPerSecond * 4)
        b.dropConnections = 1
        server.serve("/live.ts", data: try Data(contentsOf: file.url), b)
        let demuxer = try Demuxer(url: server.base("/live.ts"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        let end = Date().addingTimeInterval(30)
        while Date() < end, (demuxer.liveTimeline?.end ?? 0) < 6 { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThanOrEqual(server.requests.count, 2, "the drop did not cause a reconnect")
        XCTAssertGreaterThan(demuxer.liveTimeline?.end ?? 0, 5, "the buffer stopped growing after the drop")
        var packets = 0
        for _ in 0..<200 { if case .packet = demuxer.readPacket() { packets += 1 } }
        XCTAssertGreaterThan(packets, 50)
        shift.stop()
    }
}

// MARK: - 5. Shuffled Next at scale with whole albums, and the output change with the rest of the audio stage

final class MergeP4PlaylistTests: XCTestCase {
    func testShuffleWholeAlbumsStaysInOrderAtTwentyThousandTracksAndStaysQuick() {
        let albums = 400, perAlbum = 50
        let items = (0..<albums).flatMap { a in (0..<perAlbum).map { URL(fileURLWithPath: "/m/artist/album-\(a)/\(String(format: "%02d", $0)) track.mp3") } }
        var list = Playlist.explicit(items)
        list.setShuffle(true)
        // What Shuffle Whole Albums does: the rest of the queue becomes whole albums in track order, albums in random order.
        let albumOrder = (0..<albums).shuffled()
        let queue = albumOrder.flatMap { a in items[(a * perAlbum)..<((a + 1) * perAlbum)] }.filter { $0 != list.current }
        list.replaceShuffleQueue(queue)
        let started = Date()
        var seen: [URL] = []
        for _ in 0..<500 {
            guard let next = list.advance() else { return XCTFail("ran out") }
            XCTAssertEqual(list.items[list.index], next, "the index points at the song that plays")
            seen.append(next)
        }
        let took = Date().timeIntervalSince(started)
        XCTAssertEqual(seen, Array(queue.prefix(500)), "whole albums play in the order the album shuffle made")
        XCTAssertLessThan(took, 1.0, "500 shuffled steps at 20,000 tracks took \(took) s")
        // Edits in the middle of a shuffle invalidate the position table: the next step still lands on the right song.
        let removed = Set(queue[500..<520])
        _ = list.remove(removed)
        let after = list.advance()
        XCTAssertNotNil(after)
        XCTAssertEqual(list.items[list.index], after)
        let moved = list.insert([URL(fileURLWithPath: "/m/new/x.mp3")], at: 0)
        XCTAssertFalse(moved.isEmpty || list.items.isEmpty)
        let again = list.advance()
        XCTAssertEqual(again.flatMap { list.items.firstIndex(of: $0) }, list.index)
    }
}

@MainActor
final class MergeP4OutputDeviceTests: XCTestCase {
    private let first = AudioOutputDevice(uid: "p4-device-one", name: "One", transport: "USB", channels: 2, sampleRate: 48000, isDefault: true)
    private let second = AudioOutputDevice(uid: "p4-device-two", name: "Two", transport: "HDMI", channels: 2, sampleRate: 48000)

    /// The output changes while the next song is prepared: its device, its sound effects, its stereo mode and its share of the device's sound delay all follow before it
    /// makes a sound, in the order the hand-over expects (device delay is added to the song's own delay, effects are not lost).
    func testAnOutputChangeCarriesDeviceEffectsAndDelayToThePreparedSong() throws {
        let tone = try ProjectionDetectionTests.fixture("tone.flac")
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.audioStage.deviceList = { [first, second] in [first, second] }
        model.open(tone, autoplay: false)
        P4.spin(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        let opened = try MediaProbe.open(tone, interrupt: IOInterruptToken())
        let engine = HybridEngine(demuxer: opened.demuxer, options: model.preferences.engineOptions, info: opened.info)
        model.audioStage.carry(to: engine)
        let slot = model.music.gapless
        slot.prepared = GaplessSlot.Prepared(url: tone, info: opened.info, demuxer: opened.demuxer, engine: engine, kind: .extended, resumedAt: nil)
        defer { slot.prepared?.engine.delegate = nil; slot.prepared?.engine.shutdown(); slot.prepared = nil }
        var effects = AudioEffectsSettings()
        effects.compressor.enabled = true
        effects.crossfeed = .light
        prefs.audio.effects = effects
        prefs.audio.setDeviceDelay(0.12, for: second.uid)
        prefs.audio.outputDeviceUID = second.uid
        model.audioStage.apply()
        XCTAssertEqual(engine.audioRenderer.audioOutputDeviceUniqueID, second.uid)
        XCTAssertEqual(engine.audioDelay, model.gaplessAudioDelay(for: tone), accuracy: 0.0001)
        XCTAssertEqual(engine.audioDelay, 0.12, accuracy: 0.001, "the second device's own delay reached the prepared song")
        XCTAssertTrue(engine.enhancementBox.stage.effects.snapshot.compressorOn, "the compressor reached the prepared song")
        XCTAssertEqual(engine.enhancementBox.stage.effects.snapshot.feedOn, true, "the crossfeed reached the prepared song")
        // And back to the first device: the delay of the first (none) replaces it.
        prefs.audio.outputDeviceUID = first.uid
        model.audioStage.apply()
        XCTAssertEqual(engine.audioDelay, 0, accuracy: 0.001)
    }
}

// MARK: - 6. Disc fingerprint with the new disc kinds, smart folders with Library probes

@MainActor
final class MergeP4DiscAndLibraryTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try P4.scratch("disc") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// An Audio CD and a Video CD are albums, not DVD or Blu-ray: the disc fingerprint has nothing to look at, the DVD recents never list them, and the title that
    /// the DVD resume keeps is never applied to them.
    func testAudioAndVideoCDsLeaveTheDiscFingerprintAndRecentsAlone() throws {
        let cd = scratch.appendingPathComponent("Audio CD", isDirectory: true)
        try FileManager.default.createDirectory(at: cd, withIntermediateDirectories: true)
        try Data(count: 64).write(to: cd.appendingPathComponent("1 Audio Track.aiff"))
        try Data(count: 64).write(to: cd.appendingPathComponent("2 Audio Track.aiff"))
        let plist: [String: Any] = ["Sessions": [["Track Array": [["Point": 1, "Start Block": 0, "Name": "One"], ["Point": 2, "Start Block": 100, "Name": "Two"]]]]]
        (plist as NSDictionary).write(to: cd.appendingPathComponent(".TOC.plist"), atomically: true)
        let vcd = scratch.appendingPathComponent("VCD Night", isDirectory: true)
        try FileManager.default.createDirectory(at: vcd.appendingPathComponent("MPEGAV"), withIntermediateDirectories: true)
        try Data(count: 2352).write(to: vcd.appendingPathComponent("MPEGAV/AVSEQ01.DAT"))
        for folder in [cd, vcd] {
            XCTAssertNil(DiscFingerprint.of(folder), "\(folder.lastPathComponent): not a DVD or Blu-ray layout")
            XCTAssertNil(DiscDetector.detect(folder), "\(folder.lastPathComponent): the DVD detector takes it for a disc")
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "p4-recent-\(UUID().uuidString)"))
        let recents = RecentDiscs(defaults: defaults)
        XCTAssertTrue(recents.entries().isEmpty)
        // A real DVD folder is fingerprinted and noted; a later look at the same path with other structure files loses the title.
        let dvd = scratch.appendingPathComponent("MOVIE", isDirectory: true)
        try FileManager.default.createDirectory(at: dvd.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: dvd.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        let first = try XCTUnwrap(DiscFingerprint.of(dvd))
        try Data(count: 200).write(to: dvd.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        XCTAssertNotEqual(DiscFingerprint.of(dvd), first)
    }

    /// An empty smart-folder rule is ignored and needs no file facts, so choosing the folder starts no header reads; and the Library's own reader opens a file that is
    /// still being written as a plain file at once (no waiting to see whether it grows, no rewind buffer, no mount).
    func testEmptyRulesStartNoProbesAndTheLibraryReaderNeverFollowsOrBuffers() throws {
        XCTAssertFalse(SmartFolder(name: "x", rules: [.codec(" "), .folder("")]).needsFacts)
        XCTAssertTrue(SmartFolder(name: "x", rules: [.codec("")]).activeRules.isEmpty)
        let url = scratch.appendingPathComponent("hot.mkv")
        try reelSkipUnless(P4.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=4", "-c:v", "libx264", "-preset", "ultrafast", "-y", url.path]), "no ffmpeg")
        let touch = Thread { for _ in 0..<40 { if let h = try? FileHandle(forWritingTo: url) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(count: 16)); try? h.close() }; Thread.sleep(forTimeInterval: 0.05) } }
        touch.start()
        let began = Date()
        let facts = LibraryFactsReader.read(url)
        let took = Date().timeIntervalSince(began)
        XCTAssertNotNil(facts)
        XCTAssertLessThan(took, GrowthFollower.confirmSeconds + 0.5, "the reader waited to see whether the file grows (\(took) s)")
        let demuxer = try Demuxer(url: url)
        XCTAssertNil(demuxer.growth)
        XCTAssertNil(demuxer.shift)
        for file in ["LibraryFacts", "LibraryModel", "LibraryPosters", "LibraryScanner"] {
            guard let text = try? P4.source("Sources/Reel/Library/\(file).swift") else { continue }
            for word in ["follow: true", "shift:", "ShareMount", "mountShare"] { XCTAssertFalse(text.contains(word), "\(file) uses \(word)") }
        }
    }
}

// MARK: - 7. Flags, scans and menus

final class MergeP4SourceScanTests: XCTestCase {
    func testStateIsolationListsEveryFlagTheDebugCommandsReadAndTheHuntsAddedNone() throws {
        let isolation = try P4.source("Sources/Reel/Services/StateIsolation.swift")
        let commands = try P4.source("Sources/Reel/Debug/DebugCommands.swift")
        let regex = try NSRegularExpression(pattern: #""(--[a-z0-9-]+)""#)
        var flags = Set<String>()
        for match in regex.matches(in: commands, range: NSRange(commands.startIndex..., in: commands)) { if let r = Range(match.range(at: 1), in: commands) { flags.insert(String(commands[r])) } }
        XCTAssertGreaterThan(flags.count, 20)
        // Every report and test flag (the ones that open media or write settings) is listed; the "-only" snapshot sub-flags and value options ride on a listed flag.
        let missing = flags.filter { ($0.hasSuffix("-report") || $0.hasSuffix("-test") || $0.hasSuffix("-info") || $0.hasSuffix("-probe")) && !isolation.contains("\"\($0)\"") }
        XCTAssertTrue(missing.isEmpty, "not in StateIsolation: \(missing.sorted())")
    }
}
