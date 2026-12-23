import AppKit
import Foundation

/// `--snapshot DIR FILE --combined-only [--prefix NAME]`: the statistics panel with the audio rows (equalizer, Normalize Volume, Stereo Mode) and the
/// subtitle rows (second track, text encoding) on at once, at four window sizes down to the smallest, from generated files and the isolated in-memory
/// preferences of every debug flag. Checks that two features added by different changes still fit together.
extension DebugCommands {
    static func captureCombined(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("combined: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-combined-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        func srt(_ lines: [String]) -> String {
            lines.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime(Double($0.offset) * 3 + 1)) --> \(SubtitleExport.srtTime(Double($0.offset) * 3 + 3))\n\($0.element)\n" }.joined(separator: "\n")
        }
        let main = work.appendingPathComponent("combined.ru.srt"), second = work.appendingPathComponent("combined.de.srt")
        try? (srt((1...12).map { "Привет, мир! Строка номер \($0)." }).data(using: .windowsCP1251)).map { try $0.write(to: main) }
        try? srt((1...12).map { "Zweite Untertitelspur, Zeile \($0) auf Deutsch." }).write(to: second, atomically: true, encoding: .utf8)

        let audio = Preferences.shared.audio
        audio.reset()
        audio.choose(.rock)
        audio.stereoMode = .mono
        audio.normalizeVolume = true
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        let window = controller.window
        window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(3))
        model.loadSubtitleFile(main)
        model.loadSubtitleFile(second, activate: false)
        try? await Task.sleep(for: .seconds(1.2))
        model.selectSecondSubtitleTrack("ext:\(second.absoluteString)")
        model.showsStatistics = true
        model.pause()
        model.seek(to: 4.5)
        try? await Task.sleep(for: .seconds(1.5))
        for (width, height) in [(960, 640), (800, 450), (640, 360), (480, 270)] {
            window?.contentAspectRatio = .zero
            window?.setContentSize(NSSize(width: width, height: height))
            window?.center()
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            print("combined \(width)x\(height): audio rows=\(model.statistics?.audioStageRows.map(\.label) ?? []) lanes=\(model.subtitleLaneStatisticsText ?? "-")")
            await capture(window, to: out("statistics-\(width)x\(height)"))
        }
        window?.close()
        audio.reset()
    }
}
