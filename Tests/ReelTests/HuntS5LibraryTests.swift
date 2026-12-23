import XCTest
@testable import Reel

/// Lane S5: Library and Edit Details findings.
@MainActor
final class HuntS5LibraryTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-s5-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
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

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<750 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func libraryFile(_ url: URL) throws -> LibraryFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let modified = values.contentModificationDate ?? Date()
        return LibraryFile(path: url.path, folderID: UUID(), relativeDirectory: "", name: url.lastPathComponent, size: Int64(values.fileSize ?? 0), modified: modified, added: modified)
    }

    private func video(_ name: String, _ args: [String] = [], seconds: Double = 3) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("s5-" + name, ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"] + args, seconds: seconds)
        let url = tempDir("video").appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    /// A hash of every packet of every stream, copied out without decoding: the same before and after means the media was not touched.
    private func media(_ url: URL) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-i", url.path, "-map", "0:v", "-map", "0:a", "-c", "copy", "-f", "streamhash", "-hash", "sha256", "-"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    // library-edit-1
    func testEditDetailsKeepsBookmarksAndSavedSubtitles() async throws {
        for name in ["keep.mp4", "keep.mkv"] {
            let url = try video(name)
            let before = try media(url)
            let code = try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: url))
            let bookmarks = Preferences.shared.bookmarkStore, subtitles = GeneratedSubtitleStore.shared
            bookmarks.save([Bookmark(time: 1, name: "here")], key: BookmarkStore.key(forFileCode: code))
            try subtitles.save([GeneratedCue(start: 0, end: 1, text: "made")], language: "en-US", key: code)
            let translated = TranslatedSubtitleKeys.key(fileKey: code, sourceFingerprint: "abc", target: "de")
            try subtitles.saveText("WEBVTT translated", key: translated)

            let model = EditDetailsModel(url: url, container: name.hasSuffix("mp4") ? "mov,mp4,m4a,3gp,3g2,mj2" : "matroska,webm")
            await model.load()
            model.edits.title = "A new title, long enough to move things \(name)"
            var saved = false
            model.onSaved = {
                saved = true
                // Already in place when the player opens the file again.
                let now = GeneratedSubtitleStore.contentKey(for: url)!
                XCTAssertNotEqual(now, code)
                XCTAssertEqual(bookmarks.load(key: BookmarkStore.key(forFileCode: now)).map(\.name), ["here"])
                XCTAssertEqual(subtitles.load(key: now)?.cues.first?.text, "made")
                XCTAssertEqual(subtitles.loadText(key: TranslatedSubtitleKeys.key(fileKey: now, sourceFingerprint: "abc", target: "de")), "WEBVTT translated")
            }
            model.save()
            await wait { saved }
            XCTAssertTrue(saved, "\(model.phase)")
            XCTAssertEqual(try media(url), before, "the media data is as it was")
        }
    }

    func testABatchEditKeepsBookmarks() async throws {
        let url = try video("batch.mp4")
        let before = try media(url)
        let code = try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: url))
        let bookmarks = Preferences.shared.bookmarkStore
        bookmarks.save([Bookmark(time: 2, name: "batch")], key: BookmarkStore.key(forFileCode: code))
        var request = BatchEditing.Request()
        request.changes = [("title", "Batch title")]
        let asked = request
        let results = await Task.detached { BatchEditing.run(urls: [url], request: asked) }.value
        XCTAssertEqual(results.first?.outcome, .changed)
        let now = try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: url))
        await wait { !bookmarks.load(key: BookmarkStore.key(forFileCode: now)).isEmpty }
        XCTAssertEqual(bookmarks.load(key: BookmarkStore.key(forFileCode: now)).map(\.name), ["batch"])
        XCTAssertEqual(try media(url), before)
    }

    // library-edit-8
    func testADescriptionIsNotShownAsACommentThatCannotBeCleared() async throws {
        for (name, container) in [("desc.mkv", "matroska,webm"), ("desc.mp4", "mov,mp4,m4a,3gp,3g2,mj2")] {
            let url = try video(name, ["-metadata", "description=About this film"])
            XCTAssertEqual(MediaDetails.load(url)?.tag("description"), "About this film")
            let model = EditDetailsModel(url: url, container: container)
            await model.load()
            XCTAssertEqual(model.edits.comment, "", name)
            let before = try media(url)
            var saved = false
            model.onSaved = { saved = true }
            model.edits.title = "Titled"
            model.save()
            await wait { saved }
            XCTAssertTrue(saved, "\(model.phase)")
            XCTAssertEqual(try media(url), before, "the media data is as it was")
            XCTAssertEqual(MediaDetails.load(url)?.tag("description"), "About this film", name)
        }
    }

    // library-edit-2
    func testFilesThatAreOnlyInTheCloudAreNotRead() async throws {
        let away = try video("away.mp4")
        let original = CloudFile.flags
        defer { CloudFile.flags = original }
        CloudFile.flags = { $0 == away.path ? UInt32(SF_DATALESS) : original($0) }
        let posters = LibraryPosters(directory: tempDir("posters"))
        let file = try libraryFile(away)
        let made = await posters.poster(for: file)
        XCTAssertNil(made.image, "a picture would download the file")
        XCTAssertNil(made.duration)

        let model = makeModel()
        model.viewMode = .list
        model.open()
        model.addFolder(away.deletingLastPathComponent())
        await wait { !model.isScanning }
        model.sort = .duration
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(model.factsStore.snapshot(for: [file])[away.path], "no facts were read")
        await model.deriveNow()
        XCTAssertNil(model.item(withID: away.path)?.duration)
        // Downloaded since: it is read like any other.
        CloudFile.flags = original
        model.sort = .name
        model.sort = .duration
        model.fillFactsIfNeeded()
        await wait { !model.factsStore.snapshot(for: [file]).isEmpty }
        XCTAssertFalse(model.factsStore.snapshot(for: [file]).isEmpty)
        model.close()
    }

    // check: the footer's count ends although cloud files are not read
    func testTheFooterStopsSayingReadingDetailsWithCloudFiles() async throws {
        let original = CloudFile.flags
        defer { CloudFile.flags = original }
        let videos = tempDir("videos")
        for i in 0..<4 { try Data("not a film".utf8).write(to: videos.appendingPathComponent("v\(i).mkv")) }
        CloudFile.flags = { $0.hasSuffix("v3.mkv") ? original($0) : UInt32(SF_DATALESS) }
        let model = makeModel()
        model.viewMode = .list
        model.open()
        model.addFolder(videos)
        await wait { !model.isScanning && model.factsWanted > 0 && model.factsKnown >= model.factsWanted }
        XCTAssertGreaterThanOrEqual(model.factsKnown, model.factsWanted, "Reading details \(model.factsKnown) of \(model.factsWanted) stays")
        model.close()
    }

    // library-edit-3
    func testADiskThatGoesAwayDoesNotLeaveFilesMarkedAsHavingNoFacts() async throws {
        let videos = tempDir("videos")
        for name in ["junk.mkv", "unplugged.mkv"] { try Data("not a film".utf8).write(to: videos.appendingPathComponent(name)) }
        let junk = try libraryFile(videos.appendingPathComponent("junk.mkv")), gone = try libraryFile(videos.appendingPathComponent("unplugged.mkv"))
        let model = makeModel()
        // The file goes away after the list was made and before it is read.
        model.probe.isLocal = { url in
            if url.lastPathComponent == "unplugged.mkv" { try? FileManager.default.removeItem(at: url) }
            return true
        }
        model.viewMode = .list
        model.open()
        model.addFolder(videos)
        await wait { model.factsStore.snapshot(for: [junk])[junk.path] != nil }
        try await Task.sleep(for: .seconds(1))
        XCTAssertNotNil(model.factsStore.facts(for: junk), "a file that is there and is not a film is not tried again")
        XCTAssertNil(model.factsStore.facts(for: gone), "a file that could not be reached is tried again")
        model.close()
    }

    // library-edit-4, freeze-main-7
    func testTheVolumeOfEachFileIsNotAskedOnTheMainThread() async throws {
        final class Asked: @unchecked Sendable { let lock = NSLock(); var onMain = 0, off = 0 }
        let asked = Asked()
        for i in 0..<3 { try Data([1]).write(to: folder.appendingPathComponent("v\(i).mkv")) }
        let model = makeModel()
        model.probe.isLocal = { _ in
            asked.lock.withLock { if Thread.isMainThread { asked.onMain += 1 } else { asked.off += 1 } }
            return true
        }
        model.viewMode = .list
        model.open()
        model.addFolder(folder)
        await wait { !model.isScanning }
        model.sort = .duration
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(asked.lock.withLock { asked.off }, 0)
        XCTAssertEqual(asked.lock.withLock { asked.onMain }, 0)
        model.close()
    }

    // library-edit-5
    func testWatchedIsWrittenAtOnceWhenQuitting() throws {
        let directory = tempDir("history")
        let history = LibraryHistory(directory: directory)
        history.noteFinished(URL(fileURLWithPath: "/nonexistent/s5/end.mkv"))
        history.saveNow()
        XCTAssertTrue(LibraryHistory(directory: directory).isFinished("/nonexistent/s5/end.mkv"))
    }

    // library-edit-6
    func testABatchAsksAboutPlayerWindowsOnTheMainThread() async throws {
        final class Asked: @unchecked Sendable { var threads: [Bool] = [] }
        let asked = Asked()
        let model = BatchEditModel(urls: [folder.appendingPathComponent("none.mp4")])
        model.held = { _ in asked.threads.append(Thread.isMainThread); return "Held." }
        model.fields[0].enabled = true
        model.fields[0].value = "x"
        model.run()
        await wait { !model.isRunning }
        XCTAssertEqual(asked.threads, [true])
        XCTAssertEqual(model.results.first?.outcome, .refused("Held."))
    }

    // library-edit-7
    func testAPictureIsAskedForAgainWhenTheDiskIsBack() async throws {
        let url = try video("back.mp4")
        let file = try libraryFile(url)
        let posters = LibraryPosters(directory: tempDir("posters"))
        let parked = folder.appendingPathComponent("parked.mp4")
        try FileManager.default.moveItem(at: url, to: parked)
        let away = await posters.poster(for: file)
        XCTAssertNil(away.image)
        try FileManager.default.moveItem(at: parked, to: url)
        let back = await posters.poster(for: file)
        XCTAssertNotNil(back.image)
        XCTAssertNotEqual(LibraryCell.pictureID(file, missing: true), LibraryCell.pictureID(file, missing: false))
    }
}
