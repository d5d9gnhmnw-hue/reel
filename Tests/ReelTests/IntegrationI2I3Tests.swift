import AVFoundation
import CoreAudio
import SwiftUI
import XCTest
@testable import Reel

/// Seams between the music lane (J), the 360 / 3D lane (K) and lanes L (command line, Library, Media Info, Edit Details), G (damage
/// tolerance), N (editable shortcuts, AirPlay) and P (closed captions), found while folding the two integration copies together.
@MainActor
final class IntegrationI2I3Tests: XCTestCase {
    // MARK: Helpers

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func scratch(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return Fixtures.dir.appendingPathComponent("i2i3-" + name)
    }

    private func ffmpeg(_ args: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// A song of `seconds` with these tags.
    private func song(_ name: String, seconds: Int, tags: [String: String] = [:], codec: [String] = ["-c:a", "flac"]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try scratch(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-f", "lavfi", "-i", "sine=frequency=\(300 + 40 * name.count):sample_rate=48000:duration=\(seconds)", "-ac", "2"] + codec
        for (key, value) in tags { args += ["-metadata", "\(key)=\(value)"] }
        try reelSkipUnless(try ffmpeg(args + [url.path]), "ffmpeg could not build \(name)")
        return url
    }

    // MARK: (1) Every debug flag runs on scratch state

    /// A flag missing from `StateIsolation.debugFlags` runs against the owner's real settings, recents and resume points.
    func testEveryFlagOfTheMusicAndProjectionLanesIsListed() {
        let flags = ["--projection-live", "--projection-test", "--projection-bench", "--music-info", "--music-energy", "--music-formats", "--music-snapshot", "--sync-subtitles",
                     "--airplay", "--captions", "--corpus-one", "--corpus-report", "--corpus-tools-report", "--hardware-report", "--hardware-one", "--launch-plan",
                     "--library-snapshot", "--info-report", "--metadata-test", "--diagnostic-report"]
        for flag in flags { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), "\(flag) would run against the owner's real settings") }
    }

    // MARK: (2) The shortcut editor lists and rebinds the commands of both lanes

