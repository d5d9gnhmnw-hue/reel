import AppKit
import Foundation

/// `--snapshot DIR FILE --statistics-only [--no-avoidance]`: the statistics panel with a two-line subtitle on screen, at four
/// window sizes, one PNG each named `0.1.22-statistics-WxH.png` (`--no-avoidance` draws the 0.1.21 layout for a before
/// picture). The subtitle is Fixtures/pattern.srt, loaded from the folder next to FILE.
extension DebugCommands {
    static func captureStatistics(into dir: URL, file: URL?) async {
        guard let file else { print("statistics: needs a video FILE"); return }
        if CommandLine.arguments.contains("--no-avoidance") { PlayerLayout.statisticsAvoidanceEnabled = false }
        let prefix = CommandLine.arguments.contains("--no-avoidance") ? "before" : "after"
        let controller = WindowManager.shared.newWindow()
        controller.window?.makeKeyAndOrderFront(nil)
        let model = controller.model
        model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(2.5))
        let srt = file.deletingLastPathComponent().appendingPathComponent("pattern.srt")
        model.loadSubtitleFile(srt)
        model.showsStatistics = true
        model.pause()
        model.seek(to: 3.5)
        try? await Task.sleep(for: .seconds(1.5))
        for (width, height) in [(960, 600), (800, 450), (640, 360), (480, 270)] {
            controller.window?.contentAspectRatio = .zero
            controller.window?.setContentSize(NSSize(width: width, height: height))
            controller.window?.center()
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            print("statistics \(prefix) \(width)x\(height): cues=\(model.activeCues.compactMap(\.text)) bar=\(model.controlsVisible || !model.isPlaying)")
            await capture(controller.window, to: dir.appendingPathComponent("0.1.22-statistics-\(prefix)-\(width)x\(height).png"))
        }
        controller.window?.close()
    }
}
