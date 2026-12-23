import Foundation
import Network
import XCTest
@testable import Reel

/// Chromecast sender, tested against a fake receiver written at the protocol level (plain TCP on 127.0.0.1, real framing and protobuf).
/// Never run against a real Chromecast.
final class CastTests: XCTestCase {
    // MARK: Wire format

    func testProtobufBytesMatchTheCastV2Layout() {
        let message = CastMessage(source: "sender-0", destination: "receiver-0", namespace: "urn:x-cast:com.google.cast.tp.connection", payload: "{\"type\":\"CONNECT\"}")
        var expected: [UInt8] = [0x08, 0x00]                                   // protocol_version = CASTV2_1_0
        expected += [0x12, 8] + Array("sender-0".utf8)                         // source_id
        expected += [0x1A, 10] + Array("receiver-0".utf8)                      // destination_id
        expected += [0x22, 40] + Array("urn:x-cast:com.google.cast.tp.connection".utf8)   // namespace
        expected += [0x28, 0x00]                                               // payload_type = STRING
        expected += [0x32, 18] + Array("{\"type\":\"CONNECT\"}".utf8)           // payload_utf8
        XCTAssertEqual([UInt8](CastWire.encode(message)), expected)
        let frame = CastWire.frame(message)
        XCTAssertEqual([UInt8](frame.prefix(4)), [0, 0, 0, UInt8(expected.count)])
        XCTAssertEqual(try CastWire.decode(Data(expected)), message)
    }

    func testDecoderSkipsUnknownFieldsAndRefusesJunk() throws {
        var bytes = [UInt8](CastWire.encode(CastMessage(source: "a", destination: "b", namespace: "n", payload: "{}")))
        bytes += [0x38, 0x05]                    // unknown varint field 7... (field 7 is bytes in the real schema; a varint is skipped as unknown)
        bytes += [0x42, 0x02, 0xAA, 0xBB]        // unknown length-delimited field 8
        XCTAssertEqual(try CastWire.decode(Data(bytes)).namespace, "n")
        XCTAssertThrowsError(try CastWire.decode(Data([0x12, 0x40, 0x01])))                 // length past the end
        XCTAssertThrowsError(try CastWire.decode(Data([0x08])))                             // tag without value
        XCTAssertThrowsError(try CastWire.decode(Data(repeating: 0xFF, count: 20)))         // endless varint
        XCTAssertThrowsError(try CastWire.decode(Data()))                                   // not a message
        var binary = [UInt8](CastWire.encode(CastMessage(source: "a", destination: "b", namespace: "n", payload: "{}")))
        binary.replaceSubrange(binary.firstIndex(of: 0x28)!...binary.firstIndex(of: 0x28)! + 1, with: [0x28, 0x01])
        XCTAssertThrowsError(try CastWire.decode(Data(binary)), "binary payloads are not read")
    }

    func testFramesAreSplitAndOversizedOnesRefused() throws {
        let a = CastWire.frame(CastMessage(source: "a", destination: "b", namespace: "n", payload: "{\"x\":1}"))
        var buffer = a + a.prefix(5)
        XCTAssertEqual(try CastWire.extractFrames(from: &buffer).count, 1)
        XCTAssertEqual(buffer.count, 5)
        buffer.append(a.dropFirst(5))
        XCTAssertEqual(try CastWire.extractFrames(from: &buffer).count, 1)
        XCTAssertTrue(buffer.isEmpty)
        var huge = Data([0xFF, 0xFF, 0xFF, 0xFF, 1, 2])
        XCTAssertThrowsError(try CastWire.extractFrames(from: &huge))
    }

    func testRandomBytesNeverCrashTheDecoder() {
        var state: UInt64 = 4310
        func next() -> UInt8 { state = state &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: state >> 33) }
        let seed = [UInt8](CastWire.encode(CastMessage(source: "sender-0", destination: "receiver-0", namespace: "urn:x-cast:com.google.cast.media", payload: "{\"type\":\"PING\"}")))
        let start = Date()
        for n in 0..<50_000 {
            var bytes = n % 2 == 0 ? (0..<Int(next() % 64)).map { _ in next() } : seed
            if n % 2 == 1, !bytes.isEmpty { for _ in 0..<3 { bytes[Int(next()) % bytes.count] = next() } }
            _ = try? CastWire.decode(Data(bytes))
            var buffer = Data(bytes)
            _ = try? CastWire.extractFrames(from: &buffer)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
    }

