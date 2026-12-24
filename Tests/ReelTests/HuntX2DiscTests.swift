import Foundation
import XCTest
@testable import Reel

/// Lane X2 bug hunt over discs: each test here failed before its fix.
final class HuntX2DiscTests: XCTestCase {
    private var scratch: URL!
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x2-disc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { DiscGuard.helperExecutable = nil; try? FileManager.default.removeItem(at: scratch) }

    /// A DVD folder whose VIDEO_TS.IFO is cut short crashes libdvdread; the folder must be looked at by the helper process like an image is,
    /// so the app refuses it instead of dying.
    func testADamagedDVDFolderIsRefusedNotOpenedInProcess() throws {
        let helper = root.appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "the app executable is not built")
        let src = root.appendingPathComponent("Fixtures/disc/dvd-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: src.path), "disc fixture is missing")
        let copy = scratch.appendingPathComponent("disc")
        try FileManager.default.copyItem(at: src, to: copy)
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] {   // the copy too: a disc with a whole copy is read from it
            let ifo = copy.appendingPathComponent("VIDEO_TS/\(name)")
            let data = try Data(contentsOf: ifo)
            try data.prefix(data.count / 3).write(to: ifo)
        }
        DiscGuard.helperExecutable = helper
        let source = try XCTUnwrap(DiscDetector.detect(copy))
        XCTAssertEqual(source.origin, .folder)
        XCTAssertThrowsError(try DiscGuard.resolve(source), "a damaged folder reached the C libraries inside the app")
    }

    /// An undamaged folder still passes through the helper.
    func testAGoodDVDFolderStillResolvesThroughTheHelper() throws {
        let helper = root.appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "the app executable is not built")
        let src = root.appendingPathComponent("Fixtures/disc/dvd-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: src.path), "disc fixture is missing")
        DiscGuard.helperExecutable = helper
        let resolved = try DiscGuard.resolve(try XCTUnwrap(DiscDetector.detect(src)))
        XCTAssertEqual(resolved.kind, .dvd)
    }
}
