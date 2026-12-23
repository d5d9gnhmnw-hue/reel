import AppKit
import AVKit
import XCTest
@testable import Reel

/// Lane W5: windows, opening, the end-of-playlist action and what reaches the log.
@MainActor
final class HuntW5WindowTests: XCTestCase {
    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-w5-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func window() -> (PlayerModel, PlayerWindowController) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        controller.window?.setFrame(NSRect(x: 100, y: 100, width: 800, height: 450), display: false)
        return (model, controller)
    }

    // MARK: Damaged files

    private func box(_ type: String, _ body: Data) -> Data {
        var data = Data([0, 0, 0, 0]) + Data(type.utf8) + body
        let size = UInt32(data.count)
        data.replaceSubrange(0..<4, with: [UInt8(size >> 24), UInt8(size >> 16 & 255), UInt8(size >> 8 & 255), UInt8(size & 255)])
        return data
    }

    private func wideBox(_ size: UInt64) -> Data {
        Data([0, 0, 0, 1]) + Data("free".utf8) + Data((0..<8).map { UInt8(size >> (56 - $0 * 8) & 255) })
    }

    func testAHugeBoxSizeInsideMoovDoesNotEndReel() throws {
        for size in [UInt64(1) << 63, UInt64(Int64.max) - 2, UInt64.max] {
            _ = MP4Tags.parse(moov: box("moov", box("free", Data()) + wideBox(size)))
        }
    }

    func testAHugeTopLevelBoxSizeDoesNotEndReel() throws {
        let url = try scratch().appendingPathComponent("damaged.mp4")
        try (box("ftyp", Data("isom0000".utf8)) + wideBox(UInt64.max - 4) + box("moov", Data())).write(to: url)
        XCTAssertNil(MP4Tags.read(url))
    }

    // MARK: Windows

    func testAFreeWindowIsBroughtForwardForTheNextFile() throws {
        let manager = WindowManager.shared
        let free = manager.newWindow()
        defer { free.window?.close() }
        free.window?.orderOut(nil)
        manager.current = nil
        try reelSkipUnless(manager.reusableModel() === free.model, "another free window is around")
        let model = manager.windowForOpening()
        XCTAssertTrue(model === free.model)
        XCTAssertTrue(manager.current === free.model)
        XCTAssertEqual(free.window?.isVisible, true)
    }

    func testChoosing3DInFullScreenIsRememberedForTheWayBack() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        model.open(try Fixtures.make("w5-wide1.mp4", ["-vf", "scale=640:180,setsar=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"]), autoplay: false)
        await wait(20) { model.status == .ready }
        controller.isFullScreenForFitting = { true }
        model.isFullScreen = true
        model.projection.choose(layout: .sideBySide)
        model.projectionSetupChanged()
        XCTAssertEqual(model.displayNaturalSize.width / model.displayNaturalSize.height, 16.0 / 9, accuracy: 0.05, "the side by side picture")
        controller.isFullScreenForFitting = { false }
        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        let shape = model.displayNaturalSize
        XCTAssertEqual(controller.window!.contentAspectRatio.width / max(1, controller.window!.contentAspectRatio.height), shape.width / shape.height, accuracy: 0.02)
    }

    func testClosingA360VideoGivesDraggingBack() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        model.open(try Fixtures.make("w5-wide1.mp4", ["-vf", "scale=640:180,setsar=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"]), autoplay: false)
        await wait(20) { model.status == .ready }
        model.projection.choose(kind: .equirect360)
        model.projectionSetupChanged()
        XCTAssertEqual(controller.window?.isMovableByWindowBackground, false)
        model.close()
        XCTAssertEqual(controller.window?.isMovableByWindowBackground, true)
    }

    func testTheFirstFilmInAFullScreenWindowIsFittedOnTheWayBack() throws {
        let shared = Preferences.shared
        let before = (shared.rememberWindow, shared.savedWindowFrame)
        defer { shared.rememberWindow = before.0; shared.savedWindowFrame = before.1 }
        shared.rememberWindow = true
        shared.savedWindowFrame = NSRect(x: 100, y: 100, width: 800, height: 450)
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        controller.isFullScreenForFitting = { true }
        model.naturalSize = CGSize(width: 640, height: 480)
        controller.mediaDidLoad()
        XCTAssertEqual(controller.window!.contentAspectRatio.width, 0, "nothing is reshaped in full screen")
        controller.isFullScreenForFitting = { false }
        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        XCTAssertEqual(controller.window!.contentAspectRatio.width / max(1, controller.window!.contentAspectRatio.height), 640.0 / 480, accuracy: 0.01)
    }

    func testLeavingTheMiniPlayerGivesASmallWindowItsOwnSizeBack() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = window()
        controller.window?.orderFrontRegardless()
        defer { model.shutdown(); controller.window?.orderOut(nil); controller.window?.close() }
        model.open(try Fixtures.make("w5-scope.mp4", ["-vf", "scale=322:134,setsar=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"]), autoplay: false)
        await wait(20) { model.status == .ready }
        await wait(0.3)
        let small = NSRect(x: 300, y: 300, width: 320, height: 133)
        controller.window?.setFrame(small, display: true)
        controller.enterMiniPlayer(preferences: prefs)
        await wait(0.5)
        controller.exitMiniPlayer()
        await wait(0.5)
        XCTAssertEqual(controller.window?.frame.size, small.size, "the window grew by leaving the mini player")
    }

    func testActualSizeOfAHugeFilmKeepsItsShape() throws {
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        model.naturalSize = CGSize(width: 16_000, height: 9_000)
        controller.setScale(1)
        let size = controller.window!.contentRect(forFrameRect: controller.window!.frame).size
        XCTAssertEqual(size.width / size.height, 16.0 / 9, accuracy: 0.02)
    }

    func testTheSmallWindowsReturnButtonIsAnswered() {
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        XCTAssertTrue(controller.pictureInPicture.responds(to: NSSelectorFromString("pictureInPictureController:restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:")))
    }

    func testARecentFilmFromTheDockMenuBringsReelForward() throws {
        let delegate = AppDelegate()
        var order: [String] = []
        delegate.activateForDockChoice = { order.append("activate") }
        delegate.openFromDock = { _ in order.append("open") }
        let item = NSMenuItem()
        item.representedObject = URL(fileURLWithPath: "/w5/none.mp4")
        delegate.perform(NSSelectorFromString("openRecent:"), with: item)
        XCTAssertEqual(order, ["activate", "open"])
    }

    // MARK: Opening

    private final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(String, Bool)] = []
        func add(_ url: URL) { lock.lock(); all.append((url.lastPathComponent, Thread.isMainThread)); lock.unlock() }
        var values: [(String, Bool)] { lock.lock(); defer { lock.unlock() }; return all }
    }

    private func countingDiscLooks(_ looks: Looks) -> () -> Void {
        let real = WindowManager.looksAtDisc
        WindowManager.looksAtDisc = { looks.add($0); return real($0) }
        return { WindowManager.looksAtDisc = real }
    }

    func testAnOrdinaryMediaFileIsNotCheckedForADisc() throws {
        let folder = try scratch()
        let file = folder.appendingPathComponent("a.mp4")
        try Data("x".utf8).write(to: file)
        let looks = Looks()
        let restore = countingDiscLooks(looks)
        defer { restore() }
        XCTAssertEqual(WindowManager.mediaURLs(in: [file]), [file])
        XCTAssertEqual(looks.values.count, 0)
    }

    func testAddingToThePlaylistLooksAtTheFilesOffTheMainThread() async throws {
        let folder = try scratch()
        let image = folder.appendingPathComponent("a.iso")
        try Data("x".utf8).write(to: image)
        let looks = Looks()
        let restore = countingDiscLooks(looks)
        defer { restore() }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.addToPlaylist([image])
        await wait(5) { !looks.values.isEmpty }
        XCTAssertFalse(looks.values.isEmpty)
        XCTAssertEqual(looks.values.filter { $0.1 }.count, 0)
    }

    func testOpeningAnAlbumFolderWithItsListPlaysItOnce() async throws {
        let folder = try scratch()
        let song = X5.fixture("tone.flac")
        let songs = ["a.flac", "b.flac"].map { folder.appendingPathComponent($0) }
        for url in songs { try FileManager.default.copyItem(at: song, to: url) }
        let list = folder.appendingPathComponent("album.m3u")
        try Data("a.flac\nb.flac\n".utf8).write(to: list)
        let manager = WindowManager.shared
        for controller in manager.controllers { controller.window?.close() }
        defer { for controller in manager.controllers { controller.window?.close() } }
        manager.open(songs + [list])
        await wait(10) { manager.controllers.contains { $0.model.hasMedia && $0.model.playlist.count == 2 } }
        await wait(1)
        XCTAssertEqual(manager.controllers.filter { $0.model.url != nil }.count, 1)
    }

    // MARK: The end of the playlist

    func testNothingSleepsWhileAConversionRuns() {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        var converting = true
        let film = EndOfPlaylistActionTests.Window()
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) }, isPlaying: { false }, isRecording: { false }, isConverting: { converting })
        end.choose(.sleepMac)
        end.playlistDidEnd(in: film)
        clock += 31; end.tick()
        XCTAssertEqual(done, [])
        XCTAssertFalse(end.isCounting)
        XCTAssertTrue(film.shown.last?.contains("conversion") == true)
        converting = false; end.tick()
        XCTAssertTrue(end.isCounting, "the conversion is done")
        converting = true; end.tick()
        XCTAssertFalse(end.isCounting, "another one started during the notice")
        converting = false; end.tick()
        clock += 31; end.tick()
        XCTAssertEqual(done, [.sleepMac])
    }

    func testAQueuedConversionCountsAsRunning() throws {
        let queue = ConversionQueue.shared
        let before = queue.runner
        let block = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in _ = block.wait(timeout: .now() + 10); throw ConvertError.failed("stopped") }
        defer { queue.runner = before }
        XCTAssertFalse(EndOfPlaylistAction.appIsConverting())
        let folder = try scratch()
        let job = queue.enqueue(ConvertRequest(source: X5.fixture("tone.flac"), destination: folder.appendingPathComponent("out.mkv"), preset: .keepQuality))
        XCTAssertTrue(EndOfPlaylistAction.appIsConverting())
        block.signal()
        let deadline = Date().addingTimeInterval(10)
        while job.state.isActive, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertFalse(EndOfPlaylistAction.appIsConverting())
        queue.clearFinished()
    }

    // MARK: The log

    func testNoLoginReachesTheLog() {
        let store = LogStore()
        store.record(.debug, "FFmpeg", "Opening 'http://user:pa@sswordx@127.0.0.1/a.ts' for reading")
        store.record(.debug, "FFmpeg", "http://127.0.0.1/p?url=http%3A%2F%2Fuser%3Asecretpw%40host%2Fa.ts")
        store.record(.debug, "FFmpeg", "request for u=http%3A%2F%2Fhost%2Fa%3Ftoken%3Dsecrettoken%26x%3D1")
        store.record(.debug, "FFmpeg", "Opening 'http://127.0.0.1/p?mail=a@b.example' for reading")
        let text = store.snapshot().map(\.message).joined(separator: "\n")
        for secret in ["sswordx", "secretpw", "secrettoken", "user%3A"] { XCTAssertFalse(text.contains(secret), "\(secret) in \(text)") }
        XCTAssertTrue(text.contains("host%2Fa.ts"), "the address itself stays")
        XCTAssertTrue(text.contains("x%3D1"))
        XCTAssertTrue(text.contains("127.0.0.1/p?mail=a@b.example"), "an @ after the host is no login")
    }

    func testARawPasswordStaysOutOfTheLog() {
        var components = URLComponents(string: "http://127.0.0.1/a.ts")!
        components.user = "user"
        components.password = "it's-secretpw"
        let store = LogStore()
        store.record(.debug, "FFmpeg", "Opening '\(components.string!)' for reading")
        store.record(.debug, "FFmpeg", "Opening 'http://user:say\"secretpw@127.0.0.1/a.ts' for reading")
        store.record(.debug, "FFmpeg", "Opening 'http://user:why?secretpw@127.0.0.1/a.ts' for reading")
        store.record(.debug, "FFmpeg", "Opening 'http://user:hash#secretpw@127.0.0.1/a.ts' for reading")
        store.record(.debug, "FFmpeg", "u=http%3A%2F%2Fuser%3Ait's-secretpw%40host%2Fa.ts")
        for message in store.snapshot().map(\.message) { XCTAssertFalse(message.contains("secretpw"), message) }
    }

    func testAPausedConversionHoldsUpTheOnesBehindIt() async throws {
        let queue = ConversionQueue.shared
        let before = queue.runner
        let block = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in _ = block.wait(timeout: .now() + 20); throw ConvertError.failed("stopped") }
        defer { queue.runner = before }
        let folder = try scratch()
        let first = queue.enqueue(ConvertRequest(source: X5.fixture("tone.flac"), destination: folder.appendingPathComponent("a.mkv"), preset: .keepQuality))
        let second = queue.enqueue(ConvertRequest(source: X5.fixture("tone.flac"), destination: folder.appendingPathComponent("b.mkv"), preset: .keepQuality))
        queue.pause(first)
        await wait(1)
        XCTAssertTrue(first.isPaused)
        XCTAssertFalse(EndOfPlaylistAction.appIsConverting(), "nothing moves until somebody presses Resume")
        queue.cancel(second)
        queue.cancel(first)
        block.signal()
        await wait(10) { !first.state.isActive }
        queue.clearFinished()
    }

    func testTheFirstFilmInFullScreenKeepsTheRememberedWidth() {
        let shared = Preferences.shared
        let before = (shared.rememberWindow, shared.savedWindowFrame)
        defer { shared.rememberWindow = before.0; shared.savedWindowFrame = before.1 }
        shared.rememberWindow = true
        shared.savedWindowFrame = NSRect(x: 100, y: 100, width: 800, height: 450)
        let (model, controller) = window()
        defer { model.shutdown(); controller.window?.close() }
        controller.isFullScreenForFitting = { true }
        model.naturalSize = CGSize(width: 1920, height: 1080)
        controller.mediaDidLoad()
        controller.isFullScreenForFitting = { false }
        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        XCTAssertEqual(controller.window!.frame.width, 800, accuracy: 2)
    }

    // MARK: HLG

    func testBroadcastHLGIsNamedHLG() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = try scratch()
        let pictures = folder.appendingPathComponent("hlg.mkv"), tagged = folder.appendingPathComponent("broadcast.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=1", "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-x265-params",
                       "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc", "-color_primaries", "bt2020", "-color_trc", "arib-std-b67",
                       "-colorspace", "bt2020nc", "-y", pictures.path])
        // The container says BT.2020 standard range; the pictures say HLG.
        try X5.ffmpeg(["-i", pictures.path, "-c", "copy", "-color_primaries", "bt2020", "-color_trc", "bt2020-10", "-colorspace", "bt2020nc", "-y", tagged.path])
        XCTAssertEqual(try MediaProbe.probe(tagged).primaryVideo?.hdr.format, .hlg)
    }
}

