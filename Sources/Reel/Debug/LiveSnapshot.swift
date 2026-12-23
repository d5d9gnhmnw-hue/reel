import AppKit
import Foundation

/// `--snapshot DIR --live-only [--prefix NAME]`: captures the capture-device sheet (camera, capture card, microphone, screen, denied permission),
/// a live window with the statistics panel, and the Streaming pill with the Stream to Network and Cast sheets, from fake devices and generated
/// pictures only. No camera, microphone or screen is touched and no permission is asked.
enum LiveDebug {
    /// Replaces the system's device list in the capture sheet (snapshots only).
    nonisolated(unsafe) static var catalog: LiveDeviceCatalog?
}

extension DebugCommands {
    static func captureLive(into dir: URL, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        var catalog = FakeDeviceCatalog.sample
        LiveDebug.catalog = catalog
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1.0))
        let window = controller.window

        // The capture sheet: camera, capture card (second camera), microphone, screen.
        model.showsCaptureSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("capture-sheet-camera"))
        model.showsCaptureSheet = false
        try? await Task.sleep(for: .seconds(0.6))
        // The denied state: one sentence and the button that opens the right pane.
        catalog.accessByKind[.camera] = .denied
        catalog.answerToAsking = .denied
        LiveDebug.catalog = catalog
        model.showsCaptureSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("capture-sheet-denied"))
        model.showsCaptureSheet = false
        try? await Task.sleep(for: .seconds(0.6))

        // A live window: fake camera, statistics panel, the live bar.
        catalog.accessByKind = [:]
        catalog.answerToAsking = .allowed
        LiveDebug.catalog = catalog
        let backend = FakeCaptureBackend(width: 1280, height: 720, frameRate: 30, withAudio: true, title: "Studio Camera")
        model.startLive(backend: backend, request: LiveRequest(kind: .camera, title: "Studio Camera"))
        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(2.5))
        model.noteActivity()
        await capture(window, to: out("live-window-statistics"))

        // The Streaming pill and the sheets, on this Mac only.
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        model.showsStreamSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("stream-sheet-off"))
        await state.start(model: model)
        try? await Task.sleep(for: .seconds(3.5))
        await capture(window, to: out("stream-sheet-on"))
        state.sheetMode = .chromecast
        state.cast.apply([CastDevice(id: "d1", name: "Living Room TV", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: 9))])
        try? await Task.sleep(for: .seconds(1.0))
        await capture(window, to: out("cast-sheet"))
        model.showsStreamSheet = false
        try? await Task.sleep(for: .seconds(0.8))
        model.noteActivity()
        await capture(window, to: out("live-window-streaming-pill"))
        // The worst case at the top of a small window: the Record mark, the Live pill and the Streaming pill in one column, the sleep offer, the skip pill
        // and the statistics panel, all at once. Nothing may cover anything else (TopPillLayout; checked in TopPillLayoutTests).
        RecordingRegistry.shared.beginForSnapshot(model)
        model.sleepSetOffer(true)
        for (width, height) in [(900.0, 560.0), (640.0, 360.0), (480.0, 300.0), (360.0, 240.0)] {
            controller.window?.setContentSize(NSSize(width: width, height: height))
            try? await Task.sleep(for: .seconds(0.8))
            model.controlsVisible = false
            model.skipPill = SkipPillContent(kind: .intro, label: "Skip Intro", isUndo: false, isNextEpisode: false)
            try? await Task.sleep(for: .seconds(0.8))
            await capture(window, to: out("worst-case-pills-\(Int(width))x\(Int(height))"))
        }
        model.sleepSetOffer(false)
        model.skipPill = nil
        RecordingRegistry.shared.endForSnapshot(model)
        model.stopStreaming()
        model.close()
        controller.window?.close()
        LiveDebug.catalog = nil
    }
}
