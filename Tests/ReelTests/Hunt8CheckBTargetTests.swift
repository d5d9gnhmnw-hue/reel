import CFFmpeg
import XCTest
@testable import Reel

/// HUNT8 B2, B3, B4 and B6: the place a conversion or a GIF is saved to moves, goes away or refuses. Copies and small GIFs only.
@MainActor
final class Hunt8CheckBTargetTests: XCTestCase {
    private var scratch: URL!
    private var keptDefaults: UserDefaults!

    override func setUpWithError() throws {
        scratch = try X5.scratch("h8cb-dst")
        keptDefaults = PartialFiles.defaults
        PartialFiles.defaults = MemoryDefaults()
    }
    override func tearDownWithError() throws {
        PartialFiles.defaults = keptDefaults
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Helpers

    private func film() throws -> URL {
        let url = scratch.appendingPathComponent("film.mkv")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=30", "-f", "lavfi", "-i", "sine=d=30", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "3M", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }
    private func folder(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func all(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func hidden(_ folder: URL) -> [String] { all(folder).filter { $0.contains("reel-partial") } }
    private func files(_ folder: URL) -> [String] { all(folder).filter { !$0.hasPrefix(".") } }
    private func opens(_ url: URL) -> Double { (try? MediaProbe.probe(url).duration) ?? -1 }

    private enum Ended: CustomStringConvertible {
        case saved(URL), failed(Error)
        var url: URL? { if case .saved(let u) = self { u } else { nil } }
        var isCancelled: Bool { if case .failed(let e) = self { (e as? ConvertError) == .cancelled } else { false } }
        var description: String { switch self { case .saved(let u): "saved as \(u.path)"; case .failed(let e): "failed: \(e.localizedDescription)" } }
    }

    private func converter(to destination: URL, replaceable: Replaceable? = nil) throws -> MediaConverter {
        var request = ConvertRequest(source: try film(), destination: destination, preset: .keepQuality)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == destination.pathExtension }) { request.container = c }
        request.replaceable = replaceable
        let info = try MediaProbe.forConverting(request.source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return MediaConverter(request: request, info: info, plan: plan)
    }
    /// A copy; `body` runs once in its middle.
    private func convert(to destination: URL, replaceable: Replaceable? = nil, midway body: (@Sendable (MediaConverter) -> Void)? = nil) throws -> Ended {
        let c = try converter(to: destination, replaceable: replaceable)
        c.stageHook = { [unowned c] in if $0 == .midway { body?(c) } }
        do { return .saved(try c.run().url) } catch { return .failed(error) }
    }
    /// A small GIF; `body` runs once when it is about half done.
    private func gif(to destination: URL, start: Double = 2, seconds: Double = 4, midway body: (() -> Void)? = nil) throws -> Ended {
        var options = GifExporter.Options(); options.width = 160; options.frameRate = 10; options.start = start; options.end = start + seconds
        let g = GifExporter(source: try film(), destination: destination, options: options)
        nonisolated(unsafe) var done = false
        nonisolated(unsafe) let run = body
        g.onProgress = { f in if !done, f > 0.6 { done = true; run?() } }
        let ended: Ended
        do { ended = .saved(try g.run().url) } catch { ended = .failed(error) }
        if body != nil { XCTAssertTrue(done, "the middle was never reached") }
        return ended
    }

    // MARK: B2: the folder gets another name

    private func assertSavedInRenamed(_ ended: Ended, _ renamed: URL, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ended.url.map { ConvertNaming.sameFile($0, renamed.appendingPathComponent(name)) }, true, "\(name): \(ended); the renamed folder has \(all(renamed))", file: file, line: line)
        XCTAssertEqual(files(renamed), [name], file: file, line: line)
        XCTAssertEqual(hidden(renamed), [], "a hidden file as large as the film stays for good", file: file, line: line)
        XCTAssertEqual(PartialFiles.paths, [], file: file, line: line)
    }

    func testTheFolderGetsANewName() throws {
        for ext in ["mkv", "mp4"] {
            let old = try folder("New Folder \(ext)"), renamed = scratch.appendingPathComponent("Trip \(ext)", isDirectory: true)
            let ended = try convert(to: old.appendingPathComponent("film.\(ext)")) { _ in try? FileManager.default.moveItem(at: old, to: renamed) }
            assertSavedInRenamed(ended, renamed, "film.\(ext)")
            XCTAssertEqual(opens(renamed.appendingPathComponent("film.\(ext)")), 30, accuracy: 0.5)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "the old folder was made again")
        }
    }

    func testTheFolderOfAGIFGetsANewName() throws {
        let old = try folder("New Folder"), renamed = scratch.appendingPathComponent("Trip", isDirectory: true)
        let ended = try gif(to: old.appendingPathComponent("film.gif")) { try? FileManager.default.moveItem(at: old, to: renamed) }
        assertSavedInRenamed(ended, renamed, "film.gif")
    }

    /// Canceled after the folder got a new name: nothing hidden stays either.
    func testCancelAfterTheFolderGotANewName() throws {
        let old = try folder("New Folder"), renamed = scratch.appendingPathComponent("Trip", isDirectory: true)
        let ended = try convert(to: old.appendingPathComponent("film.mkv")) { c in try? FileManager.default.moveItem(at: old, to: renamed); c.cancel() }
        XCTAssertTrue(ended.isCancelled, "\(ended)")
        XCTAssertEqual(all(renamed), [], "a hidden file as large as the film stays for good")
        XCTAssertEqual(PartialFiles.paths, [])
    }

    /// The folder is put into the Trash meanwhile: that is no place to save to, and nothing hidden stays in it.
    func testTheFolderIsThrownAway() throws {
        let old = try folder("New Folder"), trash = try folder(".Trash"), thrown = trash.appendingPathComponent("New Folder", isDirectory: true)
        let ended = try convert(to: old.appendingPathComponent("film.mkv")) { _ in try? FileManager.default.moveItem(at: old, to: thrown) }
        XCTAssertNil(ended.url, "called done, and it lies in the Trash: \(ended)")
        XCTAssertEqual(all(thrown), [], "left in the Trash")
        XCTAssertEqual(PartialFiles.paths, [])
    }

    // MARK: B3: the drive is pulled

    /// A drive that goes and comes back like a real one: its folder goes with it (hdiutil would leave the mount folder standing).
    private final class Drive: @unchecked Sendable {
        let volume: X5SmallVolume
        private let image: URL
        var mount: URL { volume.mount }
        init(_ label: String, in scratch: URL) throws {
            let made = X5SmallVolume(megabytes: 100, in: scratch, label: label)
            try reelSkipUnless(made != nil, "hdiutil could not make or attach an image here")
            volume = made!
            image = scratch.appendingPathComponent("\(label).dmg")
        }
        func pull() {
            sync()
            for _ in 0..<5 where X5SmallVolume.run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) != 0 { Thread.sleep(forTimeInterval: 0.3) }
            rmdir(mount.path)
        }
        func plugIn() -> Bool {
            try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            return X5SmallVolume.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-quiet"]) == 0
        }
    }

