import AppKit
import ImageIO
import XCTest
@testable import Reel

/// Lane G1: Save Frame and Copy Frame while an HDR picture is projected follow the same rules as for a flat HDR video: the PNG is tone-mapped
/// to SDR, and the "HEIC (10-bit HDR)" choice of the save panel writes a real HEIC.
@MainActor
final class HuntG1ProjectionSaveFrameTests: XCTestCase {
    private var savedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedDefaults = ProjectionMemory.defaults
        ProjectionMemory.defaults = MemoryDefaults()
    }

    override func tearDown() {
        ProjectionMemory.defaults = savedDefaults
        super.tearDown()
    }

    private func wait(_ seconds: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func middle(_ image: CGImage) -> [Double]? {
        var bytes = [UInt8](repeating: 0, count: 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let crop = image.cropping(to: CGRect(x: image.width / 2 - 2, y: image.height / 2 - 2, width: 4, height: 4)) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.prefix(3).map(Double.init)
    }

    private func saved(_ name: String) async throws {
        try skipIfScreenIsLocked()
        let url = try ProjectionDetectionTests.fixture(name)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        await wait(20) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "\(name) did not open")
        model.projection.choose(kind: .equirect360)
        XCTAssertTrue(model.projection.isActive)
        XCTAssertEqual(model.info?.primaryVideo?.hdr.format.isHDR, true, "an HDR fixture")

        let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { host.setProjection(nil); window.close() }
        host.hostedLayer = model.engine?.layer
        host.setProjection(model.projection)
        host.layoutSubtreeIfNeeded()
        let start = ProjectionDiagnostics.shared.snapshot.draws
        await wait(8) { ProjectionDiagnostics.shared.snapshot.draws > start }
        try reelSkipUnless(ProjectionDiagnostics.shared.snapshot.draws > start, "the window never got a drawable")

        let frame = try await model.frameForExport(url: url, info: model.info, engine: model.engineKind, seconds: 0, wantsHDRData: true)
        XCTAssertTrue(frame.isHDR)
        XCTAssertEqual(frame.image.bitsPerComponent, 8, "the PNG choice is labelled tone-mapped to SDR")
        XCTAssertEqual(frame.image.colorSpace?.name as String?, CGColorSpace.sRGB as String)
        let heic = try XCTUnwrap(frame.hdrHEIC, "without it the HEIC choice writes PNG bytes into a .heic file")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(heic as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.heic")
        let picture = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertGreaterThan(picture.bitsPerComponent, 8, "10-bit")
        XCTAssertEqual(picture.width, frame.image.width)
        // The middle of the window looks at the middle of the panorama: the same spot the flat export of the file shows there.
        let flat = try await FrameExporter.render(url: url, info: model.info, engine: model.engineKind, seconds: 0).image
        let a = try XCTUnwrap(middle(frame.image)), b = try XCTUnwrap(middle(flat))
        for channel in 0..<3 { XCTAssertEqual(a[channel], b[channel], accuracy: 16, "projected \(a) flat \(b)") }
    }

    func testSavingAProjectedPQFrame() async throws { try await saved("proj-equirect360-pq.mp4") }
    func testSavingAProjectedHLGFrame() async throws { try await saved("proj-equirect360-hlg.mp4") }
}
