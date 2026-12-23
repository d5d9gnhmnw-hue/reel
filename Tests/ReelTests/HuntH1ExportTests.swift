import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import Reel

private func solidImage(_ w: Int, _ h: Int) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try XCTUnwrap(context.makeImage())
}

/// Hunt H1: whether Save Frame, Copy Frame and the snapshot command turn and crop the picture is decided by where the picture came from (a captured
/// projected view, or a flat frame of the file), not by whether the projection is on when the file is written.
@MainActor
final class HuntH1ExportTests: ExternalControlTestCase {
    /// A 360 fixture open with the projection on and a quarter turn stored. No projection view exists in a test, so there is nothing to capture.
    private func openProjected() async throws -> (PlayerModel, URL) {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.autoLoadSubtitles = false
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        let url = try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4")
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(30)
        while model.status != .ready, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        try reelSkipUnless(model.status == .ready, "the 360 fixture did not open")
        if !model.projection.isActive { model.projection.choose(kind: .equirect360) }
        let on = Date().addingTimeInterval(5)
        while !model.projection.isActive, Date() < on { try? await Task.sleep(for: .milliseconds(20)) }
        try reelSkipUnless(model.projection.isActive, "the 360 fixture did not open projected")
        var geometry = VideoGeometry(); geometry.turns = 1
        model.look.geometry = geometry
        return (model, url)
    }

    func testAFlatFrameOfTheFileIsTurnedEvenWhileTheProjectionIsOn() async throws {
        let (model, _) = try await openProjected()
        defer { model.shutdown() }
        let flat = RenderedFrame(image: try solidImage(64, 32), hdrHEIC: nil, isHDR: false, time: nil)
        let written = model.shownFrame(flat)
        XCTAssertEqual(written.width, 32, "a flat frame of the file gets the quarter turn")
        XCTAssertEqual(written.height, 64)
    }

    func testAProjectedViewSavedAsHEICIsAHEICFile() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        var view = RenderedFrame(image: try solidImage(64, 32), hdrHEIC: nil, isHDR: false, time: nil)
        view.isProjectedView = true
        let data = try XCTUnwrap(model.frameData(view, heic: true))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.heic", "a file named .heic must not hold PNG bytes")
    }

    func testTheSnapshotCommandWritesTheViewTheWindowShowsWhileProjected() async throws {
        let (model, _) = try await openProjected()
        defer { model.shutdown() }
        let view = RenderedFrame(image: try solidImage(50, 20), hdrHEIC: nil, isHDR: false, time: nil)
        model.projection.viewSnapshot = { _ in view }
        aim(model)
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("h1-snap-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        control.home = folder.resolvingSymlinksInPath().path
        let destination = folder.resolvingSymlinksInPath().appendingPathComponent("shot.png")
        let (outcome, file) = await control.takeSnapshot(to: destination, via: .script)
        let written = try XCTUnwrap(file, "\(outcome)")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(written as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 50, "the projected view, as Save Current Frame writes it")
        XCTAssertEqual(image.height, 20)
    }
}

/// Hunt H1: a file the link rules would refuse (not media, not a disc) was still donated to Spotlight and Handoff by its full path.
@MainActor
final class HuntH1DonationTests: XCTestCase {
    func testOnlyFilesALinkCouldOpenAreDonated() {
        for path in ["/Users/x/Movies/notes.txt", "/Users/x/Movies/archive.zip", "/Users/x/Movies/noextension"] {
            XCTAssertNil(ActivityDonation.payload(url: URL(fileURLWithPath: path), title: "A", position: 5, duration: 100, isLive: false), path)
        }
        XCTAssertNotNil(ActivityDonation.payload(url: URL(fileURLWithPath: "/Users/x/Movies/clip.MKV"), title: "A", position: 5, duration: 100, isLive: false))
    }

    /// The link rules open a disc only as a folder, so a disc image must not be offered and a disc folder still is.
    func testADiscImageIsNotOfferedAndADiscFolderStillIs() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("h1-disc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let folder = dir.appendingPathComponent("Disc", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        defer { try? FileManager.default.removeItem(at: dir) }
        var bytes = [UInt8](repeating: 0, count: 0x8000 + 8 * 2048)
        for (i, c) in "\u{1}CD001".utf8.enumerated() { bytes[0x8000 + i] = c }
        let image = dir.appendingPathComponent("made-up.iso")
        try Data(bytes).write(to: image)
        XCTAssertNotNil(DiscDetector.detect(image), "the made-up image looks like a disc")
        XCTAssertNil(ActivityDonation.payload(url: image, title: "A", position: 5, duration: 100, isLive: false))
        XCTAssertNotNil(ActivityDonation.payload(url: folder, title: "A", position: 5, duration: 100, isLive: false))
    }
}
