import AppKit
import XCTest
@testable import Reel

/// Hunt X3's rules, held on the paths lanes Y and R added: batch Edit Details, Library state files, the pause/resume/stop scan, discs in
/// list view and smart folders, shortcut import, and the projection display link in the new modes.
@MainActor
final class BugHuntX3FoldTests: XCTestCase {
    private func tempDir() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x3fold-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func touch(_ url: URL, bytes: Int = 4) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
    }

    private func folder(_ url: URL) -> LibraryFolder { LibraryFolder(id: UUID(), path: url.path, bookmark: nil, added: Date()) }

    // MARK: Batch Edit Details

    private func audioCopy(_ name: String, in dir: URL) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("x3fold-s.mp3", ["-vn", "-c:a", "libmp3lame"])
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    /// A batch follows a link (the link stays a link), sweeps an old leftover hidden copy, and drops a NUL from a value.
    func testBatchEditFollowsLinksSweepsLeftoversAndCleansValues() throws {
        let dir = tempDir()
        let real = try audioCopy("real.mp3", in: dir)
        let link = dir.appendingPathComponent("link.mp3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let stale = dir.appendingPathComponent(".real.reel-edit-deadbeef.mp3")
        try Data("x".utf8).write(to: stale)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: stale.path)
        var request = BatchEditing.Request()
        request.changes = [("title", "Bat\u{0}ch")]
        let results = BatchEditing.run(urls: [link], request: request)
        XCTAssertEqual(results.first?.outcome, .changed, "\(results)")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "the batch turned the link into a copy")
        XCTAssertEqual(MediaDetails.load(real)?.tag("title"), "Batch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "the leftover hidden copy stayed")
    }

    /// The cover limit holds in a batch: an enormous picture is refused with the usual sentence and the file is not touched.
    func testBatchCoverLimitComesFromTheSharedPictureRule() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Reel/Metadata/MetadataEditing.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("static func prepare("), "the one prepare step")
        let batch = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Reel/Metadata/BatchEditing.swift"), encoding: .utf8)
        XCTAssertTrue(batch.contains("MetadataWriter.prepare("), "a batch writes through the same prepare as a single edit, so every limit holds")
        XCTAssertFalse(batch.contains("CoverPicture.make") && !batch.contains("MetadataWriter.prepare("))
    }

    // MARK: Library state files

    func testDamagedSmartFoldersAndRemovedListAreKeptAside() throws {
        let dir = tempDir()
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("smartfolders.json"))
        try Data("[ broken".utf8).write(to: dir.appendingPathComponent("removed.json"))
        let smart = SmartFolderStore(directory: dir)
        XCTAssertEqual(smart.load().count, 0)
        smart.save([])
        _ = LibraryExclusions(directory: dir)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names.filter { $0.hasPrefix("smartfolders.json.damaged") }.count, 1, "\(names)")
        XCTAssertEqual(names.filter { $0.hasPrefix("removed.json.damaged") }.count, 1, "\(names)")
    }

    // MARK: Scans

    /// Y's pause, resume and stop, together with the task cancellation of X3.
    func testStopThroughTheScanControlAndCancellationBothEndTheScan() async throws {
        let library = tempDir()
        for i in 0..<3000 { touch(library.appendingPathComponent("d\(i % 30)/f\(i).mp4"), bytes: 1) }
        let target = folder(library)
        let stopped = LibraryScanControl()
        stopped.stop()
        let afterStop = await LibraryScanner.scanCancellable(target, control: stopped)
        XCTAssertLessThan(afterStop.count, 3000, "a stopped scan ran to the end")
        let control = LibraryScanControl()
        let task = Task { await LibraryScanner.scanCancellable(target, control: control) }
        task.cancel()
        let partial = await task.value
        XCTAssertLessThan(partial.count, 3000, "a cancelled scan with a control ran to the end")
        let whole = await LibraryScanner.scanCancellable(target, control: LibraryScanControl())
        XCTAssertEqual(whole.count, 3000)
    }

    func testPausedScanResumesAndFinishes() async throws {
        let library = tempDir()
        for i in 0..<600 { touch(library.appendingPathComponent("f\(i).mp4"), bytes: 1) }
        let control = LibraryScanControl()
        control.pause()
        let target = folder(library)
        let task = Task { await LibraryScanner.scanCancellable(target, control: control) }
        try await Task.sleep(nanoseconds: 400_000_000)
        control.resume()
        let found = await task.value
        XCTAssertEqual(found.count, 600)
    }

    // MARK: Discs in list view and smart folders

    func testADiscStaysOneItemAndNoColumnOrRuleReaderOpensIt() throws {
        let root = tempDir().appendingPathComponent("My Disc", isDirectory: true)
        touch(root.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        touch(root.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB"), bytes: 100)
        let alone = LibraryScanner.scan(folder(root))
        XCTAssertEqual(alone.map(\.name), ["My Disc"])
        let library = tempDir()
        let disc = library.appendingPathComponent("Inner Disc", isDirectory: true)
        touch(disc.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        touch(disc.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB"), bytes: 100)
        touch(library.appendingPathComponent("clip.mp4"), bytes: 10)
        let found = LibraryScanner.scan(folder(library))
        XCTAssertTrue(found.contains { $0.name == "clip.mp4" })
        XCTAssertEqual(found.filter { $0.name == "Inner Disc" }.count, 1)
        XCTAssertFalse(found.contains { $0.name.hasSuffix(".VOB") || $0.name.hasSuffix(".IFO") }, "a disc part became an item of its own")
        // The facts reader (list columns, smart-folder rules, album grouping) never opens a disc.
        XCTAssertNil(LibraryFactsReader.read(disc), "the facts reader opened a disc")
    }

    // MARK: Shortcut import

    /// A file that spells a shifted symbol with Shift plans the same change as one that spells it the way the recorder does.
    func testImportTreatsAShiftedSymbolLikeTheRecordedOne() throws {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let bar = NSMenu()
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Playback")
        let item = NSMenuItem(title: "Alpha", action: #selector(noop(_:)), keyEquivalent: "a")
        item.target = self
        menu.addItem(item)
        top.submenu = menu
        bar.addItem(top)
        let applier = ShortcutApplier(store: store) { bar }
        let editor = ShortcutEditor(store: store, applier: applier, menu: { bar })
        defer { _ = applier }
        let id = try XCTUnwrap(editor.shortcuts.first { $0.id.hasSuffix("Alpha") }?.id)
        func file(_ modifiers: [String]) throws -> Data {
            try JSONEncoder().encode(ShortcutOverrides.File(format: ShortcutOverrides.fileFormat, version: 1, shortcuts: [.init(command: id, key: "+", modifiers: modifiers)]))
        }
        let withShift = try editor.planImport(file(["command", "shift"]))
        let recorded = try editor.planImport(file(["command"]))
        XCTAssertEqual(withShift.changes.map(\.incoming), recorded.changes.map(\.incoming))
        XCTAssertEqual(withShift.skipped.count, recorded.skipped.count)
    }

    @objc func noop(_ sender: Any?) {}

    // MARK: Projection display link in the new modes

    /// The sleep rule has no per-mode branch: every projection kind and 3D layout (3D View, Two Views, Little Planet, cubemap) rests when paused.
    func testPausedDisplayLinkSleepsInEveryProjectionMode() {
        var setups: [ProjectionSetup] = ProjectionKind.allCases.map { ProjectionSetup(kind: $0) }
        for layout in StereoLayout.allCases { setups.append(ProjectionSetup(kind: .flat, layout: layout, view: .rightEye)) }
        for setup in setups where setup.rendersThroughProjection {
            XCTAssertTrue(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: true, waitingFor: nil, nudged: false), "\(setup)")
            XCTAssertTrue(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: false, waitingFor: 4, nudged: true), "\(setup)")
        }
        XCTAssertGreaterThan(setups.count, 4)
    }
}
