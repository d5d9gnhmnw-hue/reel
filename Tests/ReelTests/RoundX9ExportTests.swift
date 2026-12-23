import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import Reel

/// Round X9: the rule for exports while a 360° or 3D picture is projected. Export Clip and Export Animated GIF ignore the window's turn, crop and
/// sliders (the window shows the projection, not them) and write the flat picture the file holds; Save Frame / Copy Frame write what is shown, so
/// the stored turn and crop are not applied on top of the captured view either. With the picture flat again the turn comes back everywhere.
@MainActor
final class RoundX9ProjectedExportTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("x9-export-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func openProjected(turned: Bool = true) async throws -> (PlayerModel, URL) {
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
        try reelSkipUnless(model.status == .ready && model.projection.isActive, "the 360 fixture did not open projected")
        if turned {
            var geometry = VideoGeometry(); geometry.turns = 1
            model.look.geometry = geometry
        }
        return (model, url)
    }

    private func settle(_ model: PlayerModel, _ until: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func size(of url: URL) throws -> (Int, Int) {
        let info = try MediaProbe.probe(url)
        let v = try XCTUnwrap(info.primaryVideo)
        // A turn may be written as the file's rotation flag instead of new pixels; either way this is the size a player shows.
        let sideways = Int((v.rotation / 90).rounded()) % 2 != 0
        return sideways ? (v.height, v.width) : (v.width, v.height)
    }

    private func clip(_ model: PlayerModel, _ url: URL) async throws -> URL {
        let sheet = ConvertSheetModel(mode: .clip, source: url, context: model.convertContext(mode: .clip))
        await sheet.probe()
        sheet.preset = .appleHEVC   // a preset that re-encodes: Keep Quality copies the picture and cannot turn it
        var request = sheet.request(destination: scratch.appendingPathComponent("clip-\(UUID().uuidString.prefix(5)).mp4"))
        request.from = 0.2; request.to = 1.0; request.isClip = true
        let info = try MediaProbe.probe(url)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        return try await Task.detached { try MediaConverter(request: request, info: info, plan: plan).run().url }.value
    }

    func testExportClipWhileProjectedWritesTheFlatPictureAndFlatAgainTurnsIt() async throws {
        let (model, url) = try await openProjected()
        defer { model.shutdown() }
        model.look.picture.brightness = 0.3
        model.look.pictureOn = true
        let file = try size(of: url)
        let projected = try await clip(model, url)
        let wrote = try size(of: projected)
        XCTAssertEqual(wrote.0, file.0, "projected: the clip is as wide as the file (the stored turn is not applied)")
        XCTAssertEqual(wrote.1, file.1)
        model.projection.choose(kind: .flat)
        await settle(model) { !model.projection.isActive }
        let flat = try await clip(model, url)
        let turned = try size(of: flat)
        XCTAssertEqual(turned.0, file.1, "flat again: the quarter turn swaps the sides of the clip")
        XCTAssertEqual(turned.1, file.0)
    }

    func testExportGifWhileProjectedWritesTheFlatPictureAndFlatAgainTurnsIt() async throws {
        let (model, url) = try await openProjected()
        defer { model.shutdown() }
        model.look.picture.brightness = 0.3
        model.look.pictureOn = true
        func gifSize() async throws -> (Int, Int) {
            let sheet = GifExportPresenter.makeModel(for: model, url: url, rangeStart: 0.2, rangeEnd: 1.0)
            var options = sheet.exportOptions()
            options.width = 320; options.frameRate = 10
            let out = scratch.appendingPathComponent("g-\(UUID().uuidString.prefix(5)).gif")
            let opts = options
            _ = try await Task.detached { try GifExporter(source: url, destination: out, options: opts).run() }.value
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return (image.width, image.height)
        }
        let sheet = GifExportPresenter.makeModel(for: model, url: url, rangeStart: 0.2, rangeEnd: 1.0)
        XCTAssertTrue(sheet.picture.isNeutral, "projected: no turn, flip or crop goes to the GIF")
        XCTAssertNil(sheet.adjustments, "projected: no sliders go to the GIF")
        XCTAssertFalse(sheet.windowLookIsSet, "projected: the sheet does not claim a window look")
        let wide = try await gifSize()
        XCTAssertGreaterThan(wide.0, wide.1, "projected: the GIF has the file's wide shape")
        model.projection.choose(kind: .flat)
        await settle(model) { !model.projection.isActive }
        let upright = try await gifSize()
        XCTAssertGreaterThan(upright.1, upright.0, "flat again: the quarter turn makes the GIF tall")
    }

    func testSaveAndCopyFrameWriteWhatIsShownNotTheStoredTurnOnTopOfIt() async throws {
        let (model, _) = try await openProjected()
        defer { model.shutdown() }
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let shown = try XCTUnwrap(context.makeImage())
        let view = RenderedFrame(image: shown, hdrHEIC: nil, isHDR: false, time: nil)
        model.projection.viewSnapshot = { _ in view }
        let captured = try await model.frameForExport(url: URL(fileURLWithPath: "/unused"), info: nil, engine: nil, seconds: 0, wantsHDRData: false)
        let projected = model.shownFrame(captured)
        XCTAssertEqual(projected.width, 64, "projected: the captured view is written as it is")
        XCTAssertEqual(projected.height, 32)
        model.projection.choose(kind: .flat)
        await settle(model) { !model.projection.isActive }
        let flat = model.shownFrame(view)
        XCTAssertEqual(flat.width, 32, "flat again: the turn is applied like the window shows it")
        XCTAssertEqual(flat.height, 64)
    }
}
