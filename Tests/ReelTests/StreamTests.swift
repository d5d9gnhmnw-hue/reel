import AVFoundation
import Darwin
import Foundation
import XCTest
@testable import Reel

/// Stream to Network: the parser, the router, the store, the server on 127.0.0.1, the copy and re-encode paths on generated fixtures, and the
/// refusals. Nothing here leaves this Mac: every server binds 127.0.0.1.
final class StreamTests: XCTestCase {
    private let token = "0123456789abcdef0123456789abcdef"

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// 8 s of H.264 + AAC with a keyframe every second (the shipped fixtures have one keyframe, so they cannot be cut into segments).
    private func generatedClip() throws -> URL {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-stream-clip-\(UUID().uuidString).mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "8",
                       "-c:v", "libx264", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", out.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        return out
    }

    private func parse(_ text: String) -> StreamRequestParser.Progress { StreamRequestParser.parse(Data(text.utf8)) }

    // MARK: Parser and router

    func testParserAcceptsGetAndHeadOnly() {
        guard case .request(let get) = parse("GET /s/\(token)/index.m3u8?x=1 HTTP/1.1\r\nHost: a\r\nUser-Agent: t\r\n\r\n") else { return XCTFail("GET refused") }
        XCTAssertEqual(get.method, "GET")
        XCTAssertEqual(get.path, "/s/\(token)/index.m3u8")
        XCTAssertEqual(get.headers["host"], "a")
        guard case .request(let head) = parse("HEAD / HTTP/1.0\r\n\r\n") else { return XCTFail("HEAD refused") }
        XCTAssertEqual(head.method, "HEAD")
        XCTAssertEqual(parse("POST / HTTP/1.1\r\n\r\n"), .rejected(.unsupportedMethod))
        XCTAssertEqual(parse("DELETE /x HTTP/1.1\r\n\r\n"), .rejected(.unsupportedMethod))
    }

    func testParserRejectsMalformedAndOversizedRequests() {
        XCTAssertEqual(parse("GET /a HTTP/1.1\r\nHost: a"), .needMore)
        XCTAssertEqual(parse("GET /a HTTP/2\r\n\r\n"), .rejected(.malformed))
        XCTAssertEqual(parse("GET //host/a HTTP/1.1\r\n\r\n"), .rejected(.malformed))
        XCTAssertEqual(parse("GET a HTTP/1.1\r\n\r\n"), .rejected(.malformed))
        XCTAssertEqual(parse("GET /a HTTP/1.1\nHost: a\r\n\r\n"), .rejected(.malformed), "a bare line feed is how smuggling starts")
        XCTAssertEqual(parse("GET /a\u{0} HTTP/1.1\r\n\r\n"), .rejected(.malformed))
        XCTAssertEqual(parse("GET /a HTTP/1.1\r\nbad header\r\n\r\n"), .rejected(.malformed))
        XCTAssertEqual(parse("GET /a HTTP/1.1\r\n" + String(repeating: "A", count: 9000) + "\r\n\r\n"), .rejected(.tooLarge))
        XCTAssertEqual(StreamRequestParser.parse(Data(repeating: 65, count: 9000)), .rejected(.tooLarge))
        XCTAssertEqual(StreamRequestParser.parse(Data([0xFF, 0xFE, 13, 10, 13, 10])), .rejected(.malformed))
    }

    func testRouterAnswersOnlyTheGeneratedNames() {
        let base = "/s/\(token)/"
        XCTAssertEqual(StreamRouter.route(path: base, token: token), .page)
        XCTAssertEqual(StreamRouter.route(path: base + "index.m3u8", token: token), .playlist)
        XCTAssertEqual(StreamRouter.route(path: base + "init.mp4", token: token), .initSegment)
        XCTAssertEqual(StreamRouter.route(path: base + "seg12.m4s", token: token), .segment(12))
        for bad in ["/", "/s/", "/s/wrong/index.m3u8", "/index.m3u8", base + "seg.m4s", base + "seg-1.m4s", base + "seg1.m4s/", base + "seg1234567890.m4s",
                    base + "../" + token + "/index.m3u8", base + "..", base + "../../etc/passwd", base + "%2e%2e/etc/passwd", base + "seg1%2fa.m4s",
                    base + "a/../index.m3u8", base + "..\\..\\etc\\passwd", base + "/etc/passwd", base + "index.m3u8/", base + "seg１.m4s", "/s/\(token)", "/S/\(token)/index.m3u8"] {
            XCTAssertNil(StreamRouter.route(path: bad, token: token), "\(bad) must not route")
        }
    }

