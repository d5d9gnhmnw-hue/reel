import Darwin
import Foundation
import Network
import XCTest
@testable import Reel

/// Lane X2 bug hunt over Stream to Network: each test here failed before its fix.
@MainActor
final class HuntX2StreamTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x2-stream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func clip(seconds: Int) throws -> URL {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let out = scratch.appendingPathComponent("clip.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "\(seconds)",
                       "-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", out.path]
        try p.run(); p.waitUntilExit()
        return out
    }

    /// A raw blocking client socket to 127.0.0.1:port, small receive buffer, returns the fd.
    nonisolated static func connectRaw(port: UInt16, receiveBuffer: Int32 = 0) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var rb = receiveBuffer, quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        if receiveBuffer > 0 { setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rb, socklen_t(MemoryLayout<Int32>.size)) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    /// Closing the window (or starting another file) while the stream is still starting must not leave a listener behind.
    func testStopDuringStartingLeavesNothingListening() async throws {
        let url = try clip(seconds: 3)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.close() }
        model.open(url, autoplay: false)
        for _ in 0..<300 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.status, .ready)
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        let task = Task { await state.start(model: model) }
        var sawStarting = false
        for _ in 0..<2000 {
            if state.phase == .starting { sawStarting = true; break }
            if state.phase == .active { break }
            await Task.yield()
        }
        try reelSkipUnless(sawStarting, "the start finished before the window could close it")
        model.stopStreamForEngineChange()   // what closing the window does
        await task.value
        let leftover = state.session
        defer { leftover?.stop() }
        XCTAssertNil(leftover, "a stream that was stopped while starting came up anyway: it is listening at \(leftover?.pageURL?.absoluteString ?? "?")")
        XCTAssertEqual(state.phase, .off)
    }

    /// Viewers that connect and never read must not hold the connection slots forever.
    func testViewersThatNeverReadDoNotLockOutOthers() async throws {
        let store = StreamStore()
        store.setInitialization(Data(repeating: 1, count: 100))
        store.append(segment: Data(repeating: 7, count: 30_000_000), duration: 2)
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        defer { server.stop() }
        let token = server.token
        var fds: [Int32] = []
        defer { fds.forEach { close($0) } }
        for _ in 0..<StreamServer.maximumConnections {
            let fd = Self.connectRaw(port: server.port, receiveBuffer: 4096)
            XCTAssertGreaterThanOrEqual(fd, 0)
            let req = "GET /s/\(token)/seg0.m4s HTTP/1.1\r\nHost: x\r\n\r\n"
            _ = req.withCString { send(fd, $0, strlen($0), 0) }
            fds.append(fd)
        }
        try await Task.sleep(for: .seconds(StreamServer.headTimeout + 12))
        var request = URLRequest(url: server.pageURL!.appendingPathComponent("init.mp4"))
        request.timeoutInterval = 5
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            XCTAssertEqual(data.count, 100)
        } catch { XCTFail("a normal viewer is locked out by \(fds.count) viewers that never read: \(error)") }
    }

    // MARK: Cast

    private func castSetup(_ fake: CastTests.FakeReceiver) async throws -> (PlayerModel, CastWindowState) {
        let url = try clip(seconds: 3)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(url, autoplay: false)
        for _ in 0..<300 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in CastClient(transport: NWCastTransport(endpoint: device.endpoint, tls: false)) }
        return (model, cast)
    }

    /// A Chromecast that refuses the stream: the stream casting turned on must not stay up on the network.
    func testARefusedCastLeavesNoStreamListening() async throws {
        let fake = try CastTests.FakeReceiver()
        fake.behavior = .rejectLoad
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castSetup(fake)
        defer { model.close() }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertNotNil(cast.failure)
        XCTAssertFalse(model.streamState.isActive, "the stream that casting started is still listening after the cast failed")
        model.streamState.stopSession()
    }

    /// A Chromecast that disappears in the middle of a cast takes the stream it started with it.
    func testALostChromecastStopsTheStreamItStarted() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        let (model, cast) = try await castSetup(fake)
        defer { model.close() }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        fake.stop()
        for _ in 0..<100 where cast.phase != .idle { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertFalse(model.streamState.isActive, "the Chromecast is gone but its stream is still listening")
        model.streamState.stopSession()
    }

    // MARK: Held up (kept as regression tests)

    private func raw(_ port: UInt16, _ bytes: [UInt8], read: Bool = true) -> String {
        let fd = Self.connectRaw(port: port)
        guard fd >= 0 else { return "REFUSED" }
        defer { close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = bytes.withUnsafeBufferPointer { send(fd, $0.baseAddress, $0.count, 0) }
        guard read else { return "" }
        var out = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &out, out.count, 0)
        return n > 0 ? String(decoding: out[0..<n], as: UTF8.self) : "NONE"
    }

    func testServerAnswersOnlyTheTokenAddressAndClosesWhenStopped() async throws {
        let store = StreamStore()
        store.setInitialization(Data("INIT".utf8))
        store.append(segment: Data("SEG".utf8), duration: 1)
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        let t = server.token, port = server.port
        func get(_ path: String) -> String { raw(port, Array("GET \(path) HTTP/1.1\r\nHost: x\r\n\r\n".utf8)) }
        XCTAssertTrue(get("/s/\(t)/init.mp4").hasPrefix("HTTP/1.1 200"))
        for bad in ["/", "/index.m3u8", "/s/x/init.mp4", "/s/\(t)/../../etc/passwd", "/s/\(t)/seg0.m4s/../..", "/s/\(t)/%2e%2e/x", "/s/\(t.dropLast())/init.mp4", "/s/\(t)x/init.mp4", "/S/\(t)/init.mp4", "/s/\(t)//init.mp4"] {
            XCTAssertTrue(get(bad).hasPrefix("HTTP/1.1 404") || get(bad).hasPrefix("HTTP/1.1 400"), "\(bad) -> \(get(bad).prefix(40))")
        }
        XCTAssertTrue(raw(port, Array("POST /s/\(t)/init.mp4 HTTP/1.1\r\n\r\n".utf8)).hasPrefix("HTTP/1.1 405"))
        XCTAssertTrue(raw(port, Array("GET /s/\(t)/init.mp4 HTTP/1.1\nHost: x\n\n".utf8), read: true) == "NONE", "bare line feeds are not an answer")
        XCTAssertTrue(raw(port, Array("GET /\(String(repeating: "a", count: 20_000)) HTTP/1.1\r\n\r\n".utf8)).hasPrefix("HTTP/1.1 431"))
        XCTAssertTrue(raw(port, [0xFF, 0x00, 0x13, 0x37, 13, 10, 13, 10]).hasPrefix("HTTP/1.1 400"))
        // A request line that is cut off and a head that never ends are dropped by the head timeout.
        let started = Date()
        XCTAssertEqual(raw(port, Array("GET /s/\(t)/ini".utf8)), "NONE")
        XCTAssertLessThan(Date().timeIntervalSince(started), 9.5)
        server.stop()
        var refused = false
        for _ in 0..<40 {
            let fd = Self.connectRaw(port: port)
            if fd < 0 { refused = true; break }
            close(fd)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(refused, "the port must be closed shortly after stop")
    }

    func testServerListensOnlyOnTheChosenAddress() async throws {
        let others = NetworkInterfaces.choices().filter { !$0.isLoopback }
        try reelSkipUnless(!others.isEmpty, "no other network address on this Mac")
        let server = StreamServer(store: StreamStore())
        try await server.start(host: "127.0.0.1")
        defer { server.stop() }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = server.port.bigEndian
        addr.sin_addr.s_addr = inet_addr(others[0].address)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertNotEqual(rc, 0, "a stream chosen for this Mac only answered on \(others[0].address)")
    }

    func testHostileCastPayloadsNeverCrash() {
        XCTAssertNil(CastWire.parse(String(repeating: "[", count: 60_000)))
        XCTAssertNil(CastWire.parse(String(repeating: "{\"a\":", count: 10_000)))
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<3000 {
            var buffer = Data((0..<Int.random(in: 0...300, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? CastWire.extractFrames(from: &buffer)
        }
        var big = Data([0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3])
        XCTAssertThrowsError(try CastWire.extractFrames(from: &big))
    }

    /// A port the owner asked for that is busy fails once, at once, with a plain sentence (it is not retried 12 times).
    func testABusyRequestedPortFailsAtOnce() async throws {
        let first = StreamServer(store: StreamStore())
        try await first.start(host: "127.0.0.1")
        defer { first.stop() }
        let second = StreamServer(store: StreamStore())
        do { try await second.start(host: "127.0.0.1", port: first.port); XCTFail("two servers on one port") } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Reel could not open a port"), error.localizedDescription)
        }
        XCTAssertEqual(second.startAttempts, 1)
    }

    /// The address is compared in constant time: no early exit on the first differing character, no prefix/hasPrefix on the secret.
    func testTokenComparisonDoesNotStopAtTheFirstDifferingByte() throws {
        XCTAssertTrue(StreamRouter.constantTimeEquals("abcdef", "abcdef"))
        XCTAssertFalse(StreamRouter.constantTimeEquals("abcdef", "abcdeg"))
        XCTAssertFalse(StreamRouter.constantTimeEquals("abcdef", "abcde"))
        XCTAssertFalse(StreamRouter.constantTimeEquals("", "a"))
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Stream/StreamRouting.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("path.hasPrefix(prefix)"), "the token is matched with an early-exit prefix compare")
        XCTAssertEqual(StreamRouter.route(path: "/s/tok/init.mp4", token: "tok"), .initSegment)
        XCTAssertNil(StreamRouter.route(path: "/s/tox/init.mp4", token: "tok"))
        XCTAssertNil(StreamRouter.route(path: "/s/tok2/init.mp4", token: "tok"))
        XCTAssertNil(StreamRouter.route(path: "/s/to/init.mp4", token: "tok"))
    }
}