    /// The next conversion to the same place takes away what the pulled drive kept.
    func testAPulledDriveIsCleanedByTheNextConversion() throws {
        let drive = try Drive("H8CBNext", in: scratch)
        addTeardownBlock { drive.volume.detach() }
        let first = try convert(to: drive.mount.appendingPathComponent("film.mkv")) { _ in drive.pull() }
        XCTAssertNil(first.url, "\(first)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: drive.mount.path), "the test's drive did not go")
        XCTAssertTrue(drive.plugIn())
        XCTAssertEqual(hidden(drive.mount).count, 1, "the experiment left nothing behind, so it says nothing")
        let second = try convert(to: drive.mount.appendingPathComponent("film.mkv"))
        XCTAssertNotNil(second.url, "\(second)")
        XCTAssertEqual(files(drive.mount), ["film.mkv"])
        XCTAssertEqual(hidden(drive.mount), [], "a hidden file as large as the film stays on the drive for good")
        XCTAssertEqual(PartialFiles.paths, [])
        drive.pull()
    }

    /// Without another conversion the next start of Reel does it.
    func testAPulledDriveIsCleanedAtTheNextStart() throws {
        let drive = try Drive("H8CBStart", in: scratch)
        addTeardownBlock { drive.volume.detach() }
        for isGIF in [false, true] {
            let ended = isGIF ? try gif(to: drive.mount.appendingPathComponent("film.gif")) { drive.pull() } : try convert(to: drive.mount.appendingPathComponent("film.mkv")) { _ in drive.pull() }
            XCTAssertNil(ended.url, "\(ended)")
            XCTAssertEqual(PartialFiles.paths.count, 1, "\(isGIF ? "GIF" : "conversion"): forgotten, so no start will ever look for it")
            asIfFromAnEarlierRun()
            PartialFiles.sweep()
            XCTAssertEqual(PartialFiles.paths.count, 1, "the drive is still away, and its entry was dropped")
            XCTAssertTrue(drive.plugIn())
            PartialFiles.sweep()
            XCTAssertEqual(hidden(drive.mount), [], "\(isGIF ? "GIF" : "conversion"): a hidden file stays on the drive for good")
            XCTAssertEqual(PartialFiles.paths, [])
            for name in hidden(drive.mount) { try? FileManager.default.removeItem(at: drive.mount.appendingPathComponent(name)) }
            for path in PartialFiles.paths { PartialFiles.remove(URL(fileURLWithPath: path)) }
        }
        drive.pull()
    }

    func testCancelAfterThePull() throws {
        let drive = try Drive("H8CBCancel", in: scratch)
        addTeardownBlock { drive.volume.detach() }
        let ended = try convert(to: drive.mount.appendingPathComponent("film.mkv")) { c in drive.pull(); c.cancel() }
        XCTAssertTrue(ended.isCancelled, "\(ended)")
        XCTAssertEqual(PartialFiles.paths.count, 1, "forgotten, so no start will ever look for it")
        asIfFromAnEarlierRun()
        XCTAssertTrue(drive.plugIn())
        PartialFiles.sweep()
        XCTAssertEqual(hidden(drive.mount), [], "a hidden file stays on the drive for good")
        drive.pull()
    }

    /// Every entry of the list gets the number of a process that is gone, whatever else the entries carry.
    private func asIfFromAnEarlierRun() {
        let defaults = PartialFiles.defaults
        guard let list = defaults.array(forKey: "export.partialFiles") as? [[String: String]] else { return }
        defaults.set(list.map { entry in var e = entry; if Int32(e["process"] ?? "") == getpid() { e["process"] = "999999" }; return e }, forKey: "export.partialFiles")
    }

    /// Two windows convert into one folder: the second must not take the hidden file of the first for something left over.
    func testTheFileOfAnotherConversionIsLeftAlone_control() throws {
        let place = try folder("both")
        let others = place.appendingPathComponent(".other.mkv.reel-partial-0123ABCD")
        try Data("being written".utf8).write(to: others)
        PartialFiles.add(others)
        let ended = try convert(to: place.appendingPathComponent("film.mkv"))
        XCTAssertNotNil(ended.url, "\(ended)")
        XCTAssertEqual(hidden(place), [others.lastPathComponent], "the file another conversion was writing is gone")
        XCTAssertEqual(PartialFiles.paths, [others.path])
    }

    /// An ordinary failure leaves nothing: neither the file nor its entry.
    func testAnOrdinaryCancelLeavesNothing_control() throws {
        let place = try folder("cancel")
        let ended = try convert(to: place.appendingPathComponent("film.mkv")) { $0.cancel() }
        XCTAssertTrue(ended.isCancelled, "\(ended)")
        XCTAssertEqual(all(place), [])
        XCTAssertEqual(PartialFiles.paths, [])
    }

    // MARK: B4: the file that is to be replaced refuses

    func testALockedFileCostsNoWork() throws {
        for ext in ["mkv", "gif"] {
            let place = try folder("locked-\(ext)"), target = place.appendingPathComponent("target.\(ext)")
            try Data("old".utf8).write(to: target)
            XCTAssertEqual(chflags(target.path, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(target.path, 0) }
            let ended = ext == "gif" ? try gif(to: target) : try convert(to: target, replaceable: .now(target))
            XCTAssertEqual(ended.url?.lastPathComponent, "target 2.\(ext)", "all the work for nothing: \(ended)")
            XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8), "the locked file was changed")
            XCTAssertEqual(files(place), ["target 2.\(ext)", "target.\(ext)"])
            XCTAssertEqual(hidden(place), [])
            XCTAssertEqual(PartialFiles.paths, [])
        }
    }

