import AppKit
import Foundation

extension DebugCommands {
    /// `--snapshot DIR FILE --bookmarks-only [--prefix P]`: the timeline with bookmark markers (paused, hovering one, hovering a chapter beside one, a narrow
    /// window), the Go to Time sheet (empty, with a time typed, with a bad entry) and the Add Bookmark sheet. Bookmarks go to the isolated in-memory
    /// preferences; nothing of the owner's is read.
    static func captureBookmarks(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("bookmarks: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(3.0))
        let d = model.duration
        print("bookmarks: duration=\(String(format: "%.1f", d)) ready=\(model.bookmarksReady) key=\(model.bookmarkKey == nil ? "none" : "set")")
        for (fraction, name) in [(0.12, "Cold open"), (0.31, nil), (0.33, "Two close together"), (0.55, "The long name of a bookmark that keeps going and going on"), (0.88, "Finale")] as [(Double, String?)] {
            model.seek(to: d * fraction)
            model.addBookmark(named: name)
        }
        model.seek(to: d * 0.2)
        model.noteActivity()
        try? await Task.sleep(for: .seconds(1.2))
        print("bookmarks: \(model.bookmarks.count) \(model.bookmarks.map(\.title))")
        await capture(controller.window, to: out("timeline"))
        for (fraction, label) in [(0.55, "hover"), (0.31, "hover-unnamed"), (0.12, "hover-near-start")] {
            model.pinnedHoverFraction = fraction
            model.hoverTimeline(at: d * fraction)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.5))
            await capture(controller.window, to: out(label))
        }
        model.pinnedHoverFraction = nil
        model.endHoverTimeline()
        controller.window?.setContentSize(NSSize(width: 480, height: 320))
        model.noteActivity()
        try? await Task.sleep(for: .seconds(1.0))
        await capture(controller.window, to: out("timeline-narrow"))
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        try? await Task.sleep(for: .seconds(0.6))
        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(1.2))
        await capture(controller.window, to: out("statistics"))
        model.showsStatistics = false
        model.showsBookmarkName = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(controller.window, to: out("name-sheet"))
        model.showsBookmarkName = false
        try? await Task.sleep(for: .seconds(0.6))
        model.showsGoToTime = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(controller.window, to: out("go-to-time-sheet"))
        controller.window?.close()
    }
}
