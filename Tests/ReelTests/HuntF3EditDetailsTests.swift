import AppKit
import SwiftUI
import XCTest
@testable import Reel

// Lane F3, audit finding 3: Edit Details writes into the owner's files. Whatever happens while it works, the original is either the old file or the
// complete new one, what was typed is not dropped, and no hidden copy is left beside it.

private final class Gate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
}

/// A reading of the file that the test finishes when it likes.
private actor ReadHold {
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { waiting = $0 } } }
    func open() { released = true; waiting?.resume(); waiting = nil }
}

@MainActor
final class HuntF3EditDetailsTests: XCTestCase {
    private func makeCopy(_ name: String = "f3.mkv") throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("f3-source.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let dir = Fixtures.dir.appendingPathComponent("f3-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    private func leftovers(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains(".reel-edit-") }
    }

    private func pngData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func loaded(_ url: URL) async -> EditDetailsModel {
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        await model.load()
        return model
    }

    /// The copy is real; the report says the format drops a tag, so the sheet asks "Save Anyway".
    private func askFirst(_ model: EditDetailsModel) {
        let real = model.prepare
        model.prepare = { url, changes, cover, chapters, token, progress in
            let made = try real(url, changes, cover, chapters, token, progress)
            return MetadataWriter.Prepared(original: made.original, temporary: made.temporary, droppedTags: ["Something"], format: made.format, checks: made.checks,
                                           stamp: made.stamp, copy: made.copy)
        }
    }