    /// A folder that takes nothing (read-only) still ends as a failure with a reason.
    func testAFolderThatTakesNothingFails_control() throws {
        let place = try folder("shut"), target = place.appendingPathComponent("target.mkv")
        try Data("old".utf8).write(to: target)
        XCTAssertEqual(chmod(place.path, 0o555), 0)
        defer { _ = chmod(place.path, 0o755) }
        let ended = try convert(to: target, replaceable: .now(target))
        XCTAssertNil(ended.url, "\(ended)")
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        XCTAssertEqual(all(place), ["target.mkv"])
    }

    // MARK: B6: a file that came meanwhile

    func testAGIFReplacesNothingThatCameMeanwhile() throws {
        let place = try folder("late"), target = place.appendingPathComponent("late.gif")
        let ended = try gif(to: target) { try? Data("mine".utf8).write(to: target) }
        XCTAssertEqual(try? Data(contentsOf: target), Data("mine".utf8), "a file nobody agreed to replace is gone")
        XCTAssertEqual(ended.url?.lastPathComponent, "late 2.gif", "\(ended)")
        XCTAssertEqual(files(place), ["late 2.gif", "late.gif"])
    }

    /// Two windows, the same film, two ranges, the name both save panels offer: neither panel had a reason to ask.
    func testTwoGIFsUnderOneName() throws {
        let place = try folder("two"), target = place.appendingPathComponent("film.gif")
        var second: Ended?
        let first = try gif(to: target, start: 2, seconds: 5) { [self] in second = try? gif(to: target, start: 15, seconds: 2) }
        XCTAssertNotNil(first.url); XCTAssertNotNil(second?.url)
        XCTAssertEqual(files(place), ["film 2.gif", "film.gif"], "one of the two is gone")
    }

    /// The save panel asked and the person said Replace.
    func testAGIFReplacesTheFileThatWasAgreedTo_control() throws {
        let place = try folder("agreed"), target = place.appendingPathComponent("agreed.gif")
        try Data("old".utf8).write(to: target)
        let ended = try gif(to: target)
        XCTAssertEqual(ended.url?.lastPathComponent, "agreed.gif", "\(ended)")
        XCTAssertEqual(files(place), ["agreed.gif"])
        XCTAssertEqual(try Data(contentsOf: target).prefix(3), Data("GIF".utf8))
    }

    /// The name is a link to nowhere (known in BACKLOG): the GIF is not lost, and nothing is written where the link points.
    func testAGIFWhoseNameIsALinkToNowhere() throws {
        let place = try folder("link"), target = place.appendingPathComponent("film.gif")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: place.appendingPathComponent("nowhere.gif"))
        let ended = try gif(to: target)
        XCTAssertEqual(ended.url?.lastPathComponent, "film 2.gif", "\(ended)")
        XCTAssertEqual(files(place), ["film 2.gif", "film.gif"])
    }
}
