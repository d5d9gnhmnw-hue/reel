import Network
import XCTest
@testable import Reel

/// Lane Z, item 4: the cast queue and the model check. Only the loopback receiver stub from CastTests is used; there is no real Chromecast here, so
/// what a real device does with these streams is unverified.
final class CastQueueTests: XCTestCase {
    private func url(_ n: String) -> URL { URL(fileURLWithPath: "/media/\(n).mp4") }
    private let everything: (URL) -> Bool = { _ in true }

    func testTheNextItemsFollowInOrderOnceEach() {
        let list = Playlist.explicit(["a", "b", "c"].map(url))
        var q = CastQueue(first: url("a"), playlist: list)
        XCTAssertEqual(q.next(in: list, exists: everything), url("b"))
        XCTAssertEqual(q.next(in: list, exists: everything), url("c"))
        XCTAssertNil(q.next(in: list, exists: everything), "the end of the list ends the queue")
    }

    func testRepeatAllWrapsButRepeatOneStays() {
        var list = Playlist.explicit(["a", "b"].map(url))
        list.repeatMode = .all
        var q = CastQueue(first: url("a"), playlist: list)
        XCTAssertEqual(q.next(in: list, exists: everything), url("b"))
        XCTAssertEqual(q.next(in: list, exists: everything), url("a"))
        list.repeatMode = .one
        XCTAssertEqual(q.next(in: list, exists: everything), url("a"))
    }

    func testEditsMadeWhileCastingAreHonored() {
        var list = Playlist.explicit(["a", "b", "c", "d"].map(url))
        var q = CastQueue(first: url("a"), playlist: list)
        list.items.insert(url("x"), at: 1)          // an item added right after the playing one
        XCTAssertEqual(q.next(in: list, exists: everything), url("x"))
        list.items.removeAll { $0 == url("b") }     // the one that would have come next was removed
        XCTAssertEqual(q.next(in: list, exists: everything), url("c"))
        list.items.removeAll { $0 == url("c") }     // the playing file itself was removed: what slid into its place follows
        XCTAssertEqual(q.next(in: list, exists: everything), url("d"))
    }

    func testAFileThatIsGoneIsSkippedAndAnEmptiedListEnds() {
        var list = Playlist.explicit(["a", "b", "c"].map(url))
        var q = CastQueue(first: url("a"), playlist: list)
        XCTAssertEqual(q.next(in: list, exists: { $0 != self.url("b") }), url("c"))
        list.items = []
        XCTAssertNil(q.next(in: list, exists: everything))
    }

    // MARK: Model check

    func testKnownModelsAreJudgedAndUnknownOnesAreNot() throws {
        let hevc = try XCTUnwrap(Self.info("cc-hevc.mp4"))
        let plain = CastReceiverProfile.profile(model: "Chromecast")
        let ultra = CastReceiverProfile.profile(model: "Chromecast Ultra")
        XCTAssertNil(CastReceiverProfile.profile(model: "Some Brand TV 3000"), "an unknown model gets no warning")
        let verdict = try XCTUnwrap(plain).assess(hevc)
        XCTAssertTrue(verdict.convertToH264)
        XCTAssertEqual(verdict.warning, "Chromecast does not play HEVC or 10-bit video, so Reel converts the video to H.264 for it.")
        XCTAssertEqual(try XCTUnwrap(ultra).assess(hevc), CastReceiverProfile.Assessment())
        let speaker = try XCTUnwrap(CastReceiverProfile.profile(model: "Google Home Mini")).assess(hevc)
        XCTAssertTrue(speaker.refuses)
    }

    func testTheH264OnlyPlanConvertsWhatWouldBeCopied() throws {
        let hevc = try XCTUnwrap(Self.info("cc-hevc.mp4"))
        XCTAssertEqual(StreamPlan.make(info: hevc).video, .copy)
        guard case .encode(let codec, let reason) = StreamPlan.make(info: hevc, h264Only: true).video else { return XCTFail("expected a conversion") }
        XCTAssertEqual(codec, .h264)
        XCTAssertTrue(reason.contains("does not play HEVC"), reason)
        let h264 = try XCTUnwrap(Self.info("pattern-h264-aac.mp4"))
        XCTAssertEqual(StreamPlan.make(info: h264, h264Only: true).video, .copy, "H.264 still goes out unchanged")
    }

