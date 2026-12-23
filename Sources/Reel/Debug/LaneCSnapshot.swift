import AppKit
import Foundation

/// `--snapshot DIR FILE --subtitle-lanes-only [--prefix NAME]`: the second subtitle track, a legacy-encoded subtitle file, the online search sheet and the
/// playlist panel with search, titles and a missing file, from generated files only (a made-up playlist; the sheets' contents are set directly, no network).
extension DebugCommands {
    static func captureSubtitleLanes(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let file else { print("subtitle lanes: needs a file"); return }
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-lanes-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        func srt(_ lines: [String]) -> String {
            lines.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime(Double($0.offset) * 3 + 1)) --> \(SubtitleExport.srtTime(Double($0.offset) * 3 + 3))\n\($0.element)\n" }.joined(separator: "\n")
        }
        let main = work.appendingPathComponent("lanes.en.srt"), second = work.appendingPathComponent("lanes.de.srt"), russian = work.appendingPathComponent("lanes.ru.srt")
        try? srt((1...12).map { "Main subtitle line number \($0), in English." }).write(to: main, atomically: true, encoding: .utf8)
        try? srt((1...12).map { "Zweite Untertitelspur, Zeile \($0) auf Deutsch." }).write(to: second, atomically: true, encoding: .utf8)
        try? (srt((1...12).map { "Привет, мир! Строка номер \($0)." }).data(using: .windowsCP1251)).map { try $0.write(to: russian) }

        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        try? await Task.sleep(for: .seconds(2.5))
        let window = controller.window
        window?.setContentSize(NSSize(width: 960, height: 640))
        window?.center()
        model.loadSubtitleFile(main)
        model.loadSubtitleFile(second, activate: false)
        try? await Task.sleep(for: .seconds(1.2))
        model.selectSecondSubtitleTrack("ext:\(second.absoluteString)")
        model.seek(to: 4.5)
        try? await Task.sleep(for: .seconds(1.0))
        model.noteActivity()
        await capture(window, to: out("second-top"))

        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(1.0))
        await capture(window, to: out("second-top-statistics"))
        model.showsStatistics = false

        model.showsPlaylist = true
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("second-top-playlist-open"))
        model.showsPlaylist = false

        SecondSubtitleSettings.shared.position = .aboveMain
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("second-above-main"))
        window?.setContentSize(NSSize(width: 480, height: 320))
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("second-above-main-small"))
        window?.setContentSize(NSSize(width: 960, height: 640))
        SecondSubtitleSettings.shared.position = .top
        SleepTimer.shared.start(.minutes(1))
        SleepTimer.shared.noteInteraction()
        model.noteActivity()
        try? await Task.sleep(for: .seconds(1.2))
        await capture(window, to: out("second-sleep-pill"))
        SleepTimer.shared.cancel()
        model.selectSecondSubtitleTrack(nil)

        // A Windows-1251 file, read right without any choice, with the statistics row that says how.
        model.loadSubtitleFile(russian)
        try? await Task.sleep(for: .seconds(1.2))
        model.seek(to: 4.5)
        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(1.0))
        await capture(window, to: out("encoding-cyrillic-statistics"))
        model.showsStatistics = false

        // The online search sheet: what is sent, then results (set directly, nothing is sent).
        model.onlineEnv.credentials = OpenSubtitlesCredentials(store: MemorySecretStore())
        model.online = OnlineSubtitleState(phase: .consent, query: OnlineSubtitleQuery(movieHash: "8e245d9679d31e12", title: "Some Movie", year: 2019), fileSize: 734_003_200)
        model.showsOnlineSearch = true
        try? await Task.sleep(for: .seconds(1.5))
        await capture(window, to: out("online-consent"))
        model.online.phase = .results
        model.online.results = [
            OnlineSubtitleResult(fileID: 1, fileName: "a.srt", language: "en", release: "Some.Movie.2019.1080p.BluRay.x264-GROUP", downloadCount: 15234, hearingImpaired: false, fromTrusted: true, hashMatch: true),
            OnlineSubtitleResult(fileID: 2, fileName: "b.srt", language: "en", release: "Some Movie (2019) WEB-DL with a very long release name that has to be cut in the middle somewhere", downloadCount: 912, hearingImpaired: true, fromTrusted: false, hashMatch: false),
            OnlineSubtitleResult(fileID: 3, fileName: "c.srt", language: "en", release: "Some.Movie.2019.720p.HDRip", downloadCount: 41, hearingImpaired: false, fromTrusted: false, hashMatch: false)]
        model.online.selectedID = 1
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("online-results"))
        model.online.phase = .done
        model.online.savedName = "Some.Movie.2019.1080p.BluRay.x264-GROUP"
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("online-done"))
        model.showsOnlineSearch = false
        model.online = OnlineSubtitleState()
        try? await Task.sleep(for: .seconds(0.6))

        // The playlist panel: titles from a playlist file, a missing file, search, and the footer.
        var files: [URL] = []
        for name in ["Show S01E10.mkv", "Show S01E2.mkv", "Show S01E1.mkv", "Café Extra.mkv"] { files.append(work.appendingPathComponent(name)) }
        files[0] = file
        let missing = work.appendingPathComponent("Gone Missing.mkv")
        var list = Playlist.explicit(files + [missing])
        list.index = 0
        model.playlist = list
        PlaylistMetadata.shared.declare([files[1]: .init(title: "Episode Two (from the playlist file)", duration: 1320), files[2]: .init(title: "Episode One", duration: 1500),
                                         files[3]: .init(title: nil, duration: 300), missing: .init(title: nil, duration: nil, isMissing: true)])
        model.showsPlaylist = true
        try? await Task.sleep(for: .seconds(1.2))
        await capture(window, to: out("playlist-panel"))
        model.sortPlaylist(.episode)
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("playlist-sorted-episodes"))
        model.listPanel.filter = "cafe"
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("playlist-search"))
        model.listPanel.filter = "zzz"
        try? await Task.sleep(for: .seconds(0.8))
        await capture(window, to: out("playlist-search-empty"))
        model.listPanel.filter = ""
        model.listPanel.stopAfter = model.url
        print("subtitle lanes: stop after current = \(model.stopsAfterCurrent)")
        print("subtitle lanes: done")
    }
}
