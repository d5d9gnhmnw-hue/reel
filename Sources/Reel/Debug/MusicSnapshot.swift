import AppKit
import Darwin
import SwiftUI

/// `Reel --music-snapshot DIR FILE [--prefix NAME]`: opens a music file headlessly, waits for its tags, picture and lyrics, and draws the
/// Now Playing view off screen at several window sizes into PNGs (no screen access, so it also works on a locked screen). Generated
/// fixtures only. The control bar is glass and does not render off screen; the bottom of each image keeps the room it takes.
enum MusicSnapshot {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--music-info"), i + 1 < args.count { printInfo(URL(fileURLWithPath: args[i + 1])); exit(0) }
        if let i = args.firstIndex(of: "--music-energy"), i + 1 < args.count {
            NSApp.setActivationPolicy(.regular)
            // A web address works too (paused wakeups of a network stream are measured this way).
            let file = args[i + 1].contains("://") ? (URL(string: args[i + 1]) ?? URL(fileURLWithPath: args[i + 1])) : URL(fileURLWithPath: args[i + 1])
            let seconds = args.firstIndex(of: "--seconds").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 8
            DebugWatchdog.arm("music energy", seconds: seconds * 4 + 60)
            Task { @MainActor in await energy(file: file, seconds: seconds); exit(0) }
            return true
        }
        guard let i = args.firstIndex(of: "--music-snapshot"), i + 2 < args.count else { return false }
        let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        let file = URL(fileURLWithPath: args[i + 2])
        let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "music"
        let real = args.contains("--window")
        DebugCommands.applyLook()
        NSApp.setActivationPolicy(real ? .regular : .accessory)
        if real { NSApp.activate() }
        DebugWatchdog.arm("music snapshot", seconds: 240)
        Task { @MainActor in
            if real { await runWindows(dir: dir, file: file, prefix: prefix) } else { await run(dir: dir, file: file, prefix: prefix) }
            exit(0)
        }
        return true
    }

    private static func usage() -> (cpu: Double, wakeups: UInt64) {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard ok == 0 else { return (0, 0) }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ns = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
        return (ns / 1e9, info.ri_pkg_idle_wkups + info.ri_interrupt_wkups)
    }

    /// `Reel --music-energy FILE [--seconds N]`: plays the file and prints this process's CPU (percent of one core) and wakeups per second
    /// with the window showing, minimized, and with playback paused.
    @MainActor
    private static func energy(file: URL, seconds: Double) async {
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        controller.window?.makeKeyAndOrderFront(nil)
        model.volume = 0
        model.open(file, autoplay: true)
        for _ in 0..<100 where !model.isPlaying { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .seconds(2))
        func phase(_ name: String) async {
            let a = usage(), t0 = Date()
            try? await Task.sleep(for: .seconds(seconds))
            let b = usage(), dt = Date().timeIntervalSince(t0)
            print(String(format: "energy %-22@ cpu %5.2f%% of one core · %6.1f wakeups/s · playing %@ at %.1f s", name as NSString, (b.cpu - a.cpu) / dt * 100, Double(b.wakeups - a.wakeups) / dt, model.isPlaying ? "yes" : "no", model.currentTime))
        }
        await phase("window visible")
        controller.window?.miniaturize(nil)
        try? await Task.sleep(for: .seconds(1))
        await phase("window minimized")
        controller.window?.orderOut(nil)
        try? await Task.sleep(for: .seconds(1))
        await phase("window hidden")
        controller.window?.deminiaturize(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        model.pause()
        try? await Task.sleep(for: .seconds(1))
        await phase("paused, visible")
        model.close()
    }

    /// `Reel --music-info FILE`: what the player knows about a music file (tags, format line, picture, lyrics, CUE sheet, ReplayGain).
    @MainActor
    private static func printInfo(_ url: URL) {
        guard let opened = try? MediaProbe.open(url) else { print("cannot open \(url.lastPathComponent)"); return }
        let info = opened.info
        let tags = MusicTags(info.tags)
        print("file: \(url.lastPathComponent)")
        print("format: \(MusicFormat.line(for: info) ?? "-") · container \(info.container) · \(String(format: "%.3f", info.duration)) s")
        print("tags: title \(tags.title ?? "-") · artist \(tags.artist ?? "-") · album \(tags.album ?? "-") · \(tags.detailLine ?? "-") · genre \(tags.genre ?? "-")")
        let g = tags.replayGain
        print("replaygain: track \(g.trackGain.map { String(format: "%+.2f dB", $0) } ?? "-") · album \(g.albumGain.map { String(format: "%+.2f dB", $0) } ?? "-")")
        if let art = CoverArt.load(for: url) { print("art: \(art.source) \(Int(art.originalSize.width))×\(Int(art.originalSize.height)) → \(art.image.width)×\(art.image.height)") } else { print("art: none") }
        let lyrics = tags.lyrics.map { Lyrics.parse($0) }
        print("lyrics: " + (lyrics.map { ($0.isSynced ? "embedded synced \($0.lines.count) lines" : "embedded plain") } ?? "no embedded") + (PlayerModel.sidecarLyrics(for: url).map { " · sidecar \($0.1)" } ?? ""))
        if let cueURL = CueSheet.sidecar(for: url), let data = try? Data(contentsOf: cueURL), let sheet = CueSheet.parse(data: data) { print("cue: \(cueURL.lastPathComponent) · \(sheet.tracks.count) tracks") } else if tags.cueSheet != nil { print("cue: embedded") } else { print("cue: none") }
        print("book: \(BookSpeed.isBook(url: url, info: info, tags: tags) ? "yes (remembers its own speed)" : "no")")
    }

    /// The same states in a real player window (control bar included), captured through ScreenCaptureKit: needs an unlocked screen.
    @MainActor
    private static func runWindows(dir: URL, file: URL, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        let window = controller.window
        window?.setContentSize(NSSize(width: 900, height: 600))
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        model.open(file, autoplay: false)
        for _ in 0..<100 where model.music.loadedFor == nil || model.music.art == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .seconds(1.2))
        model.seek(to: 5.5)
        func shot(_ name: String, _ size: NSSize, lyrics: Bool = false, at time: Double? = nil) async {
            window?.setContentSize(size)
            window?.center()
            model.music.showsLyrics = lyrics
            if let time { model.seek(to: time) }
            model.noteActivity()
            try? await Task.sleep(for: .seconds(1.0))
            await DebugCommands.capture(window, to: dir.appendingPathComponent("\(prefix)-window-\(name).png"))
            print("music snapshot: window \(name) captured")
        }
        await shot("wide", NSSize(width: 900, height: 600))
        await shot("default-size", NSSize(width: 640, height: 400))
        await shot("tall", NSSize(width: 420, height: 680))
        await shot("mini", NSSize(width: 420, height: 270))
        await shot("lyrics-wide", NSSize(width: 900, height: 600), lyrics: true, at: 5.5)
        await shot("lyrics-tall", NSSize(width: 460, height: 760), lyrics: true, at: 11)
        model.close()
    }

    @MainActor
    private static func run(dir: URL, file: URL, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(file, autoplay: false)
        for _ in 0..<100 where model.music.loadedFor == nil || model.music.art == nil { try? await Task.sleep(for: .milliseconds(100)) }
        // Give the lyrics and CUE reads a moment more.
        try? await Task.sleep(for: .milliseconds(600))
        print("music snapshot: \(model.musicTitle) · \(model.musicArtist ?? "-") · \(model.musicAlbum ?? "-") · \(model.musicDetail ?? "-") · \(model.musicFormatLine ?? "-")")
        print("music snapshot: art \(model.music.art.map { "\($0.source) \(Int($0.originalSize.width))×\(Int($0.originalSize.height)) → \($0.image.width)×\($0.image.height)" } ?? "none"), lyrics \(model.music.lyricsSource ?? "none")\(model.music.lyrics?.isSynced == true ? " synced" : ""), cue \(model.music.cueSource ?? "none")")
        func render(_ name: String, _ size: CGSize, time: Double? = nil, a11y: ReelA11y = ReelA11y()) {
            if let time { model.showSampleReadouts(statistics: nil, system: nil, time: time, duration: model.duration) }
            let view = MusicNowPlayingView(model: model)
                .environment(\.colorScheme, .dark)
                .environment(\.reelA11y, a11y)
                .environment(\.hdrInterface, .off)
                .frame(width: size.width, height: size.height)
                .background(Color.black)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { print("music snapshot: \(name) failed"); return }
            try? png.write(to: dir.appendingPathComponent("\(prefix)-\(name).png"))
            print("music snapshot: \(prefix)-\(name).png \(Int(size.width))×\(Int(size.height))")
        }
        model.music.showsLyrics = false
        render("wide", CGSize(width: 900, height: 560))
        render("window-default", CGSize(width: 640, height: 400))
        render("tall", CGSize(width: 420, height: 640))
        render("mini", CGSize(width: 420, height: 238))
        render("tiny", CGSize(width: 300, height: 160))
        render("reduce-transparency", CGSize(width: 900, height: 560), a11y: ReelA11y(reduceTransparency: true))
        if model.music.hasLyrics {
            model.music.showsLyrics = true
            render("lyrics-wide", CGSize(width: 900, height: 560), time: 5.5)
            render("lyrics-tall", CGSize(width: 420, height: 700), time: 11)
        }
        model.close()
    }
}
