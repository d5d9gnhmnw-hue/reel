import AppKit
import Foundation

/// `--snapshot` captures of the playlist panel: several items with one playing and one selected, the same list
/// after the playing item moved (nothing may shift), a narrow window, and the empty state.
extension DebugCommands {
    static func capturePlaylist(into dir: URL, file: URL?) async {
        let prefs = Preferences.shared
        // Empty state, in a window with nothing open.
        let empty = WindowManager.shared.newWindow()
        empty.window?.setContentSize(NSSize(width: 900, height: 560))
        empty.window?.center()
        empty.window?.makeKeyAndOrderFront(nil)
        empty.model.showsPlaylist = true
        try? await Task.sleep(for: .seconds(1.0))
        await capture(empty.window, to: dir.appendingPathComponent("playlist-empty.png"))
        empty.window?.close()
        guard let file else { return }

        // A folder of "episodes" (links to the sample) plus an audio file that does not exist and a stream.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-playlist-snapshot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ext = file.pathExtension
        let names = ["Episode 1 - Pilot", "Episode 2", "Episode 3 - A rather long title that has to be cut in the middle of the name",
                     "Episode 10", "Episode 11"]
        var items: [URL] = []
        for name in names {
            let link = folder.appendingPathComponent("\(name).\(ext)")
            try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            items.append(link)
        }
        items.append(folder.appendingPathComponent("Soundtrack.mp3"))
        items.append(URL(string: "https://example.com/stream/live.m3u8")!)
        // The natural-order listing the "next episodes" queue uses, for the log.
        let order = PlaylistImport.neighbors(of: items[0]).map { $0.deletingPathExtension().lastPathComponent }
        print("playlist: siblings in natural order = \(order)")

        prefs.savePosition(40, for: items[1])
        defer { items.forEach { prefs.savePosition(nil, for: $0) } }

        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 900, height: 560))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(items[0], playlist: .explicit(items), autoplay: true)
        controller.model.showsPlaylist = true
        controller.model.listPanel.selection = [items[2]]
        try? await Task.sleep(for: .seconds(5.0))
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(0.5))
        print("playlist: items=\(controller.model.playlist.count) playing=\(controller.model.url?.lastPathComponent ?? "-") selected=\(controller.model.listPanel.selection.count)")
        await capture(controller.window, to: dir.appendingPathComponent("playlist-panel.png"))

        // The playing item moves on and the selection with it: row heights and columns must stay put.
        controller.model.openNext()
        controller.model.listPanel.selection = [items[1], items[3]]
        controller.model.playlist.repeatMode = .all
        controller.model.playlist.setShuffle(true)
        try? await Task.sleep(for: .seconds(2.0))
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(0.5))
        await capture(controller.window, to: dir.appendingPathComponent("playlist-panel-next.png"))

        // A wide window: the control bar steps aside instead of sitting under the panel.
        controller.window?.setContentSize(NSSize(width: 1400, height: 800))
        controller.window?.center()
        try? await Task.sleep(for: .seconds(1.0))
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(0.5))
        await capture(controller.window, to: dir.appendingPathComponent("playlist-panel-wide.png"))

        // A narrow window.
        controller.window?.setContentSize(NSSize(width: 480, height: 420))
        try? await Task.sleep(for: .seconds(1.0))
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(0.5))
        await capture(controller.window, to: dir.appendingPathComponent("playlist-panel-narrow.png"))
        controller.window?.close()
    }

    /// `--snapshot DIR FILE --playlist-small-only`: the playlist panel in small windows, paused with the control bar up,
    /// once with a subtitle cue showing and once without (the sample needs a subtitle track with a cue near 1.5 s).
    static func capturePlaylistSmallWindows(into dir: URL, file: URL?) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("playlist-small: needs a file"); return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-playlist-small-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var items: [URL] = []
        for n in 1...6 {
            let link = folder.appendingPathComponent("Episode \(n).\(file.pathExtension)")
            try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            items.append(link)
        }
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(items[0], playlist: .explicit(items), autoplay: true)
        controller.model.showsPlaylist = true
        try? await Task.sleep(for: .seconds(4.0))
        controller.model.pause()
        if let sub = controller.model.subtitleTracks.first { controller.model.selectSubtitleTrack(sub.id) }
        for (width, height) in [(480.0, 270.0), (480.0, 320.0), (640.0, 360.0), (960.0, 540.0)] {
            controller.window?.setContentSize(NSSize(width: width, height: height))
            for (label, time) in [("cue", 1.5), ("nocue", 2.7)] {
                controller.model.seek(to: time)
                controller.model.noteActivity()
                try? await Task.sleep(for: .seconds(1.2))
                print("playlist-small \(Int(width))x\(Int(height)) \(label): frame=\(controller.window?.frame.size ?? .zero) layoutRect=\(controller.window?.contentLayoutRect.size ?? .zero) cues=\(controller.model.activeCues.compactMap(\.text).count) bar=\(controller.model.controlsVisible || !controller.model.isPlaying)")
                await capture(controller.window, to: dir.appendingPathComponent("playlist-small-\(Int(width))x\(Int(height))-\(label).png"))
            }
        }
        controller.window?.close()
    }
}
