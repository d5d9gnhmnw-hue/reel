import AppKit
import AVFoundation
import Darwin
import XCTest
@testable import Reel

@MainActor
final class HuntY2SmallTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("y2small") }
    override func tearDown() {
        RecordingRegistry.waitForOK = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    // MARK: Two recordings with one name

    private func sound(_ recorder: LiveFileRecorder) throws {
        for i in 0..<10 {
            recorder.liveSource(didOutputAudio: try XCTUnwrap(SyntheticMedia.audioSample(time: CMTime(value: CMTimeValue(i * 960), timescale: 48_000))))
        }
    }

    private func stop(_ recorder: LiveFileRecorder) async {
        let done = expectation(description: "stopped")
        recorder.stop { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 60)
    }

    func testTwoRecordingsBegunInTheSameSecondGetNamesOfTheirOwn() async throws {
        let first = LiveFileRecorder(folder: scratch, baseName: "same", audioOnly: true)
        let second = LiveFileRecorder(folder: scratch, baseName: "same", audioOnly: true)
        XCTAssertNotEqual(first.outputURL, second.outputURL)
        try sound(first)
        await wait(30) { first.audioBuffers > 0 }
        try sound(second)
        await wait(30) { second.audioBuffers > 0 || second.failure != nil }
        XCTAssertNil(second.failure)
        await stop(second)
        await stop(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.outputURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.outputURL.path))
    }

    func testARecordingThatCouldNotStartLeavesAFileThatIsNotItsOwn() async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "theirs", audioOnly: true)
        try Data("someone else's".utf8).write(to: recorder.outputURL)
        try sound(recorder)
        await wait(30) { recorder.failure != nil }
        XCTAssertNotNil(recorder.failure)
        await stop(recorder)
        XCTAssertEqual(try? String(contentsOf: recorder.outputURL, encoding: .utf8), "someone else's")
    }

    // MARK: A stream that can be read once

    /// A UDP port on this Mac that is being read, the way the window's player reads it.
    private func busyPort() throws -> (socket: Int32, port: UInt16) {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, length) == 0 && getsockname(s, $0, &length) == 0 } }
        XCTAssertTrue(bound)
        return (s, UInt16(bigEndian: address.sin_port))
    }

    func testAStreamSentToThisMacSaysInPlainWordsThatItCanBeReadOnce() throws {
        let busy = try busyPort()
        defer { close(busy.socket) }
        let recorder = LiveRecorder(source: URL(string: "udp://@127.0.0.1:\(busy.port)")!, folder: scratch, baseName: "udp")
        recorder.start()
        let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60), "hang")
        guard case .failure(let error) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(error.localizedDescription, "This stream can be read only once on this Mac. Close its window, then use Record in Background.")
    }

    func testARecordingThatCannotStartIsToldOnce() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let file = scratch.appendingPathComponent("live.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=6"] + HuntY2Media.encode + ["-f", "mpegts", "-y", file.path])
        let data = try Data(contentsOf: file)
        let server = try StubServer()
        defer { server.stop() }
        let gone = OSAllocatedFlag()
        // No length: a live feed, until it is switched off.
        server.route("/live.ts") { _, c in
            if gone.isSet { c.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); return }
            c.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
            c.send(data)
            Darwin.shutdown(c.fd, SHUT_WR)
        }
        let saved = RecordingRegistry.shared.preferences
        defer { RecordingRegistry.shared.preferences = saved }
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(scratch)
        RecordingRegistry.shared.preferences = preferences
        var told: [String] = []
        RecordingRegistry.waitForOK = { told.append($0.informativeText) }
        let player = Preferences(defaults: MemoryDefaults())
        player.resumePlayback = false
        let model = PlayerModel(preferences: player)
        model.volume = 0
        defer { model.shutdown() }
        model.open(server.base("/live.ts"), autoplay: false)
        await wait(60) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        gone.set()
        RecordingRegistry.shared.start(model)
        await wait(60) { !told.isEmpty }
        await wait(1)
        XCTAssertEqual(told.count, 1, "\(told)")
        XCTAssertFalse(RecordingRegistry.shared.isRecording(model))
    }

    // MARK: The network changes

    private final class Addresses { var list: [NetworkChoice] = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)] }

    private func streaming(_ addresses: Addresses) async throws -> (PlayerModel, StreamWindowState) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        model.open(X5.fixture("pattern-h264-aac.mp4"))
        await wait(60) { model.status == .ready }
        let state = model.streamState
        state.addressList = { addresses.list }
        state.choices = addresses.list
        state.selectedAddress = "127.0.0.1"
        state.graceSeconds = 120
        state.addressPatience = 1.5
        await state.start(model: model)
        XCTAssertEqual(state.phase == .off, false)
        return (model, state)
    }

    func testAStreamWhoseAddressIsGoneStopsAndSaysWhy() async throws {
        let addresses = Addresses()
        let (model, state) = try await streaming(addresses)
        defer { model.close() }
        addresses.list = [NetworkChoice(interfaceName: "en0", address: "192.0.2.7", isLoopback: false)]
        await wait(30) { state.phase == .off }
        XCTAssertEqual(state.phase, .off)
        XCTAssertNil(state.session)
        XCTAssertEqual(state.failure, "This Mac's network address changed, so the stream stopped.")
    }

    func testAShortDropOfTheNetworkDoesNotEndAStream() async throws {
        let addresses = Addresses()
        let (model, state) = try await streaming(addresses)
        defer { model.close() }
        state.addressPatience = 20
        let kept = addresses.list
        addresses.list = []
        await wait(1.5)
        addresses.list = kept
        state.addressPatience = 1.5
        await wait(2.5)
        XCTAssertNotEqual(state.phase, .off)
        XCTAssertNil(state.failure)
    }
}

/// A flag a server's thread reads.
private final class OSAllocatedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
