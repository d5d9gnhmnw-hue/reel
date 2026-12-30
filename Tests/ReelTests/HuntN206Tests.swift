import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// N206: the player window. The films are made by N206/media-u206/make.sh (the room and the eye are HuntU206Support).
@MainActor
class HuntN206Room: XCTestCase {
    func up() -> Double { ProcessInfo.processInfo.systemUptime }
    /// The numbered films of make.sh, or (where they are not, as in a full run) films of the same shapes, two seconds long.
    func film(_ name: String) throws -> URL {
        let url = U206.folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let size = name.hasPrefix("p") ? "1080:1920" : name.hasPrefix("c") ? "1440:1080" : "1920:1080"
        try ownFolder("n206")
        return try Fixtures.make("n206/" + name, ["-vf", "scale=\(size),setsar=1", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
    }
    /// A folder of its own for what is made here: beside the other tests' films, the next film of the folder would be one of these.
    @discardableResult func ownFolder(_ name: String) throws -> URL {
        let folder = Fixtures.dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    func room(width: CGFloat = 960, height: CGFloat = 540, x: CGFloat = 60, y: CGFloat = 140, remember: Bool = false) -> U206Room {
        U206Room(.automatic, frame: NSRect(x: x, y: y, width: width, height: height), remember: remember)
    }
    func show(_ r: U206Room, _ name: String) throws { r.open(try film(name), autoplay: false, settle: 0.2) }

    /// Five seconds of silence, made here.
    func music() throws -> URL {
        let url = try ownFolder("n206-music").appendingPathComponent("silence.wav")
        var d = Data("RIFF".utf8)
        func n32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func n16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes: UInt32 = 48_000 * 2 * 5
        n32(36 + bytes); d.append(Data("WAVEfmt ".utf8)); n32(16); n16(1); n16(1); n32(48_000); n32(96_000); n16(2); n16(16)
        d.append(Data("data".utf8)); n32(bytes); d.append(Data(count: Int(bytes)))
        try d.write(to: url)
        return url
    }
    func playMusic(_ r: U206Room) throws {
        let url = try music()
        r.model.open(url, playlist: .explicit([url]), autoplay: false)
        r.watch(8) { r.model.status == .ready && r.model.isAudioOnly }
        r.watch(0.3)
        XCTAssertTrue(r.model.isAudioOnly)
    }
    func ratio(_ r: U206Room) -> CGFloat { r.window.frame.width / r.window.frame.height }
    /// Three points more at the bottom: the Dock's height changes by two when another program comes or goes between the window's fit and this look.
    func onScreen(_ frame: NSRect, _ r: U206Room) -> Bool {
        var seen = (r.window.screen ?? NSScreen.main!).visibleFrame.insetBy(dx: -1, dy: -1)
        seen.origin.y -= 3; seen.size.height += 3
        return seen.contains(frame)
    }
}

// MARK: - A window that frees its shape

final class HuntN206ZoomTests: HuntN206Room {
    private func zoomsAndStands(_ r: U206Room, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let before = r.window.frame
        r.window.performZoom(nil); r.watch(0.6)
        U206.say("N206 \(what): \(before) -> \(r.window.frame)")
        XCTAssertTrue(r.window.frame.height.isFinite && r.window.frame.origin.y.isFinite, what, file: file, line: line)
        XCTAssertNotEqual(r.window.frame, before, "\(what): Zoom did something", file: file, line: line)
    }

    /// On 2.0.5 AppKit throws here (frame {219, nan}); in a running app that is the end of the process.
    func testZoomInAMusicWindow() throws {
        let r = room(); defer { r.end() }
        try playMusic(r)
        let before = r.window.frame
        zoomsAndStands(r, "music")
        XCTAssertGreaterThan(r.window.frame.width, before.width + 100)
        XCTAssertEqual(r.window.contentAspectRatio, .zero)
        // And back.
        r.window.performZoom(nil); r.watch(0.6)
        XCTAssertEqual(r.window.frame.width, before.width, accuracy: 2)
    }
    func testZoomInAMusicWindowThatPlayedAFilm() throws {
        let r = room(); defer { r.end() }
        try show(r, "a.mkv")
        try playMusic(r)
        zoomsAndStands(r, "music after a film")
    }
    /// The film after the music has its own shape again, and Zoom keeps it (the step size does not stay behind).
    func testAFilmAfterMusicKeepsItsShapeAndZooms() throws {
        let r = room(); defer { r.end() }
        try playMusic(r)
        try show(r, "a.mkv")
        XCTAssertEqual(r.window.contentAspectRatio.width / r.window.contentAspectRatio.height, 16.0 / 9, accuracy: 0.01)
        XCTAssertEqual(ratio(r), 16.0 / 9, accuracy: 0.02)
        zoomsAndStands(r, "film after music")
        XCTAssertEqual(ratio(r), 16.0 / 9, accuracy: 0.02)
        try playMusic(r)
        zoomsAndStands(r, "music again")
        try show(r, "c.mkv")
        XCTAssertEqual(r.window.contentAspectRatio.width / r.window.contentAspectRatio.height, 4.0 / 3, accuracy: 0.01)
        zoomsAndStands(r, "4:3 after music")
        XCTAssertEqual(ratio(r), 4.0 / 3, accuracy: 0.02)
    }
    func testTheMusicWindowSizesAndThenZoom() throws {
        let r = room(); defer { r.end() }
        try playMusic(r)
        r.model.setMiniPlayerSize(); r.watch(0.2)
        zoomsAndStands(r, "music Mini Player size")
        r.model.setStandardMusicSize(); r.watch(0.2)
        zoomsAndStands(r, "Standard Music Window")
    }
    /// Music that starts inside the Mini Video Player, and the way out.
    func testMusicInTheMiniPlayerAndOut() throws {
        let r = room(); defer { r.end() }
        try show(r, "a.mkv")
        r.controller.enterMiniPlayer(preferences: r.prefs); r.watch(0.3)
        XCTAssertTrue(r.controller.isMini)
        try playMusic(r)
        r.controller.exitMiniPlayer(); r.watch(0.4)
        XCTAssertFalse(r.controller.isMini)
        zoomsAndStands(r, "music out of the Mini Player")
    }
    /// What a drag to full screen or a tiling asks for, and the Window menu's own commands as far as they can be asked from here.
    func testTheWholeScreenAndTheSystemsOwnArrangements() throws {
        let r = room(); defer { r.end() }
        try playMusic(r)
        let screen = try XCTUnwrap(r.window.screen ?? NSScreen.main)
        r.window.setFrame(screen.frame, display: true); r.watch(0.3)
        XCTAssertTrue(r.window.frame.height.isFinite)
        r.window.setFrame(screen.visibleFrame, display: true); r.watch(0.3)
        XCTAssertEqual(r.window.frame.width, screen.visibleFrame.width, accuracy: 2)
        r.window.zoom(nil); r.watch(0.6)
        XCTAssertTrue(r.window.frame.height.isFinite)
        r.window.center(); r.watch(0.2)
        var asked: [String] = []
        for name in ["_zoomFill:", "_zoomCenter:", "_zoomLeft:", "_zoomRight:", "_zoomTop:", "_zoomBottom:", "_zoomTopLeft:", "_zoomUntile:"] {
            let action = NSSelectorFromString(name)
            guard r.window.responds(to: action) else { continue }
            r.window.perform(action, with: nil); r.watch(0.6)
            asked.append("\(name) \(r.window.frame)")
            XCTAssertTrue(r.window.frame.height.isFinite, name)
        }
        U206.say("N206 system arrangements: \(asked.isEmpty ? "none answered" : asked.joined(separator: "; "))")
    }
    func testZoomOnTheStartPage() throws {
        let r = room(); defer { r.end() }
        r.watch(0.3)
        zoomsAndStands(r, "start page")
    }
}

// MARK: - The width comes back

final class HuntN206WidthTests: HuntN206Room {
    private var saved: CGRect?
    override func setUp() async throws { saved = Preferences.shared.savedWindowFrame }
    override func tearDown() async throws { Preferences.shared.savedWindowFrame = saved; Preferences.shared.rememberWindow = false }

    private func wide(_ x: CGFloat = 60, _ y: CGFloat = 100, remember: Bool = false) -> U206Room { room(width: 1500, height: 844, x: x, y: y, remember: remember) }

    /// The first wide film, at a size that the screen does not decide about: the Dock changes its height by a point or two when other programs come and go.
    private func begin(_ r: U206Room, _ name: String = "a.mkv", at place: NSPoint = NSPoint(x: 60, y: 130)) throws {
        try show(r, name)
        r.window.setFrame(NSRect(origin: place, size: NSSize(width: 1400, height: 788)), display: true); r.watch(0.1)
    }

    private func width(after middle: String, _ ext: String) throws -> (before: CGRect, middle: CGRect, after: CGRect) {
        let r = wide(remember: true); defer { r.end() }
        try begin(r, "a." + ext)
        let before = r.window.frame
        try show(r, middle + "." + ext)
        let between = r.window.frame
        try show(r, "b." + ext)
        return (before, between, r.window.frame)
    }
    func testTheWindowIsAsWideAsBeforeAfterAStandingFilm() throws {
        for ext in ["mkv", "mp4"] {
            let w = try width(after: "p", ext)
            U206.say("N206 \(ext) standing film: \(w)")
            XCTAssertLessThan(w.middle.width, w.before.width - 100, "the standing film is limited by the screen's height")
            XCTAssertEqual(w.after.width, w.before.width, accuracy: 2, "\(ext): the next wide film gets the width the person had")
            XCTAssertEqual(w.after.midX, w.before.midX, accuracy: 2)
            XCTAssertEqual(w.after.maxY, w.before.maxY, accuracy: 2)
        }
    }
    func testTheWindowIsAsWideAsBeforeAfterA43Film() throws {
        let w = try width(after: "c", "mkv")
        U206.say("N206 4:3 film: \(w)")
        XCTAssertEqual(w.after.width, w.before.width, accuracy: 2)
    }
    func testTurningRightAndLeftGivesTheWindowItsSizeBack() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let before = r.window.frame
        r.model.rotate(right: true); r.watch(0.3)
        r.model.rotate(right: false); r.watch(0.3)
        U206.say("N206 turned right and left: \(before) -> \(r.window.frame)")
        XCTAssertEqual(r.window.frame.width, before.width, accuracy: 2)
    }
    /// Ten times tall and wide, with the window against each side of the screen: it stands where it stood, and never outside the screen.
    func testTallAndWideTenTimesDoesNotMoveTheWindow() throws {
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let places = [NSPoint(x: visible.minX + 40, y: visible.minY + 60), NSPoint(x: visible.minX, y: visible.minY),
                      NSPoint(x: visible.maxX - 1400, y: visible.maxY - 788)]
        for place in places {
            let r = wide(place.x, place.y); defer { r.end() }
            try begin(r, at: place)
            let start = r.window.frame
            for turn in 1...10 {
                r.model.rotate(right: true); r.watch(0.15)
                XCTAssertTrue(onScreen(r.window.frame, r), "tall \(turn): \(r.window.frame)")
                XCTAssertLessThan(r.window.frame.width, start.width - 100)
                r.model.rotate(right: false); r.watch(0.15)
                XCTAssertTrue(onScreen(r.window.frame, r), "wide \(turn): \(r.window.frame)")
            }
            U206.say("N206 ten times from \(start): \(r.window.frame)")
            XCTAssertEqual(r.window.frame.width, start.width, accuracy: 2)
            XCTAssertEqual(r.window.frame.midX, start.midX, accuracy: 2)
            XCTAssertEqual(r.window.frame.maxY, start.maxY, accuracy: 2)
        }
    }
    /// The width the person gives the window while the standing film is up is theirs from then on.
    func testAWidthThePersonChoseInBetweenStays() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        try show(r, "p.mkv")
        r.window.setFrame(NSRect(x: 60, y: 100, width: 400, height: 711), display: true); r.watch(0.2)
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, 400, accuracy: 4)
    }
    /// A drag by hand counts even when it ends at the same width.
    func testADragByHandThatEndsAtTheSameWidthCounts() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        try show(r, "p.mkv")
        let narrow = r.window.frame.width
        // What AppKit asks during a drag, with the mouse's own event under way (it asks for Zoom and the tiling too: that is no hand).
        func mouse(_ type: NSEvent.EventType) {
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: r.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!, atStart: true)
            _ = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
        }
        mouse(.leftMouseDragged)
        _ = r.controller.windowWillResize(r.window, to: r.window.frame.size)
        mouse(.leftMouseUp)
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, narrow, accuracy: 2)
    }
    /// The narrow window moved (not resized): the old width, at the new place.
    func testAMovedNarrowWindowGetsItsWidthWhereItStands() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let own = r.window.frame.width
        try show(r, "p.mkv")
        r.window.setFrameOrigin(NSPoint(x: r.window.frame.minX + 100, y: r.window.frame.minY)); r.watch(0.2)
        let moved = r.window.frame.midX
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, own, accuracy: 2)
        XCTAssertEqual(r.window.frame.midX, moved, accuracy: 2)
        XCTAssertTrue(onScreen(r.window.frame, r))
    }
    func testTheSizeCommandsWhileNarrow() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let own = r.window.frame.width
        try show(r, "p.mkv")
        // Larger than the screen: the screen's height stops it again, so the old width still holds.
        r.controller.fitToScreen(); r.watch(0.3)
        r.controller.setScale(2); r.watch(0.3)
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, own, accuracy: 2, "after Fit to Screen and Double Size")
        // A size that fits is the person's choice.
        try show(r, "p.mkv")
        r.controller.setScale(0.5); r.watch(0.3)
        let half = r.window.frame.width
        XCTAssertLessThan(half, 700)
        try show(r, "b.mkv")
        XCTAssertEqual(r.window.frame.width, half, accuracy: 2, "Half Size is a width the person chose")
    }
    func testTheMiniPlayerWhileNarrow() throws {
        for other in [false, true] {
            let r = wide(); defer { r.end() }
            try begin(r)
            let own = r.window.frame.width
            try show(r, "p.mkv")
            r.controller.enterMiniPlayer(preferences: r.prefs); r.watch(0.4)
            if other { try show(r, "b.mkv") }
            r.controller.exitMiniPlayer(); r.watch(0.5)
            if !other { try show(r, "b.mkv") }
            XCTAssertEqual(r.window.frame.width, own, accuracy: 2, other ? "a wide film started in the Mini Player" : "a wide film after it")
        }
    }
    /// Full screen left with another film's shape (the screen is not taken: the window is told it is in full screen).
    func testFullScreenLeftWithAnotherShape() throws {
        let r = wide(); defer { r.end() }
        try begin(r)
        let own = r.window.frame.width
        try show(r, "p.mkv")
        r.controller.isFullScreenForFitting = { true }
        try show(r, "b.mkv")
        r.controller.isFullScreenForFitting = { false }
        r.controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: r.window)); r.watch(0.6)
        XCTAssertEqual(r.window.frame.width, own, accuracy: 2)
    }
    /// The app ends while a tall film shows: what is remembered is the window the person had.
    func testWhatIsRememberedWhileATallFilmShows() throws {
        Preferences.shared.savedWindowFrame = nil
        let r = wide(remember: true)
        try begin(r)
        let before = r.window.frame
        try show(r, "p.mkv")
        r.end()
        let kept = try XCTUnwrap(Preferences.shared.savedWindowFrame)
        XCTAssertEqual(kept.width, before.width, accuracy: 2)
        XCTAssertEqual(kept.height, before.height, accuracy: 2)
        XCTAssertEqual(kept.midX, before.midX, accuracy: 2)
    }
    func testANewWindowAfterAStandingFilmHasTheOldWidth() throws {
        let shared = Preferences.shared
        shared.savedWindowFrame = NSRect(x: 100, y: 120, width: 1500, height: 844)
        var frames: [CGRect] = []
        for name in ["a", "p", "b", "p", "p", "b"] {
            let r = U206Room(.automatic, frame: nil, remember: true)
            try show(r, name + ".mkv")
            frames.append(r.window.frame)
            r.end()
        }
        U206.say("N206 a new window each: \(frames)")
        for i in [2, 5] {
            XCTAssertEqual(frames[i].width, frames[0].width, accuracy: 2)
            XCTAssertEqual(frames[i].minX, frames[0].minX, accuracy: 2)
        }
    }
    /// Nothing remembered: a standing film as the first one of a new window does not leave the next one tiny.
    func testAStandingFilmFirstInANewWindow() throws {
        Preferences.shared.savedWindowFrame = nil
        let r = U206Room(.automatic, frame: nil); defer { r.end() }
        let before = r.window.frame.width
        try show(r, "p.mkv")
        XCTAssertLessThan(r.window.frame.width, before - 100)
        try show(r, "a.mkv")
        U206.say("N206 standing first: \(before) -> \(r.window.frame.width)")
        XCTAssertEqual(r.window.frame.width, before, accuracy: 2)
    }
}

