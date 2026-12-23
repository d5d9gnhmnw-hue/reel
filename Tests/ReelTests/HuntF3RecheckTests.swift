import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

// Lane F3, what the check of the lane found.

@MainActor
private final class Shown: ObservableObject { @Published var sheet = true }

private struct Removable<Content: View>: View {
    @ObservedObject var on: Shown
    let content: () -> Content
    var body: some View { if on.sheet { content() } else { Color.clear.frame(width: 480, height: 640) } }
}

@MainActor
final class HuntF3RecheckSheetTests: XCTestCase {
    private func makeCopy() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let source = try Fixtures.make("f3r-source.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let dir = Fixtures.dir.appendingPathComponent("f3r-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("f3r.mkv")
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    private func waitFor(_ what: String, seconds: Double = 20, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    private func fields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { $0.isEditable || $0.isSelectable ? [$0] : [] } ?? view.subviews.flatMap(fields)
    }

    private func host(_ view: some View) -> (NSWindow, NSView) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        return (window, hosting)
    }

    private func withChapters(_ url: URL) -> EditDetailsModel {
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        model.read = { _ in (nil, [ChapterInfo(start: 0, end: 1, title: "The Start"), ChapterInfo(start: 1, end: 2, title: "The Heist")], 2) }
        return model
    }

    private func type(_ text: String, into field: NSTextField, of window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    func testTheCursorIsInTitleOnceTheFileIsRead() async throws {
        let url = try makeCopy()
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        let real = model.read
        model.read = { url in
            try? await Task.sleep(for: .milliseconds(500))
            return await real(url)
        }
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: EditDetailsSheet(model: model, onClose: {})))
        sheet.isReleasedWhenClosed = false
        parent.beginSheet(sheet, completionHandler: nil)
        defer { parent.endSheet(sheet); parent.close() }
        await waitFor("read") { model.isLoaded }
        let content = try XCTUnwrap(sheet.contentView)
        func inTitle() -> Bool {
            content.layoutSubtreeIfNeeded()
            let top = fields(content).max { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }
            guard let editor = sheet.firstResponder as? NSTextView, let top else { return false }
            return editor.delegate === top
        }
        await waitFor("the cursor is in Title", seconds: 5) { inTitle() }
    }

    func testRevertIsOnForATimeThatCannotBeRead() async throws {
        let url = try makeCopy()
        let model = withChapters(url)
        let (window, hosting) = host(EditDetailsSheet(model: model, onClose: {}))
        defer { window.close() }
        await waitFor("rows") { hosting.layoutSubtreeIfNeeded(); return fields(hosting).contains { $0.stringValue == "0:00:01" } }
        let field = try XCTUnwrap(fields(hosting).first { $0.stringValue == "0:00:01" })
        try type("abc", into: field, of: window)
        await waitFor("refused") { model.chapterProblem != nil }
        XCTAssertTrue(model.canRevertChapters, "Revert is the way out")
        window.makeFirstResponder(nil)
        model.revertChapters()
        await waitFor("the time is back") { field.stringValue == "0:00:01" }
        XCTAssertNil(model.chapterProblem)
        XCTAssertFalse(model.canRevertChapters)
    }

    func testRevertPutsTheChapterTitleBackInItsField() async throws {
        let url = try makeCopy()
        let model = withChapters(url)
        let (window, hosting) = host(EditDetailsSheet(model: model, onClose: {}))
        defer { window.close() }
        await waitFor("rows") { hosting.layoutSubtreeIfNeeded(); return fields(hosting).contains { $0.stringValue == "The Heist" } }
        let field = try XCTUnwrap(fields(hosting).first { $0.stringValue == "The Heist" })
        try type("Typed title", into: field, of: window)
        await waitFor("taken over") { model.edits.chapters?.last?.title == "Typed title" }
        window.makeFirstResponder(nil)
        model.revertChapters()
        await waitFor("the field shows what Save would write") { field.stringValue == "The Heist" }
        XCTAssertEqual(model.edits.chapters?.last?.title, "The Heist")
    }

    /// Media Info closed while the sheet asks "Save Anyway": nobody pressed Cancel, and the model is still held.
    func testASheetThatGoesAwayDuringTheQuestionLeavesNoCopy() async throws {
        let url = try makeCopy()
        let model = EditDetailsModel(url: url, container: "matroska,webm")
        let player = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let on = Shown()
        let (window, hosting) = host(Removable(on: on) { EditDetailsHost(editor: model, model: player, details: .constant(nil), close: {}) })
        defer { window.close() }
        await waitFor("read") { hosting.layoutSubtreeIfNeeded(); return model.isLoaded }
        let real = model.prepare
        model.prepare = { url, changes, cover, chapters, token, progress in
            let made = try real(url, changes, cover, chapters, token, progress)
            return MetadataWriter.Prepared(original: made.original, temporary: made.temporary, droppedTags: ["Something"], format: made.format, checks: made.checks, stamp: made.stamp, copy: made.copy)
        }
        model.edits.title = "one"
        model.save()
        await waitFor("the question") { if case .confirmDrop = model.phase { true } else { false } }
        func leftovers() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains(".reel-edit-") }
        }
        XCTAssertEqual(leftovers().count, 1)
        on.sheet = false
        await waitFor("the copy is gone", seconds: 5) { hosting.layoutSubtreeIfNeeded(); return leftovers().isEmpty }
    }
}

