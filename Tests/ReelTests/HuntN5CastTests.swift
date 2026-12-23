import AVFoundation
import AVKit
import Network
import XCTest
@testable import Reel

/// Lane N5: casting to a Chromecast or a TV (both stand-ins on 127.0.0.1) and the AirPlay list.
final class HuntN5CastTests: XCTestCase {
    @MainActor
    private func model(_ file: URL = X5.fixture("pattern-h264-aac.mp4")) async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(file)
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        model.streamState.selectedAddress = "127.0.0.1"
        return model
    }

    @MainActor
    private func casting(_ fake: CastTests.FakeReceiver) async throws -> (PlayerModel, CastWindowState) {
        let model = try await model()
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        return (model, cast)
    }

    private func waitFor(_ timeout: Double = 8, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @MainActor
    func testTheVolumeSliderStartsWhereTheChromecastIs() async throws {
        let fake = try CastTests.FakeReceiver()
        fake.volumeLevel = 0.2
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await casting(fake)
        XCTAssertEqual(cast.volume, 0.2, accuracy: 0.001)
        model.stopStreaming()
        model.close()
    }

    @MainActor
    func testANewSearchThatHasNotFoundTheChosenDeviceYetDoesNotChooseAnother() {
        let cast = CastWindowState()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 8009)
        let a = CastDevice(id: "a", name: "Kitchen", model: "x", endpoint: endpoint), b = CastDevice(id: "b", name: "Living Room", model: "x", endpoint: endpoint)
        cast.apply([a, b])
        cast.selectedID = "b"
        cast.apply([])
        cast.apply([a])
        XCTAssertEqual(cast.selectedID, "b")
        XCTAssertEqual(cast.deviceName, "Living Room")
        cast.apply([a, b])
        XCTAssertEqual(cast.devices.count, 2)
        XCTAssertEqual(cast.selectedID, "b")
    }

    @MainActor
    func testTheChromecastIsAskedWhereItIsWhileItPlays() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, _) = try await casting(fake)
        await waitFor(CastClient.heartbeatInterval * 2) { !fake.messages(in: CastNamespace.media, type: "GET_STATUS").isEmpty }
        XCTAssertFalse(fake.messages(in: CastNamespace.media, type: "GET_STATUS").isEmpty, "a Chromecast sends its position only when asked")
        model.stopStreaming()
        model.close()
    }

    @MainActor
    func testAStreamTheChromecastCannotPlayIsSaidSoAndStopped() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await casting(fake)
        fake.failMedia()
        await waitFor { cast.phase == .idle }
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertEqual(cast.failure, "Living Room could not play this stream.")
        XCTAssertFalse(model.streamState.isActive)
        model.stopStreaming()
        model.close()
    }

    /// A far seek or the next playlist item stops the stream for a moment before the new one starts: closing the window in that moment.
    @MainActor
    func testClosingTheWindowWhileTheStreamIsBeingReplacedEndsTheCast() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let (model, cast) = try await casting(fake)
        model.streamState.stopSession(keepingCast: true)
        model.stopStreamForEngineChange()
        XCTAssertEqual(cast.phase, .idle)
        model.stopStreaming()
        model.close()
    }

    @MainActor
    private func sending(_ r: DLNATests.Renderer, file: URL = X5.fixture("pattern-h264-aac.mp4")) async throws -> (PlayerModel, DLNAWindowState) {
        let model = try await model(file)
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(50)
        dlna.apply([r.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        return (model, dlna)
    }

    @MainActor
    func testATVThatAcceptsTheStreamButNeverPlaysItIsSaidSo() async throws {
        let r = try DLNATests.Renderer()
        defer { r.stop() }
        r.playGives = "STOPPED"
        let (model, dlna) = try await sending(r)
        await waitFor { dlna.phase == .idle }
        XCTAssertEqual(dlna.phase, .idle)
        XCTAssertEqual(dlna.failure, "Test TV did not play the stream.")
        XCTAssertFalse(model.streamState.isActive)
        model.stopStreaming()
        model.close()
    }

    @MainActor
    func testAFarSeekThatLeavesTheTVStoppedForAMomentDoesNotEndSending() async throws {
        let r = try DLNATests.Renderer()
        defer { r.stop() }
        try reelSkipUnless(Fixtures.available, "ffmpeg is needed to build the long file")
        let long = try Fixtures.make("n5-long.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 90)
        let (model, dlna) = try await sending(r, file: long)
        await waitFor { r.names.filter { $0 == "GetTransportInfo" }.count >= 3 }
        r.playGives = "STOPPED"      // as a TV does while it loads the new address
        let session = model.streamState.session
        await dlna.seek(to: dlna.duration - 1, model: model)
        XCTAssertFalse(model.streamState.session === session, "far outside what the stream holds: a new one")
        let polls = r.names.filter { $0 == "GetTransportInfo" }.count
        await waitFor { r.names.filter { $0 == "GetTransportInfo" }.count >= polls + 3 }
        XCTAssertEqual(dlna.phase, .playing, dlna.playerText)
        r.setState("PLAYING")
        let asked = r.names.filter { $0 == "GetTransportInfo" }.count
        await waitFor { r.names.filter { $0 == "GetTransportInfo" }.count >= asked + 3 }
        r.setState("STOPPED")
        await waitFor { dlna.phase == .idle }
        XCTAssertEqual(dlna.phase, .idle, "the end is still the end")
        XCTAssertNil(dlna.failure)
        model.stopStreaming()
        model.close()
    }

    @MainActor
    func testTheAirPlayListFollowsTheFileThatIsOpenAndItsHelperGoesAway() throws {
        let original = AirPlayActions.press
        defer { AirPlayActions.press = original; AirPlayActions.transient?.removeFromSuperview(); AirPlayActions.transient = nil }
        AirPlayActions.press = { _ in }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let first = AVPlayer(), second = AVPlayer()
        AirPlayActions.openList(in: window, content: content, player: first)
        AirPlayActions.openList(in: window, content: content, player: second)
        let picker = try XCTUnwrap(AirPlayPickerRegistry.picker(in: window))
        XCTAssertTrue(picker.player === second)
        let delegate = try XCTUnwrap(picker.delegate, "the invisible button is taken away when its list closes")
        delegate.routePickerViewDidEndPresentingRoutes?(picker)
        XCTAssertNil(picker.superview)
        XCTAssertNil(AirPlayActions.transient)
    }
}
