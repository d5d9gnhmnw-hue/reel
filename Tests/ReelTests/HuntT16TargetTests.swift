import XCTest
@testable import Reel

/// T16: the branches of the cures for a conversion's target that Hunt8CheckBTargetTests does not walk through.
final class HuntT16TargetTests: XCTestCase {
    private var scratch: URL!
    private var keptDefaults: UserDefaults!

    override func setUpWithError() throws {
        scratch = try X5.scratch("t16-dst")
        keptDefaults = PartialFiles.defaults
        PartialFiles.defaults = MemoryDefaults()
    }
    override func tearDownWithError() throws {
        PartialFiles.defaults = keptDefaults
        try? FileManager.default.removeItem(at: scratch)
    }

    private func folder(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func all(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// The GIF's file is opened only in the second pass: a new folder name during the first one must not lose it.
    func testAFolderRenamedDuringTheFirstPassOfAGIF() throws {
        let film = scratch.appendingPathComponent("film.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=4", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", film.path])
        let old = try folder("New Folder"), renamed = scratch.appendingPathComponent("Trip", isDirectory: true)
        var options = GifExporter.Options(); options.width = 160; options.frameRate = 10; options.start = 0; options.end = 3
        let exporter = GifExporter(source: film, destination: old.appendingPathComponent("film.gif"), options: options)
        nonisolated(unsafe) var done = false
        exporter.onProgress = { fraction in if !done, fraction < 0.5 { done = true; try? FileManager.default.moveItem(at: old, to: renamed) } }
        let result = try exporter.run()
        XCTAssertTrue(done)
        XCTAssertTrue(ConvertNaming.sameFile(result.url, renamed.appendingPathComponent("film.gif")), result.url.path)
        XCTAssertEqual(all(renamed), ["film.gif"])
        XCTAssertEqual(PartialFiles.paths, [])
    }

    /// The folder went into the Trash and another took its name: the reason is said, and nothing goes into either.
    func testAThrownFolderWhoseNameIsTakenAgain() throws {
        let old = try folder("New Folder"), thrown = try folder(".Trash").appendingPathComponent("New Folder", isDirectory: true)
        let temporary = old.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
        try Data("new".utf8).write(to: temporary)
        let target = TargetFolder(old)
        try FileManager.default.moveItem(at: old, to: thrown)
        _ = try folder("New Folder")
        XCTAssertThrowsError(try target.moveIntoPlace(temporary, as: old.appendingPathComponent("film.mkv"), replaceable: .nothing)) {
            XCTAssertTrue($0.localizedDescription.contains("is gone"), $0.localizedDescription)
        }
        XCTAssertEqual(all(old), [])
        XCTAssertTrue(ConvertNaming.sameFile(target.file(temporary), thrown.appendingPathComponent(temporary.lastPathComponent)))
    }

    /// A file that is still there when its writer is done stays listed, and the next start takes it, also while this process runs.
    func testAFileThatWouldNotGoStaysListed() throws {
        let place = try folder("kept"), temporary = place.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
        try Data("half".utf8).write(to: temporary)
        PartialFiles.add(temporary)
        PartialFiles.remove(temporary)
        XCTAssertEqual(PartialFiles.paths, [temporary.path])
        PartialFiles.sweepLeft(in: try folder("another"))
        XCTAssertEqual(all(place), [temporary.lastPathComponent], "only the folder a new file goes into is looked at")
        PartialFiles.sweep()
        XCTAssertEqual(all(place), [])
        XCTAssertEqual(PartialFiles.paths, [])
    }

    /// The drive's mount folder, or another folder of the same name, is there, but it is not the one the file was written in.
    func testAnotherFolderUnderTheNameKeepsTheEntry() throws {
        let old = try folder("a")
        let temporary = old.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
        try Data("half".utf8).write(to: temporary)
        PartialFiles.add(temporary)
        try FileManager.default.moveItem(at: old, to: scratch.appendingPathComponent("b"))
        _ = try folder("a")
        PartialFiles.remove(temporary)
        XCTAssertEqual(PartialFiles.paths, [temporary.path])
    }

    /// "Replace" was agreed and the folder renamed: the yes goes with it.
    func testAnAgreedReplaceFollowsTheFolder() throws {
        let old = try folder("New Folder"), renamed = scratch.appendingPathComponent("Trip", isDirectory: true)
        let film = old.appendingPathComponent("film.mkv"), temporary = old.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
        try Data("old".utf8).write(to: film)
        try Data("new".utf8).write(to: temporary)
        let agreed = Replaceable.now(film), target = TargetFolder(old)
        try FileManager.default.moveItem(at: old, to: renamed)
        let saved = try target.moveIntoPlace(temporary, as: film, replaceable: agreed)
        XCTAssertEqual(saved.lastPathComponent, "film.mkv")
        XCTAssertEqual(all(renamed), ["film.mkv"])
        XCTAssertEqual(try Data(contentsOf: saved), Data("new".utf8))
    }

    /// The old file's access list forbids deleting: the new one is saved beside it and nothing hidden stays.
    func testAnOldFileThatMayNotBeDeletedCostsNoWork() throws {
        let place = try folder("acl")
        let film = place.appendingPathComponent("film.mkv"), temporary = place.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
        try Data("old".utf8).write(to: film)
        try Data("new".utf8).write(to: temporary)
        XCTAssertEqual(X5SmallVolume.run("/bin/chmod", ["+a", "everyone deny delete", film.path]), 0)
        defer { X5SmallVolume.run("/bin/chmod", ["-R", "-N", place.path]) }
        let saved = try TargetFolder(place).moveIntoPlace(temporary, as: film, replaceable: .now(film))
        XCTAssertEqual(saved.lastPathComponent, "film 2.mkv")
        XCTAssertEqual(all(place), ["film 2.mkv", "film.mkv"])
        XCTAssertEqual(try Data(contentsOf: film), Data("old".utf8))
    }

    /// The row names the file when it did not get the name asked for.
    @MainActor
    func testTheRowNamesAFileSavedUnderAnotherName() async throws {
        let queue = ConversionQueue()
        queue.runner = { job, _ in   // stands for a conversion whose old file was locked
            let other = job.request.destination.deletingLastPathComponent().appendingPathComponent("Movie 2.mp4")
            try FileManager.default.copyItem(at: X5.fixture("bands-sdr.mp4"), to: other)
            return ConvertResult(url: other, wallSeconds: 1, mediaSeconds: 1, bytes: 1_000, videoFrames: 30)
        }
        let job = queue.enqueue(ConvertRequest(source: X5.fixture("cc-h264.ts"), destination: scratch.appendingPathComponent("Movie.mp4"), preset: .appleH264))
        let end = Date().addingTimeInterval(30)
        while !job.state.isFinal, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(job.state, .finished)
        let text = ConversionRow(job: job, queue: queue).statusText
        XCTAssertTrue(text.hasPrefix("Saved as Movie 2.mp4 · "), text)
    }

    /// exFAT and FAT32, the usual file systems of USB drives (and HFS+): replacing, a renamed folder, a locked-down name.
    func testReplacingOnOtherFileSystems() throws {
        for (number, system) in ["ExFAT", "MS-DOS FAT32", "HFS+"].enumerated() {
            let image = scratch.appendingPathComponent("fs\(number).dmg"), mount = try folder("vol\(number)")
            guard X5SmallVolume.run("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", system, "-volname", "T16FS", "-quiet", image.path]) == 0,
                  X5SmallVolume.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-quiet"]) == 0 else {
                try reelSkipUnless(false, "hdiutil could not make or attach a \(system) image here")
                return
            }
            defer { X5SmallVolume.run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) }
            let old = mount.appendingPathComponent("New Folder", isDirectory: true), renamed = mount.appendingPathComponent("Trip", isDirectory: true)
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            let film = old.appendingPathComponent("film.mkv"), temporary = old.appendingPathComponent(".film.mkv.reel-partial-0123ABCD")
            func write() throws -> Replaceable {
                try Data("old".utf8).write(to: film)
                try Data("new".utf8).write(to: temporary)
                PartialFiles.add(temporary)
                return Replaceable.now(film)
            }
            var agreed = try write()
            var target = TargetFolder(old)
            var saved = try target.moveIntoPlace(temporary, as: film, replaceable: agreed)
            PartialFiles.remove(temporary, now: target.file(temporary))
            XCTAssertEqual(try Data(contentsOf: saved), Data("new".utf8), system)
            XCTAssertEqual(saved.lastPathComponent, "film.mkv", system)
            XCTAssertEqual(PartialFiles.paths, [], system)
            // Renamed during the work. Should this file system not let the folder be followed, the job fails and the old file stays.
            agreed = try write()
            target = TargetFolder(old)
            try FileManager.default.moveItem(at: old, to: renamed)
            do {
                saved = try target.moveIntoPlace(temporary, as: film, replaceable: agreed)
                XCTAssertEqual(try Data(contentsOf: saved), Data("new".utf8), system)
            } catch {
                XCTFail("\(system): a renamed folder is not followed: \(error.localizedDescription)")
                XCTAssertEqual(try Data(contentsOf: renamed.appendingPathComponent("film.mkv")), Data("old".utf8), system)
            }
            PartialFiles.remove(temporary, now: target.file(temporary))
            PartialFiles.defaults.set([[String: String]](), forKey: "export.partialFiles")
        }
    }
}
