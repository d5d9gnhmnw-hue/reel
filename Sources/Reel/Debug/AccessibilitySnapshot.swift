import AppKit
import ScreenCaptureKit

/// `--snapshot` captures for the display settings: a 480-pt-wide window (control bar collapsed into More, subtitles above
/// the bar and the playlist panel), then the same window over a bright picture with Increase Contrast, Reduce
/// Transparency and Differentiate Without Color forced on. Prints the measured contrast of the bar's text.
extension DebugCommands {
    static func captureAccessibility(into dir: URL, file: URL?) async {
        guard file != nil else { return }
        guard let white = brightClip() else { print("a11y: no ffmpeg, bright-picture captures skipped"); return }
        let subtitles = file.map { $0.deletingLastPathComponent().appendingPathComponent("pattern.srt") }
        let savedForced = ReelA11y.forced
        let savedQueue = Preferences.shared.queueNextEpisodes
        defer { ReelA11y.forced = savedForced; Preferences.shared.queueNextEpisodes = savedQueue }
        Preferences.shared.queueNextEpisodes = false

        let modes: [(name: String, forced: ReelA11y)] = [
            ("normal", ReelA11y()),
            ("increase-contrast", ReelA11y(increaseContrast: true)),
            ("reduce-transparency", ReelA11y(reduceTransparency: true)),
            ("differentiate", ReelA11y(differentiateWithoutColor: true)),
        ]
        for mode in modes {
            ReelA11y.forced = mode.forced
            let controller = PlayerWindowController(model: PlayerModel())
            let model = controller.model
            controller.show()
            controller.window?.setContentSize(NSSize(width: 960, height: 540))
            controller.window?.center()
            model.open(white, autoplay: false)
            await AccessibilityDump.wait(8) { model.status == .ready }
            if let subtitles, FileManager.default.fileExists(atPath: subtitles.path) { model.loadSubtitleFile(subtitles) }
            model.seek(to: 1.0)
            if mode.name == "normal" {
                // The bar and the playlist panel over a plain white picture, with nothing else on screen: the hardest case
                // for glass. Paused, so the bar stays up.
                model.noteActivity()
                try? await Task.sleep(for: .seconds(0.6))
                await capture(controller.window, to: dir.appendingPathComponent("bright-controls.png"))
                if let image = await image(of: controller.window) { print("bright: \(contrastReport(image, window: controller.window))") }
                model.playlist = Playlist.explicit(AccessibilityDump.fixtureLinks(for: white))
                model.showsPlaylist = true
                model.listPanel.selection = [model.playlist.items[1]]
                try? await Task.sleep(for: .seconds(0.7))
                await capture(controller.window, to: dir.appendingPathComponent("bright-playlist.png"))
                model.showsPlaylist = false
            }
            model.playlist = Playlist.explicit(AccessibilityDump.fixtureLinks(for: white))
            model.showsPlaylist = true
            model.listPanel.selection = [model.playlist.items[1]]
            model.showsStatistics = true
            model.noteActivity()
            model.flash(symbol: "speaker.wave.2.fill", text: "60%")
            try? await Task.sleep(for: .seconds(0.7))
            let wide = await image(of: controller.window)
            await capture(controller.window, to: dir.appendingPathComponent("a11y-\(mode.name)-wide.png"))
            if let wide { print("a11y: \(mode.name): \(contrastReport(wide, window: controller.window))") }
            model.showsStatistics = false

            // 480 pt wide with the playlist panel still open and a subtitle showing.
            controller.window?.setContentSize(NSSize(width: 480, height: 320))
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            await capture(controller.window, to: dir.appendingPathComponent("a11y-\(mode.name)-480.png"))
            controller.window?.close()
        }
    }

    /// A few seconds of plain white, the worst background for white text.
    private static func brightClip() -> URL? {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reel-bright-\(ProcessInfo.processInfo.processIdentifier).mp4")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "color=c=white:size=1280x720:rate=24",
                             "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "20", "-pix_fmt", "yuv420p",
                             "-c:v", "libx264", "-c:a", "aac", url.path]
        guard (try? process.run()) != nil else { return nil }
        ScratchFiles.removeAtExit(url)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? url : nil
    }

    static func image(of window: NSWindow?) async -> CGImage? {
        guard let window else { return nil }
        let id = CGWindowID(window.windowNumber)
        guard id > 0, let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let sc = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(sc.frame.width * window.backingScaleFactor)
        config.height = Int(sc.frame.height * window.backingScaleFactor)
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
    }

    /// The control bar sits 18 pt above the bottom edge and is about 96 pt tall. Text covers a small part of it, so the
    /// 70th-percentile luminance of its pixels is the background the text sits on; contrast is white text against that.
    private static func contrastReport(_ image: CGImage, window: NSWindow?) -> String {
        let scale = Double(window?.backingScaleFactor ?? 2)
        let width = image.width, height = image.height
        let x0 = Int(40 * scale), x1 = width - Int(40 * scale)
        let y1 = height - Int(18 * scale), y0 = y1 - Int(96 * scale)
        guard x1 > x0, y0 > 0, let provider = image.dataProvider, let data = provider.data, let bytes = CFDataGetBytePtr(data) else { return "n/a" }
        let bytesPerPixel = image.bitsPerPixel / 8, rowBytes = image.bytesPerRow
        var lums: [Double] = []
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                let p = bytes + y * rowBytes + x * bytesPerPixel
                // BGRA order in a little-endian capture.
                lums.append(Contrast.luminance(r: Double(p[2]) / 255, g: Double(p[1]) / 255, b: Double(p[0]) / 255))
            }
        }
        lums.sort()
        let background = lums[Int(Double(lums.count - 1) * 0.7)]
        let strong = Contrast.whiteText(alpha: 1, over: background), secondary = Contrast.whiteText(alpha: 0.78, over: background)
        return String(format: "bar background luminance %.3f; white text %.1f:1, 78%% white text %.1f:1 (needs 4.5:1)", background, strong, secondary)
    }
}
