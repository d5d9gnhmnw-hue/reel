import XCTest
@testable import Reel

/// Cures of PC210: a film that is on its way to a TV or into the small window stays with the system's player, marked fields or not.
@MainActor
final class HuntPC210CureTests: XCTestCase {
    @MainActor
    private final class SmallWindow: PictureInPictureControlling {
        var isPictureInPictureActive = false
        var isPictureInPicturePossible = true
        func startPictureInPicture() { isPictureInPictureActive = true }
        func stopPictureInPicture() { isPictureInPictureActive = false }
        func invalidatePlaybackState() {}
    }

    private func film(_ name: String, _ rate: String, _ then: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = PC210.folder.appendingPathComponent("cure-" + name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=\(rate):duration=4", "-vf", "scroll=horizontal=0.006:vertical=0.004," + then,
                       "-c:v", "libx264", "-preset", "veryfast", "-crf", "12", "-pix_fmt", "yuv420p", "-flags", "+ildct+ilme", "-x264-params", "tff=1", "-y", url.path])
        return PC210.aged(url)
    }

    private func films() throws -> (whole: URL, real: URL) {
        (try film("whole.mp4", "25", "format=yuv420p"), try film("real.mp4", "50", "format=yuv420p,tinterlace=interleave_top"))
    }

    func testTheSmallWindowKeepsTheNextFilmWithTheSystem() throws {
        let (whole, real) = try films()
        let room = U206Room(.automatic)
        defer { room.end() }
        let pip = room.controller.pictureInPicture
        pip.isSupported = { true }
        pip.hasPicture = { _ in true }
        pip.makeController = { _ in SmallWindow() }
        PC210.open(whole, room)
        pip.toggle()
        XCTAssertTrue(pip.isActive)
        PC210.open(real, room)
        XCTAssertEqual(room.model.engineKind, .native, "into the small window")
        room.watch(3) { pip.isActive }
        XCTAssertTrue(pip.isActive, "the small window came back")
        pip.toggle()
        PC210.open(whole, room)
        PC210.open(real, room)
        XCTAssertEqual(room.model.engineKind, .extended, "in the window again")
    }

    func testTheTVKeepsTheNextFilmWithTheSystem() throws {
        let (whole, real) = try films()
        let room = U206Room(.automatic)
        defer { room.end() }
        room.model.externalPlaybackForTests = true
        room.model.open(whole, playlist: .explicit([whole]), autoplay: false)
        XCTAssertEqual(room.model.status, .loading)
        // Next, pressed before the first one is there.
        room.model.externalPlaybackForTests = false
        PC210.open(real, room)
        XCTAssertEqual(room.model.engineKind, .native, "on the TV")
        PC210.open(whole, room)
        PC210.open(real, room)
        XCTAssertEqual(room.model.engineKind, .extended, "no TV any more")
    }
}
