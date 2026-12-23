import AVFoundation
import CFFmpeg
import Network
import XCTest
@testable import Reel

/// The cures from the check of lane O2: disc and broadcast files, open groups of pictures, a sound track that has ended, and Stop or the
/// slider at awkward moments of a cast or a send to a TV. Everything on 127.0.0.1, generated files only.
@available(macOS, deprecated: 27.0)
extension HuntO2StreamTests {
    // MARK: Disc and broadcast files

    private func discFile(_ name: String = "disc.vob") throws -> URL {
        try beepClip(name, seconds: 14, gop: 15, video: ["-c:v", "mpeg2video", "-b:v", "2M", "-bf", "2"], audio: ["-c:a", "ac3"])
    }

    /// Two Dolby Digital packets with the same time ended the whole stream, or gave none.
    func testDolbyDigitalFromAProgramStreamPlaysToTheEnd() async throws {
        let url = try discFile()
        for start in [0.0, 3.3, 6.1] {
            let r = try await produce(url, startAt: start)
            let h = try await hear(r.joined)
            XCTAssertGreaterThan(h.audioEnd, 14 - start - 1, "from \(start)")
            XCTAssertGreaterThan(h.peak, 0.02, "from \(start)")
        }
    }

    /// The start that ended Reel in the check (FFmpeg cannot seek well in so small a file, so the stream starts late).
    func testAProgramStreamStartedInTheMiddleDoesNotEndReel() async throws {
        let url = try discFile("disc.mpg")
        let r = try await produce(url, startAt: 3.5)
        XCTAssertNil(r.stats.failure)
    }

    /// A write that fails in the middle of the kept sound must leave nothing on the list for the caller to free again.
    func testKeptSoundThatCannotBeWrittenIsFreedOnce() {
        var held = (0..<3).compactMap { _ -> UnsafeMutablePointer<AVPacket>? in
            let p = av_packet_alloc()
            if let p { XCTAssertEqual(av_new_packet(p, 64), 0) }
            return p
        }
        var sent = 0
        XCTAssertThrowsError(try FileStreamProducer.handOver(&held) { _ in
            sent += 1
            if sent == 2 { throw FFmpegError(-1, "refused") }
        })
        XCTAssertTrue(held.isEmpty)
        for p in held { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }   // what the producer does on its way out
    }

    private func assertTogether(_ url: URL, forceEncode: Bool = false, startAt: Double = 0, file: StaticString = #filePath, line: UInt = #line) async throws {
        let r = try await produce(url, forceEncode: forceEncode, startAt: startAt)
        XCTAssertTrue(r.plan.needsVideoEncoder, r.plan.summary, file: file, line: line)
        let h = try await hear(r.joined)
        XCTAssertLessThan(abs(h.audioStart - h.videoStart), 0.1, "sound \(h.audioStart), picture \(h.videoStart)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 3, file: file, line: line)
        XCTAssertLessThan(h.worstSync, 0.06, "flashes \(h.flashes) beeps \(h.beeps)", file: file, line: line)
    }

    /// A converted broadcast recording that begins, or is started, between two key pictures.
    func testAConvertedTransportStreamStartedBetweenKeyPicturesKeepsSoundAndPictureTogether() async throws {
        let url = try beepClip("tv-seek.ts", seconds: 12, gop: 60)
        try await assertTogether(url, forceEncode: true, startAt: 3.5)
    }

    func testARecordingThatBeginsBetweenKeyPicturesKeepsSoundAndPictureTogether() async throws {
        let whole = try beepClip("tv-whole.ts", seconds: 12, gop: 60, video: ["-c:v", "mpeg2video", "-b:v", "2M", "-bf", "2"], audio: ["-c:a", "ac3"])
        let data = try Data(contentsOf: whole)
        // Cut off the first part at a transport packet boundary, inside the first group of pictures.
        let cut = whole.deletingLastPathComponent().appendingPathComponent("tv-cut.ts")
        try Data(data.dropFirst(data.count / 188 / 16 * 188)).write(to: cut)
        try await assertTogether(cut)
    }

    // MARK: Open groups of pictures

    func testAnOpenGroupMKVCanBeStartedInTheMiddle() async throws {
        let url = try ffmpeg("open.mkv", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", Self.beep, "-t", "12", "-g", "60", "-keyint_min", "60",
                                           "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-x265-params", "open-gop=1:bframes=4:scenecut=0:log-level=error", "-c:a", "aac"])
        for start in [3.5, 5, 6.2, 9.9] {
            let r = try await produce(url, startAt: start)
            XCTAssertEqual(r.plan.video, .copy)
            let h = try await hear(r.joined, flashes: false)
            XCTAssertGreaterThan(h.videoFrames, 30, "from \(start)")
        }
    }

    // MARK: A sound track that has ended