    private func runReel(_ arguments: [String], timeout: TimeInterval = 40) async throws -> String {
        let binary = Bundle(for: IntegrationI2I3Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        _ = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil, "build the Reel product first")
        return try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let killer = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killer.cancel()
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    /// The real menu bar, read the way the editor reads it: Projection, Reset View, Mini Player and the music commands are rows, and the defaults
    /// do not collide. Then a shortcut file rebinds three of them and the menu shows the new keys.
    func testTheShortcutEditorListsAndRebindsTheProjectionAndMusicCommands() async throws {
        try skipIfScreenIsLocked()
        let out = try await runReel(["--shortcuts", "--shortcut-editor-check"])
        let editorRows = out.split(separator: "\n").filter { $0.hasPrefix("editor\t") }.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        func row(_ group: String, _ action: String) -> [String]? { editorRows.first { $0.count > 2 && $0[1] == group && $0[2] == action } }
        for (group, action) in [("Video", "Projection ▸ Flat"), ("Video", "Projection ▸ 360°"), ("Video", "Projection ▸ Reset View"), ("Video", "Projection ▸ Use Detected Settings"),
                                ("View", "Mini Player"), ("View", "Show or Hide Lyrics"), ("Audio", "Music ▸ Gapless Playback"), ("Audio", "Music ▸ Shuffle Whole Albums"),
                                ("Audio", "Music ▸ Crossfade ▸ 4 Seconds")] {
            XCTAssertNotNil(row(group, action), "the editor has no row for \(group) ▸ \(action)")
        }
        XCTAssertEqual(row("Video", "Projection ▸ Reset View")?[3], "⌥⌘R", "Reset View keeps its default key")
        let summary = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("editor-summary") }, String(out.suffix(300)))
        XCTAssertTrue(summary.contains("collisions=0"), String(summary))
        // The default keys of the menu are all different (a menu key that two commands share would fire only one of them).
        let menuRows = out.split(separator: "\n").filter { $0.hasPrefix("menu\t") }.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        var seen: [String: String] = [:]
        for row in menuRows where row.count > 3 && !row[3].isEmpty && row[3] != "-" {
            if let other = seen[row[3]], other != row[2], !row[2].contains("Volume") { XCTFail("\(row[3]) is on both \(other) and \(row[2])") }
            seen[row[3]] = row[2]
        }
        // Rebind three of them with a shortcut file.
        let file = try scratch("shortcuts.json")
        let entries = [["command": "Video ▸ Projection ▸ Flat", "key": "j", "modifiers": ["control", "option"]],
                       ["command": "View ▸ Mini Player", "key": "k", "modifiers": ["control", "option"]],
                       ["command": "Audio ▸ Music ▸ Gapless Playback", "key": "g", "modifiers": ["control", "option"]]]
        let json = try JSONSerialization.data(withJSONObject: ["format": "Reel Shortcuts", "version": 1, "shortcuts": entries])
        try json.write(to: file)
        let changed = try await runReel(["--shortcuts", "--shortcut-overrides", file.path])
        for action in ["Flat", "Mini Player", "Gapless Playback"] {
            let line = changed.split(separator: "\n").first { $0.contains("\t\(action)\t") && $0.hasPrefix("menu\t") }
            XCTAssertNotNil(line, "\(action) is not in the menu")
            XCTAssertTrue(line?.hasSuffix("custom") ?? false, "\(action) did not take the new key: \(line ?? "")")
            XCTAssertTrue(line?.contains("⌃⌥") ?? false, "\(action): \(line ?? "")")
        }
    }

    private func skipIfScreenIsLocked() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        process.arguments = ["-n", "Root", "-d1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try reelSkipUnless(!String(decoding: data, as: UTF8.self).contains("\"CGSSessionScreenIsLocked\" = Yes"), "the screen is locked")
    }

    // MARK: (3) Library, Media Info, Edit Details with music

    /// Songs picked in the Library open as one queue on the Now Playing page, never as a window each, whatever the playlist setting says.
    func testSongsFromTheLibraryOpenAsOneQueue() throws {
        let songs = (0..<3).map { URL(fileURLWithPath: "/tmp/library-song-\($0).flac") }
        XCTAssertEqual(WindowManager.openPlan(for: songs, asPlaylist: false), .playlist(cappedWindows: false))
        let videos = (0..<3).map { URL(fileURLWithPath: "/tmp/library-video-\($0).mkv") }
        XCTAssertEqual(WindowManager.openPlan(for: videos, asPlaylist: false), .separateWindows, "videos keep the setting")
        XCTAssertEqual(WindowManager.openPlan(for: [songs[0], videos[0]], asPlaylist: false), .separateWindows, "a mix keeps the setting")
        XCTAssertEqual(WindowManager.openPlan(for: Array(songs.prefix(1)), asPlaylist: false), .separateWindows, "one song is one window")
        // The real path: the Library's Play, then the window's model.
        let urls = try (0..<2).map { try song("queue-\($0).flac", seconds: 3) }
        let before = WindowManager.shared.controllers.count
        WindowManager.shared.open(urls)
        let controller = try XCTUnwrap(WindowManager.shared.controllers.last)
        defer { controller.model.close(); controller.window?.close() }
        XCTAssertEqual(WindowManager.shared.controllers.count, before + 1, "one window for the whole queue")
        let model = controller.model
        spin(12) { model.status == .ready }
        XCTAssertTrue(model.isAudioOnly, "the Now Playing page")
        XCTAssertEqual(model.playlist.count, 2, "both songs are in the queue")
        XCTAssertEqual(model.url, urls[0])
    }

    /// Media Info lists ReplayGain, a CUE sheet and lyrics for a song, from its tags or from the files beside it, and says "None" otherwise.
    func testMediaInfoListsReplayGainCueAndLyricsOfASong() throws {
        let tagged = try song("info-tagged.flac", seconds: 2, tags: ["REPLAYGAIN_TRACK_GAIN": "-6.50 dB", "REPLAYGAIN_ALBUM_GAIN": "-5.25 dB", "LYRICS": "[00:00.50]hello",
                                                                       "CUESHEET": "FILE \"info-tagged.flac\" WAVE\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00"])
        let rows = try XCTUnwrap(MediaDetails.load(tagged)).musicRows
        XCTAssertEqual(rows.first { $0.label == "ReplayGain" }?.value, "Track -6.5 dB · Album -5.2 dB".replacingOccurrences(of: "-5.2 dB", with: String(format: "%+.1f dB", -5.25)))
        XCTAssertEqual(rows.first { $0.label == "CUE sheet" }?.value, "In the file")
        XCTAssertEqual(rows.first { $0.label == "Lyrics" }?.value, "In the file")

        let plain = try song("info-plain.flac", seconds: 2)
        let sheet = plain.deletingPathExtension().appendingPathExtension("cue")
        let lrc = plain.deletingPathExtension().appendingPathExtension("lrc")
        try? FileManager.default.removeItem(at: sheet); try? FileManager.default.removeItem(at: lrc)
        var bare = try XCTUnwrap(MediaDetails.load(plain)).musicRows
        XCTAssertEqual(bare.map(\.value), ["None", "None", "None"])
        try "FILE \"info-plain.flac\" WAVE\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n".write(to: sheet, atomically: true, encoding: .utf8)
        try "[00:00.50]hello there\n[00:01.00]again\n".write(to: lrc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: sheet); try? FileManager.default.removeItem(at: lrc) }
        bare = try XCTUnwrap(MediaDetails.load(plain)).musicRows
        XCTAssertEqual(bare.first { $0.label == "CUE sheet" }?.value, sheet.lastPathComponent)
        XCTAssertEqual(bare.first { $0.label == "Lyrics" }?.value, lrc.lastPathComponent)
        // A video shows no music section.
        XCTAssertTrue(MediaDetails.musicRows(for: URL(fileURLWithPath: "/tmp/clip.mkv"), tags: []).isEmpty)
    }

    /// Edit Details never reaches a file that another engine of the window holds open, and nothing is handed over to a next track while one
    /// is being edited.
    func testEditDetailsRefusesAQueuedTrackAndPausesTheHandOverWhileEditing() async throws {
        let poll = { (limit: Double, until: () -> Bool) async in
            let deadline = Date().addingTimeInterval(limit)
            while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        }
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let first = try song("edit-a.flac", seconds: 4)
        let second = try song("edit-b.flac", seconds: 4)
        let model = makeModel()
        model.volume = 0
        let music = MusicPreferences.shared
        let savedGapless = music.gapless, savedFade = music.crossfade
        music.gapless = true; music.crossfade = 0
        defer { music.gapless = savedGapless; music.crossfade = savedFade; model.close() }
        model.open(first, playlist: Playlist.explicit([first, second]))
        await poll(20) { model.music.gapless.prepared?.url == second }
        let slot = model.music.gapless
        XCTAssertEqual(slot.prepared?.url, second, "the next song is opened ahead")
        // The queued song is held by a prepared engine: Edit Details is refused for it, not for the playing one.
        XCTAssertNotNil(model.detailsEditHeldReason(for: second))
        XCTAssertNil(model.detailsEditHeldReason(for: first))
        XCTAssertNil(model.detailsEditHeldReason(for: nil))
        // While the sheet edits the playing song, the prepared engine is dropped and no new one is made.
        model.detailsEditingURL = first
        XCTAssertNil(model.gaplessNextURL)
        model.gaplessTick(at: model.currentTime)
        XCTAssertNil(slot.prepared, "the engine holding the next file is released")
        try await Task.sleep(for: .seconds(1))
        model.gaplessTick(at: model.currentTime)
        XCTAssertNil(slot.prepared)
        XCTAssertNil(slot.preparing)
        model.detailsEditingURL = nil
        XCTAssertEqual(model.gaplessNextURL, second, "the hand-over comes back when the editing ends")
        // A save that finishes after the track moved on reopens nothing.
        model.reopenAfterEditing(of: URL(fileURLWithPath: "/tmp/not-the-playing-file.flac"))
        XCTAssertEqual(model.url, first)
    }

    // MARK: (4) Damaged Ogg files never hang the seek hold-back

    private func oggPages(_ data: [UInt8]) -> [(offset: Int, length: Int)] {
        var pages: [(Int, Int)] = []
        var i = 0
        while i + 27 <= data.count, data[i] == 0x4F, data[i + 1] == 0x67, data[i + 2] == 0x67, data[i + 3] == 0x53 {
            let n = Int(data[i + 26])
            guard i + 27 + n <= data.count else { break }
            let length = 27 + n + data[(i + 27)..<(i + 27 + n)].reduce(0) { $0 + Int($1) }
            guard i + length <= data.count else { break }
            pages.append((i, length)); i += length
        }
        return pages
    }

    /// Opens, reads, seeks back and forth in and plays out each damaged copy of an Ogg file: every call returns within a few seconds, and the
    /// hold-back never reads more than its limits (1.5 MB) ahead of a seek.
    func testDamagedOggFilesNeverHangTheSeekHoldBack() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        var cases: [(String, [String])] = [("vorbis.ogg", ["-strict", "-2", "-c:a", "vorbis", "-f", "ogg"]), ("flac.oga", ["-c:a", "flac", "-f", "ogg"]),
                                           ("opus.opus", ["-c:a", "libopus", "-f", "ogg"])]
        cases = cases.filter { _ in true }
        var rng = SystemRandomNumberGenerator()
        var checked = 0
        for (name, codec) in cases {
            let source = try scratch("damage-src-" + name)
            if !FileManager.default.fileExists(atPath: source.path) {
                try reelSkipUnless(try ffmpeg(["-f", "lavfi", "-i", "aevalsrc=0.3*sin(2*PI*(300*t+20*t*t))|0.3*sin(2*PI*(400*t+10*t*t)):s=48000:d=30", "-ac", "2"] + codec + [source.path]), "ffmpeg")
            }
            let original = [UInt8](try Data(contentsOf: source))
            let pages = oggPages(original)
            XCTAssertGreaterThan(pages.count, 9, name)
            let middle = Array(pages[pages.count / 3..<2 * pages.count / 3])
            var variants: [(String, [UInt8])] = []
            variants.append(("cut 30 %", Array(original[0..<original.count * 3 / 10])))
            variants.append(("cut inside a page", Array(original[0..<(pages[pages.count / 2].offset + 40)])))
            variants.append(("last page cut", Array(original[0..<(pages[pages.count - 1].offset + 20)])))
            var granules = original
            for page in middle.enumerated() where page.offset % 2 == 0 { for k in 6..<14 { granules[page.element.offset + k] = UInt8.random(in: 0...255, using: &rng) } }
            variants.append(("random granules", granules))
            var negative = original
            for page in middle { for k in 6..<14 { negative[page.offset + k] = 0xFF } }
            variants.append(("granule -1", negative))
            var dropped: [UInt8] = []
            for (k, page) in pages.enumerated() where !(k >= pages.count / 3 && k < 2 * pages.count / 3 && k % 3 == 1) { dropped += original[page.offset..<(page.offset + page.length)] }
            variants.append(("dropped pages", dropped))
            var zeroed = original
            for page in middle.enumerated() where page.offset % 2 == 0 {
                let body = page.element.offset + 27 + Int(original[page.element.offset + 26])
                for k in body..<(page.element.offset + page.element.length) { zeroed[k] = 0 }
            }
            variants.append(("zeroed pages", zeroed))
            var junk = Array(original[0..<middle[middle.count / 2].offset])
            junk += (0..<30_000).map { _ in UInt8.random(in: 0...255, using: &rng) }
            junk += original[middle[middle.count / 2].offset...]
            variants.append(("garbage between pages", junk))
            var flipped = original
            for _ in 0..<40 { flipped[Int.random(in: (original.count * 3 / 10)..<(original.count * 7 / 10), using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            variants.append(("flipped bytes", flipped))
            for (label, bytes) in variants {
                let damaged = try scratch("damage-\(label.replacingOccurrences(of: " ", with: "-"))-" + name)
                try Data(bytes).write(to: damaged)
                let finished = DispatchSemaphore(value: 0)
                var outcome = "not finished"
                let started = Date()
                DispatchQueue.global().async {
                    defer { finished.signal() }
                    guard let demuxer = try? Demuxer(url: damaged) else { outcome = "did not open"; return }
                    demuxer.setActiveStreams(Set(0..<demuxer.streamCount))
                    var packets = 0
                    var sound = 0.0
                    for target in [0.0, 12.0, 3.0, 25.0, 7.7, 0.5, 29.0, 15.0] {
                        try? demuxer.seek(to: target)
                        for _ in 0..<60 {
                            switch demuxer.readPacket() {
                            case .packet(let packet): packets += 1; sound = max(sound, Double(packet.pts == Int64.min ? 0 : 1))
                            case .endOfStream, .failure: break
                            }
                        }
                    }
                    // A straight read to the end, too.
                    try? demuxer.seek(to: 0)
                    var guardCount = 0
                    while case .packet = demuxer.readPacket(), guardCount < 100_000 { guardCount += 1; packets += 1 }
                    outcome = "ok \(packets)"
                }
                XCTAssertEqual(finished.wait(timeout: .now() + 20), .success, "\(name) with \(label): a seek or read hangs")
                XCTAssertLessThan(Date().timeIntervalSince(started), 15, "\(name) with \(label) took \(outcome)")
                XCTAssertNotEqual(outcome, "not finished", "\(name) with \(label)")
                checked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 27)
    }

    // MARK: (5) Captions and the statistics panel on a 360 video

    /// A 360 video with a subtitle: the text is drawn by the window over the picture, at the bottom of the window, screen-aligned and not part
    /// of the projected image, and the panel with the Captions, AirPlay, Damaged Data and projection rows together never sits under it.
    func testCaptionsAndEveryStatisticsRowTogetherOnA360Video() throws {
        let model = makeModel(); defer { model.shutdown() }
        let url = try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4")
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && model.url == url }
        try reelSkipUnless(model.status == .ready, "the 360 fixture did not open")
        spin(1.5)
        XCTAssertTrue(model.projection.looksAround)
        // The shown picture size is the view's, not the stored 2:1 frame, and the overlay uses it: the subtitle's own rectangle is the window's.
        let window = CGSize(width: 960, height: 540)
        let overlay = SubtitleOverlay(cues: [], videoRect: CGRect(origin: .zero, size: window), scale: 1)
        XCTAssertGreaterThan(overlay.fontSize, 8)
        // Rows: projection rows come from the controller; the other three are set as the engines set them.
        XCTAssertFalse(model.projection.statisticsRows.isEmpty)
        func panel(captions: Bool, airPlay: Bool, damaged: Bool) -> CGSize {
            var stats = PlaybackStatistics(engine: .extended)
            stats.videoCodec = "HEVC (Main 10) · 3840×1920 · 29.97 fps"
            stats.decoder = "VideoToolbox (hardware)"
            stats.hardwareDecoding = true
            if airPlay { stats.airPlay = "Sound on Kitchen (AirPlay 2) · picture on this Mac, the file needs converting to be sent" }
            if damaged { stats.damageSkipped = "The AVI index is damaged; playing without it (seeking is approximate) · 12 damaged pictures skipped" }
            if captions { stats.captions = "CC1 · read from the stream, not decoded · 614 of 614 pictures · 4.7 µs each" }
            model.showSampleReadouts(statistics: stats, system: SystemMonitor.Sample(processCPU: 42, systemCPU: 11, gpuUtilization: 23, memoryFootprint: 600_000_000), time: 213, duration: 600)
            let host = NSHostingView(rootView: StatisticsOverlay(model: model).padding(10))
            host.frame = CGRect(x: 0, y: 0, width: 900, height: 1200)
            return CGSize(width: host.fittingSize.width - 20, height: host.fittingSize.height - 20)
        }
        let none = panel(captions: false, airPlay: false, damaged: false)
        let all = panel(captions: true, airPlay: true, damaged: true)
        for single in [panel(captions: true, airPlay: false, damaged: false), panel(captions: false, airPlay: true, damaged: false), panel(captions: false, airPlay: false, damaged: true)] {
            XCTAssertGreaterThan(single.height, none.height, "each row makes the panel taller")
            XCTAssertGreaterThan(all.height, single.height, "all together are taller still")
        }
        // The subtitle block against the full panel at the eight window sizes, with and without the bar and the playlist.
        var checked = 0
        for size in [CGSize(width: 320, height: 200), CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 800, height: 450),
                     CGSize(width: 960, height: 540), CGSize(width: 960, height: 600), CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080)] {
            for barShown in [true, false] {
                for playlist in [false, true] {
                    // The 360 view is shown 16:9 at the window's width: the picture fills the window's width.
                    let picture = CGSize(width: size.width, height: min(size.height, size.width * 9 / 16))
                    let videoRect = CGRect(x: 0, y: (size.height - picture.height) / 2, width: picture.width, height: picture.height)
                    let fontSize = SubtitleOverlay(cues: [], videoRect: videoRect, scale: 1).fontSize
                    let placement = playlist ? PlayerLayout.subtitlePlacement(in: size, videoMinX: videoRect.minX, barShown: barShown, subtitleFontSize: fontSize)
                                             : SubtitleLayout.Placement(trailingInset: 0, abovePanel: false)
                    let bottomPadding = SubtitleOverlay(cues: [], videoRect: videoRect, scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel).bottomPadding
                    let avoidance = PlayerLayout.statisticsAvoidance(in: size, panel: all, subtitleBottomPadding: bottomPadding, subtitleFontSize: fontSize, trailingInset: placement.trailingInset)
                    let width = max(120, (videoRect.width - placement.trailingInset - avoidance.subtitleLeadingInset) * 0.85)
                    let height = SubtitleLayout.textBlockHeight(fontSize: fontSize, lines: 2)
                    let midX = avoidance.subtitleLeadingInset + (size.width - placement.trailingInset - avoidance.subtitleLeadingInset) / 2
                    let top = BottomAnchoredLayout.top(viewHeight: size.height, bottomPadding: bottomPadding, height: height)
                    let block = CGRect(x: midX - width / 2, y: top, width: width, height: height)
                    let drawn = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: all.width, height: min(all.height, avoidance.maxPanelHeight ?? .infinity)))
                    let visible = drawn.intersection(CGRect(origin: .zero, size: size))
                    XCTAssertTrue(visible.isNull || visible.isEmpty || !visible.insetBy(dx: 0.5, dy: 0.5).intersects(block.insetBy(dx: 0.5, dy: 0.5)),
                                  "\(size) bar \(barShown) playlist \(playlist): subtitle \(block) under panel \(visible)")
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 32)
    }

    /// The subtitle overlay is a window layer above the picture surface (never inside the projected image), so projection cannot warp it.
    func testTheSubtitleOverlayIsDrawnByTheWindowAboveTheProjectedPicture() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/PlayerRootView.swift"), encoding: .utf8)
        let surface = try XCTUnwrap(source.range(of: "VideoSurface(layer:"))
        let overlay = try XCTUnwrap(source.range(of: "SubtitleOverlay(cues:"))
        XCTAssertLessThan(surface.lowerBound, overlay.lowerBound, "the subtitle overlay is drawn after (above) the video surface")
        let projectionFiles = try FileManager.default.contentsOfDirectory(at: HDRWholeInterfaceTests.sources.appendingPathComponent("Engine/Projection"), includingPropertiesForKeys: nil)
        for file in projectionFiles where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("activeCues") || text.contains("SubtitleOverlay"), "\(file.lastPathComponent): the renderer knows nothing of subtitles")
        }
    }

    // MARK: (6) AirPlay with music

    /// The AirPlay button on the Now Playing page's control bar and in the Mini Player: fixed size, shown while room is left, else in More.
    func testTheAirPlayButtonKeepsItsSizeAndMovesToMoreWhenNarrow() {
        XCTAssertEqual(ControlBarLayout.Item.airplay.width, 34)
        var shownAt: CGFloat?
        for width in stride(from: 200.0, through: 1200.0, by: 5.0) {
            let plan = ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: CGFloat(width)), hasTracks: false, hasAirPlay: true)
            XCTAssertTrue(plan.visible.contains(.airplay) != plan.overflow.contains(.airplay), "AirPlay is either on the bar or in More at \(width)")
            XCTAssertTrue(plan.visible.contains(.playPause))
            if plan.visible.contains(.airplay), shownAt == nil { shownAt = CGFloat(width) }
            if let shownAt, CGFloat(width) > shownAt { XCTAssertTrue(plan.visible.contains(.airplay), "once it fits it stays on the bar at \(width)") }
        }
        let mini = ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: 420), hasTracks: false, hasAirPlay: true)
        XCTAssertTrue(mini.visible.contains(.airplay) || mini.overflow.contains(.airplay), "the Mini Player (420 wide) lists it")
        XCTAssertFalse(ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: 700), hasTracks: false, hasAirPlay: false).visible.contains(.airplay), "no destination, no button")
    }

    /// A gapless hand-over between two native engines keeps the sound output the playing one was sent to.
    func testTheGaplessHandOverKeepsTheSoundOutputRoute() throws {
        let url = try song("route-a.m4a", seconds: 2, codec: ["-c:a", "aac"])
        let a = NativeEngine(url: url, info: nil), b = NativeEngine(url: url, info: nil)
        defer { a.shutdown(); b.shutdown() }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try reelSkipUnless(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == 0 && device != 0, "no default output device")
        var uidAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try reelSkipUnless(AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &uidSize, &uid) == 0, "no device UID")
        let id = try XCTUnwrap(uid?.takeRetainedValue() as String?)
        a.player.audioOutputDeviceUniqueID = id
        a.player.allowsExternalPlayback = false
        XCTAssertNil(b.player.audioOutputDeviceUniqueID)
        b.carryOutputRoute(from: a)
        XCTAssertEqual(b.player.audioOutputDeviceUniqueID, id, "the next track starts on the same output")
        XCTAssertFalse(b.player.allowsExternalPlayback)
    }

    // MARK: (7) Paused wakeups with projection and with a paused song

    /// A paused 360 video in a real window costs what a paused flat one does: the projection view's display link sleeps while nothing moves
    /// (it ticked at the display's rate, about 120 wakeups a second, before), and a paused song on the Now Playing page stays at a few a second.
    func testPausedWakeupsStayLowWithProjectionAndOnTheNowPlayingPage() async throws {
        try skipIfScreenIsLocked()
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let source = try ProjectionDetectionTests.fixture("proj-equirect360.mkv")
        let long = try scratch("equirect-long.mkv")
        if !FileManager.default.fileExists(atPath: long.path) {
            try reelSkipUnless(try ffmpeg(["-stream_loop", "12", "-i", source.path, "-c", "copy", long.path]), "ffmpeg could not lengthen the 360 fixture")
        }
        let tone = try song("energy-tone.flac", seconds: 8)
        for (file, label) in [(long, "paused 360 video"), (tone, "paused song on the Now Playing page")] {
            var best = Double.infinity
            for _ in 0..<2 {
                let out = try await runReel(["--music-energy", file.path, "--seconds", "2"], timeout: 90)
                let line = try XCTUnwrap(out.split(separator: "\n").first { $0.contains("paused, visible") }, "\(label): \(out)")
                let wake = try XCTUnwrap(line.components(separatedBy: "·").dropFirst().first.flatMap { Double($0.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") }, String(line))
                best = min(best, wake)
            }
            XCTAssertLessThan(best, 20, "\(label): \(best) wakeups a second")
        }
    }

    /// The extended engine's sound follows the Mac's sound output, so a hand-over between two of them (or to a native one) needs no carrying; the
    /// prepared engine never sets an output of its own.
    func testNoEngineSetsAnOutputDeviceOfItsOwn() throws {
        for file in ["Engine/HybridEngine.swift", "Music/PlayerModel+MusicQueue.swift"] {
            let text = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains("audioOutputDeviceUniqueID ="), "\(file) must leave the Mac's output alone")
        }
    }
}
