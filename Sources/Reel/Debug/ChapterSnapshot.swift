import AppKit
import Foundation

extension DebugCommands {
    /// `--snapshot DIR FILE --chapters-only`: the player of a chaptered file at three window sizes, paused inside a chapter
    /// with the timeline preview pinned (there is no real pointer here), with and without the preview.
    static func captureChapters(into dir: URL, file: URL?) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("chapters: needs a file"); return }
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(3.0))
        controller.model.pause()
        let model = controller.model
        print("chapters: \(model.chapters.count) engine=\(model.engineKind?.rawValue ?? "-") duration=\(String(format: "%.1f", model.duration))")
        for (width, height) in [(480.0, 320.0), (960.0, 540.0), (1280.0, 720.0)] {
            controller.window?.setContentSize(NSSize(width: width, height: height))
            let size = "\(Int(width))x\(Int(height))"
            model.seek(to: model.duration * 0.4)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            print("chapters \(size): current=\(model.currentChapterIndex.map(String.init) ?? "-") title=\(model.chapterStatisticsText ?? "-")")
            await capture(controller.window, to: dir.appendingPathComponent("chapters-\(size)-paused.png"))
            model.pinnedHoverFraction = 0.55
            model.hoverTimeline(at: model.duration * 0.55)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.5))
            await capture(controller.window, to: dir.appendingPathComponent("chapters-\(size)-hover.png"))
            model.pinnedHoverFraction = 0.93
            model.hoverTimeline(at: model.duration * 0.93)
            try? await Task.sleep(for: .seconds(1.2))
            await capture(controller.window, to: dir.appendingPathComponent("chapters-\(size)-hover-end.png"))
            model.pinnedHoverFraction = nil
            model.endHoverTimeline()
        }
        model.showsStatistics = true
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        try? await Task.sleep(for: .seconds(1.6))
        await capture(controller.window, to: dir.appendingPathComponent("chapters-960x540-stats.png"))
        controller.window?.close()
    }
}
