import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// What has to end, or has to stay, when the engine or the file goes.
@MainActor
final class HuntW14EndsTests: HuntO6Case {
    private func clip(_ name: String, seconds: Double = 20) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    private func opened(_ url: URL) async -> PlayerModel {
        let model = model { $0.resumePlayback = false; $0.autoLoadSubtitles = false }
        model.open(url, autoplay: false)
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return model
    }

    func testTheTimelineIsLetGoWhenTheSystemPlayerGivesUp() async throws {
        let model = await opened(try clip("w14-held.mp4"))
        defer { model.shutdown() }
        XCTAssertEqual(model.engineKind, .native)
        model.beginScrub()
        model.scrub(to: 8)
        let engine = try XCTUnwrap(model.engine)
        model.engine(engine, didFail: NSError(domain: "Reel", code: 1))
        await wait(20) { model.engineKind == .extended && model.status == .ready }
        await wait(0.5)
        XCTAssertFalse(model.isScrubbing)
        XCTAssertEqual(model.displayTime, 8, accuracy: 1.5)
    }

    /// Pixels that are clearly not black outside the middle of the window.
    private func litPixels(_ model: PlayerModel) throws -> Int {
        let size = NSSize(width: 960, height: 600)
        let host = NSHostingView(rootView: PlayerRootView(model: model).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var lit = 0
        let w = rep.pixelsWide, h = rep.pixelsHigh
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) where !(abs(x - w / 2) < w / 8 && abs(y - h / 2) < h / 8) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), max(c.redComponent, c.greenComponent, c.blueComponent) > 0.25 { lit += 1 }
            }
        }
        return lit
    }

    func testTheWelcomeScreenDoesNotShowWhileTheEngineChanges() async throws {
        let model = await opened(try clip("w14-welcome.mp4"))
        defer { model.shutdown() }
        var picture = PictureAdjustments()
        picture.contrast = 1.25
        model.setPicture(picture)
        XCTAssertFalse(model.hasMedia)
        XCTAssertEqual(try litPixels(model), 0, "the welcome screen shows over a film that is playing")
    }

    func testTheFolderIsNotSearchedAtEveryQuestion() async throws {
        let film = try clip("w14-folder.mp4")
        let model = await opened(film)
        defer { model.shutdown() }
        let folder = film.deletingLastPathComponent()
        let files = [folder.appendingPathComponent("a.mp4"), film, folder.appendingPathComponent("z.mp4")]
        model.applyFolderWalk(files, for: film, generation: model.loadGeneration)
        let before = PlayerModel.folderSearches
        for _ in 0..<100 { XCTAssertTrue(model.canOpenNext); XCTAssertTrue(model.canOpenPrevious) }
        XCTAssertLessThanOrEqual(PlayerModel.folderSearches - before, 1)
        XCTAssertEqual(model.folderNeighbor(offset: 1), files[2])
    }

    func testACameraStartsWithoutTheRemovedFilmsLinesAndTurn() async throws {
        let film = try clip("w14-camera.mp4")
        let model = await opened(film)
        defer { model.shutdown() }
        let words = drive.folder.appendingPathComponent("w14c.srt")
        try "1\n00:00:00,000 --> 00:00:05,000\nwords\n".write(to: words, atomically: true, encoding: .utf8)
        drive.wake()
        model.loadSubtitleFile(words, activate: false)
        await wait(5) { !model.externalSubtitles.isEmpty }
        model.applySecondSubtitle("ext:" + words.absoluteString, announce: false)
        model.engine(try XCTUnwrap(model.engine), timeDidChange: 1)
        XCTAssertFalse(model.secondCues.isEmpty)
        model.rotate(right: true)
        model.removeFromPlaylist([film])
        XCTAssertEqual(model.status, .empty)
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Camera", kind: .camera),
                        request: LiveRequest(kind: .camera, title: "Camera"))
        await wait(5) { model.status == .ready }
        model.engine(try XCTUnwrap(model.engine), timeDidChange: 1)
        XCTAssertTrue(model.secondCues.isEmpty)
        XCTAssertTrue(model.look.geometry.isDefault)
    }

    func testRemovingTheLastEntryEndsItsSubtitleJob() async throws {
        let film = try clip("w14-job.mp4")
        let model = model { $0.resumePlayback = false; $0.autoLoadSubtitles = false }
        let stub = StubTranscriber()
        stub.perChunkDelay = 300_000_000
        model.speechTranscriber = stub
        model.generatedStore = GeneratedSubtitleStore()
        model.open(film, autoplay: false)
        await wait(20) { model.status == .ready }
        defer { model.shutdown() }
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(5) { model.generated.isRunning }
        XCTAssertTrue(model.generated.isRunning)
        model.removeFromPlaylist([film])
        await wait(4)
        XCTAssertFalse(model.generated.isRunning)
        XCTAssertFalse(model.generated.hasTrack)
        XCTAssertTrue(model.externalSubtitles.isEmpty)
        XCTAssertFalse(model.hud?.text?.hasPrefix("Subtitles are ready") ?? false)
    }
}