    private static func info(_ name: String) -> MediaInfo? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try? Demuxer(url: root.appendingPathComponent("Fixtures/\(name)")).info
    }

    // MARK: Receiver stub

    private func waitFor(_ timeout: Double = 8, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private static var fixtureFolder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    }

    @MainActor
    private func castingModel(_ fake: CastTests.FakeReceiver, files: [String], deviceModel: String = "Chromecast Ultra") async throws -> (PlayerModel, CastWindowState) {
        let urls = files.map { Self.fixtureFolder.appendingPathComponent($0) }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(urls[0], playlist: .explicit(urls))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: deviceModel, endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in CastClient(transport: NWCastTransport(endpoint: device.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        return (model, cast)
    }

    @MainActor
    func testWhenTheFileEndsTheNextPlaylistItemIsLoadedOnTheReceiver() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castingModel(fake, files: ["pattern-h264-aac.mp4", "pattern-h264-aac.mp4".replacingOccurrences(of: "pattern", with: "pattern")].prefix(1) + ["cc-h264.mp4"])
        XCTAssertEqual(cast.upNextText, "Next: cc-h264.mp4")
        let firstSession = try XCTUnwrap(model.streamState.session)
        fake.finishMedia()
        await waitFor { fake.messages(in: CastNamespace.media, type: "LOAD").count == 2 }
        XCTAssertEqual(fake.messages(in: CastNamespace.media, type: "LOAD").count, 2, cast.failure ?? "")
        XCTAssertEqual(cast.castingURL?.lastPathComponent, "cc-h264.mp4")
        XCTAssertEqual(cast.phase, .casting)
        let second = try XCTUnwrap(model.streamState.session)
        XCTAssertFalse(firstSession === second)
        XCTAssertFalse(firstSession.isListening, "the finished item's port is closed")
        XCTAssertEqual(cast.position, 0, accuracy: 0.5)
        XCTAssertEqual(cast.upNextText, "", "nothing follows the last item")
        // The window itself keeps showing the file the owner opened.
        XCTAssertEqual(model.url?.lastPathComponent, "pattern-h264-aac.mp4")
        model.stopStreaming()
        XCTAssertNil(model.streamState.session)
        model.close()
    }

    @MainActor
    func testStoppingWhileTheQueueAdvancesLeavesNothingRunning() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castingModel(fake, files: ["pattern-h264-aac.mp4", "cc-h264.mp4"])
        let stream = model.streamState
        let advancing = Task { await cast.advanceQueue() }
        await Task.yield()
        model.stopStreaming()          // the owner stops while the next stream is being made
        await advancing.value
        await waitFor(2) { false }
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertFalse(stream.isActive, "no stream is left running")
        XCTAssertNil(stream.session)
        XCTAssertEqual(fake.messages(in: CastNamespace.media, type: "LOAD").count, 1, "nothing more was loaded after the stop")
        model.close()
    }

    @MainActor
    func testTurningTheQueueOffEndsAfterTheFirstItem() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await castingModel(fake, files: ["pattern-h264-aac.mp4", "cc-h264.mp4"])
        cast.continuesWithPlaylist = false
        fake.finishMedia()
        await waitFor(1.5) { false }
        XCTAssertEqual(fake.messages(in: CastNamespace.media, type: "LOAD").count, 1)
        model.stopStreaming()
        model.close()
    }
}

/// A conversion started while a cast transcode runs: both use the video encoder chip, neither may disturb the other.
final class CastWhileConvertingTests: XCTestCase {
    @MainActor
    func testAConversionRunsToTheEndWhileACastTranscodeKeepsGoing() async throws {
        try reelSkipUnless(Fixtures.available, "no fixtures")
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(source)
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        stream.forceEncode = true                       // the cast transcodes on the media engine
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        let session = try XCTUnwrap(stream.session)
        XCTAssertTrue(session.plan?.needsVideoEncoder == true)
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-castconv-\(UUID().uuidString.prefix(8)).mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        var request = ConvertRequest(source: source, destination: out, preset: .appleH264)
        request.container = .mp4
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let before = session.productionStats.producedSeconds
        let result = try await Task.detached { try MediaConverter(request: request, info: info, plan: plan).run() }.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
        XCTAssertEqual(try Demuxer(url: result.url).info.duration, info.duration, accuracy: 0.3, "the conversion is complete")
        XCTAssertNil(session.productionStats.failure, "the cast's encoder was not disturbed")
        XCTAssertGreaterThanOrEqual(session.productionStats.producedSeconds, before)
        XCTAssertEqual(cast.phase, .casting)
        model.stopStreaming()
        model.close()
    }
}
