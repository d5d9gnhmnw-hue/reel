import XCTest
@testable import Reel

/// The last check of 1.0.8: the switch of engines, bare picture streams and a drive that falls silent, all at once.
@MainActor
final class HuntMergeATogetherTests: HuntP7Base {
    private let drive = C7.Drive()
    private var notice = 0.0

    override func setUp() async throws {
        try await super.setUp()
        notice = HybridEngine.slowDriveNotice
    }

    override func tearDown() async throws {
        drive.wake()
        Demuxer.beforeRead = nil
        HybridEngine.slowDriveNotice = notice
        try await super.tearDown()
    }

    /// A bare .h264 on a drive that falls silent, also with a jump meanwhile: the window names the drive while it is the drive, and the search for the place
    /// while it is that; never the wrong one, and none stays.
    func testABareStreamOnASilentDriveSaysOneThingAtATime() throws {
        HybridEngine.slowDriveNotice = 0.5
        let minute = try sample("ma-minute.mp4", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25"] + Self.h264 + ["-bf", "0"], seconds: 60)
        let raw = Fixtures.dir.appendingPathComponent("ma-far.h264")
        if !FileManager.default.fileExists(atPath: raw.path) {
            try ffmpeg(["-stream_loop", "3", "-i", minute.path, "-c", "copy", "-bsf:v", "h264_mp4toannexb", "-f", "h264", raw.path])
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: raw.path)
        }
        drive.attach()
        let model = play(raw, until: 1)
        spin(10) { model.duration > 0 }
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        var seen: [String] = []
        func look() { if let text = model.hud?.text, seen.last != text { seen.append(text) } }
        drive.fallSilent()
        spin(8) { look(); return engine.isWaitingForSource }
        XCTAssertTrue(engine.isWaitingForSource)
        let place = model.currentTime
        spin(1.5) { look(); return false }
        XCTAssertEqual(seen, [ResilienceWording.waitingForDrive])
        drive.wake()
        spin(5) { look(); return model.currentTime > place + 1 }
        XCTAssertGreaterThan(model.currentTime, place + 1)
        XCTAssertLessThan(model.currentTime, place + 2, "nothing was left out")
        XCTAssertNil(model.hud?.text)
        // A jump while it stands.
        seen = []
        drive.fallSilent()
        spin(8) { engine.isWaitingForSource }
        model.seek(to: 200)
        spin(1.5) { look(); return false }
        XCTAssertFalse(seen.contains(HybridEngine.findingPlace), "\(seen)")
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        drive.wake()
        spin(30) { look(); return model.currentTime > 201 }
        XCTAssertGreaterThan(model.currentTime, 201)
        XCTAssertLessThan(model.currentTime, 202.5)
        spin(0.5) { false }
        XCTAssertNil(model.hud?.text, "\(seen)")
        XCTAssertEqual(engine.firstFrameSpan?.start ?? 0, 200, accuracy: 0.2)
    }

    /// A film that stays black in the system player, opened at its saved place from a list, and whose drive says nothing for a while just as the other engine
    /// begins: it goes on at its place, the place is never forgotten, nothing else opens, and it changes engines once.
    func testABlackFilmKeepsItsPlaceWhenItsDriveIsSilentDuringTheSwitch() throws {
        HybridEngine.slowDriveNotice = 0.5
        let url = try sample("ma-jpeg444.mov", Self.picture + Self.tone + ["-c:v", "mjpeg", "-pix_fmt", "yuvj444p", "-c:a", "aac"], seconds: 40)
        let next = try sample("ma-next.mp4", Self.picture + Self.tone + Self.h264 + ["-c:a", "aac"])
        let preferences = prefs(.automatic)
        preferences.resumePlayback = true
        for jump in [nil, 25.0] {
            preferences.savePosition(15, for: url, duration: 40)
            let model = PlayerModel(preferences: preferences)
            model.isMuted = true
            defer { model.shutdown() }
            drive.attach()
            drive.fallSilent(60)
            model.open(url, playlist: .explicit([url, next]), autoplay: true)
            spin(10) { model.status == .ready }
            XCTAssertEqual(model.engineKind, .native)
            if let jump { spin(1.2) { false }; model.seek(to: jump) }
            var changes: [EngineKind] = [.native], least = Double.infinity, kept = true
            func look() {
                if let kind = model.engineKind, changes.last != kind { changes.append(kind) }
                kept = kept && model.preferences.savedPosition(for: url) != nil
                XCTAssertEqual(model.url, url)
            }
            let from = jump ?? 15
            spin(12) { look(); return model.engineKind == .extended && model.status == .ready }
            XCTAssertEqual(model.engineKind, .extended)
            spin(3) { look(); least = min(least, model.currentTime); return false }
            XCTAssertGreaterThan(least, from - 0.5, "the clock while the drive is silent")
            XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
            drive.wake()
            let stood = model.currentTime
            spin(8) { look(); return model.currentTime > stood + 1 }
            XCTAssertGreaterThan(model.currentTime, stood + 1)
            XCTAssertLessThan(model.currentTime, from + 8)
            XCTAssertNotEqual(model.hud?.text, ResilienceWording.waitingForDrive)
            XCTAssertEqual(changes, [.native, .extended])
            XCTAssertTrue(kept)
            XCTAssertGreaterThan(delivered(model).pictures, 5)
            model.saveResumePoint()
            XCTAssertGreaterThan(model.preferences.savedPosition(for: url) ?? 0, from)
        }
    }
}
