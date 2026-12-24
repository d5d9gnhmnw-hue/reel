import Foundation
import XCTest
@testable import Reel

/// Security pass, at the merge: the Library makes pictures of files nobody opened, so a file with a gigantic picture must not cost gigabytes there.
final class HuntSECMergeTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sec-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func film(_ name: String, size: String) throws -> LibraryFile {
        let url = folder.appendingPathComponent(name)
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let make = Process()
        make.executableURL = URL(fileURLWithPath: ffmpeg)
        make.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "color=red:size=\(size):rate=1", "-frames:v", "1", "-pix_fmt", "yuvj420p", "-c:v", "mjpeg", url.path]
        try make.run()
        make.waitUntilExit()
        XCTAssertEqual(make.terminationStatus, 0)
        let bytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).int64Value
        return LibraryFile(path: url.path, folderID: UUID(), relativeDirectory: "", name: name, size: bytes, modified: Date(), added: Date())
    }

    func testAGiganticPictureGetsNoPosterAndAnOrdinaryOneDoes() async throws {
        let posters = LibraryPosters(directory: folder.appendingPathComponent("posters"))
        let ordinary = await posters.poster(for: try film("ordinary.mkv", size: "1920x1080"))
        XCTAssertNotNil(ordinary.image)
        let huge = await posters.poster(for: try film("huge.mkv", size: "8400x8400"))
        XCTAssertNil(huge.image, "more than twice 8K")
    }
}
