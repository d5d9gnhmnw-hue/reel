import Network
import XCTest
@testable import Reel

/// From the check of lane V6: what a cast knows of its file's length, a stream that began before its recording was read through, and what is copied.
@MainActor
final class HuntV6CheckTests: HuntV6Case {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A recording still being written is longer by now than when it was opened: the cast has the player's length and place, not the older one.
    func testACastOfARecordingInProgressKeepsThePlayersLength() async throws {
        let url = scratch.appendingPathComponent("growing.ts")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-v", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                       "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "40", "-flush_packets", "1", "-f", "mpegts", url.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        await spin(15) { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) > 300_000 }
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        defer { model.shutdown() }
        model.open(url, autoplay: true)
        await spin(30) { model.status == .ready && model.liveTimeline != nil && model.duration > (model.info?.duration ?? 0) + 4 && model.currentTime > (model.info?.duration ?? 0) + 1 }
        let opened = try XCTUnwrap(model.info?.duration)
        XCTAssertGreaterThan(model.duration, opened + 3, "the recording grew while it played")
        let fake = try CastTests.FakeReceiver()
        await fake.start(); defer { fake.stop() }
        let stream = model.streamState, cast = stream.cast
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        let length = model.duration, place = model.currentTime
        await cast.cast(model: model)
        defer { model.stopStreaming() }
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        await spin(1)
        XCTAssertGreaterThanOrEqual(cast.duration, length - 0.5)
        XCTAssertGreaterThanOrEqual(cast.position, place - 0.5)
    }

    /// A big recording is read through beside its stream. Where its clock starts over, the stream goes on.
    func testAStreamThatBeganBeforeTheRecordingWasReadThroughGoesOnOverTheJump() async throws {
        for (name, codecs, ext) in [("copy", E1Joined.h264, "ts"), ("encode", E1Joined.mpeg2, "mpg")] {
            let part = try E1Joined.part("v6-over-\(name).\(ext)", codecs, offset: 0)
            let url = try E2.fresh(try E1Joined.join("v6-over-j-\(name).\(ext)", [part, part, part]))
            defer { try? FileManager.default.removeItem(at: url) }
            let saved = TimelineMap.synchronousLimit
            TimelineMap.synchronousLimit = 0
            let gate = DispatchSemaphore(value: 0)
            TimelineMap.beforeRead = { if gate.wait(timeout: .now() + 20) == .success { gate.signal() } }
            defer { gate.signal(); TimelineMap.beforeRead = nil; TimelineMap.synchronousLimit = saved }
            let map = try XCTUnwrap(TimelineMap.shared(for: url, kind: ext == "ts" ? .transport : .program))
            defer { map.release() }
            let store = StreamStore()
            let producer = FileStreamProducer(url: url, plan: StreamPlan.make(info: try MediaProbe.probe(url)), store: store, startAt: 0, paced: false)
            let packets = Counter()
            producer.beforeEachPacket = {
                guard packets.next() == 20 else { return }
                gate.signal()
                let end = Date().addingTimeInterval(10)
                while !map.wasReadThrough, Date() < end { Thread.sleep(forTimeInterval: 0.01) }
            }
            producer.start()
            defer { producer.stop() }
            await spin(30) { producer.stats.finished }
            XCTAssertTrue(producer.stats.finished)
            XCTAssertNil(producer.stats.failure, name)
            XCTAssertEqual(producer.stats.producedSeconds, 12, accuracy: 0.6, name)
        }
    }

    private final class Counter: @unchecked Sendable { private var n = 0; func next() -> Int { n += 1; return n } }
}
