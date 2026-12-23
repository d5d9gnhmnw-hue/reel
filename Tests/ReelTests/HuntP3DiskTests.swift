import CFFmpeg
import XCTest
@testable import Reel

/// Full and foreign disks, the hidden copies left behind, and saying why a save failed.
final class HuntP3DiskTests: XCTestCase {
    private var scratch: URL!
    private var saved: UserDefaults!

    override func setUpWithError() throws {
        scratch = try X5.scratch("p3disk")
        saved = PartialFiles.defaults
        PartialFiles.defaults = MemoryDefaults()
    }

    override func tearDown() {
        PartialFiles.defaults = saved
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// A pure copy of `source` onto a disk whose largest file is `limit` (nil: no limit), or of its part from `from` to `to`.
    private func copy(_ source: URL, limit: Int64?, from: Double? = nil, to: Double? = nil) throws -> (bytes: Int64?, started: Bool, sentence: String?) {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("copy-\(UUID().uuidString.prefix(6)).mkv"), preset: .keepQuality)
        request.container = .matroska
        request.from = from
        request.to = to
        let info = try MediaProbe.forConverting(source)
        let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: try size(source)))
        converter.largestFileOverride = limit
        nonisolated(unsafe) var started = false
        converter.stageHook = { _ in started = true }
        do { return (try converter.run().bytes, started, nil) } catch { return (nil, started, error.localizedDescription) }
    }

    private func size(_ url: URL) throws -> Int64 { Int64(try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)) }

    /// The disk holds clearly less than each of these films. Most of them state a rate for the sound only, so what the tracks state is far below the limit.
    func testACopyTooLargeForTheDiskIsRefusedBeforeItStarts() throws {
        for name in ["dolby-ac3-51.mkv", "dolby-eac3-51.mkv", "dolby-ac3-20.ts", "pattern-hevc10-ac3-vorbis.mkv", "pattern-mpeg2-mp2.ts", "pattern-h264-aac.mkv", "pattern-h264-aac.mp4", "hdr10-pq.mkv"] {
            let source = X5.fixture(name)
            let result = try copy(source, limit: try size(source) * 6 / 10)
            XCTAssertNil(result.bytes, "\(name) was written")
            XCTAssertTrue(result.sentence?.contains("up to 4 GB") == true, "\(name): \(result.sentence ?? "nil")")
            XCTAssertFalse(result.started, name)
        }
    }

    /// A transport stream that states no rates shrinks in Matroska: a copy that just fits is made.
    func testACopyThatFitsIsNotRefused() throws {
        let film = scratch.appendingPathComponent("film.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=4", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "12",
                       "-pix_fmt", "yuv420p", "-y", film.path])
        for source in [film, X5.fixture("dolby-ac3-20.ts"), X5.fixture("pattern-mpeg2-mp2.ts")] {
            let written = try XCTUnwrap(try copy(source, limit: nil).bytes)
            XCTAssertLessThan(written, try size(source))
            let result = try copy(source, limit: written)
            XCTAssertNotNil(result.bytes, "\(source.lastPathComponent): \(result.sentence ?? "nil")")
        }
    }

    /// A quiet stretch of a video needs far less than the average says; a part that is much too large all the same is refused.
    func testAPartOfAVideoIsRefusedOnlyWhenItIsFarTooLarge() throws {
        let film = scratch.appendingPathComponent("film.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=c=gray:s=320x180:r=25:d=12,noise=alls=100:allf=t:enable='lt(t,6)'", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                       "-pix_fmt", "yuv420p", "-y", film.path])
        let whole = try size(film)
        let quiet = try copy(film, limit: whole * 3 / 10, from: 7, to: 12)
        XCTAssertNotNil(quiet.bytes, quiet.sentence ?? "nil")
        XCTAssertLessThan(quiet.bytes ?? 0, whole / 10)
        let loud = try copy(film, limit: whole * 2 / 10, from: 0, to: 6)
        XCTAssertNil(loud.bytes)
        XCTAssertFalse(loud.started)
    }

    /// The image of a disc holds more than the title that is copied: its size says nothing about the copy's.
    func testATitleOfADiscImageThatFitsIsNotRefused() throws {
        let helper = DiscGuard.helperExecutable
        DiscGuard.helperExecutable = nil
        defer { DiscGuard.helperExecutable = helper }
        for name in ["disc/dvd-basic.iso", "disc/bluray-basic.iso"] {
            let source = X5.fixture(name)
            let written = try XCTUnwrap(try copy(source, limit: nil).bytes, name)
            print("P3-DISC \(name): image \(try size(source)), title \(written)")
            let result = try copy(source, limit: written)
            XCTAssertNotNil(result.bytes, "\(name): \(result.sentence ?? "nil")")
        }
    }

    func testTheSystemsFileTooLargeIsSaidAsTheDisksLimit() {
        XCTAssertTrue(MediaConverter.plainMessage(-EFBIG).contains("up to 4 GB"), MediaConverter.plainMessage(-EFBIG))
    }

    func testARecordingGoesOnInANewPartBeforeTheDisksLimit() throws {
        let source = X5.fixture("pattern-mpeg2-mp2.ts")
        let size = try XCTUnwrap(source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let recorder = LiveRecorder(source: source, folder: scratch, baseName: "long")
        recorder.largestFileOverride = Int64(size) / 2
        recorder.start()
        let summary = try XCTUnwrap(recorder.waitUntilFinished(timeout: 30)).get()
        XCTAssertGreaterThan(summary.parts.count, 1)
        for part in summary.parts {
            let bytes = try XCTUnwrap(part.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            XCTAssertLessThan(bytes, size / 2, part.lastPathComponent)
        }
        XCTAssertEqual(summary.parts.dropFirst().first?.deletingPathExtension().lastPathComponent, "long part 02")
    }

    func testAHiddenCopyOfEditDetailsLeftByAProcessThatIsGoneIsRemovedAtTheNextStart() throws {
        let gone = scratch.appendingPathComponent(".Film.reel-edit-0A1B2C3D.mkv"), mine = scratch.appendingPathComponent(".Other.reel-edit-99999999.mp4")
        let unlisted = scratch.appendingPathComponent(".Else.reel-edit-11111111.mkv")
        for url in [gone, mine, unlisted] { try Data("x".utf8).write(to: url) }
        PartialFiles.add(gone, process: 999_999)
        PartialFiles.add(mine)
        PartialFiles.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unlisted.path))
    }

    func testEditDetailsListsItsCopyWhileThereIsOne() throws {
        let film = scratch.appendingPathComponent("film.mkv")
        try FileManager.default.copyItem(at: X5.fixture("pattern-h264-aac.mkv"), to: film)
        nonisolated(unsafe) var during: [String] = []
        let prepared = try MetadataWriter.prepare(url: film, changes: [("title", "P3")], cover: .keep, afterWriting: { _ in during = PartialFiles.paths })
        XCTAssertEqual(during.map { ($0 as NSString).lastPathComponent }, [prepared.temporary.lastPathComponent])
        XCTAssertTrue(during.allSatisfy { PartialFiles.isPartialName(($0 as NSString).lastPathComponent) })
        MetadataWriter.discard(prepared)
        XCTAssertEqual(PartialFiles.paths, [])
    }

    func testASnapshotGoesToADiskThatCannotRenameExclusivelyAndNeverOverAFile() throws {
        let target = scratch.appendingPathComponent("shot.png")
        let unsupported: (String, String) -> Int32 = { _, _ in errno = ENOTSUP; return -1 }
        try SnapshotDestination.write(Data("one".utf8), to: target, renameExclusive: unsupported)
        XCTAssertEqual(try Data(contentsOf: target), Data("one".utf8))
        XCTAssertThrowsError(try SnapshotDestination.write(Data("two".utf8), to: target, renameExclusive: unsupported))
        XCTAssertEqual(try Data(contentsOf: target), Data("one".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), ["shot.png"])
    }

    @MainActor
    func testSavingAPlaylistOverOneOfItsFilesSaysWhy() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        let inList = scratch.appendingPathComponent("list.m3u8")
        var list = Playlist()
        list.items = [inList]
        model.playlist = list
        model.savePlaylistChosen(inList)
        XCTAssertEqual(model.hud?.text, "Could not save: list.m3u8 is in the playlist. Choose another name.")
    }

    func testTheSentencesAreTrue() {
        XCTAssertEqual(MenuReasons.noMiniVideoMusic, "A song has the Mini Player below")
        XCTAssertTrue(LaunchHelp.text.contains("16:9, 4:3, 1.85:1, 2.39:1 or 1:1"))
    }
}
