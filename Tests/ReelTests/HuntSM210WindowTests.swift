import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// SM210: small things in the player window: its least size, commands on a card that cannot play, chapters, the A–B loop after Edit Details.
@MainActor
final class HuntSM210WindowTests: XCTestCase {
    private func film(_ name: String, size: String = "640x360", extra: [String] = []) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir.appendingPathComponent("sm210w", isDirectory: true), withIntermediateDirectories: true)
        return try Fixtures.make("sm210w/" + name, extra + ["-vf", "scale=\(size.replacingOccurrences(of: "x", with: ":")),setsar=1", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 8)
    }
    private func open(_ r: U206Room, _ url: URL, autoplay: Bool = false) {
        r.model.open(url, playlist: .explicit([url]), autoplay: autoplay)
        r.watch(10) { r.model.status == .ready }
        r.watch(0.5)
        XCTAssertEqual(r.model.status, .ready)
    }

    func testTheLeastSizeForEveryShape() {
        let screen = CGSize(width: 1920, height: 1050)
        for aspect in [CGSize(width: 16, height: 9), CGSize(width: 4, height: 3), CGSize(width: 9, height: 16), CGSize(width: 32, height: 9), CGSize(width: 1, height: 10), CGSize(width: 40, height: 1), .zero] {
            let least = WindowFrameMemory.leastSize(aspect: aspect, screen: screen)
            XCTAssertLessThanOrEqual(least.width, screen.width, "\(aspect)")
            XCTAssertLessThanOrEqual(least.height, screen.height, "\(aspect)")
            if aspect.width > 0 {
                XCTAssertEqual(least.width / least.height, aspect.width / aspect.height, accuracy: aspect.width / aspect.height * 0.02, "\(aspect)")
                if aspect.width / aspect.height > 0.3, aspect.width / aspect.height < 8 {
                    XCTAssertGreaterThanOrEqual(least.width, 320, "\(aspect)")
                    XCTAssertGreaterThanOrEqual(least.height, 200, "\(aspect)")
                }
            }
            let raised = WindowFrameMemory.raised(CGSize(width: 10, height: 10), aspect: aspect, screen: screen)
            XCTAssertEqual(raised.width, least.width, accuracy: 1.5, "\(aspect)")
            let large = CGSize(width: max(least.width, 800), height: max(least.height, 600))
            if aspect == .zero { XCTAssertEqual(WindowFrameMemory.raised(large, aspect: aspect, screen: screen), large) }
        }
    }

    /// Dragged, set by a program, or by the delegate's own answer: the window does not go below its least size once a film shows.
    func testTheWindowKeepsItsLeastSizeOnceAFilmShows() throws {
        for (name, size) in [("wide.mp4", "640x360"), ("tall.mp4", "360x640")] {
            let url = try film(name, size: size)
            let r = U206Room(.automatic, frame: NSRect(x: 80, y: 120, width: 640, height: 360)); defer { r.end() }
            open(r, url)
            let screen = (r.window.screen ?? NSScreen.main!).visibleFrame.size
            let least = WindowFrameMemory.leastSize(aspect: r.window.contentAspectRatio, screen: screen)
            r.controller.isLiveResizing = { true }
            let asked = r.window.delegate!.windowWillResize!(r.window, to: r.window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 60)).size)
            let allowed = r.window.contentRect(forFrameRect: NSRect(origin: .zero, size: asked)).size
            XCTAssertGreaterThanOrEqual(allowed.width, least.width - 1.5, "\(name): a drag")
            XCTAssertGreaterThanOrEqual(allowed.height, least.height - 1.5, "\(name): a drag")
            // Whoever resizes another way (a window manager, through accessibility) asks the window for its least size.
            XCTAssertEqual(r.window.minSize.width, least.width, accuracy: 1.5, "\(name): the least size it tells")
            XCTAssertEqual(r.window.minSize.height, least.height, accuracy: 1.5, "\(name): the least size it tells")
            // The app's own resizing (Half Size, the picture's shape).
            r.controller.setContentSize(NSSize(width: 100, height: 60), animated: false); r.watch(0.3)
            let content = r.window.contentRect(forFrameRect: r.window.frame).size
            XCTAssertGreaterThanOrEqual(content.width, least.width - 1.5, "\(name): set by the app")
            XCTAssertGreaterThanOrEqual(content.height, least.height - 1.5, "\(name): set by the app")
            // The Mini Video Player keeps its own, and the window has this one again afterwards.
            r.controller.enterMiniPlayer(); r.watch(0.4)
            XCTAssertLessThan(r.window.minSize.width, 320)
            r.controller.exitMiniPlayer(); r.watch(0.4)
            XCTAssertEqual(r.window.minSize.width, least.width, accuracy: 1.5, "\(name): after the Mini Video Player")
            XCTAssertLessThanOrEqual(r.window.frame.width, screen.width + 1)
            XCTAssertLessThanOrEqual(r.window.frame.height, screen.height + 1)
        }
    }

    func testCommandsAreOffOnACardThatCannotPlayAndOnAgainForTheNextFilm() throws {
        let good = try film("good.mp4")
        let bad = Fixtures.dir.appendingPathComponent("sm210w/not-a-film.mp4")
        try Data(repeating: 0x41, count: 4096).write(to: bad)
        let r = U206Room(.automatic); defer { r.end() }
        r.model.open(bad, playlist: .explicit([bad]), autoplay: false)
        r.watch(15) { r.model.isFailed }
        XCTAssertTrue(r.model.isFailed)
        XCTAssertFalse(r.model.hasTimeline, "Skip, Go to Time")
        XCTAssertFalse(r.model.canResizeWindow)
        XCTAssertFalse(r.model.canStepFrames)
        XCTAssertFalse(r.model.canPictureInPicture)
        XCTAssertFalse(r.model.canChangeFraming, "Rotate")
        XCTAssertFalse(r.model.canChangeVideo)
        XCTAssertFalse(r.model.canChangeProjection)
        XCTAssertEqual(r.model.bookmarksUnavailableReason, MenuReasons.failed, "Add Bookmark")
        XCTAssertEqual(r.model.subtitleDelayUnavailableReason, MenuReasons.failed)
        XCTAssertEqual(r.model.audioDelayUnavailableReason, MenuReasons.failed)
        XCTAssertEqual(r.model.gifExportReason, MenuReasons.failed)
        open(r, good)
        XCTAssertFalse(r.model.isFailed)
        XCTAssertTrue(r.model.hasTimeline)
        XCTAssertTrue(r.model.canResizeWindow)
        XCTAssertTrue(r.model.canStepFrames)
        XCTAssertTrue(r.model.canChangeFraming)
        XCTAssertNil(r.model.bookmarksUnavailableReason)
        XCTAssertNotEqual(r.model.gifExportReason, MenuReasons.failed)
    }

    func testNextChapterIsOffInTheLastOneAndPreviousStaysOnInTheFirst() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let base = try film("good.mp4")
        let meta = Fixtures.dir.appendingPathComponent("sm210w/chapters.txt")
        try ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=4000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=4000\nEND=8000\ntitle=Two\n".write(to: meta, atomically: true, encoding: .utf8)
        let url = try Fixtures.transcode(base, to: "sm210w/chapters.mkv", ["-i", meta.path, "-map_metadata", "1", "-map_chapters", "1", "-c", "copy"])
        let r = U206Room(.automatic); defer { r.end() }
        open(r, url)
        r.watch(3) { r.model.chapters.count == 2 }
        XCTAssertEqual(r.model.chapters.count, 2)
        r.model.seek(to: 2); r.watch(0.6)
        XCTAssertFalse(r.model.isInLastChapter)
        r.model.previousChapter(); r.watch(0.8)
        XCTAssertLessThan(r.model.currentTime, 0.3, "Previous Chapter in the first chapter goes to its beginning")
        r.model.seek(to: 6); r.watch(0.8)
        XCTAssertTrue(r.model.isInLastChapter)
    }

    func testTheLoopStaysAfterTheFilmIsOpenedAgainForEditDetails() throws {
        let url = try film("good.mp4")
        let r = U206Room(.automatic); defer { r.end() }
        open(r, url)
        r.model.abLoop = ABLoop(a: 1, b: 3)
        r.model.reopenAfterEditing(of: url)
        r.watch(10) { r.model.status == .ready }
        r.watch(1.0)
        XCTAssertEqual(r.model.abLoop.a, 1)
        XCTAssertEqual(r.model.abLoop.b, 3)
        // Another film does not get it.
        let other = try film("tall.mp4", size: "360x640")
        open(r, other)
        XCTAssertTrue(r.model.abLoop.isEmpty)
    }

    /// Convert… reads the file by itself: a film that failed while it played (a sound output, a lost drive) can still be converted.
    func testConvertStaysOnForAFilmThatFailedWhilePlaying() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let good = try Fixtures.make("sm210-card.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 6)
        defer { try? FileManager.default.removeItem(at: good) }
        let r = U206Room(.extended, frame: NSRect(x: 60, y: 140, width: 960, height: 540)); defer { r.end() }
        r.open(good); r.watch(0.5)
        let engine = try XCTUnwrap(r.model.engine)
        r.model.engine(engine, didFail: NSError(domain: "Reel", code: 9, userInfo: [NSLocalizedDescriptionKey: "The sound output failed"]))
        r.watch(0.3)
        XCTAssertTrue(r.model.isFailed)
        XCTAssertNil(ExportFileMenuItems(model: r.model).sourceReason)
    }
}
