import XCTest
@testable import Reel

/// Audit finding 5: a DVD copied without its VIDEO_TS folder.
@MainActor
final class HuntI1DiscTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func looseCopy() throws -> (parent: URL, disc: URL) {
        let fixture = Self.root.appendingPathComponent("Fixtures/disc/dvd-basic/VIDEO_TS")
        try reelSkipUnless(FileManager.default.fileExists(atPath: fixture.path), "no dvd-basic fixture")
        let parent = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i1-disc-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        ScratchFiles.removeAtExit(parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let disc = parent.appendingPathComponent("Copied Disc", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: disc)
        return (parent, disc)
    }

    func testTheFolderItselfIsTheDisc() throws {
        let (_, disc) = try looseCopy()
        let source = try XCTUnwrap(DiscDetector.detect(disc))
        XCTAssertEqual(source.root.standardizedFileURL.path, disc.path)
        XCTAssertNotNil(try? DVDStructure(path: source.root.path))
        XCTAssertFalse((try DVDStructure(path: source.root.path)).titles().isEmpty)
    }

    func testARealDiscBesideItIsNotPlayedInItsPlace() throws {
        let (parent, disc) = try looseCopy()
        try FileManager.default.createDirectory(at: parent.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: parent.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO").path, contents: Data("other disc".utf8))
        XCTAssertEqual(DiscDetector.detect(disc)?.root.standardizedFileURL.path, disc.path)
        XCTAssertNotEqual(DiscDetector.detect(disc)?.identity, DiscDetector.detect(parent)?.identity)
    }

    func testItOpensInThePlayer() throws {
        let (_, disc) = try looseCopy()
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.open(disc, autoplay: false)
        let end = Date().addingTimeInterval(30)
        while Date() < end, model.status != .ready { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(model.status, .ready)
        model.shutdown()
        RecentDiscs.shared.clear()
    }
}