    func testAStartAfterACopiedDolbyTrackHasEndedStillGivesAStream() async throws {
        let url = try ffmpeg("short-sound.mkv", ["-f", "lavfi", "-i", Self.flash, "-f", "lavfi", "-t", "5", "-i", Self.beep, "-t", "14", "-g", "30",
                                                  "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "ac3"])
        let r = try await produce(url, startAt: 7)
        let h = try await hear(r.joined, flashes: false)
        XCTAssertGreaterThan(h.videoFrames, 150)
        XCTAssertEqual(h.audioCodec, "aac ", "silence stands in")
        XCTAssertEqual(r.plan.video, .copy)
    }

    // MARK: No time below zero

    /// The decode time of every fragment (`tfdt`), read as the unsigned number a receiver reads.
    private func fragmentTimes(_ data: Data) -> [UInt64] {
        let bytes = [UInt8](data)
        var out: [UInt64] = []
        for i in 0..<max(0, bytes.count - 16) where bytes[i] == 0x74 && bytes[i + 1] == 0x66 && bytes[i + 2] == 0x64 && bytes[i + 3] == 0x74 {
            let count = bytes[i + 4] == 1 ? 8 : 4
            var value: UInt64 = 0
            for b in bytes[(i + 8)..<(i + 8 + count)] { value = value << 8 | UInt64(b) }
            out.append(count == 4 && value > 0x7FFF_FFFF ? UInt64.max : value)
        }
        return out
    }

    func testConvertedSoundThatLeadsThePictureHasNoTimeBelowZero() async throws {
        let url = try ffmpeg("lead.mkv", ["-itsoffset", "0.2", "-f", "lavfi", "-i", Self.flash, "-f", "lavfi", "-i", Self.beep, "-t", "6", "-g", "30",
                                           "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let r = try await produce(url, forceEncode: true)
        let times = fragmentTimes(try Data(contentsOf: r.joined))
        XCTAssertGreaterThanOrEqual(times.count, 2)
        XCTAssertTrue(times.allSatisfy { $0 < 1 << 40 }, "\(times)")
    }
}

/// Stop, a second start and the slider while a cast or a send to a TV is between two of its steps.
@available(macOS, deprecated: 27.0)
@MainActor
final class HuntO2CureRaceTests: XCTestCase {
    /// A file whose first piece takes a while to convert.
    private func slowClip(_ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("o2-\(name).mp4", ["-vf", "scale=1920:1080", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 40)
    }

    private func model(_ urls: [URL]) async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(urls[0], playlist: .explicit(urls))
        for _ in 0..<500 where model.status != .ready { try await Task.sleep(for: .milliseconds(20)) }
        model.pause()
        model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        model.streamState.selectedAddress = "127.0.0.1"
        model.streamState.forceEncode = true
        return model
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(20)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    private func casting(_ r: HuntO2CastStopTests.Receiver, _ model: PlayerModel) async throws -> CastWindowState {
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: r.endpoint)])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        return cast
    }

    /// The first file has ended and the next one's stream is being made.
    private func advancing(_ r: HuntO2CastStopTests.Receiver, _ model: PlayerModel) async throws {
        let first = model.streamState.session
        r.report("IDLE", reason: "FINISHED")
        try await wait("the next stream was started") { model.streamState.session != nil && model.streamState.session !== first }
    }

    func testTheSliderDoesNothingWhileTheNextItemIsPrepared() async throws {
        let r = try HuntO2CastStopTests.Receiver(); await r.start(); defer { r.end() }
        let model = try await model([try slowClip("adv-a"), try slowClip("adv-b")])
        defer { model.close() }
        let cast = try await casting(r, model)
        try await advancing(r, model)
        XCTAssertFalse(cast.canSeek)
        await cast.seek(to: 20, model: model)
        try await wait("the next item was loaded") { r.loads == 2 || cast.phase == .idle }
        XCTAssertEqual(cast.phase, .casting)
        XCTAssertNil(cast.failure)
        model.stopStreaming()
    }

    func testAPauseReportedForTheOldItemDoesNotHoldTheNextOne() async throws {
        let r = try HuntO2CastStopTests.Receiver(); await r.start(); defer { r.end() }
        let model = try await model([try slowClip("hold-a"), try slowClip("hold-b")])
        defer { model.close() }
        let cast = try await casting(r, model)
        r.loadDelay = 1.5
        try await advancing(r, model)
        try await wait("LOAD left") { r.loads == 2 }
        r.report("PAUSED")
        try await wait("the pause arrived") { cast.isPaused }
        XCTAssertEqual(model.streamState.session?.fileProducer?.isHeld, false)
        model.stopStreaming()
    }

    func testAnAdvanceThatWasStoppedDoesNotEndTheNextCast() async throws {
        let r = try HuntO2CastStopTests.Receiver(); await r.start(); defer { r.end() }
        let model = try await model([try slowClip("again-a"), try slowClip("again-b")])
        defer { model.close() }
        let cast = try await casting(r, model)
        model.streamState.firstPiecePoll = .seconds(3)
        try await advancing(r, model)
        try await Task.sleep(for: .milliseconds(100))
        model.stopStreaming()
        model.streamState.firstPiecePoll = .milliseconds(50)
        _ = try await casting(r, model)
        try await Task.sleep(for: .seconds(3.5))
        XCTAssertEqual(cast.phase, .casting)
        XCTAssertNil(cast.failure)
        XCTAssertNotNil(model.streamState.session, "the old advance stopped the new stream")
        model.stopStreaming()
    }

    func testStopWhileTheReceiverAppOpensClosesTheApp() async throws {
        let r = try HuntO2CastStopTests.Receiver(); r.launchDelay = 0.15; await r.start(); defer { r.end() }
        let model = try await model([try slowClip("launch")])
        defer { model.close() }
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: r.endpoint)])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        let task = Task { await cast.cast(model: model) }
        try await wait("LAUNCH left") { r.launches == 1 }
        model.stopStreaming()
        await task.value
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(r.stops, 1, "the app was left on the TV")
        XCTAssertEqual(cast.phase, .idle)
    }

    // MARK: The TV

    func testASendThatWasStoppedDoesNotEndTheNextOne() async throws {
        let renderer = try DLNATests.Renderer(); defer { renderer.stop() }
        let model = try await model([try slowClip("tv-again")])
        defer { model.close() }
        let stream = model.streamState, dlna = stream.dlna
        dlna.apply([renderer.device])
        stream.firstPiecePoll = .seconds(3)
        let first = Task { await dlna.send(model: model) }
        try await wait("a stream") { stream.session != nil }
        try await Task.sleep(for: .milliseconds(100))
        model.stopStreaming()
        stream.firstPiecePoll = .milliseconds(50)
        await dlna.send(model: model)
        await first.value
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        XCTAssertNotNil(stream.session, "the old send stopped the new stream")
        model.stopStreaming()
    }

    func testAMoveThatWasStoppedDoesNotEndTheNextSend() async throws {
        let renderer = try DLNATests.Renderer(); defer { renderer.stop() }
        let model = try await model([try slowClip("tv-move")])
        defer { model.close() }
        let stream = model.streamState, dlna = stream.dlna
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        let old = stream.session
        stream.firstPiecePoll = .seconds(3)
        let move = Task { await dlna.seek(to: 30, model: model) }
        try await wait("a new stream") { stream.session != nil && stream.session !== old }
        try await Task.sleep(for: .milliseconds(100))
        model.stopStreaming()
        stream.firstPiecePoll = .milliseconds(50)
        await dlna.send(model: model)
        await move.value
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        XCTAssertNotNil(stream.session, "the old move stopped the new stream")
        model.stopStreaming()
    }

    private final class Actions: @unchecked Sendable {
        private let lock = NSLock()
        private var _names: [String] = []
        func add(_ n: String) { lock.withLock { _names.append(n) } }
        var names: [String] { lock.withLock { _names } }
    }

    /// A TV that takes `delay` seconds to take an address.
    private func slowRenderer(delay: @escaping @Sendable () -> Double, _ actions: Actions) throws -> DLNATests.Renderer {
        let renderer = try DLNATests.Renderer()
        renderer.server.route("/ctl/AVT") { request, c in
            let action = (request.headers["soapaction"] ?? "").split(separator: "#").last.map { String($0.dropLast()) } ?? "?"
            actions.add(action)
            let inner = action == "GetTransportInfo" ? "<CurrentTransportState>PLAYING</CurrentTransportState>" : ""
            let body = Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:\(action)Response xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\">\(inner)</u:\(action)Response></s:Body></s:Envelope>".utf8)
            // A TV takes one thing at a time: it answers Stop after the address it is still taking.
            let wait = action == "SetAVTransportURI" ? delay() : action == "Stop" ? 1 : 0
            nonisolated(unsafe) let c = c
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
                c.send("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"); c.send(body); c.close()
            }
        }
        return renderer
    }

    func testStopWhileTheTVTakesTheAddressSendsNoPlay() async throws {
        let actions = Actions()
        let renderer = try slowRenderer(delay: { 0.5 }, actions); defer { renderer.stop() }
        let model = try await model([try slowClip("tv-stop")])
        defer { model.close() }
        let dlna = model.streamState.dlna
        dlna.apply([renderer.device])
        let task = Task { await dlna.send(model: model) }
        try await wait("the address left") { actions.names.contains("SetAVTransportURI") }
        model.stopStreaming()
        await task.value
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(actions.names.contains("Play"), "\(actions.names)")
    }

    func testStopWhileTheTVTakesTheAddressOfAMoveSendsNoPlay() async throws {
        let actions = Actions()
        let renderer = try slowRenderer(delay: { actions.names.filter { $0 == "SetAVTransportURI" }.count > 1 ? 0.5 : 0 }, actions); defer { renderer.stop() }
        let model = try await model([try slowClip("tv-stop-move")])
        defer { model.close() }
        let dlna = model.streamState.dlna
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        let task = Task { await dlna.seek(to: 30, model: model) }
        try await wait("the second address left") { actions.names.filter { $0 == "SetAVTransportURI" }.count == 2 }
        model.stopStreaming()
        await task.value
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(actions.names.filter { $0 == "Play" }.count, 1, "\(actions.names)")
    }
}
