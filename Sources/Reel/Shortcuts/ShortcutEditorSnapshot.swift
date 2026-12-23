import AppKit
import Foundation

/// `--snapshot DIR FILE --shortcut-editor-only [--prefix P]`: the Keyboard Shortcuts window in each state of its edit mode, and the control bar with the
/// AirPlay button, from generated fixtures only. The changes made while capturing live in the throwaway in-memory settings of a debug run.
extension DebugCommands {
    static func captureShortcutEditor(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        ShortcutApplier.shared.install()
        AirPlayRoutes.shared.startWatching()
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        if let file { controller.model.open(file, autoplay: false) }
        try? await Task.sleep(for: .seconds(1.5))

        func shot(_ name: String, _ note: String = "") async {
            DebugWatchdog.note("shortcut editor: \(name)")
            try? await Task.sleep(for: .seconds(0.8))
            print("\(name): window \(KeyboardShortcutsWindow.current?.frame.size.debugDescription ?? "none") \(note)")
            await capture(KeyboardShortcutsWindow.current, to: out(name))
        }

        KeyboardShortcutsWindow.show()
        await shot("list-with-edit-button")
        KeyboardShortcutsWindow.close()
        try? await Task.sleep(for: .seconds(0.4))

        let editor = ShortcutEditor()
        /// Each state is captured in a fresh window, filtered to the rows that show it.
        func edit(_ name: String, query: String, _ note: String = "") async {
            KeyboardShortcutsWindow.close()
            try? await Task.sleep(for: .seconds(0.3))
            KeyboardShortcutsWindow.show(initialQuery: query, editing: true, editor: editor)
            await shot(name, note)
        }

        KeyboardShortcutsWindow.show(editing: true, editor: editor)
        await shot("edit-mode", "\(editor.shortcuts.count) commands")

        editor.beginRecording("Audio ▸ Mute")
        await edit("recording", query: "mute", "recording \(editor.recordingID ?? "-")")

        editor.record(ShortcutBinding(key: "q", flags: [.command]))
        await edit("refused-reserved", query: "mute", editor.message)
        editor.cancelRecording()

        editor.beginRecording("Audio ▸ Mute")
        editor.record(ShortcutBinding(key: "d", flags: [.command]))
        await edit("conflict", query: "mute", editor.pending?.message ?? "no conflict")
        editor.resolve(replace: true)
        await edit("after-replace", query: "d", editor.message)

        editor.beginRecording("Playback ▸ Play or Pause")
        editor.record(ShortcutBinding(key: "p", flags: []))
        await edit("changed-rows", query: "play", "custom: \(editor.customCount) · \(editor.message)")

        await edit("edit-search", query: "bookmark")
        KeyboardShortcutsWindow.close()
        try? await Task.sleep(for: .seconds(0.4))

        // The control bar with the AirPlay button (only when the system sees a destination).
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(1.0))
        print("airplay: routes available \(AirPlayRoutes.shared.routesAvailable), button shown \(AirPlayActions.showsButton(for: controller.model))")
        await capture(controller.window, to: out("control-bar-airplay"))
        controller.window?.setContentSize(NSSize(width: 520, height: 400))
        try? await Task.sleep(for: .seconds(0.8))
        await capture(controller.window, to: out("control-bar-airplay-narrow"))
    }
}