    private func waitFor(_ what: String = "condition", seconds: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    private func isAsking(_ model: EditDetailsModel) -> Bool { if case .confirmDrop = model.phase { true } else { false } }

    private func toTheQuestion(_ url: URL, title: String = "one") async -> EditDetailsModel {
        let model = await loaded(url)
        askFirst(model)
        model.edits.title = title
        model.save()
        await waitFor("the question") { self.isAsking(model) }
        return model
    }

    // (a) typing after the question
    func testTextTypedAfterTheQuestionIsNotThrownAway() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await toTheQuestion(url)
        model.edits.title = "two"
        model.confirmDrop()
        XCTAssertEqual(try Data(contentsOf: url), before, "the copy made before the change must not replace the file")
        XCTAssertEqual(model.edits.title, "two")
        XCTAssertEqual(model.phase, .editing)
        XCTAssertEqual(leftovers(url), [], "the outdated copy is thrown away")
        model.save()
        await waitFor("the question again") { self.isAsking(model) }
        model.confirmDrop()
        XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "two")
        XCTAssertEqual(leftovers(url), [])
    }

    // (b) typing before the file is read
    func testTheFieldsAreOffUntilTheFileIsRead() async throws {
        let url = try makeCopy()
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        let hold = ReadHold()
        let real = model.read
        model.read = { url in await hold.wait(); return await real(url) }
        let hosting = NSHostingView(rootView: EditDetailsSheet(model: model, onClose: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { $0.isEditable || $0.isSelectable ? [$0] : [] } ?? view.subviews.flatMap(fields)
        }
        await waitFor("the fields exist") { hosting.layoutSubtreeIfNeeded(); return fields(hosting).count >= 6 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.isLoaded)
        XCTAssertTrue(fields(hosting).allSatisfy { !$0.isEnabled }, "nothing can be typed into a field that is about to be replaced")
        await hold.open()
        await waitFor("read") { model.isLoaded }
        await waitFor("fields on") { hosting.layoutSubtreeIfNeeded(); return fields(hosting).allSatisfy(\.isEnabled) }
    }

    // (c) a new cover during the question
    func testANewCoverDuringTheQuestionLeavesNoHiddenCopy() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await toTheQuestion(url)
        XCTAssertEqual(leftovers(url).count, 1)
        model.setCover(try pngData())
        XCTAssertEqual(model.phase, .editing)
        XCTAssertEqual(leftovers(url), [])
        model.save()
        await waitFor("asked again") { self.isAsking(model) }
        XCTAssertEqual(leftovers(url).count, 1, "a second save keeps only its own copy")
        model.setCover(try pngData())   // the same picture again changes nothing in the edits
        XCTAssertEqual(leftovers(url).count, model.phase == .editing ? 0 : 1)
        model.cancel()
        XCTAssertEqual(leftovers(url), [])
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testAnUnusablePictureDuringTheQuestionLeavesNoHiddenCopy() async throws {
        let url = try makeCopy()
        let model = await toTheQuestion(url)
        model.setCover(Data("not a picture".utf8))
        XCTAssertEqual(leftovers(url), [])
        if case .failed = model.phase {} else { XCTFail("the sheet says the picture cannot be used") }
    }

    func testRemovingTheCoverDuringTheQuestionLeavesNoHiddenCopy() async throws {
        let url = try makeCopy()
        let model = await toTheQuestion(url)
        model.removeCover()
        XCTAssertEqual(model.phase, .editing)
        XCTAssertEqual(leftovers(url), [])
    }

    // (d) Cancel at the last moment
    func testCancelAfterTheLastCheckDoesNotReplaceTheFile() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await loaded(url)
        let real = model.prepare
        let done = DispatchSemaphore(value: 0)
        model.prepare = { url, changes, cover, chapters, token, progress in
            defer { done.signal() }
            return try real(url, changes, cover, chapters, token, progress)
        }
        model.edits.title = "canceled after all"
        model.save()
        await Task.yield()
        // The writer has finished and returned success, and the sheet has not yet heard of it: Cancel is pressed now.
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        model.cancel()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(leftovers(url), [])
    }

    func testCancelSeenByNobodyInTheWriterLeavesNoCopy() async throws { try await cancelSeenByNobody(slow: 0) }

    /// The same with a slow disk.
    func testCancelSeenByNobodyInASlowWriterLeavesNoCopy() async throws { try await cancelSeenByNobody(slow: 0.6) }

    private func cancelSeenByNobody(slow: Double) async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await loaded(url)
        let real = model.prepare
        let done = DispatchSemaphore(value: 0)
        model.prepare = { url, changes, cover, chapters, token, progress in
            defer { done.signal() }
            let made = try real(url, changes, cover, chapters, token, progress)
            Thread.sleep(forTimeInterval: slow)
            token.cancel()   // Cancel between the last check and the end of the writer
            return made
        }
        model.edits.title = "x"
        var saved = false
        model.onSaved = { saved = true }
        model.save()
        // (No copy is there before the writer begins either: without this the wait below was over at once, and a busy Mac had 0.3 s for all of it.)
        var isDone = false
        await waitFor("the writer is done") { isDone = isDone || done.wait(timeout: .now()) == .success; return isDone }
        await waitFor("the copy is dealt with") { self.leftovers(url).isEmpty && (saved || (try? Data(contentsOf: url)) == before) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(leftovers(url), [])
    }

    func testASheetThatIsGoneWhileTheCopyIsMadeLeavesNoCopy() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        var model: EditDetailsModel? = await loaded(url)
        let gate = Gate()
        let real = try XCTUnwrap(model).prepare
        model?.prepare = { url, changes, cover, chapters, token, progress in
            gate.entered.signal(); gate.release.wait()
            return try real(url, changes, cover, chapters, token, progress)
        }
        model?.edits.title = "x"
        model?.save()
        await Task.yield()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 30), .success)
        model = nil
        gate.release.signal()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(leftovers(url), [])
    }

    // closing the window
    func testClosingTheWindowDuringTheQuestionLeavesNoCopy() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let editor = await toTheQuestion(url)
        let player = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        player.detailsEditor = editor
        player.shutdown()
        XCTAssertEqual(leftovers(url), [])
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testTheSheetTellsItsWindowAboutTheEditor() async throws {
        let url = try makeCopy()
        let editor = EditDetailsModel(url: url, container: "matroska,webm")
        let player = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let hosting = NSHostingView(rootView: EditDetailsHost(editor: editor, model: player, details: .constant(nil), close: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        await waitFor("told") { hosting.layoutSubtreeIfNeeded(); return player.detailsEditor === editor }
    }

    // quitting
    func testQuittingDuringTheQuestionLeavesNoCopy() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await toTheQuestion(url)
        XCTAssertEqual(leftovers(url).count, 1)
        QuitCleanup.run()
        XCTAssertEqual(leftovers(url), [])
        XCTAssertEqual(try Data(contentsOf: url), before)
        _ = model
    }

    func testQuittingWhileTheCopyIsBeingWrittenLeavesNoCopy() async throws {
        let url = try makeCopy()
        let before = try Data(contentsOf: url)
        let model = await loaded(url)
        let writing = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        let real = model.prepare
        model.prepare = { url, changes, cover, chapters, token, progress in
            try real(url, changes, cover, chapters, token) { fraction in
                progress(fraction)
                if fraction >= 1 { writing.signal(); goOn.wait() }
            }
        }
        model.edits.title = "x"
        model.save()
        await Task.yield()
        XCTAssertEqual(writing.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(leftovers(url).count, 1)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { goOn.signal() }
        QuitCleanup.run()
        XCTAssertEqual(leftovers(url), [], "gone by the time the app may exit")
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // a second save
    func testOneSaveAtATimeAndOneAfterAnother() async throws {
        let url = try makeCopy()
        let model = await loaded(url)
        model.edits.title = "first"
        var saved = 0
        model.onSaved = { saved += 1 }
        model.save()
        model.save()
        await waitFor("saved") { saved == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "first")
        XCTAssertEqual(leftovers(url), [])
    }

    // audit-OUTPUT 15: a chapter time typed and not confirmed with Return
    func testAChapterTimeTypedWithoutReturnIsSaved() async throws {
        let model = EditDetailsModel(url: URL(fileURLWithPath: "/nonexistent/f3.mkv"), container: nil)
        model.read = { _ in (nil, [ChapterInfo(start: 0, end: 720, title: "A"), ChapterInfo(start: 720, end: 900, title: "B")], 900) }
        await model.load()
        model.edits.chapters = ChapterEdit.from([ChapterInfo(start: 0, end: 720, title: "A"), ChapterInfo(start: 720, end: 900, title: "B")])
        let row = try XCTUnwrap(model.edits.chapters?[1])
        let hosting = NSHostingView(rootView: ChapterEditRow(chapter: row, index: 1, update: { updated in
            if let at = model.edits.chapters?.firstIndex(where: { $0.id == updated.id }) { model.edits.chapters?[at] = updated }
        }, remove: {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
        await waitFor("the row is filled in") { hosting.layoutSubtreeIfNeeded(); return fields(hosting).contains { $0.stringValue == "0:12:00" } }
        let field = try XCTUnwrap(fields(hosting).first { $0.stringValue == "0:12:00" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("0:12:30", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.edits.chapters?[1].start, 750, "typed, no Return: Save must see it")
        XCTAssertNil(model.chapterProblem)
    }

    func testATimeThatCannotBeReadKeepsSaveOff() async throws {
        let model = EditDetailsModel(url: URL(fileURLWithPath: "/nonexistent/f3.mkv"), container: nil)
        model.read = { _ in (nil, [], 900) }
        await model.load()
        model.edits.chapters = [ChapterEdit(start: 0, title: "A")]
        let id = try XCTUnwrap(model.edits.chapters?.first?.id)
        model.chapterTime(id, reads: false)
        XCTAssertNotNil(model.chapterProblem)
        model.chapterTime(id, reads: true)
        XCTAssertNil(model.chapterProblem)
        model.chapterTime(id, reads: false)
        model.removeChapter(id)
        XCTAssertNil(model.chapterProblem)
    }
}