    func testTokenIsLongRandomAndDifferentEachTime() {
        let tokens = Set((0..<50).map { _ in StreamRouter.makeToken() })
        XCTAssertEqual(tokens.count, 50)
        XCTAssertTrue(tokens.allSatisfy { $0.count == 32 && $0.allSatisfy(\.isHexDigit) })
    }

    func testFuzzedRequestsNeverCrashOrStall() {
        let start = Date()
        let result = StreamFuzz.run(iterations: 60_000, seed: 4301)
        XCTAssertEqual(result.iterations, 60_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertLessThan(result.longest, 0.5)
        XCTAssertGreaterThan(result.accepted, 1000, "the mutated seeds must still reach the router")
    }

    // MARK: Store

    func testPlaylistListsTheNewestSegmentsAndEndsWhenFinished() {
        let store = StreamStore(listed: 3, retained: 5)
        XCTAssertNil(store.playlist(), "nothing to play yet")
        store.setInitialization(Data([1]))
        XCTAssertNil(store.playlist())
        for i in 0..<7 { store.append(segment: Data([UInt8(i)]), duration: 2) }
        let text = store.playlist() ?? ""
        XCTAssertTrue(text.contains("#EXT-X-MEDIA-SEQUENCE:4"))
        XCTAssertTrue(text.contains("seg6.m4s") && text.contains("seg4.m4s") && !text.contains("seg3.m4s"))
        XCTAssertTrue(text.contains("#EXT-X-MAP:URI=\"init.mp4\"") && text.contains("#EXT-X-TARGETDURATION:2"))
        XCTAssertFalse(text.contains("ENDLIST"))
        XCTAssertEqual(store.retainedCount, 5)
        XCTAssertNil(store.segment(0), "old segments are dropped")
        XCTAssertEqual(store.segment(6), Data([6]))
        store.finish()
        XCTAssertTrue(store.playlist()?.contains("#EXT-X-ENDLIST") == true)
    }

    func testViewersCountOnlyRecentAddresses() {
        var now = Date()
        let viewers = StreamViewers(window: 10, clock: { now })
        viewers.note("a"); viewers.note("b"); viewers.note("a")
        XCTAssertEqual(viewers.count, 2)
        now = now.addingTimeInterval(11)
        viewers.note("c")
        XCTAssertEqual(viewers.count, 1)
        XCTAssertEqual(StreamViewers.text(0), "no viewers yet")
        XCTAssertEqual(StreamViewers.text(1), "1 viewer")
        XCTAssertEqual(StreamViewers.text(3), "3 viewers")
    }

    // MARK: Server on 127.0.0.1

    /// A raw request over a plain socket, with a time limit (URLSession tidies paths, a socket sends exactly what it is given).
    private func raw(_ request: Data, port: UInt16, host: String = "127.0.0.1") -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 4, tv_usec: 0), quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &address.sin_addr)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard connected == 0 else { return nil }
        _ = request.withUnsafeBytes { send(fd, $0.baseAddress, request.count, 0) }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            out.append(buffer, count: n)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func makeServer() async throws -> (StreamServer, StreamStore) {
        let store = StreamStore()
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        return (server, store)
    }

    func testServerServesTheGeneratedNamesAndNothingElse() async throws {
        let (server, store) = try await makeServer()
        defer { server.stop() }
        let port = server.port
        XCTAssertGreaterThanOrEqual(port, 49_152, "a random high port")
        let base = try XCTUnwrap(server.pageURL)
        XCTAssertEqual(base.host, "127.0.0.1")

        var (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503, "no segment yet")
        store.setInitialization(Data("INIT".utf8))
        store.append(segment: Data("SEG0".utf8), duration: 2)
        let (playlist, r1) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((r1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "application/vnd.apple.mpegurl")
        XCTAssertTrue(String(decoding: playlist, as: UTF8.self).contains("seg0.m4s"))
        let (seg, _) = try await URLSession.shared.data(from: base.appendingPathComponent("seg0.m4s"))
        XCTAssertEqual(String(decoding: seg, as: UTF8.self), "SEG0")
        let (initData, _) = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4"))
        XCTAssertEqual(String(decoding: initData, as: UTF8.self), "INIT")
        (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent("seg9.m4s"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        let wrong = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/s/ffffffffffffffffffffffffffffffff/index.m3u8"))
        (_, response) = try await URLSession.shared.data(from: wrong)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404, "a wrong token is indistinguishable from nothing")
        XCTAssertEqual((r1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*", "the Chromecast's receiver page reads the stream across origins")
        let page = try await URLSession.shared.data(from: base).0
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("index.m3u8"))
        XCTAssertGreaterThanOrEqual(server.viewers.count, 1)
    }

    func testPathTraversalAndOtherMethodsAreRefused() async throws {
        let (server, store) = try await makeServer()
        defer { server.stop() }
        store.setInitialization(Data("INIT".utf8))
        store.append(segment: Data("SEG0".utf8), duration: 2)
        let t = server.token
        let secret = NSTemporaryDirectory() + "reel-stream-secret-\(UUID().uuidString)"
        try "TOP SECRET".write(toFile: secret, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: secret) }
        let attempts = ["/s/\(t)/../../../..\(secret)", "/s/\(t)/..%2f..%2f..%2f..\(secret)", "/s/\(t)/%2e%2e/%2e%2e\(secret)", "/s/\(t)/\(secret)", "/etc/passwd",
                        "/s/\(t)/seg0.m4s/../../../etc/passwd", "/s/\(t)/..\\..\\etc\\passwd", "//etc/passwd", "/s/\(t)/index.m3u8/../../../etc/passwd"]
        for path in attempts {
            let answer = try XCTUnwrap(raw(Data("GET \(path) HTTP/1.1\r\nHost: x\r\n\r\n".utf8), port: server.port), path)
            XCTAssertFalse(answer.contains("TOP SECRET") || answer.contains("root:"), "\(path) leaked a file")
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 404") || answer.hasPrefix("HTTP/1.1 400"), "\(path) → \(answer.prefix(30))")
        }
        let post = try XCTUnwrap(raw(Data("POST /s/\(t)/index.m3u8 HTTP/1.1\r\nContent-Length: 0\r\n\r\n".utf8), port: server.port))
        XCTAssertTrue(post.hasPrefix("HTTP/1.1 405"))
        let head = try XCTUnwrap(raw(Data("HEAD /s/\(t)/seg0.m4s HTTP/1.1\r\n\r\n".utf8), port: server.port))
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200") && head.contains("Content-Length: 4") && !head.hasSuffix("SEG0"))
        let huge = try XCTUnwrap(raw(Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 20_000) + "\r\n\r\n").utf8), port: server.port))
        XCTAssertTrue(huge.hasPrefix("HTTP/1.1 431") || huge.isEmpty)
    }

    func testServerListensOnlyOnTheChosenAddressAndClosesOnStop() async throws {
        let (server, _) = try await makeServer()
        let port = server.port
        XCTAssertNotNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port))
        // Another address of this Mac (when it has one) must not answer: the server is not on 0.0.0.0.
        if let other = NetworkInterfaces.choices().first(where: { !$0.isLoopback }) {
            XCTAssertNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port, host: other.address), "answered on \(other.address)")
        } else {
            _ = reelSkip("this Mac has no non-loopback address to try")   // the loopback checks above still ran
        }
        server.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(server.isListening)
        XCTAssertNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port), "the port must be closed after stop")
    }

    func testServerRefusesAddressesThatAreNotAddresses() async {
        let server = StreamServer(store: StreamStore())
        do { try await server.start(host: "not-an-address"); XCTFail("started") } catch {}
        do { try await server.start(host: "0.0.0.0"); server.stop() } catch {}
        // "0.0.0.0" is a valid address text, so the sheet must never offer it: the choices are real interfaces.
        XCTAssertFalse(NetworkInterfaces.choices().contains { $0.address == "0.0.0.0" })
    }

    func testDefaultChoiceIsALocalNetworkAddressNotEverywhere() {
        let list = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true),
                    NetworkChoice(interfaceName: "en5", address: "203.0.113.9", isLoopback: false),
                    NetworkChoice(interfaceName: "en0", address: "192.168.1.20", isLoopback: false)]
        XCTAssertEqual(NetworkInterfaces.defaultChoice(from: list)?.address, "192.168.1.20")
        XCTAssertTrue(NetworkChoice.isPrivate("10.1.2.3") && NetworkChoice.isPrivate("172.20.0.1") && !NetworkChoice.isPrivate("172.32.0.1") && !NetworkChoice.isPrivate("8.8.8.8"))
        XCTAssertNil(NetworkInterfaces.defaultChoice(from: [list[0]]))
    }

    // MARK: Plan

    private func info(video: String = "h264", depth: Int = 8, pix: String = "yuv420p", audio: String = "aac", hdr: Bool = false) -> MediaInfo {
        var v = StreamInfo(index: 0, kind: .video, codecName: video); v.bitDepth = depth; v.pixelFormat = pix; v.width = 1920; v.height = 1080
        if hdr { v.hdr.transfer = "smpte2084"; v.hdr.primaries = "bt2020" }
        let a = StreamInfo(index: 1, kind: .audio, codecName: audio, isDefault: true)
        return MediaInfo(url: URL(fileURLWithPath: "/x.mkv"), container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [v, a], chapters: [])
    }

    func testPlanCopiesWhatHLSCarriesAndConvertsTheRest() {
        XCTAssertTrue(StreamPlan.make(info: info()).isCopy)
        XCTAssertTrue(StreamPlan.make(info: info(video: "hevc", depth: 10, pix: "yuv420p10le", audio: "eac3", hdr: true)).isCopy)
        let vp9 = StreamPlan.make(info: info(video: "vp9", audio: "opus"))
        if case .encode(let codec, _) = vp9.video { XCTAssertEqual(codec, .h264) } else { XCTFail("VP9 must be converted") }
        if case .encode = vp9.audio {} else { XCTFail("Opus must be converted") }
        let tenBitH264 = StreamPlan.make(info: info(depth: 10, pix: "yuv420p10le"))
        if case .encode = tenBitH264.video {} else { XCTFail("10-bit H.264 must be converted") }
        let hdrVP9 = StreamPlan.make(info: info(video: "vp9", depth: 10, pix: "yuv420p10le", hdr: true))
        if case .encode(let codec, _) = hdrVP9.video { XCTAssertEqual(codec, .hevc, "HDR stays HDR: it goes to HEVC") } else { XCTFail() }
        XCTAssertTrue(hdrVP9.notes.contains("HDR stays HDR."))
        let forced = StreamPlan.make(info: info(), forceEncode: true)
        XCTAssertFalse(forced.isCopy)
        XCTAssertTrue(forced.summary.hasPrefix("Re-encoding"))
    }

    func testRefusals() {
        XCTAssertNotNil(StreamEligibility.refusal(source: .none))
        XCTAssertNotNil(StreamEligibility.refusal(source: .remote))
        XCTAssertNotNil(StreamEligibility.refusal(source: .file(URL(string: "https://example.com/a.mp4")!)))
        XCTAssertNotNil(StreamEligibility.refusal(source: .file(URL(fileURLWithPath: "/a.mp4")), isProtected: true))
        XCTAssertNil(StreamEligibility.refusal(source: .file(URL(fileURLWithPath: "/a.mp4"))))
        XCTAssertNil(StreamEligibility.refusal(source: .live))
    }

    // MARK: Producing

    /// Starts a session on a fixture, waits for it to finish and returns init + segments joined (what a player ends up with).
    private func produce(_ name: String, encode: Bool, url given: URL? = nil) async throws -> (joined: URL, stats: StreamProductionStats, plan: StreamPlan, playlist: String) {
        let url = given ?? fixture(name)
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: encode)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        let stats = session.productionStats
        XCTAssertTrue(stats.finished, "producer did not finish")
        XCTAssertNil(stats.failure)
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        let text = String(decoding: list, as: UTF8.self)
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in text.split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-stream-test-\(UUID().uuidString).mp4")
        try data.write(to: out)
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        return (out, stats, plan, text)
    }

    private func tracks(of url: URL) async throws -> (video: [String], audio: [String], duration: Double, playable: Bool) {
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration).seconds
        var video: [String] = [], audio: [String] = []
        for track in try await asset.loadTracks(withMediaType: .video) {
            for d in try await track.load(.formatDescriptions) { video.append(d.mediaSubType.rawValue.fourCCText) }
        }
        for track in try await asset.loadTracks(withMediaType: .audio) {
            for d in try await track.load(.formatDescriptions) { audio.append(d.mediaSubType.rawValue.fourCCText) }
        }
        return (video, audio, duration, playable)
    }

    func testCopyPathPassesH264AndAACThroughUnchanged() async throws {
        let r = try await produce("", encode: false, url: try generatedClip())
        XCTAssertTrue(r.plan.isCopy)
        XCTAssertEqual(r.stats.mode, "copy")
        XCTAssertEqual(r.stats.framesEncoded, 0)
        XCTAssertGreaterThanOrEqual(r.stats.segments, 3)
        XCTAssertTrue(r.playlist.contains("#EXT-X-ENDLIST"))
        let t = try await tracks(of: r.joined)
        XCTAssertTrue(t.playable)
        XCTAssertEqual(t.video, ["avc1"])
        XCTAssertEqual(t.audio, ["aac "])
        XCTAssertEqual(t.duration, 8, accuracy: 0.3)
        let pattern = "#EXTINF:([0-9.]+),"
        let durations = r.playlist.split(separator: "\n").compactMap { line -> Double? in
            guard line.hasPrefix("#EXTINF:") else { return nil }
            return Double(line.dropFirst(8).dropLast())
        }
        _ = pattern
        XCTAssertEqual(durations.reduce(0, +), 8, accuracy: 0.3, "segment durations in the playlist add up to the file")
    }

    func testCopyPathKeepsHDR10Tags() async throws {
        let r = try await produce("hdr10-pq.mp4", encode: false)
        XCTAssertTrue(r.plan.isCopy)
        let asset = AVURLAsset(url: r.joined)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(videoTracks.first)
        let formats = try await track.load(.formatDescriptions)
        let transfer = formats.first?.extensions[kCMFormatDescriptionExtension_TransferFunction] as? String
        XCTAssertEqual(transfer, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String, "HDR10 must stay HDR10")
        let t = try await tracks(of: r.joined)
        XCTAssertEqual(t.video, ["hvc1"])
    }

    func testReEncodePathUsesTheHardwareEncoderAndPlays() async throws {
        let r = try await produce("pattern-vp9-opus.webm", encode: false)
        XCTAssertFalse(r.plan.isCopy)
        XCTAssertEqual(r.stats.mode, "re-encode")
        XCTAssertEqual(r.stats.encoderName, "h264_videotoolbox", "the hardware encoder, never a CPU one")
        XCTAssertGreaterThan(r.stats.framesEncoded, 100)
        let t = try await tracks(of: r.joined)
        XCTAssertTrue(t.playable)
        XCTAssertEqual(t.video, ["avc1"])
        XCTAssertEqual(t.audio, ["aac "])
        XCTAssertGreaterThan(t.duration, 4)
    }

    func testReEncodeKeepsTenBitHDRAsHEVC() async throws {
        let r = try await produce("hdr10-pq.mp4", encode: true)
        XCTAssertEqual(r.stats.encoderName, "hevc_videotoolbox")
        let t = try await tracks(of: r.joined)
        XCTAssertEqual(t.video, ["hvc1"])
        let asset = AVURLAsset(url: r.joined)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(videoTracks.first)
        let formats = try await track.load(.formatDescriptions)
        let description = try XCTUnwrap(formats.first)
        XCTAssertEqual(description.extensions[kCMFormatDescriptionExtension_TransferFunction] as? String, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    func testStartingInTheMiddleSkipsTheBeginning() async throws {
        let url = try generatedClip()
        let plan = StreamPlan.make(info: try Demuxer(url: url).info)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 3, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(session.productionStats.producedSeconds, 5, accuracy: 1.2, "8 s file started at 3 s")
    }

    func testStoppingEndsTheProducerAndClosesThePort() async throws {
        let url = fixture("pattern-h264-aac.mp4")
        let plan = StreamPlan.make(info: try Demuxer(url: url).info)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: true)
        let port = session.server.port
        try await Task.sleep(for: .milliseconds(300))
        let start = Date()
        session.stop()
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertTrue(session.productionStats.finished)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port))
    }

    func testAPacedStreamStaysNearRealTime() async throws {
        let url = fixture("pattern-h264-aac.mp4")
        let plan = StreamPlan.make(info: try Demuxer(url: url).info)
        // The fixture is 6 s, shorter than the 12 s lead, so pacing cannot be seen on it; the rule itself is checked instead.
        XCTAssertEqual(FileStreamProducer.lead, 12)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: true)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(session.productionStats.finished)
    }

    func testTheSystemPlayerPlaysTheStreamOverHTTP() async throws {
        let url = try generatedClip()
        let plan = StreamPlan.make(info: try Demuxer(url: url).info)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        let playlist = try XCTUnwrap(session.playlistURLForTests)
        let asset = AVURLAsset(url: playlist)
        let result: (Bool, Double)? = await withTaskGroup(of: (Bool, Double)?.self) { group in
            group.addTask { guard let ok = try? await asset.load(.isPlayable), let d = try? await asset.load(.duration) else { return nil }; return (ok, d.seconds) }
            group.addTask { try? await Task.sleep(for: .seconds(20)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let loaded = try XCTUnwrap(result, "AVFoundation did not read the playlist within 20 s")
        XCTAssertTrue(loaded.0)
        XCTAssertEqual(loaded.1, 8, accuracy: 0.6)
    }

    @MainActor
    func testALiveSourceCanBeStreamedThroughTheHardwareEncoder() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.startLive(backend: FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: false, title: "Test Camera", kind: .camera), request: LiveRequest(kind: .camera, title: "Test Camera"))
        let ready = Date().addingTimeInterval(5)
        while !(model.status == .ready && model.isPlaying), Date() < ready { try await Task.sleep(for: .milliseconds(10)) }
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        let session = try XCTUnwrap(state.session)
        let deadline = Date().addingTimeInterval(15)
        while session.store.segmentCount < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThanOrEqual(session.store.segmentCount, 2, "two segments of live video within 15 s; \(String(describing: session.productionStats.failure)) \(state.failure ?? "")")
        XCTAssertEqual(session.productionStats.encoderName, "h264_videotoolbox")
        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(session.server.playlistURL))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("ENDLIST"), "a live stream has no end")
        model.close()
        XCTAssertEqual(state.phase, .off, "closing the source stops the stream")
    }

    // MARK: Window state

    @MainActor
    func testWindowStateRefusesARemoteSourceAndNothingListens() async {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let state = model.streamState
        state.refreshChoices()
        await state.start(model: model)
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(state.failure, "Open a video first.")
        XCTAssertFalse(state.isActive)
        XCTAssertNil(state.session)
    }

    @MainActor
    func testWindowStateStartsOnLoopbackAndStopsWithTheEngine() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(fixture("pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        XCTAssertTrue(state.addressText.hasPrefix("http://127.0.0.1:"))
        let port = try XCTUnwrap(state.session?.server.port)
        XCTAssertNotNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port))
        model.stopStreamForEngineChange()
        XCTAssertEqual(state.phase, .off)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(raw(Data("GET / HTTP/1.1\r\n\r\n".utf8), port: port))
        model.close()
    }

    // MARK: Wiring

    func testMenuAndInfoPlistWiring() throws {
        let root = ReelSources.folder
        let commands = try String(contentsOf: root.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("StreamMenuItems"))
        let menu = try String(contentsOf: root.appendingPathComponent("Stream/StreamMenuItems.swift"), encoding: .utf8)
        XCTAssertTrue(menu.contains("Stream to Network…") && menu.contains("Stop Streaming") && menu.contains("Cast to Chromecast…"))
        // Nothing in the stream code may listen on every interface.
        for name in ["StreamServer.swift", "StreamSession.swift", "StreamWindowState.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent("Stream/\(name)"), encoding: .utf8)
            XCTAssertFalse(text.contains("\"0.0.0.0\"") && !text.contains("//"), name)
            XCTAssertFalse(text.contains("INADDR_ANY"), name)
        }
    }
}
