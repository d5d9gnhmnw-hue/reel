#if DEBUG
import AppKit
import Foundation
import SwiftUI

/// `--snapshot DIR FILE --design-d1-only [--look light|dark] [--prefix NAME]`: the design check of the interface added in 0.1.42–0.1.47 that no
/// other capture flag covers: the batch Convert sheet, the Stream to Network sheet on all three tabs with a file, Edit Details (with chapters),
/// the Library as a list, the smart-folder editor and an offline folder, the audio-effects editor, the Blu-ray title picker, the log window,
/// the Mini Video Player with the LIVE button at its narrowest, and the control bar of a rewindable live stream.
/// Generated fixtures only (FILE is any video in Fixtures/); nothing is sent, converted or written outside a scratch folder.
extension DebugCommands {
    /// A plain window around a SwiftUI view at its fixed size, for sheets that are only ever shown over a player window.
    @MainActor
    private static func hostWindow<V: View>(_ view: V, size: CGSize, title: String) -> NSWindow {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func captureDesignD1(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("design d1: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let fixtures = file.deletingLastPathComponent()
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-d1-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        let only = CommandLine.arguments.firstIndex(of: "--scene").flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil }
        func wanted(_ name: String) -> Bool { only == nil || only == name }

        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 760))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(2.5))
        let window = controller.window
        window?.contentAspectRatio = .zero
        window?.setContentSize(NSSize(width: 960, height: 760))
        window?.center()
        try? await Task.sleep(for: .seconds(0.8))

        // The batch Convert sheet (three files) and the Convert sheet for an interlaced file.
        if wanted("convert") {
            let batch = ["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4", "pattern-vp9-opus.webm"].map { fixtures.appendingPathComponent($0) }
            ConvertSheetPresenter.present(mode: .convert, source: batch.first, batch: batch, over: window)
            try? await Task.sleep(for: .seconds(2.0))
            if window?.attachedSheet != nil { await capture(window, to: out("convert-batch")) } else { print("design d1: no batch sheet") }
            ConvertSheetPresenter.dismiss()
            try? await Task.sleep(for: .seconds(0.6))
        }

        // The interlaced fixture's Convert sheet, captured through the sheet's own window (the path that once hung), for the hang investigation.
        if only == "interlaced-sheet" || only == "interlaced-after-batch" {
            if only == "interlaced-after-batch" {
                let batch = ["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"].map { fixtures.appendingPathComponent($0) }
                ConvertSheetPresenter.present(mode: .convert, source: batch.first, batch: batch, over: window)
                try? await Task.sleep(for: .seconds(2.0))
                ConvertSheetPresenter.dismiss()
                try? await Task.sleep(for: .seconds(0.6))
            }
            ConvertSheetPresenter.present(mode: .convert, source: fixtures.appendingPathComponent("interlaced-h264-1080i.mkv"), over: window)
            try? await Task.sleep(for: .seconds(2.0))
            if CommandLine.arguments.contains("--small-parent") { window?.contentAspectRatio = NSSize(width: 16, height: 9); window?.setContentSize(NSSize(width: 960, height: 540)); try? await Task.sleep(for: .seconds(1)) }
            print("design d1: sheet window = \(String(describing: window?.attachedSheet?.frame))")
            if let sheet = window?.attachedSheet { await capture(sheet, to: out("convert-interlaced-sheetwindow")) }
            ConvertSheetPresenter.dismiss()
        }

        // Stream to Network with a file, on its three tabs.
        if wanted("stream") {
            let state = model.streamState
            state.choices = [NetworkChoice(interfaceName: "en0", address: "192.168.1.20", isLoopback: false), NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
            state.selectedAddress = "192.168.1.20"
            state.choicesAreFixedForCapture = true
            model.showsStreamSheet = true
            try? await Task.sleep(for: .seconds(1.5))
            await capture(window, to: out("stream-web"))
            state.sheetMode = .chromecast
            state.cast.apply([CastDevice(id: "d1", name: "Living Room TV", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: 9))])
            try? await Task.sleep(for: .seconds(1.0))
            await capture(window, to: out("stream-chromecast"))
            state.sheetMode = .dlna
            state.dlna.apply([DLNARenderer(name: "Bedroom TV", model: "MediaRenderer", location: URL(string: "http://127.0.0.1:9/d.xml")!, controlURL: URL(string: "http://127.0.0.1:9/c")!)])
            try? await Task.sleep(for: .seconds(1.0))
            await capture(window, to: out("stream-dlna"))
            model.showsStreamSheet = false
            state.sheetMode = .network
            try? await Task.sleep(for: .seconds(0.6))
        }

        // Edit Details with chapters.
        if wanted("details") {
            let chaptered = fixtures.appendingPathComponent("chapters-titled.mkv")
            model.open(chaptered, autoplay: false)
            try? await Task.sleep(for: .seconds(2.2))
            window?.contentAspectRatio = .zero
            window?.setContentSize(NSSize(width: 960, height: 760))
            try? await Task.sleep(for: .seconds(0.5))
            model.editsDetailsOnOpen = true
            model.showsMediaInfo = true
            try? await Task.sleep(for: .seconds(2.0))
            await capture(window, to: out("edit-details"))
            model.showsMediaInfo = false
            try? await Task.sleep(for: .seconds(0.8))
            model.showsMediaInfo = true
            try? await Task.sleep(for: .seconds(1.2))
            await capture(window, to: out("media-info"))
            model.showsMediaInfo = false
            try? await Task.sleep(for: .seconds(0.6))
            model.open(file, autoplay: false)
            try? await Task.sleep(for: .seconds(1.5))
        }
        if wanted("batch-edit") {
            let batch = BatchEditModel(urls: ["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"].map { fixtures.appendingPathComponent($0) })
            let w = hostWindow(BatchEditSheet(model: batch, close: {}), size: CGSize(width: 460, height: 420), title: "Edit Several Files")
            try? await Task.sleep(for: .seconds(1.2))
            await capture(w, to: out("batch-edit"))
            w.close()
        }

        // Audio effects editor, as hosted in its popover.
        if wanted("effects") {
            let audio = AudioSettings(defaults: MemoryDefaults())
            let w = hostWindow(AudioEffectsSettingsSection(audio: audio).editor.frame(width: 460).padding(.vertical, 6), size: CGSize(width: 480, height: 520), title: "Edit Effects")
            try? await Task.sleep(for: .seconds(1.0))
            await capture(w, to: out("audio-effects"))
            w.close()
        }

        // Library: list view, the smart-folder editor and an offline folder.
        if wanted("library") {
            let folder = work.appendingPathComponent("Shows", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["pattern-h264-aac.mkv", "pattern-hevc-aac.mp4", "chapters-titled.mkv", "hlg.mkv"] {
                try? FileManager.default.copyItem(at: fixtures.appendingPathComponent(name), to: folder.appendingPathComponent(name))
            }
            let gone = work.appendingPathComponent("Gone Drive", isDirectory: true)
            try? FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: file, to: gone.appendingPathComponent("On the drive.mkv"))
            let lib = LibraryModel()
            LibraryWindow.show(with: lib)
            let lw = LibraryWindow.current
            lw?.setContentSize(NSSize(width: 1000, height: 640))
            lw?.center()
            lw?.makeKeyAndOrderFront(nil)
            _ = lib.addFolder(folder)
            _ = lib.addFolder(gone)
            for _ in 0..<200 where lib.isScanning || lib.totalFiles == 0 { try? await Task.sleep(for: .milliseconds(50)) }
            await lib.deriveNow()
            try? await Task.sleep(for: .seconds(2.5))
            await capture(lw, to: out("library-grid"))
            lib.viewMode = .list
            try? await Task.sleep(for: .seconds(1.5))
            await capture(lw, to: out("library-list"))
            try? FileManager.default.removeItem(at: gone)
            lib.rescan()
            try? await Task.sleep(for: .seconds(2.5))
            await capture(lw, to: out("library-offline"))
            lw?.close()
            let editor = hostWindow(SmartFolderEditorSheet(folder: SmartFolder(name: "", rules: [.watch(.unwatched)]), save: { _ in }, cancel: {}), size: SmartFolderEditorSheet.size, title: "New Smart Folder")
            try? await Task.sleep(for: .seconds(1.0))
            await capture(editor, to: out("smart-folder-editor"))
            editor.close()
        }

        // The Blu-ray title picker (an alert with a pop-up).
        if wanted("disc") {
            let titles = [DiscTitle(id: 1, playlist: 800, duration: 7_260, chapterCount: 28, angleCount: 1, isMain: true, caution: nil),
                          DiscTitle(id: 2, playlist: 801, duration: 7_260, chapterCount: 28, angleCount: 1, isMain: false, caution: "repeats itself"),
                          DiscTitle(id: 3, playlist: 5, duration: 312, chapterCount: 1, angleCount: 1, isMain: false, caution: "short, probably a menu")]
            let (alert, _) = DiscTitlePicker.makeAlert(titles: titles, current: nil)
            alert.beginSheetModal(for: window!, completionHandler: { _ in })
            try? await Task.sleep(for: .seconds(1.2))
            await captureWithSheet(window!, to: out("disc-title-picker"))
            if let sheet = window?.attachedSheet { window?.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            try? await Task.sleep(for: .seconds(0.6))
        }

        // The log window.
        if wanted("log") {
            LogWindow.show()
            try? await Task.sleep(for: .seconds(1.5))
            await capture(LogWindow.current, to: out("log-window"))
            LogWindow.current?.close()
        }

        // The control bar of a rewindable live stream, and the Mini Video Player at its narrowest with the LIVE button.
        if wanted("live") {
            model.seek(to: 3)
            try? await Task.sleep(for: .seconds(0.8))
            model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 300)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.4))
            await capture(window, to: out("live-rewound-bar"))
            window?.setContentSize(NSSize(width: 480, height: 300))
            try? await Task.sleep(for: .seconds(0.5))
            model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 300)
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.4))
            await capture(window, to: out("live-rewound-bar-small"))
            window?.setContentSize(NSSize(width: 960, height: 760))
            model.liveTimeline = nil
            try? await Task.sleep(for: .seconds(0.5))
        }
        if wanted("mini") {
            model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 300)
            controller.toggleMiniPlayer()
            try? await Task.sleep(for: .seconds(1.0))
            if let w = controller.window {
                w.setContentSize(NSSize(width: MiniPlayerLayout.minimumWidth, height: w.minSize.height))
            }
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            await capture(controller.window, to: out("mini-player-live-min"))
            model.liveTimeline = nil
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.6))
            await capture(controller.window, to: out("mini-player-min"))
            controller.toggleMiniPlayer()
            try? await Task.sleep(for: .seconds(0.6))
        }
        window?.close()
    }
}
#endif