/// Stands in for AVKit's controller on a player layer: AVKit cannot keep a window up for a player with nothing in it.
@MainActor
private final class PlayerBoundController: PictureInPictureControlling {
    /// Held, so that it can still be asked after its engine is gone.
    var player: AVPlayer?
    var started = false, starts = 0, invalidations = 0
    var isPictureInPicturePossible = true
    var alwaysUp = false
    var onStart: () -> Void = {}
    var isPictureInPictureActive: Bool {
        started && (alwaysUp || player?.currentItem != nil)
    }
    func startPictureInPicture() { starts += 1; started = true; onStart() }
    func stopPictureInPicture() { started = false }
    func invalidatePlaybackState() { invalidations += 1 }
}

@MainActor
final class HuntF3RecheckPictureInPictureTests: XCTestCase {
    private var made: [PlayerBoundController] = []

    private func rig() async throws -> (PlayerModel, PlayerWindowController, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        let one = try Fixtures.make("f3r-one.mp4", args, seconds: 20), two = try Fixtures.make("f3r-two.mp4", args, seconds: 30)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let window = PlayerWindowController(model: model)
        window.pictureInPicture.isSupported = { true }
        window.pictureInPicture.makeController = { [unowned self] engine in
            let controller = PlayerBoundController()
            controller.player = (engine as? NativeEngine)?.playerLayer.player
            made.append(controller)
            return controller
        }
        model.open(one, autoplay: false)
        await waitFor("ready") { model.status == .ready }
        XCTAssertEqual(model.engineKind, .native)
        return (model, window, two)
    }

    private func finish(_ model: PlayerModel, _ window: PlayerWindowController) { model.shutdown(); window.window?.close() }

    private func waitFor(_ what: String, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    func testAnMP4PlaylistKeepsTheSmallWindow() async throws {
        let (model, window, two) = try await rig()
        defer { finish(model, window) }
        window.pictureInPicture.toggle()
        XCTAssertEqual(made.first?.starts, 1)
        model.open(two, autoplay: false)
        await waitFor("a window on the new file") { made.count == 2 && made[1].starts == 1 }
    }

    /// AVKit crashes the app when it starts on a sample buffer layer that has no picture yet.
    func testTheSmallWindowWaitsForTheNextFilesPicture() async throws {
        let (model, window, _) = try await rig()
        defer { finish(model, window) }
        let args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        let mkv = [try Fixtures.make("f3r-one.mkv", args, seconds: 20), try Fixtures.make("f3r-two.mkv", args, seconds: 30)]
        window.window?.orderFrontRegardless()
        var places: [CGRect] = []
        window.pictureInPicture.makeController = { [unowned self] engine in
            (engine as? HybridEngine)?.markDisplayLayerTainted()   // as the real one does, so every file gets a new layer
            let controller = PlayerBoundController()
            controller.alwaysUp = true
            controller.onStart = {
                guard let layer = (engine as? HybridEngine)?.displayLayer else { return }
                places.append(layer.value(forKey: "videoRect") as? CGRect ?? .zero)
            }
            made.append(controller)
            return controller
        }
        window.pictureInPicture.toggle()
        for n in 1...4 {
            model.open(mkv[n % 2], autoplay: n % 2 == 0)
            await waitFor("a window on file \(n)") { made.count == n + 1 && made[n].starts == 1 }
        }
        XCTAssertEqual(places.count, 4)
        XCTAssertFalse(places.contains { $0.width <= 0 || $0.height <= 0 }, "started without a picture: \(places)")
    }

    /// AVKit calls the window active only a moment after it was asked for. Next pressed in that moment must not lose it.
    func testNextRightAfterTheSmallWindowWasAskedForKeepsIt() async throws {
        let (model, window, two) = try await rig()
        defer { finish(model, window) }
        window.pictureInPicture.makeController = { [unowned self] _ in
            let controller = PlayerBoundController()   // holds no player, so it never calls itself active
            made.append(controller)
            return controller
        }
        window.pictureInPicture.toggle()
        XCTAssertEqual(made.first?.starts, 1)
        XCTAssertFalse(window.pictureInPicture.isActive)
        model.open(two, autoplay: false)
        await waitFor("a window on the new file") { made.count == 2 && made[1].starts == 1 }
    }

    func testASeekReachesTheSmallWindow() async throws {
        let (model, window, _) = try await rig()
        defer { finish(model, window) }
        window.pictureInPicture.toggle()
        let controller = try XCTUnwrap(made.first)
        try await Task.sleep(for: .milliseconds(500))
        let seen = controller.invalidations
        model.seek(to: 5)
        XCTAssertGreaterThan(controller.invalidations, seen, "at once, not at the next change of state")
    }
}