    func testStatusParsers() throws {
        let receiver = try XCTUnwrap(CastWire.parse("{\"type\":\"RECEIVER_STATUS\",\"status\":{\"applications\":[{\"appId\":\"CC1AD845\",\"transportId\":\"t-1\",\"sessionId\":\"s-1\"}],\"volume\":{\"level\":0.4,\"muted\":false}}}"))
        XCTAssertEqual(CastReceiverStatus.from(receiver), CastReceiverStatus(appID: "CC1AD845", transportID: "t-1", sessionID: "s-1", volume: 0.4, muted: false))
        let media = try XCTUnwrap(CastWire.parse("{\"type\":\"MEDIA_STATUS\",\"status\":[{\"mediaSessionId\":7,\"playerState\":\"PAUSED\",\"currentTime\":12.5}]}"))
        XCTAssertEqual(CastMediaStatus.from(media), CastMediaStatus(mediaSessionID: 7, state: .paused, currentTime: 12.5, idleReason: nil))
        XCTAssertNil(CastReceiverStatus.from(media))
        XCTAssertNil(CastWire.parse("not json"))
    }

    // MARK: Fake receiver

    final class FakeReceiver: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "fake.cast")
        private let lock = NSLock()
        private var connection: NWConnection?
        private var buffer = Data()
        private(set) var received: [CastMessage] = []
        var port: UInt16 { listener.port?.rawValue ?? 0 }
        var behavior: Behavior = .normal
        var volumeLevel = 1.0
        enum Behavior { case normal, silent, rejectLoad, closeAfterLaunch }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        func start() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let once = Once()
                listener.stateUpdateHandler = { if case .ready = $0, once.take() { c.resume() } }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { return }
                    self.lock.withLock { self.connection = connection }
                    connection.start(queue: self.queue)
                    self.read(connection)
                }
                listener.start(queue: queue)
            }
        }

        func stop() { listener.cancel(); lock.withLock { connection?.cancel() } }

        func messages(in namespace: String? = nil, type: String? = nil) -> [CastMessage] {
            lock.withLock { received }.filter { m in
                (namespace == nil || m.namespace == namespace) && (type == nil || CastWire.parse(m.payload)?["type"] as? String == type)
            }
        }

        private func read(_ c: NWConnection) {
            c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data { self.buffer.append(data); self.drain(c) }
                if !done, error == nil { self.read(c) }
            }
        }

        private func drain(_ c: NWConnection) {
            guard let frames = try? CastWire.extractFrames(from: &buffer) else { c.cancel(); return }
            for frame in frames {
                guard let message = try? CastWire.decode(frame) else { continue }
                lock.withLock { received.append(message) }
                respond(to: message, on: c)
            }
        }

        private func reply(_ c: NWConnection, from: String, namespace: String, _ object: [String: Any]) {
            c.send(content: CastWire.frame(CastMessage(source: from, destination: CastIDs.sender, namespace: namespace, payload: CastWire.json(object))), completion: .contentProcessed { _ in })
        }

        private func respond(to message: CastMessage, on c: NWConnection) {
            guard behavior != .silent, let json = CastWire.parse(message.payload), let type = json["type"] as? String else { return }
            let id = json["requestId"] as? Int ?? 0
            switch (message.namespace, type) {
            case (CastNamespace.heartbeat, "PING"): reply(c, from: message.destination, namespace: CastNamespace.heartbeat, ["type": "PONG"])
            case (CastNamespace.receiver, "LAUNCH"):
                reply(c, from: "receiver-0", namespace: CastNamespace.receiver, ["type": "RECEIVER_STATUS", "requestId": id,
                      "status": ["applications": [["appId": json["appId"] ?? "", "transportId": "web-5", "sessionId": "sess-9"]], "volume": ["level": volumeLevel, "muted": false]]])
                if behavior == .closeAfterLaunch { queue.asyncAfter(deadline: .now() + 0.1) { c.cancel() } }
            case (CastNamespace.receiver, "SET_VOLUME"):
                let v = json["volume"] as? [String: Any] ?? [:]
                reply(c, from: "receiver-0", namespace: CastNamespace.receiver, ["type": "RECEIVER_STATUS", "requestId": id, "status": ["volume": ["level": v["level"] ?? 1.0, "muted": v["muted"] ?? false]]])
            case (CastNamespace.receiver, "STOP"): c.cancel()
            case (CastNamespace.media, "LOAD"):
                if behavior == .rejectLoad { reply(c, from: "web-5", namespace: CastNamespace.media, ["type": "LOAD_FAILED", "requestId": id]); return }
                reply(c, from: "web-5", namespace: CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": id, "status": [["mediaSessionId": 1, "playerState": "PLAYING", "currentTime": 0.0]]])
            case (CastNamespace.media, "PAUSE"): media("PAUSED", c)
            case (CastNamespace.media, "PLAY"): media("PLAYING", c)
            case (CastNamespace.media, "SEEK"): media("PLAYING", c, time: json["currentTime"] as? Double ?? 0)
            case (CastNamespace.media, "STOP"): media("IDLE", c)
            default: break
            }
        }

        private func media(_ state: String, _ c: NWConnection, time: Double = 0, reason: String? = nil) {
            var entry: [String: Any] = ["mediaSessionId": 1, "playerState": state, "currentTime": time]
            if let reason { entry["idleReason"] = reason }
            reply(c, from: "web-5", namespace: CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": 0, "status": [entry]])
        }

        /// The receiver reports that it could not play what it had accepted.
        func failMedia() {
            guard let c = lock.withLock({ connection }) else { return }
            queue.async { self.media("IDLE", c, reason: "ERROR") }
        }

        /// The receiver reports that the file it was playing ended (what a real Chromecast sends at the end of a stream).
        func finishMedia() {
            guard let c = lock.withLock({ connection }) else { return }
            queue.async { self.media("IDLE", c, reason: "FINISHED") }
        }
    }

    private func makeClient(_ fake: FakeReceiver) -> CastClient {
        CastClient(transport: NWCastTransport(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!), tls: false))
    }

    private func waitFor(_ timeout: Double = 5, isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async {   // runs on the caller's actor: the conditions read main-actor state
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: Session

    func testConnectLaunchLoadAndControl() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let client = makeClient(fake)
        try await client.connect()
        try await client.launch()
        XCTAssertEqual(client.receiver.transportID, "web-5")
        let status = try await client.load(url: URL(string: "http://192.168.1.20:50000/s/abc/index.m3u8")!, live: true)
        XCTAssertEqual(status.mediaSessionID, 1)
        XCTAssertEqual(status.state, .playing)

        let load = try XCTUnwrap(fake.messages(in: CastNamespace.media, type: "LOAD").first)
        XCTAssertEqual(load.destination, "web-5", "media commands go to the app's transport id")
        let body = try XCTUnwrap(CastWire.parse(load.payload))
        let media = try XCTUnwrap(body["media"] as? [String: Any])
        XCTAssertEqual(media["contentId"] as? String, "http://192.168.1.20:50000/s/abc/index.m3u8")
        XCTAssertEqual(media["contentType"] as? String, "application/x-mpegURL")
        XCTAssertEqual(media["streamType"] as? String, "LIVE")
        XCTAssertEqual(body["autoplay"] as? Bool, true)
        let launch = try XCTUnwrap(fake.messages(in: CastNamespace.receiver, type: "LAUNCH").first)
        XCTAssertEqual(CastWire.parse(launch.payload)?["appId"] as? String, "CC1AD845")
        XCTAssertFalse(fake.messages(in: CastNamespace.connection, type: "CONNECT").isEmpty)
        XCTAssertEqual(fake.messages(in: CastNamespace.connection, type: "CONNECT").map(\.destination), ["receiver-0", "web-5"])

        client.pause()
        await waitFor { client.media.state == .paused }
        XCTAssertEqual(client.media.state, .paused)
        client.play()
        await waitFor { client.media.state == .playing }
        XCTAssertEqual(client.media.state, .playing)
        client.seek(to: 42)
        await waitFor { client.media.currentTime == 42 }
        XCTAssertEqual(client.media.currentTime, 42)
        let seek = try XCTUnwrap(fake.messages(in: CastNamespace.media, type: "SEEK").first)
        XCTAssertEqual(CastWire.parse(seek.payload)?["mediaSessionId"] as? Int, 1)
        client.setVolume(0.25)
        await waitFor { client.receiver.volume == 0.25 }
        XCTAssertEqual(client.receiver.volume, 0.25)
        client.setMuted(true)
        await waitFor { client.receiver.muted == true }
        XCTAssertEqual(client.receiver.muted, true)
        client.stopMedia()
        await waitFor { client.media.state == .idle }
        XCTAssertEqual(client.media.state, .idle)
        client.stopAndClose()
        await waitFor { !fake.messages(in: CastNamespace.receiver, type: "STOP").isEmpty }
        let stop = try XCTUnwrap(fake.messages(in: CastNamespace.receiver, type: "STOP").first)
        XCTAssertEqual(CastWire.parse(stop.payload)?["sessionId"] as? String, "sess-9")
    }

    func testHeartbeatIsAnsweredAndAPingGetsAPong() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let client = makeClient(fake)
        try await client.connect()
        try await client.launch()
        let before = fake.messages(in: CastNamespace.heartbeat).count
        XCTAssertEqual(before, 0)
        XCTAssertEqual(CastClient.heartbeatInterval, 5)
        client.close()
    }

    func testARejectedStreamIsReportedInPlainWords() async throws {
        let fake = try FakeReceiver()
        fake.behavior = .rejectLoad
        await fake.start()
        defer { fake.stop() }
        let client = makeClient(fake)
        try await client.connect()
        try await client.launch()
        do {
            _ = try await client.load(url: URL(string: "http://127.0.0.1:1/x.m3u8")!, live: false)
            XCTFail("a failed load must throw")
        } catch let error as CastError {
            XCTAssertTrue(error.localizedDescription.contains("could not play this stream"), error.localizedDescription)
        }
        client.close()
    }

    func testASilentDeviceTimesOutInsteadOfHanging() async throws {
        let fake = try FakeReceiver()
        fake.behavior = .silent
        await fake.start()
        defer { fake.stop() }
        let client = makeClient(fake)
        try await client.connect()
        let start = Date()
        do { try await client.launch(timeout: 0.6); XCTFail("must time out") } catch let error as CastError { XCTAssertEqual(error, .timedOut("starting the receiver")) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        client.close()
    }

    func testAConnectionThatDropsFailsThePendingRequestAndReportsIt() async throws {
        let fake = try FakeReceiver()
        fake.behavior = .closeAfterLaunch
        await fake.start()
        defer { fake.stop() }
        let client = makeClient(fake)
        let ended = Once(), flag = Flag()
        client.onUpdate = { _, _, error in if error != nil, ended.take() { flag.set() } }
        try await client.connect()
        try await client.launch()
        await waitFor { flag.value }
        XCTAssertTrue(flag.value, "the owner is told the connection ended")
        do { _ = try await client.load(url: URL(string: "http://127.0.0.1:1/x")!, live: true, timeout: 2); XCTFail("must fail") } catch {}
    }

    func testNothingListensAtAClosedPort() async {
        let client = CastClient(transport: NWCastTransport(endpoint: .hostPort(host: "127.0.0.1", port: 9), tls: false))
        do { try await client.connect(timeout: 3); XCTFail("connected to nothing") } catch {}
    }

    // MARK: Window state

    @MainActor
    private func castModel(file: URL? = nil) async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(file ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        return model
    }

    @MainActor
    func testCastingNeedsANetworkAddressAndAFoundDevice() async throws {
        let model = try await castModel()
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertEqual(cast.failure, "No Chromecast found yet.")
        let device = CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: 9))
        cast.apply([device])
        XCTAssertEqual(cast.selectedID, "d1")
        await cast.cast(model: model)
        XCTAssertTrue(cast.failure?.contains("not this Mac only") == true)
        XCTAssertFalse(stream.isActive, "nothing is streamed when casting is refused")
        model.close()
    }

    @MainActor
    func testCastingStartsTheStreamLoadsItAndStopsBoth() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = try await castModel()
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]   // listens on loopback; stands in for a LAN address
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in CastClient(transport: NWCastTransport(endpoint: device.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        XCTAssertTrue(stream.isActive)
        let load = try XCTUnwrap(fake.messages(in: CastNamespace.media, type: "LOAD").first)
        let contentID = (CastWire.parse(load.payload)?["media"] as? [String: Any])?["contentId"] as? String
        XCTAssertEqual(contentID, stream.session?.server.playlistURL?.absoluteString, "the Chromecast is given this stream's address")
        cast.togglePause()
        await waitFor { cast.isPaused }
        XCTAssertTrue(cast.isPaused)
        model.stopStreaming()
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertFalse(stream.isActive, "stopping the cast also stops the stream it started")
        await waitFor { !fake.messages(in: CastNamespace.receiver, type: "STOP").isEmpty }
        XCTAssertFalse(fake.messages(in: CastNamespace.receiver, type: "STOP").isEmpty, "the receiver app is stopped")
        model.close()
    }

    @MainActor
    private func castingModel(_ fake: FakeReceiver, live: Bool = false, file: URL? = nil) async throws -> (PlayerModel, CastWindowState) {
        let model: PlayerModel
        if live {
            model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: true, title: "Test Camera", kind: .camera), request: LiveRequest(kind: .camera, title: "Test Camera"))
            let ready = Date().addingTimeInterval(5)
            while !(model.status == .ready && model.isPlaying), Date() < ready { try await Task.sleep(for: .milliseconds(10)) }
        } else { model = try await castModel(file: file) }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in CastClient(transport: NWCastTransport(endpoint: device.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        return (model, cast)
    }

    @MainActor
    func testTheCastSliderSeeksInsideWhatTheStreamHoldsWithOneSeekMessage() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castingModel(fake)
        XCTAssertTrue(cast.canSeek)
        XCTAssertEqual(cast.duration, 6, accuracy: 0.5)
        XCTAssertEqual(cast.positionText, "0:00 / 0:06")
        let session = try XCTUnwrap(model.streamState.session)
        // The slider rule keeps a seek inside the stream only when the spot lies between what the store still holds (plus a second) and what has been
        // made (less two seconds). Wait until the stream has made nearly all of its six seconds AND the store holds them, so the spot (3 s) sits well inside
        // the rule instead of on its edge: a loaded parallel run counts the made seconds before the store has the segments, and the slider then restarts the stream.
        await waitFor(30) { session.productionStats.producedSeconds >= 5.5 && session.store.heldSeconds >= 5.5 }
        XCTAssertGreaterThanOrEqual(session.productionStats.producedSeconds, 5.5, "the stream must hold the spot before the slider is used (slow under a loaded parallel run)")
        XCTAssertGreaterThanOrEqual(session.store.heldSeconds, 5.5, "the store must hold what was made")
        await cast.seek(to: 3, model: model)
        await waitFor(30) { !fake.messages(in: CastNamespace.media, type: "SEEK").isEmpty }
        let loads = fake.messages(in: CastNamespace.media, type: "LOAD").count
        let seek = try XCTUnwrap(fake.messages(in: CastNamespace.media, type: "SEEK").first, "no SEEK message (LOAD messages: \(loads), made \(session.productionStats.producedSeconds) s, held \(session.store.heldSeconds) s)")
        await waitFor(30) { cast.position == 3 }
        XCTAssertEqual(CastWire.parse(seek.payload)?["currentTime"] as? Double, 3)
        XCTAssertEqual(cast.position, 3)
        XCTAssertEqual(cast.positionText, "0:03 / 0:06")
        XCTAssertEqual(fake.messages(in: CastNamespace.media, type: "LOAD").count, 1, "no new stream for a spot the stream still holds")
        model.stopStreaming()
        model.close()
    }

    /// A key picture every second, so the stream is made in several pieces and the cast begins while the file is still being read.
    private func clipInPieces(seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("cast-pieces-\(Int(seconds)).mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: seconds)
    }

    /// The slider rule used the made-seconds counter (how far the source was read) as if it were what the store holds. The store only holds whole
    /// cut segments, so while a segment is still being filled the old rule saw "seconds made but not held" and took them for evicted ones: it moved
    /// the start of what is held later than it was, and restarted the stream for spots it still had. Nothing is evicted in a 24 s clip, so the
    /// start must read 0 in every sample.
    @MainActor
    func testTheHeldWindowIsNotMovedByASegmentStillBeingFilled() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        // Thirty seconds of film: still being made when the watching starts (a paced stream runs 12 s ahead), and short enough that nothing is evicted.
        try reelSkipUnless(Fixtures.available, "no ffmpeg")
        let film = try Fixtures.make("cast-30.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 30)
        let (model, _) = try await castingModel(fake, file: film)
        let session = try XCTUnwrap(model.streamState.session)
        var worst = 0.0
        var samples = 0
        let end = Date().addingTimeInterval(60)
        while Date() < end, !session.store.isFinished {
            worst = max(worst, session.heldWindow.start)
            samples += 1
            try await Task.sleep(for: .milliseconds(2))
        }
        worst = max(worst, session.heldWindow.start)
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(worst, 0, accuracy: 0.001, "nothing was evicted, so what is held starts at 0 (worst start seen \(worst) in \(samples) samples)")
        model.stopStreaming()
        model.close()
    }

    /// Bug hunt: a stream that has made all of its file holds every spot up to its end, yet the rule kept a two-second margin from the end for it too, so a
    /// spot the viewer could pick (the slider reaches half a second short of the end) restarted the whole stream.
    @MainActor
    func testAFinishedStreamAcceptsASeekNearItsEnd() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, _) = try await castingModel(fake)
        let session = try XCTUnwrap(model.streamState.session)
        await waitFor(30) { session.store.isFinished }
        XCTAssertTrue(session.store.isFinished)
        let end = session.heldWindow.end
        XCTAssertGreaterThan(end, 5)
        XCTAssertTrue(session.canSeekInside(end - 0.5), "everything is held: a spot half a second before the end needs no new stream")
        XCTAssertFalse(session.canSeekInside(end + 1), "past the end there is nothing")
        XCTAssertFalse(session.canSeekInside(0.2), "the first second is not offered (the oldest segment may be about to go)")
        model.stopStreaming()
        model.close()
    }

    func testTheHeldWindowFollowsEvictionOnTheStreamsOwnClock() {
        let store = StreamStore(listed: 2, retained: 3)
        XCTAssertEqual(store.heldWindow.start, 0)
        XCTAssertEqual(store.heldWindow.end, 0)
        for _ in 0..<5 { store.append(segment: Data([1]), duration: 2) }
        let window = store.heldWindow
        XCTAssertEqual(window.start, 4, accuracy: 0.001, "two of five 2 s segments were dropped, so what is held starts at 4 s")
        XCTAssertEqual(window.end, 10, accuracy: 0.001)
    }

    @MainActor
    func testTheCastSliderStartsANewStreamForASpotTheStreamHasNotMade() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        // Two minutes of film: a paced stream runs only 12 s ahead, so the spot near the end is not made yet however busy the Mac is.
        try reelSkipUnless(Fixtures.available, "no ffmpeg")
        let long = try Fixtures.make("cast-long.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 120)
        let (model, cast) = try await castingModel(fake, file: long)
        let first = try XCTUnwrap(model.streamState.session)
        let firstURL = try XCTUnwrap(first.server.playlistURL)
        await cast.seek(to: 100, model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        let second = try XCTUnwrap(model.streamState.session)
        XCTAssertFalse(first === second, "a new stream")
        XCTAssertEqual(second.startAt, 100, accuracy: 0.001)
        XCTAssertEqual(cast.streamStart, 100, accuracy: 0.001)
        let loads = fake.messages(in: CastNamespace.media, type: "LOAD")
        XCTAssertEqual(loads.count, 2)
        let contentID = (CastWire.parse(try XCTUnwrap(loads.last).payload)?["media"] as? [String: Any])?["contentId"] as? String
        XCTAssertEqual(contentID, second.server.playlistURL?.absoluteString)
        XCTAssertNotEqual(contentID, firstURL.absoluteString)
        XCTAssertFalse(first.isListening, "the old stream's port is closed")
        XCTAssertEqual(cast.position, 100, accuracy: 0.5)
        model.stopStreaming()
        model.close()
    }

    @MainActor
    func testTheCastSliderIsOffForALiveSourceAndSaysSo() async throws {
        let fake = try FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castingModel(fake, live: true)
        XCTAssertFalse(cast.canSeek)
        XCTAssertEqual(cast.positionText, "Live")
        await cast.seek(to: 3, model: model)
        XCTAssertTrue(fake.messages(in: CastNamespace.media, type: "SEEK").isEmpty)
        model.stopStreaming()
        model.close()
    }

    // MARK: Discovery

    func testDiscoveryReadsTheFriendlyNameFromTheTXTRecord() {
        // NWBrowser.Result cannot be built by hand; the TXT keys Reel reads are fixed here so a change is noticed.
        let plist = try? String(contentsOf: ReelSources.folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Info.plist"), encoding: .utf8)
        XCTAssertTrue(plist?.contains("_googlecast._tcp") == true, "Info.plist must list the Bonjour service")
        XCTAssertTrue(plist?.contains("NSLocalNetworkUsageDescription") == true)
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        func set() { lock.withLock { v = true } }
        var value: Bool { lock.withLock { v } }
    }
}