// MARK: - No animation while a film opens

final class HuntN206OpenTests: HuntN206Room {
    /// The window server's pictures of the window, or nil: on this Mac the capture starts in about half of the test processes without ever giving a picture
    /// (no error; measured Dec 30 2026). So every test here asks first for the cause of the black, the main thread that is held by the window's animation
    /// (`r.away`), which needs no capture, and looks at the pictures besides when there are any.
    private func eye(on r: U206Room) -> U206Eye? {
        guard CGPreflightScreenCaptureAccess(), let eye = U206Eye(r.window) else { return nil }
        K6.spin(1.5) { !eye.seen.isEmpty }
        if eye.seen.isEmpty { eye.stop(); U206.say("N206 no capture this time: judged by the main thread alone"); return nil }
        return eye
    }
    /// What held the main thread longer than the picture may be away.
    private func held(_ r: U206Room, since at: Double) -> [(at: Double, long: Double)] { r.away.filter { $0.at >= at && $0.long > 0.2 } }
    /// The big numbered film of V206/media-u206/make.sh, or (in a full run) one made here in the same way: twenty seconds, every picture with its number + 512.
    private func numbered(_ name: String) throws -> URL {
        let big = U206.folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: big.path) { return big }
        let folder = try ownFolder("n206-numbered"), url = folder.appendingPathComponent(name), all = folder.appendingPathComponent("b.mkv")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        if !FileManager.default.fileExists(atPath: all.path) {
            try X5.ffmpeg(["-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000:duration=20",
                           "-vf", "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N+512,pow(2,floor(X*10/W))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))',scale=1920:1080:flags=neighbor",
                           "-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-pix_fmt", "yuv420p", "-c:a", "aac", all.path])
        }
        if url != all { try X5.ffmpeg(["-y", "-i", all.path, "-c", "copy", "-movflags", "+faststart", url.path]) }
        return url
    }
    /// How long the window was black after `open`; nil when nothing was captured.
    private func dark(_ r: U206Room, _ open: () throws -> Void) throws -> Double? {
        let eye = eye(on: r), t = up()
        try open()
        guard let eye else { return nil }
        eye.stop()
        let since = eye.seen.filter { $0.at >= t }
        guard since.count > 4 else { return nil }
        let dark = since.filter { $0.light < 6 }
        return (dark.last?.at ?? 0) - (dark.first?.at ?? 0)
    }
    func testAFilmOfAnotherShapeIsNotBlackForTheWindowsAnimation() throws {
        for (from, to) in [("a.mkv", "c.mkv"), ("a.mp4", "c.mp4"), ("a.mkv", "c.mp4"), ("a.mp4", "c.mkv")] {
            let r = room(); defer { r.end() }
            r.open(try film(from))
            let at = r.now
            let long = try dark(r) { r.open(try film(to), settle: 1) }
            U206.say("N206 \(from) to \(to): dark for \(long.map(U206.ms) ?? "?"), main thread away \(r.awayText(since: at))")
            XCTAssertEqual(ratio(r), 4.0 / 3, accuracy: 0.02)
            XCTAssertTrue(held(r, since: at).isEmpty, "\(from) to \(to): \(r.awayText(since: at))")
            if let long { XCTAssertLessThan(long, 0.25, "black between \(from) and \(to)") }
        }
    }
    /// Over the start page (the app's first window) the window takes the film's shape at once.
    func testTheFirstFilmOfAWindow() throws {
        for name in ["c.mkv", "c.mp4"] {
            let r = room(); defer { r.end() }
            let long = try dark(r) { r.open(try film(name), settle: 1) }
            let animated = r.away.filter { $0.long > 0.2 }
            U206.say("N206 first \(name): dark for \(long.map(U206.ms) ?? "?"), main thread away \(r.awayText())")
            XCTAssertEqual(ratio(r), 4.0 / 3, accuracy: 0.02)
            XCTAssertTrue(animated.isEmpty, "\(name): \(r.awayText())")
        }
    }
    func testAResumedFilmDoesNotShowItsBeginningWhileTheWindowGrows() throws {
        for ext in ["mkv", "mp4"] {
            let r = U206Room(.automatic, frame: nil) { $0.resumePlayback = true }
            defer { r.end() }
            let b = try numbered("b." + ext)   // by its numbers, and twenty seconds long
            r.prefs.savePosition(9.02, for: b, duration: 20)
            let e = eye(on: r), t = up(), at = r.now
            r.open(b, settle: 1)
            XCTAssertGreaterThan(r.model.currentTime, 8.9, "\(ext): the kept place")
            XCTAssertGreaterThan(r.window.frame.width, 1_000, "the window grows with this film")
            XCTAssertTrue(held(r, since: at).isEmpty, "\(ext): \(r.awayText(since: at))")
            guard let e else { continue }
            e.stop()
            let old = e.seen.filter { $0.at >= t && ($0.number ?? 0) >= 512 && $0.number! < 562 }
            let place = e.seen.first { $0.at >= t && ($0.number ?? 0) >= 730 }?.at
            let long = old.first.map { (place ?? $0.at) - $0.at } ?? 0
            U206.say("N206 \(ext) resumed at 9 s: beginning seen for \(U206.ms(long)), the place seen: \(place != nil)")
            XCTAssertLessThan(long, 0.12, "\(ext): the beginning is seen before the place")
        }
    }
    private func took(_ work: () -> Void) -> Double { let t = up(); work(); return up() - t }

    /// What the viewer asks for still glides; what the file itself says (read while or just after it opens) does not.
    func testOnlyTheViewersChangesAnimate() throws {
        let r = room(); defer { r.end() }
        try show(r, "c.mkv")
        let turn = took { r.model.rotate(right: true) }
        let back = took { r.model.rotate(right: false) }
        let choose = took { r.model.projection.choose(kind: .equirect360) }
        XCTAssertEqual(ratio(r), 16.0 / 9, accuracy: 0.03)
        // The file's own word arriving after the film is ready: here it is flat, so the shape goes back to the film's.
        r.model.projection.detectsSynchronously = true
        let engine = try XCTUnwrap(r.model.engine)
        let read = took { r.model.projection.engineStarted(engine, url: r.model.url) }
        U206.say("N206 turn \(U206.ms(turn)), back \(U206.ms(back)), choose 360 \(U206.ms(choose)), the file's own \(U206.ms(read))")
        XCTAssertEqual(ratio(r), 4.0 / 3, accuracy: 0.03, "the window has the film's shape again")
        XCTAssertGreaterThan(turn, 0.2)
        XCTAssertGreaterThan(back, 0.2)
        XCTAssertGreaterThan(choose, 0.12)
        XCTAssertLessThan(read, 0.1)
    }
    func testA360FilmOpensWithoutTheAnimation() throws {
        let url = try ownFolder("n206-round").appendingPathComponent("round_360.mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x640:rate=25:duration=4", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", url.path])
        for from in ["c.mkv", "c.mp4"] {
            let r = room(); defer { r.end() }
            try show(r, from)
            let at = r.now
            r.open(url, settle: 1)
            let away = r.away.filter { $0.at >= at && $0.long > 0.2 }
            U206.say("N206 360 after \(from): \(r.window.frame.size), main thread away \(r.awayText(since: at))")
            XCTAssertEqual(ratio(r), 16.0 / 9, accuracy: 0.03)
            XCTAssertTrue(away.isEmpty, r.awayText(since: at))
        }
    }
}
