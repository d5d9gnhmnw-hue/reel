import AppKit
import Foundation

extension DebugCommands {
    /// `--snapshot DIR FILE --captions-only [--prefix P]`: the player of a file with closed captions inside the picture data (FILE, for example
    /// Fixtures/cc-h264.ts) with Closed Captions (CC1) chosen: a pop-on caption on the picture, the gap after it, a second caption, the statistics panel
    /// with its Captions row, and a narrow window. The menu entries are printed (the captures show windows, not the menu bar).
    static func captureCaptions(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("captions: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(3.0))
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        controller.window?.center()
        try? await Task.sleep(for: .seconds(1.0))
        print("captions: tracks \(model.subtitleTracks.map { "\($0.title)\($0.disabledReason.map { " [off: \($0)]" } ?? "")" })")
        guard let track = model.subtitleTracks.first(where: { $0.id.hasPrefix("cc:") }) else { print("captions: no caption track"); controller.window?.close(); return }
        model.selectSubtitleTrack(track.id)
        for (time, name) in [(1.4, "pop-on"), (2.9, "gap"), (4.0, "second")] as [(Double, String)] {
            model.seek(to: time)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(2.0))
            print("captions: \(name) at \(time) s paused=\(!model.isPlaying) showing \(model.activeCues.compactMap(\.text))")
            await capture(controller.window, to: out(name))
        }
        model.seek(to: 1.4)
        controller.window?.setContentSize(NSSize(width: 1280, height: 900))
        controller.window?.center()
        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(controller.window, to: out("statistics"))
        model.showsStatistics = false
        controller.window?.setContentSize(NSSize(width: 480, height: 320))
        model.seek(to: 1.4)
        try? await Task.sleep(for: .seconds(1.5))
        await capture(controller.window, to: out("narrow"))
        controller.window?.close()
    }
}
