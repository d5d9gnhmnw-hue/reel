import CoreVideo
import XCTest
@testable import Reel

/// Lane G1: a file with a rotation tag (a phone held the other way up), projected. Both engines must hand the projection view an upright picture,
/// as the flat picture is shown.
@MainActor
final class HuntG1ProjectionRotationTests: XCTestCase {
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

    /// Coded picture: white top-left quarter, the rest black. The file says "show it turned by `degrees`".
    private func rotatedFile(_ degrees: Int) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let plain = try Fixtures.make("g1-corner.mp4", ["-map", "0:v", "-vf", "drawbox=0:0:iw:ih:black:fill,drawbox=0:0:iw/2:ih/2:white:fill",
                                                        "-c:v", "libx264", "-pix_fmt", "yuv420p"])
        let out = plain.deletingLastPathComponent().appendingPathComponent("g1-corner-\(degrees).mp4")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "\(degrees)", "-i", plain.path, "-c", "copy", out.path]
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not tag the rotation")
        return out
    }

    /// Which quarters of the buffer are white: top left, top right, bottom left, bottom right.
    private func quarters(_ buffer: CVPixelBuffer) -> [Bool] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        return [(1, 1), (3, 1), (1, 3), (3, 3)].map { base[($0.1 * h / 4) * stride + $0.0 * w / 4] > 128 }
    }

    private func pictureFromEngine(_ url: URL, mode: EngineSelector.Mode, expect: EngineKind) async throws -> (quarters: [Bool], width: Int, height: Int) {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        prefs.engineMode = mode
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.volume = 0
        model.open(url, autoplay: false)
        await wait(20) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == expect, "did not open on the \(expect) engine")
        model.projection.choose(layout: .sideBySide)
        XCTAssertTrue(model.projection.isActive)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        var frame: ProjectionFrame?
        await wait(10) { frame = source.projectionFrame(); return frame != nil }
        let shown = try XCTUnwrap(frame, "no picture arrived")
        return (quarters(shown.buffer), CVPixelBufferGetWidth(shown.buffer), CVPixelBufferGetHeight(shown.buffer))
    }

    private func check(_ degrees: Int) async throws {
        let url = try rotatedFile(degrees)
        let extended = try await pictureFromEngine(url, mode: .extended, expect: .extended)
        let native = try await pictureFromEngine(url, mode: .native, expect: .native)
        XCTAssertEqual(extended.quarters.filter { $0 }.count, 1, "one white quarter \(extended)")
        XCTAssertEqual(native.quarters, extended.quarters, "both engines hand over the picture the same way up")
        XCTAssertEqual(native.width, extended.width)
        XCTAssertEqual(native.height, extended.height)
    }

    func testHalfTurn() async throws { try await check(180) }
    func testQuarterTurn() async throws { try await check(90) }
    func testOtherQuarterTurn() async throws { try await check(270) }
}
