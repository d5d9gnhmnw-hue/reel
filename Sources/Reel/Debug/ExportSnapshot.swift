import AppKit
import Foundation

/// `--snapshot DIR FILE --export-only [--prefix NAME]`: the Convert sheet (with the file's real tracks), Export Clip and Extract Audio, the
/// Conversions window (a running, a waiting, a failed and a finished job, made up), the Export tab of Settings and the red recording mark.
/// Nothing is converted: the jobs are stubs. Generated fixtures only.
extension DebugCommands {
    static func captureExport(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("export capture: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 760))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(2.5))
        let window = controller.window
        window?.contentAspectRatio = .zero   // the player window keeps the picture's shape otherwise, and a tall sheet is then drawn squeezed
        window?.setContentSize(NSSize(width: 960, height: 760))
        window?.center()
        try? await Task.sleep(for: .seconds(0.8))

        for (name, mode) in [("convert-sheet", ConvertSheetModel.Mode.convert), ("clip-sheet", .clip), ("extract-sheet", .extractAudio)] {
            model.showConvertSheet(mode)
            try? await Task.sleep(for: .seconds(2.0))
            if window?.attachedSheet != nil { await capture(window, to: out(name)) } else { print("export capture: no sheet for \(name)") }
            ConvertSheetPresenter.dismiss()
            try? await Task.sleep(for: .seconds(0.6))
        }

        // Export Animated GIF…, with an A–B range.
        model.abLoop.a = 1
        model.abLoop.b = 4.5
        GifExportPresenter.present(model: model)
        try? await Task.sleep(for: .seconds(1.5))
        if window?.attachedSheet != nil { await capture(window, to: out("gif-sheet")) } else { print("export capture: no sheet for the GIF export") }
        GifExportPresenter.dismiss()
        model.abLoop.clear()
        try? await Task.sleep(for: .seconds(0.6))

        // The Conversions window with made-up jobs.
        let queue = ConversionQueue.shared
        queue.runner = { snapshot, converter in
            if snapshot.request.title == "Holiday clip" {
                converter.onProgress?(ConvertProgress(seconds: 42, total: 120, wall: 6))
                for _ in 0..<80 where !converter.interrupt.isCancelled { Thread.sleep(forTimeInterval: 0.1) }
            }
            throw ConvertError.failed("The folder cannot be written to. Choose another folder.")
        }
        let base = file.deletingLastPathComponent().appendingPathComponent("x")
        var r1 = ConvertRequest(source: file, destination: base.appendingPathExtension("mp4"), preset: .appleHEVC); r1.title = "Holiday clip"
        queue.enqueue(r1, title: "Holiday clip")
        queue.enqueue(ConvertRequest(source: file, destination: base.appendingPathExtension("m4a"), preset: .audioAAC), title: "Concert (audio only)")
        ConversionsWindow.show()
        try? await Task.sleep(for: .seconds(1.8))
        if let w = NSApp.windows.first(where: { $0.title == "Conversions" }) { await capture(w, to: out("conversions-window")) }
        queue.cancelAll()
        try? await Task.sleep(for: .seconds(1.5))
        if let w = NSApp.windows.first(where: { $0.title == "Conversions" }) { await capture(w, to: out("conversions-window-after")); w.close() }

        // The recording mark.
        RecordingRegistry.shared.beginForSnapshot(model)
        try? await Task.sleep(for: .seconds(1.6))
        await capture(window, to: out("record-indicator"))
        RecordingRegistry.shared.endForSnapshot(model)
        window?.close()
    }
}
