import XCTest
@testable import Reel

/// Hunt X6, area 4: a Chromecast that answers out of order, answers for an earlier request, errors, answers slowly, or vanishes. The transport is
/// a fake that hands the client the frames a hostile receiver would send.
final class BugHuntX6CastTests: XCTestCase {
    final class Fake: CastTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var onData: (@Sendable (Data) -> Void)?
        private var onClose: (@Sendable () -> Void)?
        var sent: [CastMessage] = []
        /// Called with every message the client sends; returns frames to answer with (after an optional delay).
        var script: (CastMessage) -> [(delay: Double, message: CastMessage)] = { _ in [] }
        func open(timeout: TimeInterval) async throws {}
        func setHandlers(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) { self.onData = onData; self.onClose = onClose }
        func send(_ data: Data) {
            var buffer = data
            guard let frames = try? CastWire.extractFrames(from: &buffer), let message = frames.first.flatMap({ try? CastWire.decode($0) }) else { return }
            lock.lock(); sent.append(message); lock.unlock()
            for reply in script(message) {
                DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in onData?(CastWire.frame(reply.message)) }
            }
        }
        func close() {}
        func vanish() { onClose?() }
        func push(_ data: Data) { onData?(data) }
    }

    private func message(_ namespace: String, _ object: [String: Any], to: String = CastIDs.sender) -> CastMessage {
        CastMessage(source: "receiver-0", destination: to, namespace: namespace, payload: CastWire.json(object))
    }

    private func requestID(_ m: CastMessage) -> Int { (CastWire.parse(m.payload)?["requestId"] as? Int) ?? -1 }

    private func launchedClient(_ fake: Fake) async throws -> CastClient {
        let launchScript = fake.script
        fake.script = { m in
            guard CastWire.parse(m.payload)?["type"] as? String == "LAUNCH" else { return launchScript(m) }
            return [(0, self.message(CastNamespace.receiver, ["type": "RECEIVER_STATUS", "requestId": self.requestID(m), "status": ["applications": [["appId": CastIDs.defaultMediaReceiver, "transportId": "tr-1", "sessionId": "s1"]], "volume": ["level": 0.5, "muted": false]]]))]
        }
        let client = CastClient(transport: fake)
        try await client.connect()
        try await client.launch(timeout: 3)
        fake.script = launchScript
        return client
    }

    /// An answer that belongs to an earlier request (another file the receiver was playing) must not be taken as the answer to this load.
    func testAStaleMediaStatusIsNotTheAnswerToTheLoad() async throws {
        let fake = Fake()
        let client = try await launchedClient(fake)
        fake.script = { m in
            guard CastWire.parse(m.payload)?["type"] as? String == "LOAD" else { return [] }
            let id = self.requestID(m)
            let stale = self.message(CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": id - 1, "status": [["mediaSessionId": 7, "playerState": "PLAYING", "currentTime": 40.0]]])
            let right = self.message(CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": id, "status": [["mediaSessionId": 8, "playerState": "BUFFERING", "currentTime": 0.0]]])
            return [(0, stale), (0.15, right)]
        }
        let status = try await client.load(url: URL(string: "http://192.0.2.1:1/s/t/index.m3u8")!, live: false, timeout: 3)
        XCTAssertEqual(status.mediaSessionID, 8, "the load was answered with the earlier file's session")
    }

    /// An error for an earlier request must not fail this one.
    func testAnEarlierRequestsFailureIsIgnored() async throws {
        let fake = Fake()
        let client = try await launchedClient(fake)
        fake.script = { m in
            guard CastWire.parse(m.payload)?["type"] as? String == "LOAD" else { return [] }
            let id = self.requestID(m)
            return [(0, self.message(CastNamespace.media, ["type": "LOAD_FAILED", "requestId": id - 1])),
                    (0.1, self.message(CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": id, "status": [["mediaSessionId": 3, "playerState": "PLAYING"]]]))]
        }
        let status = try await client.load(url: URL(string: "http://192.0.2.1:1/x.m3u8")!, live: false, timeout: 3)
        XCTAssertEqual(status.mediaSessionID, 3)
    }

    /// A receiver that vanishes mid-request, junk between frames, and an answer long after the timeout: each ends cleanly and never traps.
    func testVanishingJunkAndLateAnswersEndCleanly() async throws {
        let fake = Fake()
        let client = try await launchedClient(fake)
        fake.script = { m in
            if CastWire.parse(m.payload)?["type"] as? String == "LOAD" { return [(1.0, self.message(CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": self.requestID(m), "status": [["mediaSessionId": 1]]]))] }
            return []
        }
        do { _ = try await client.load(url: URL(string: "http://192.0.2.1:1/x.m3u8")!, live: false, timeout: 0.3); XCTFail("the slow answer should have timed out") }
        catch { XCTAssertEqual(error as? CastError, .timedOut("loading the stream")) }
        try await Task.sleep(for: .seconds(1.2))             // the late answer arrives now: ignored
        var g = SystemRandomNumberGenerator()
        for _ in 0..<200 { fake.push(Data((0..<Int.random(in: 1...300, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) })) }
        fake.push(Data([0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3]))   // a frame that claims 4 GB
        try await Task.sleep(for: .milliseconds(200))
        fake.vanish()
        do { _ = try await client.load(url: URL(string: "http://192.0.2.1:1/x.m3u8")!, live: false, timeout: 1); XCTFail("a vanished receiver cannot load") } catch {}
    }
}