/// Lane W5: the projected view's display link.
@MainActor
final class HuntW5ProjectionTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// 360 switched on while paused where there is sound but no picture: nothing can be drawn, so the link must sleep.
    func testTurningOn360WherePicturesHaveEndedLetsTheLinkSleep() throws {
        try skipIfScreenIsLocked()
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("w5-sound-past-picture.mkv", ["-map", "0:v", "-map", "1:a", "-vf", "trim=duration=5", "-c:v", "libx264",
                                                                 "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 40)
        let saved = ProjectionLayerView.longestSeekWait, memory = ProjectionMemory.defaults
        ProjectionLayerView.longestSeekWait = 3
        ProjectionMemory.defaults = MemoryDefaults()
        defer { ProjectionLayerView.longestSeekWait = saved; ProjectionMemory.defaults = memory }
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.volume = 0
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        model.seek(to: 20)
        spin(3)
        model.projection.choose(kind: .equirect360)
        let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { host.setProjection(nil); window.close() }
        host.hostedLayer = model.engine?.layer
        host.setProjection(model.projection)
        host.layoutSubtreeIfNeeded()
        spin(12)
        let before = ProjectionDiagnostics.shared.snapshot.ticks
        spin(2)
        let rate = (ProjectionDiagnostics.shared.snapshot.ticks - before) / 2
        XCTAssertLessThan(rate, 5, "\(rate) ticks a second with nothing to draw")
    }
}
