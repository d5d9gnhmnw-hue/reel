import AppKit
import Network
import XCTest
@testable import Reel

/// Where two changes of 1.0.2 meet: the end-of-playlist action beside a cast, a covered window beside the statistics, and the choice of the action
/// when its window moves on.
@MainActor
final class Merge102Tests: XCTestCase {
    private func waitFor(_ timeout: Double = 20, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func clip(_ name: String, seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // In a folder of their own: beside other tests' films the list would go on with those instead of ending.
        try FileManager.default.createDirectory(at: Fixtures.dir.appendingPathComponent("merge102"), withIntermediateDirectories: true)
        return try Fixtures.make("merge102/" + name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    func testTheMacDoesNotSleepWhileAnotherWindowSendsToAChromecast() async throws {
        let film = try clip("merge102-cast.mp4", seconds: 4), short = try clip("merge102-short.mp4", seconds: 2)
        let end = EndOfPlaylistAction.shared
        let real = end.perform
        end.perform = { _ in }   // the stand-in for the sleep: nothing sleeps or quits from a test
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        let a = WindowManager.shared.newWindow(), b = WindowManager.shared.newWindow()
        defer {
            end.cancel(); end.choose(.nothing); end.perform = real
            a.model.streamState.cast.stop(); a.model.stopStreaming()
            a.window?.close(); b.window?.close()
            fake.stop()
        }
        for model in [a.model, b.model] { model.preferences.resumePlayback = false; model.volume = 0 }

        a.model.open(film)
        await waitFor { a.model.status == .ready }
        let stream = a.model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: a.model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")

        end.choose(.sleepMac)
        a.model.play()
        await waitFor { a.model.isPlaying }
        await waitFor { !a.model.isPlaying }
        XCTAssertTrue(stream.receiverIsInTheStream, "A waits at the end of its file while the receiver plays")
        XCTAssertFalse(end.isCounting)

        b.model.open(short)
        await waitFor { b.model.isPlaying }
        await waitFor { !b.model.isPlaying }
        XCTAssertTrue(stream.receiverIsInTheStream, "still sending")
        XCTAssertFalse(end.isCounting, "the Chromecast is still playing from Reel")
        XCTAssertEqual(end.action, .sleepMac, "the choice stays")

        // Once nothing is sent any more, the next ending does ask (so the check above is not an empty one).
        cast.stop()
        await waitFor { !stream.receiverIsInTheStream }
        b.model.open(short)
        await waitFor { end.isCounting }
        XCTAssertTrue(end.isCounting)
    }

    func testTheChoiceStaysWhenTheWindowWithTheNoticeOpensAnotherFilm() async throws {
        let first = try clip("merge102-short.mp4", seconds: 2), second = try clip("merge102-cast.mp4", seconds: 4)
        let end = EndOfPlaylistAction.shared
        let real = end.perform
        end.perform = { _ in }
        let controller = WindowManager.shared.newWindow()
        defer { end.cancel(); end.choose(.nothing); end.perform = real; controller.window?.close() }
        controller.model.preferences.resumePlayback = false
        controller.model.volume = 0
        controller.model.open(first)
        await waitFor { controller.model.isPlaying }
        end.choose(.sleepMac)
        await waitFor { end.isCounting }
        XCTAssertTrue(end.isCounting)
        controller.model.open(second)
        // Asked at once, before the notice's own quarter-second look could come into the loading (or miss it).
        XCTAssertFalse(end.isCounting, "the notice goes with the film it was about")
        XCTAssertEqual(end.action, .sleepMac, "the choice stays")
    }

    /// The window server's reports about a window arrive as application events, so these are taken while waiting.
    private func pump(_ timeout: Double = 20, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testAWindowWhollyBehindAnotherIsNotReadFor() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let url = try clip("merge102-long.mp4", seconds: 60)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.preferences.resumePlayback = false
        model.volume = 0
        let controller = PlayerWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]   // seen even while another app is full screen
        let cover = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.level = .statusBar
        cover.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        cover.isOpaque = true
        cover.backgroundColor = .black
        defer { cover.orderOut(nil); cover.close(); model.shutdown(); window.orderOut(nil); window.close() }
        window.orderFrontRegardless()
        model.open(url)
        pump { model.status == .ready }
        let engine = try XCTUnwrap(model.engine as? NativeEngine, "the native engine plays this")
        model.play()
        pump(5) { window.occlusionState.contains(.visible) }
        try reelSkipUnless(window.occlusionState.contains(.visible), "the window server does not show windows here (locked screen?) [once more alone: Merge102Tests/testAWindowWhollyBehindAnotherIsNotReadFor]")
        model.showsStatistics = true
        pump { engine.frameMeter.isPolling && engine.frameMeter.counter.readout.frames > 0 }
        XCTAssertTrue(engine.frameMeter.isPolling)

        cover.setFrame(window.frame.insetBy(dx: -40, dy: -40), display: true)
        cover.orderFrontRegardless()
        pump(5) { !window.occlusionState.contains(.visible) }
        try reelSkipUnless(!window.occlusionState.contains(.visible), "the window server did not report the window as covered [once more alone: Merge102Tests/testAWindowWhollyBehindAnotherIsNotReadFor]")
        pump(1) { false }
        let seen = engine.frameMeter.counter.readout.frames
        pump(1.5) { false }
        XCTAssertTrue(model.isPlaying, "still playing behind")
        XCTAssertFalse(engine.frameMeter.isPolling, "covered: the counter is off")
        XCTAssertEqual(engine.frameMeter.counter.readout.frames, seen, "covered: nothing is sampled")

        cover.orderOut(nil)
        pump { engine.frameMeter.isPolling && engine.frameMeter.counter.readout.frames > seen }
        XCTAssertTrue(engine.frameMeter.isPolling, "uncovered: back")
        XCTAssertGreaterThan(engine.frameMeter.counter.readout.frames, seen)
    }
}
