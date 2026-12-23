import XCTest
@testable import Reel

/// What only shows once the network sources and the Video menu live in one app: the engine rules side by side, a local .sdp, and the test-only server
/// staying out of release builds.
@MainActor
final class NetworkMergeTests: XCTestCase {
    private var server: StubServer?

    override func tearDown() {
        server?.stop()
        server = nil
    }

    private func makePrefs() -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        prefs.carrySeriesChoices = false
        return prefs
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func finishedMP4OnTheStub() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let file = try Fixtures.make("merge-net.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart"], seconds: 6)
        let stub = try StubServer()
        server = stub
        stub.serve("/clip.mp4", data: try Data(contentsOf: file), StubServer.FileBehavior(contentType: "video/mp4"))
        return stub.base("/clip.mp4")
    }

    // MARK: Engines: network rule and Video-menu rule together

    /// The two rules side by side. Network rule: in Automatic a live source (no length, or a station) goes to the extended engine and a finished
    /// file stays native. Video menu rule: a look that needs the picture stage also means the extended engine. Neither undoes the other, and
    /// Always native is never overridden by either.
    func testTheNetworkRuleAndTheVideoMenuRuleAgree() throws {
        let url = try finishedMP4OnTheStub()
        let model = PlayerModel(preferences: makePrefs())
        model.volume = 0
        model.open(url, autoplay: false)
        spin(25) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isNetworkSource)
        let finished = try XCTUnwrap(model.info)
        XCTAssertGreaterThan(finished.duration, 1)
        var live = finished
        live.duration = 0
        XCTAssertEqual(model.networkEngineKind(.native, info: finished), .native, "a finished network file keeps the native engine's own caching")
        XCTAssertEqual(model.networkEngineKind(.native, info: live), .extended, "a source with no length is live")
        XCTAssertEqual(model.networkEngineKind(.extended, info: finished), .extended)
        XCTAssertEqual(EngineSelector.choose(for: finished, mode: .automatic, needsPicturePipeline: true), .extended, "a look moves a native file to the extended engine")
        // Both together: the look's choice goes through the network rule and stays extended.
        XCTAssertEqual(model.networkEngineKind(EngineSelector.choose(for: finished, mode: .automatic, needsPicturePipeline: true), info: finished), .extended)
        model.shutdown()

        let prefs = makePrefs()
        prefs.engineMode = .native
        let fixed = PlayerModel(preferences: prefs)
        fixed.volume = 0
        fixed.open(url, autoplay: false)
        spin(25) { fixed.status == .ready }
        XCTAssertEqual(fixed.networkEngineKind(.native, info: live), .native, "Always native is respected, live or not")
        fixed.shutdown()
    }

    /// A network source adjusted while it plays: the picture stage works on the address's frames and the network session and rows stay.
    func testAdjustingAPictureFromAnAddressWorksAndKeepsTheNetworkRows() throws {
        let url = try finishedMP4OnTheStub()
        let model = PlayerModel(preferences: makePrefs())
        model.volume = 0
        model.open(url, autoplay: false)
        spin(25) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        var picture = PictureAdjustments(); picture.contrast = 1.25
        model.setPicture(picture)
        spin(25) { model.engineKind == .extended && model.status == .ready }
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual((model.engine as? HybridEngine)?.pictureStage.current?.contrast, 1.25)
        let session = try XCTUnwrap(model.networkSession, "the extended engine reads the address as a network source")
        XCTAssertFalse(NetworkSession.rows(session.snapshot()).isEmpty)
        XCTAssertFalse(model.networkStatisticsRows.isEmpty)
        model.setPicture(PictureAdjustments())
        XCTAssertEqual(model.engineKind, .extended, "neutral again does not move it back in the middle of playing")
        model.shutdown()
    }

    /// A video that already has a look when it opens (saved with it) goes straight to the extended engine, address or file alike.
    func testANetworkFileWithASavedLookOpensInTheExtendedEngine() throws {
        let url = try finishedMP4OnTheStub()
        let prefs = makePrefs()
        prefs.pictureForEveryVideo = true
        var picture = PictureAdjustments(); picture.saturation = 0.4
        prefs.everyVideoPicture = picture
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertEqual((model.engine as? HybridEngine)?.pictureStage.current?.saturation, 0.4)
        model.shutdown()
    }

    // MARK: A local .sdp file

    func testALocalSDPFileIsRecognizedByOpenAndClaimedInTheDocumentTypes() throws {
        XCTAssertTrue(MediaTypes.isMedia(URL(fileURLWithPath: "/tmp/camera.sdp")))
        XCTAssertTrue(MediaTypes.isMedia(URL(fileURLWithPath: "/tmp/CAMERA.SDP")))
        XCTAssertFalse(MediaTypes.isSubtitle(URL(fileURLWithPath: "/tmp/camera.sdp")))
        XCTAssertTrue(MediaTypes.video.contains("sdp"))
    }

    /// A real RTP sender on this Mac (ffmpeg) and an SDP file that describes it: the demuxer opens it with the .sdp allow list and finds the audio.
    func testALocalSDPFileOpensAnRTPStreamSentToThisMac() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to send RTP")
        let port = 20000 + Int.random(in: 0..<20000) / 2 * 2
        let dir = Fixtures.dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sdp = dir.appendingPathComponent("merge-\(port).sdp")
        try "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=Reel test\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio \(port) RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n".write(to: sdp, atomically: true, encoding: .utf8)
        let sender = Process()
        sender.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        sender.arguments = ["-hide_banner", "-loglevel", "error", "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=8000", "-ac", "1", "-c:a", "pcm_mulaw", "-t", "30", "-f", "rtp", "rtp://127.0.0.1:\(port)"]
        sender.standardOutput = FileHandle.nullDevice
        sender.standardError = FileHandle.nullDevice
        try sender.run()
        defer { sender.terminate(); sender.waitUntilExit() }
        let token = IOInterruptToken()
        let opened: Result<MediaInfo, Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                do { continuation.resume(returning: .success(try Demuxer(url: sdp, interrupt: token).info)) } catch { continuation.resume(returning: .failure(error)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { token.cancel() }
        }
        let info = try opened.get()
        XCTAssertEqual(info.audioStreams.first?.codecName, "pcm_mulaw")
        XCTAssertEqual(info.videoStreams.count, 0)
        // The same demuxer refuses sockets for any other local file: a playlist or an .m3u cannot open udp.
        XCTAssertFalse(Demuxer.localProtocols.contains("udp"))
        XCTAssertTrue(Demuxer.sdpProtocols.contains("udp") && !Demuxer.sdpProtocols.contains("http"))
    }

    // MARK: Test-only server

    /// The loopback test server and the capture that uses it are compiled into debug builds only.
    func testTheLoopbackServerIsFencedOutOfReleaseBuilds() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
        for name in ["Debug/LoopbackStub.swift", "Debug/NetworkSnapshot.swift", "Shift/DemoLiveStream.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(source.hasPrefix("#if DEBUG\n"), "\(name) must start with #if DEBUG")
            XCTAssertTrue(source.hasSuffix("#endif\n"), "\(name) must end with #endif")
        }
        // Nothing outside those two files, and the one guarded call, names the server.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
            if relative == "Debug/LoopbackStub.swift" || relative == "Debug/NetworkSnapshot.swift" || relative == "Shift/DemoLiveStream.swift" { continue }
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(source.contains("StubServer"), "\(relative) uses the test-only server outside #if DEBUG")
            if source.contains("captureNetwork(") {
                let lines = source.components(separatedBy: "\n")
                let at = try XCTUnwrap(lines.firstIndex { $0.contains("captureNetwork(") })
                XCTAssertTrue(lines[..<at].reversed().first { $0.contains("#if") || $0.contains("#else") || $0.contains("#endif") }?.contains("#if DEBUG") == true, "\(relative): captureNetwork must sit inside #if DEBUG")
            }
        }
    }
}
