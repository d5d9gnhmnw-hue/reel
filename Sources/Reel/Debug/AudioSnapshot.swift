import AppKit
import Foundation
import SwiftUI

/// `--snapshot DIR FILE --audio-only [--prefix NAME]`: the audio interface from a generated fixture and the isolated in-memory preferences of
/// every debug flag: the Equalizer panel (flat and off, a preset, a custom curve), the Audio tab of Settings, and the statistics panel
/// with the equalizer, Normalize Volume and Stereo Mode rows. Nothing of the owner's is read.
extension DebugCommands {
    static func captureAudio(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let audio = Preferences.shared.audio
        audio.reset()

        // The panel, in three states.
        EqualizerWindow.show(settings: audio)
        try? await Task.sleep(for: .seconds(1.0))
        await capture(EqualizerWindow.current, to: out("equalizer-flat"))
        audio.choose(.rock)
        try? await Task.sleep(for: .seconds(0.6))
        await capture(EqualizerWindow.current, to: out("equalizer-rock"))
        var custom = EqualizerCurve(enabled: true, preampDB: -3, gains: [6, 4.5, 2, 0, -2.5, -1, 1.5, 4, 7, 9])
        custom.enabled = true
        audio.equalizer = custom
        try? await Task.sleep(for: .seconds(0.6))
        await capture(EqualizerWindow.current, to: out("equalizer-custom"))
        audio.equalizer = custom.switched(false)
        try? await Task.sleep(for: .seconds(0.6))
        await capture(EqualizerWindow.current, to: out("equalizer-switched-off"))
        EqualizerWindow.close()

        // The Audio tab of Settings.
        let settings = NSHostingController(rootView: SettingsView(pane: .audio))
        let window = NSWindow(contentViewController: settings)
        window.title = "Settings"
        window.styleMask.remove(.resizable)
        window.center()
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1.0))
        let fitting = settings.view.fittingSize
        print("audio settings: window=\(Int(window.frame.width))×\(Int(window.frame.height)) content fits=\(Int(fitting.width))×\(Int(fitting.height))")
        await capture(window, to: out("settings"))
        window.close()

        // The statistics rows while a file plays with the new switches on.
        guard let file else { print("audio: no FILE, the statistics capture is skipped"); return }
        audio.choose(.rock)
        audio.stereoMode = .mono
        audio.normalizeVolume = true
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(file, autoplay: true)
        controller.model.showsStatistics = true
        try? await Task.sleep(for: .seconds(6))
        controller.model.noteActivity()
        await capture(controller.window, to: out("statistics"))
        for row in controller.model.audioStage.statisticsRows() { print("audio row: \(row.label): \(row.value)") }
        print("audio path: \(controller.model.audioStage.report)")
        controller.window?.close()
        audio.reset()
    }
}
