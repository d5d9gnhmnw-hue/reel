import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Reel

/// Lane L15: batch Edit Details and posters beside a drive that does not answer.
@MainActor
final class HuntL15LibraryTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-l15-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func tempDir(_ name: String) -> URL {
        let url = folder.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeModel() -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: tempDir("support")), history: LibraryHistory(directory: tempDir("hist")), durations: LibraryDurations(directory: tempDir("dur")),
                     posters: LibraryPosters(directory: tempDir("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: tempDir("facts")), smartFolders: SmartFolderStore(directory: tempDir("smart")), exclusions: LibraryExclusions(directory: tempDir("excl")))
    }

    // MARK: Batch Edit Details

    private final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain = 0
        func note() { if Thread.isMainThread { lock.withLock { onMain += 1 } } }
        var count: Int { lock.withLock { onMain } }
    }

    func testStartingABatchDoesNotAskTheDriveOnTheMainThread() throws {
        let files = try (0..<3).map { i -> String in
            let url = folder.appendingPathComponent("film\(i).mp4")
            try Data("not a film".utf8).write(to: url)
            return url.path
        }
        let model = makeModel()
        let looks = Looks()
        DriveQuestions.beforeLook = { _ in looks.note() }
        defer { DriveQuestions.beforeLook = nil }
        let sheet = model.batchEditModel(for: files)
        let held = sheet.heldNow?(sheet.urls)
        XCTAssertEqual(held?.count, 0)
        XCTAssertEqual(looks.count, 0, "the drive was asked on the main thread")
    }

    /// Asking whether a path is a folder is a question to the drive as well.
    func testTheAddressesOfABatchAreBuiltWithoutLooking() throws {
        let sheet = makeModel().batchEditModel(for: [tempDir("Film").path])
        XCTAssertEqual(sheet.urls.first?.hasDirectoryPath, false)
    }

    func testADiscFolderInABatchIsNamedAndTheRestIsEdited() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("l15-batch.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"], seconds: 2)
        let film = tempDir("video").appendingPathComponent("film.mp4")
        try FileManager.default.copyItem(at: source, to: film)
        let disc = tempDir("Disc")
        let ts = disc.appendingPathComponent("VIDEO_TS", isDirectory: true)
        try FileManager.default.createDirectory(at: ts, withIntermediateDirectories: true)
        try Data("DVDVIDEO-VMG".utf8).write(to: ts.appendingPathComponent("VIDEO_TS.IFO"))
        XCTAssertNotNil(DiscDetector.detect(disc))
        var request = BatchEditing.Request()
        request.changes = [("title", "Batch title")]
        let asked = request
        let urls = [URL(fileURLWithPath: disc.path, isDirectory: false), film]
        let results = await Task.detached { BatchEditing.run(urls: urls, request: asked) }.value
        XCTAssertEqual(results.first?.outcome, .refused("Details cannot be edited in a disc or a disc folder"))
        XCTAssertEqual(results.last?.outcome, .changed)
        XCTAssertEqual(BatchEditing.summary(results), "1 file changed, 1 not changed.")
    }

    // MARK: Posters

    private func fake(_ path: String) -> LibraryFile {
        LibraryFile(path: path, folderID: UUID(), relativeDirectory: "", name: (path as NSString).lastPathComponent, size: 1000, modified: Date(timeIntervalSince1970: 1), added: Date(timeIntervalSince1970: 1))
    }

    /// Every file whose path holds `mark` answers only after `seconds`, and then as one that is only in the cloud.
    private func hang(_ mark: String, seconds: Double) -> () -> Void {
        let original = CloudFile.flags
        CloudFile.flags = { path in
            guard path.contains(mark) else { return original(path) }
            Thread.sleep(forTimeInterval: seconds)
            return UInt32(SF_DATALESS)
        }
        return { CloudFile.flags = original }
    }

    private func savePicture(_ posters: LibraryPosters, for file: LibraryFile) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        try FileManager.default.createDirectory(at: posters.directory, withIntermediateDirectories: true)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(posters.fileURL(for: file) as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testASavedPictureDoesNotWaitForASilentShare() async throws {
        let posters = LibraryPosters(directory: tempDir("posters"))
        let saved = fake(folder.appendingPathComponent("saved.mp4").path)
        try savePicture(posters, for: saved)
        let restore = hang("l15-silent", seconds: 3)
        defer { restore() }
        let hanging = (0..<2).map { i in let file = fake("/l15-silent/film\(i).mp4"); return Task.detached { await posters.poster(for: file) } }
        try await Task.sleep(for: .milliseconds(200))
        let started = Date()
        let answer = await posters.poster(for: saved)
        XCTAssertNotNil(answer.image)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        for task in hanging { _ = await task.value }
    }

    /// Films on one outside drive: one that is slow to answer does not hold up the drive's other pictures.
    func testOneSlowFilmDoesNotHoldTheOtherPicturesOfItsDrive() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("l15-batch.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"], seconds: 2)
        let videos = tempDir("l15-drive")
        let films = try (0..<4).map { i -> LibraryFile in
            let film = videos.appendingPathComponent("film\(i).mp4")
            try FileManager.default.copyItem(at: source, to: film)
            let values = try film.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let modified = values.contentModificationDate ?? Date()
            return LibraryFile(path: film.path, folderID: UUID(), relativeDirectory: "", name: film.lastPathComponent, size: Int64(values.fileSize ?? 0), modified: modified, added: modified)
        }
        let posters = LibraryPosters(directory: tempDir("posters"))
        DriveQuestions.folderAsDrive = "l15-drive"
        let restore = hang("l15-drive/hung", seconds: 6)
        defer { restore(); DriveQuestions.folderAsDrive = nil }
        let slow = fake("/l15-drive/hung.mp4")
        let hanging = Task.detached { await posters.poster(for: slow) }
        try await Task.sleep(for: .milliseconds(200))
        let started = Date()
        for film in films {
            let answer = await posters.poster(for: film)
            XCTAssertNotNil(answer.image)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        _ = await hanging.value
    }

    func testANewPictureOfAnotherDriveDoesNotWaitForASilentShare() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("l15-batch.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"], seconds: 2)
        let film = tempDir("video").appendingPathComponent("local.mp4")
        try FileManager.default.copyItem(at: source, to: film)
        let values = try film.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let modified = values.contentModificationDate ?? Date()
        let local = LibraryFile(path: film.path, folderID: UUID(), relativeDirectory: "", name: film.lastPathComponent, size: Int64(values.fileSize ?? 0), modified: modified, added: modified)
        let posters = LibraryPosters(directory: tempDir("posters"))
        DriveQuestions.folderAsDrive = "l15-share"
        let restore = hang("l15-share", seconds: 8)
        defer { restore(); DriveQuestions.folderAsDrive = nil }
        let hanging = (0..<2).map { i in let file = fake("/l15-share/film\(i).mp4"); return Task.detached { await posters.poster(for: file) } }
        try await Task.sleep(for: .milliseconds(200))
        let started = Date()
        let answer = await posters.poster(for: local)
        XCTAssertNotNil(answer.image)
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        for task in hanging { _ = await task.value }
    }
}
