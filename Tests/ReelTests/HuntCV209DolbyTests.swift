import XCTest
@testable import Reel

/// Lane CV209: what the sheet says of the picture under a Dolby Vision film, and what a new file really holds.
/// The profile 5 fixture is the 8.1 stream with a profile 5 record (no real profile 5 film exists here): what is kept is proven, color is not.
final class HuntCV209DolbyTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        folder = Fixtures.dir.appendingPathComponent("cv209d-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    private func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "dv fixture missing")
        return url
    }

    private func plan(_ name: String, _ preset: ConvertPreset, _ container: OutputContainer) throws -> ConvertPlan {
        let source = try fixture(name)
        var r = ConvertRequest(source: source, destination: folder.appendingPathComponent("x.\(container.fileExtension)"), preset: preset)
        r.container = container
        return ConvertPlanner.plan(info: try MediaProbe.probe(source), request: r, sourceBytes: nil)
    }

    func testTheSheetNamesThePictureThatIsReallyUnderneath() throws {
        for (name, stays) in [("dv-p81-rpu.mkv", "the HDR10 picture stays"), ("dv-p84-rpu.mkv", "the HLG picture stays")] {
            for (preset, container) in [(ConvertPreset.keepQuality, OutputContainer.mov), (.appleHEVC, .mp4)] {
                let notes = try plan(name, preset, container).notes.joined(separator: " ")
                XCTAssertTrue(notes.contains(stays), "\(name) \(preset): \(notes)")
            }
        }
    }

    func testProfileFiveIsWarnedOfAndNothingIsCalledKept() throws {
        let mov = try plan("dv-p5-tagged.mkv", .keepQuality, .mov)
        XCTAssertTrue(mov.notes.contains { $0.contains("colors would come out wrong") && $0.contains("MP4 and Matroska (MKV) keep it") }, "\(mov.notes)")
        XCTAssertFalse(mov.notes.contains { $0.contains("picture stays") }, "\(mov.notes)")
        let encoded = try plan("dv-p5-tagged.mkv", .appleHEVC, .mp4)
        XCTAssertNotNil(encoded.blocker)
        XCTAssertFalse(encoded.notes.contains { $0.contains("picture stays") || $0.hasPrefix("HDR is kept") }, "\(encoded.notes)")
    }

    /// What the sentences rest on: a MOV loses the Dolby Vision record, MP4 and Matroska keep it, and the pictures are copied as they are.
    func testOnlyAMOVLosesTheDolbyVisionRecord() throws {
        let source = try fixture("dv-p5-tagged.mkv")
        for (container, profile) in [(OutputContainer.mov, Int?.none), (.mp4, 5), (.matroska, 5)] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("p5.\(container.fileExtension)"), preset: .keepQuality, container: container)
            XCTAssertEqual(try MediaProbe.probe(made.result.url).primaryVideo?.hdr.dolbyVisionProfile, profile, "\(container)")
            XCTAssertEqual(made.failed, [], "\(container)")
        }
    }
}
