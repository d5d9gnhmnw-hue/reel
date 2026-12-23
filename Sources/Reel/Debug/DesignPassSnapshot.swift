import AppKit
import Foundation

/// `--snapshot DIR FILE --design-pass-only [--prefix NAME]`: captures the interface added since 0.1.24 in the states a design check needs
/// (the Generate and Translate sheets, the skip and sleep pills, the volume slider above 100 percent, every long center message) from
/// generated fixtures only. FILE should be a video with chapters named like an intro and credits (Fixtures/chapters-markers.mkv).
/// Nothing of the owner's (recents, preferences, files) is read: the preferences are the isolated in-memory ones of every debug flag.
extension DebugCommands {
    /// A translator with a made-up language list, so the sheet can be seen in every state (installed, to download, not supported, long names)
    /// without touching the real framework.
    struct SheetStubTranslator: SubtitleTranslating {
        let runsOnDevice = true
        func supportedLanguages() async -> [String] { ["en", "de", "fr", "ja", "zh", "zh-TW", "ar-SA", "he", "pt", "pt-PT", "nb", "ms", "es-MX"] }
        func status(from source: String, to target: String) async -> TranslationPairStatus {
            if target == "fr" { return .needsDownload }
            if target == "ms" { return .unsupported }
            return .installed
        }
        func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String] { [:] }
    }

    static func captureDesignPass(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("design pass: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-design-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        let subtitle = work.appendingPathComponent("design.en.srt")
        let srt = (0..<12).map { "\($0 + 1)\n\(SubtitleExport.srtTime(Double($0) * 3 + 1)) --> \(SubtitleExport.srtTime(Double($0) * 3 + 3))\nThis is the line number \($0 + 1) of a made-up subtitle.\n" }.joined(separator: "\n")
        try? srt.write(to: subtitle, atomically: true, encoding: .utf8)

        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        model.generatedStore = GeneratedSubtitleStore()
        model.subtitleTranslator = SheetStubTranslator()
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(2.5))
        let window = controller.window
        window?.setContentSize(NSSize(width: 960, height: 640))
        window?.center()
        try? await Task.sleep(for: .seconds(0.8))

        // The sheets.
        model.showsGenerateSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("generate-sheet"))
        model.showsGenerateSheet = false
        try? await Task.sleep(for: .seconds(0.6))
        model.loadSubtitleFile(subtitle)
        try? await Task.sleep(for: .seconds(1.0))
        model.showsTranslateSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("translate-sheet"))
        model.showsTranslateSheet = false
        try? await Task.sleep(for: .seconds(0.6))
        // The other states of the sheet: a pair to download, a pair this Mac cannot translate, and the longest language names.
        for (name, target) in [("download", "fr"), ("unsupported", "ms"), ("long-names", "zh-TW")] {
            model.preferences.preferredSubtitleLanguage = target
            model.showsTranslateSheet = true
            try? await Task.sleep(for: .seconds(1.5))
            await capture(window, to: out("translate-sheet-\(name)"))
            model.showsTranslateSheet = false
            try? await Task.sleep(for: .seconds(0.6))
        }

        // The sync sheet in its three steps (the listening and the finding are set directly: no sound is read here).
        model.subtitleSync = SubtitleSyncState()
        model.showsSyncSheet = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("sync-sheet"))
        model.subtitleSync.phase = .listening
        model.subtitleSync.heard = 2
        model.subtitleSync.total = 6
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("sync-sheet-listening"))
        model.subtitleSync.phase = .finished
        model.subtitleSync.message = "Subtitles were 2.4 seconds late and ran 4% fast."
        model.subtitleSync.result = SubtitleSyncResult(method: .words, offset: 2.4, rate: 25.0 / 23.976, snappedRatio: "25/23.976", anchors: 61, inliers: 58, windowsHeard: 3, windowsAgreeing: 3,
                                                       medianResidual: 0.04, piecewise: false, confidence: .high, verdict: .apply)
        model.subtitleSync.applied = AppliedSubtitleSync(key: "design", offset: 2.4, rate: 25.0 / 23.976, method: .words, snappedRatio: "25/23.976", previousShift: 0, previousRate: 1)
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("sync-sheet-found"))
        model.subtitleSync.result = SubtitleSyncResult(method: .words, offset: 0, rate: 1, snappedRatio: nil, anchors: 9, inliers: 3, windowsHeard: 3, windowsAgreeing: 0,
                                                       medianResidual: 0.5, piecewise: false, confidence: .low, verdict: .refused(.differentText))
        model.subtitleSync.applied = nil
        model.subtitleSync.message = "These subtitles do not match what is said in this video."
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("sync-sheet-refused"))
        model.subtitleSync = SubtitleSyncState()
        model.showsSyncSheet = false
        try? await Task.sleep(for: .seconds(0.6))

        // The skip pill, at two window sizes, for an intro and for credits.
        for (name, size, time) in [("skip-intro", NSSize(width: 960, height: 640), 5.0), ("skip-credits-small", NSSize(width: 480, height: 320), 33.0)] {
            window?.setContentSize(size)
            model.seek(to: time)
            model.play()
            try? await Task.sleep(for: .seconds(1.0))
            model.pause()
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.8))
            print("design pass: \(name) pill = \(model.skipPill?.label ?? "none")")
            await capture(window, to: out(name))
        }
        window?.setContentSize(NSSize(width: 960, height: 640))

        // The sleep timer's last minute: its pill with Keep Watching.
        SleepTimer.shared.start(.minutes(1))
        SleepTimer.shared.noteInteraction()
        model.noteActivity()
        try? await Task.sleep(for: .seconds(1.2))
        print("design pass: sleep offer visible = \(model.sleepOfferVisible)")
        await capture(window, to: out("sleep-pill"))
        SleepTimer.shared.cancel()
        try? await Task.sleep(for: .seconds(0.5))

        // The volume slider above 100 percent, and the message that comes with it.
        model.volume = 1.6
        model.flash(symbol: "speaker.wave.3.fill", text: "160%", duration: 60)
        model.noteActivity()
        try? await Task.sleep(for: .seconds(1.0))
        await capture(window, to: out("volume-160"))
        model.volume = 1.0

        // Every long center message at a comfortable and at a small window size.
        let messages: [(String, String, String)] = [
            ("series-carry", "arrow.triangle.2.circlepath", "Using English 5.1 and English subtitles from the last episode"),
            ("generation-done", "captions.bubble", "The sound of this file stops at 4:12, before the video ends (42:10). Subtitles are ready for what could be heard (118 lines)"),
            ("translation-done", "character.bubble", "Translated into German. 7 lines could not be translated and stay as they were"),
            ("translation-saved-failed", "exclamationmark.triangle", "The translation is ready but could not be saved: The file could not be written because the disk is full."),
            ("speech-model-missing", "exclamationmark.triangle", "The speech language model is not on this Mac yet. Use Generate Subtitles to download it first"),
            ("speech-denied", "exclamationmark.triangle", "Speech recognition is turned off for Reel. Allow it in System Settings ▸ Privacy & Security ▸ Speech Recognition, then try again."),
            ("translation-stopped", "character.bubble", "Stopped. The lines translated so far stay until you open another video"),
        ]
        for (size, label) in [(NSSize(width: 960, height: 640), "wide"), (NSSize(width: 480, height: 320), "small")] {
            window?.setContentSize(size)
            for (name, symbol, text) in messages {
                model.flash(symbol: symbol, text: text, duration: 60)
                try? await Task.sleep(for: .seconds(0.7))
                await capture(window, to: out("message-\(name)-\(label)"))
            }
        }
        window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.close()
    }
}
