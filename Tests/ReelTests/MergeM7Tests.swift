import AppKit
import AVFoundation
import CFFmpeg
import SwiftUI
import XCTest
@testable import Reel

// Merge M7: the 0.1.46 project (Library round 2, captions round 2, spatial and 3D View modes, launch options, Media Info JSON, hunt X3) with merge P3
// (rewind buffer and growing files, automation, picture geometry, audio effects, programs, clipboard open). Each test is a place where a feature of one
// side meets a feature of the other. Measured on generated fixtures and the loopback stub; nothing was heard or seen.

private enum M7 {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func source(_ relative: String) throws -> String { try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) }
    static func fixture(_ name: String) throws -> URL {
        let url = root.appendingPathComponent("Fixtures/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "\(name) is missing")
        return url
    }
    static func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
    @MainActor static func prefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.resumePlayback = false; p.autoLoadSubtitles = false; p.queueNextEpisodes = false
        return p
    }
}

// MARK: - 1. Menus and the shortcut editor

final class MergeM7MenuTests: XCTestCase {
    /// Every item either side added is in the live menu bar exactly once, in the menu it was designed for, and no menu is taller than the screen allows
    /// with every row that appears only for some files added.
    func testEveryNewItemOfBothSidesIsThereOnceAndNoMenuIsTooTall() throws {
        let lines = try ReelCLI.menus()
        let paths = lines.map(\.path)
        let required = [
            "Video ▸ Projection ▸ 3D View ▸ Red/Cyan Glasses", "Video ▸ Projection ▸ Little Planet", "Video ▸ Projection ▸ Cubemap", "Video ▸ Projection ▸ 3D Layout ▸ Two Views (Spatial Video)",
            "Playback ▸ Sleep Timer ▸ At End of Playlist ▸ Do Nothing", "Playback ▸ Disc ▸ Choose Title…", "Playback ▸ AirPlay ▸ Choose AirPlay Destination…",
            "File ▸ Open Other ▸ From Clipboard", "File ▸ Open Disc…", "File ▸ Convert…", "Playback ▸ Recording ▸ Record from 30 Seconds Ago",
            "View ▸ Mini Player", "View ▸ Mini Video Player", "Playback ▸ Go to Live", "Window ▸ Library",
            "Audio ▸ Audio Effects ▸ Reset Audio Effects", "Audio ▸ Equalizer…", "Subtitles ▸ Export Captions…",
        ]
        for path in required { XCTAssertEqual(paths.filter { $0 == path }.count, 1, "\(path) should be in the menus once") }
        XCTAssertEqual(lines.first { $0.path == "Playback ▸ Go to Live" }?.shortcut, "⌃⌘G")
        XCTAssertEqual(lines.first { $0.path == "View ▸ Mini Video Player" }?.shortcut, "⌃⌘M")
        XCTAssertEqual(lines.first { $0.path == "Window ▸ Library" }?.shortcut, "⌃⌘L")
        XCTAssertEqual(lines.first { $0.path == "Playback ▸ AirPlay ▸ Choose AirPlay Destination…" }?.shortcut, "⌥⌘A")
        XCTAssertEqual(lines.first { $0.path == "Audio ▸ Equalizer…" }?.shortcut, "⌥⌘E")
        XCTAssertEqual(Set(paths).count, paths.count, "a menu path is listed twice")
        let keys = lines.map(\.shortcut).filter { $0 != "-" }
        XCTAssertEqual(Set(keys).count, keys.count, "two menu items share a shortcut: \(Dictionary(grouping: keys, by: { $0 }).filter { $1.count > 1 }.keys)")
        // Rows shown only for some files: Video's Quality, Program and Video Track (three submenus and their dividers), Subtitles' list of tracks.
        let optionalRows = ["Video": 3 + 2, "Playback": 0, "File": 0, "View": 0, "Audio": 0, "Subtitles": 1]
        var report: [String] = []
        for menu in ["Playback", "File", "View", "Video", "Audio", "Subtitles"] {
            let rows = lines.filter { $0.menu == menu }
            let firstLevel = Set(rows.map { $0.path.components(separatedBy: " ▸ ").prefix(2).joined(separator: " ▸ ") })
            let count = firstLevel.count + (optionalRows[menu] ?? 0)
            let height = Double(count) * 22 + Double(count / 5) * 10
            report.append("\(menu) \(count) rows ≈ \(Int(height)) pt")
            XCTAssertLessThan(height, 760, "\(menu) is about \(Int(height)) points tall with every optional row shown")
        }
        print("MERGE-M7 menu heights:", report.joined(separator: "; "))
    }

    /// The shortcut editor lists the file-dependent submenus of both sides as lists, not as commands, and the real menu bar has no default collision.
    func testTheShortcutEditorKnowsBothSidesListsAndTheDefaultsDoNotCollide() throws {
        for name in ["Open Recent", "Chapters", "Quality", "Program", "Video Track", "Disc Tracks", "Audio CD Tracks", "Video CD Tracks", "Super Video CD Tracks"] {
            XCTAssertTrue(ShortcutEditing.listSubmenus.contains(name), name)
        }
        let binary = Bundle(for: MergeM7Token.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--shortcuts", "--shortcut-editor-check"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self)
        let summary = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("editor-summary") })
        XCTAssertTrue(summary.contains("collisions=0"), String(summary))
        for row in out.split(separator: "\n") where row.hasPrefix("editor\t") {
            let cells = row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            XCTAssertFalse(cells[2].hasPrefix("Program ▸") || cells[2].hasPrefix("Video Track ▸") || cells[2].hasPrefix("Quality ▸"), "a list is a row: \(cells[2])")
        }
        for action in ["Export Captions…", "Open from Clipboard", "Mini Video Player", "Go to Live"] {
            XCTAssertTrue(out.contains("\t\(action)\t"), "\(action) is not a row of the editor")
        }
    }
}

private final class MergeM7Token {}

// MARK: - 1b. Shortcut import across both sides' commands

@MainActor
final class MergeM7ShortcutImportTests: XCTestCase {
    private var retained: [(NSMenu, ShortcutApplier)] = []
    @objc func noop(_ sender: Any?) {}

    /// A menu bar with the real titles and default keys of commands from both sides that sit near each other (the Library's ⌃⌘L, Go to Live's ⌃⌘G,
    /// the Mini Video Player's ⌃⌘M, the Equalizer's ⌥⌘E and AirPlay's ⌥⌘A).
    private func editor() -> ShortcutEditor {
        let bar = NSMenu()
        func top(_ title: String, _ items: [(String, String, NSEvent.ModifierFlags)]) {
            let menu = NSMenu(title: title)
            for (name, key, flags) in items {
                let item = NSMenuItem(title: name, action: #selector(noop(_:)), keyEquivalent: key)
                item.keyEquivalentModifierMask = flags
                item.target = self
                menu.addItem(item)
            }
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            bar.addItem(holder)
        }
        top("View", [("Go to Live", "g", [.control, .command]), ("Mini Video Player", "m", [.control, .command]), ("Mini Player", "", [])])
        top("Window", [("Library", "l", [.control, .command])])
        top("Audio", [("Equalizer…", "e", [.option, .command])])
        top("Playback", [("Choose AirPlay Destination…", "a", [.option, .command])])
        top("File", [("From Clipboard", "", []), ("Export Captions…", "", [])])
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let applier = ShortcutApplier(store: store) { bar }
        retained.append((bar, applier))
        return ShortcutEditor(store: store, applier: applier, menu: { bar })
    }

    func testImportedKeysAreCheckedAgainstTheOtherSidesCommandsAndExportKeepsOnlyChanges() throws {
        let editor = editor()
        func id(_ suffix: String) throws -> String { try XCTUnwrap(editor.shortcuts.first { $0.id.hasSuffix(suffix) }?.id, suffix) }
        let live = try id("Go to Live"), library = try id("Library"), clipboard = try id("From Clipboard"), airplay = try id("Choose AirPlay Destination…")
        let file = ShortcutOverrides.File(format: ShortcutOverrides.fileFormat, version: 1, shortcuts: [
            .init(command: library, key: "g", modifiers: ["control", "command"]),          // Go to Live holds ⌃⌘G
            .init(command: clipboard, key: "v", modifiers: ["control", "command"]),        // free
            .init(command: airplay, key: "e", modifiers: ["option", "command"]),           // the Equalizer holds ⌥⌘E
        ])
        let plan = try editor.planImport(try JSONEncoder().encode(file))
        XCTAssertEqual(plan.additions.map(\.id), [clipboard])
        XCTAssertEqual(Set(plan.conflicts.map(\.id)), [library, airplay])
        XCTAssertEqual(editor.customCount, 0, "planning changes nothing")
        _ = editor.applyImport(plan, choices: [:])
        XCTAssertEqual(editor.shortcut(live)?.binding, ShortcutBinding(key: "g", flags: [.control, .command]), "Go to Live keeps its key when the choice is mine")
        XCTAssertEqual(editor.shortcut(clipboard)?.binding, ShortcutBinding(key: "v", flags: [.control, .command]))
        let exported = try JSONDecoder().decode(ShortcutOverrides.File.self, from: try editor.exportData())
        XCTAssertEqual(exported.shortcuts.map(\.command), [clipboard], "only the changed command is exported")
    }
}

// MARK: - 2. Settings

@MainActor
final class MergeM7SettingsTests: XCTestCase {
    /// The Audio pane has the effects row (P3) and the ReplayGain row (0.1.46); the Subtitles pane has the forced-subtitle rule (P3) and the two caption
    /// switches (0.1.46); Network has the rewind buffer (P3); each is in a pane that already existed, and each pane scrolls not at all.
    func testEveryRowOfBothSidesIsInItsPaneAndNoPaneScrolls() throws {
        let audio = try M7.source("Sources/Reel/Views/AudioSettingsPane.swift")
        XCTAssertTrue(audio.contains("AudioEffectsSettingsSection(audio: audio)") && audio.contains("ReplayGainModeRow("))
        let settings = try M7.source("Sources/Reel/Views/SettingsView.swift")
        for row in ["$prefs.forcedSubtitleRule", "$prefs.captionOwnStyle", "$prefs.captionsInStreams", "$prefs.carrySeriesTranslation"] { XCTAssertTrue(settings.contains(row), row) }
        XCTAssertTrue(try M7.source("Sources/Reel/Network/NetworkSettingsPane.swift").contains("TimeShiftSettingsSection()"))
        XCTAssertEqual(SettingsView.Pane.allCases.count, 11)
        var worst = 0.0
        for pane in SettingsView.Pane.allCases {
            let host = NSHostingView(rootView: SettingsView(pane: pane))
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsView.height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            M7.spin(0.3)
            host.layoutSubtreeIfNeeded()
            var scrolls: [NSScrollView] = []
            func walk(_ v: NSView) { if let s = v as? NSScrollView { scrolls.append(s) }; v.subviews.forEach(walk) }
            walk(host)
            for scroll in scrolls {
                guard let document = scroll.documentView else { continue }
                worst = max(worst, document.frame.height - scroll.contentSize.height)
                XCTAssertLessThanOrEqual(document.frame.height, scroll.contentSize.height + 1, "the \(pane.rawValue) pane scrolls")
            }
        }
        print("MERGE-M7 settings: most content over its window by \(Int(worst)) pt (negative is room)")
    }
}

// MARK: - 3. Captions with the rewind buffer, growing files and the forced-subtitle rule

@MainActor
final class MergeM7CaptionTests: XCTestCase {
    private var server: StubServer?
    private var base: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-m7-shift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }

    override func tearDown() {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    /// Serves a fixture as a live stream with no length, at `speed` times real time, and opens it with the rewind buffer.
    private func liveEngine(_ name: String, speed: Double, loops: Int = 0) throws -> (HybridEngine, Demuxer) {
        var file = try M7.fixture(name)
        if loops > 0 { file = try repeated(file, loops: loops) }
        let data = try Data(contentsOf: file)
        let probe = try Demuxer(url: file)
        let seconds = max(1, probe.info.duration)
        let stub = try StubServer()
        server = stub
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.unknownLength = true
        behavior.chunk = 9400
        behavior.pace = 9400 / (Double(data.count) / seconds * speed)
        stub.serve("/live.ts", data: data, behavior)
        let demuxer = try Demuxer(url: stub.base("/live.ts"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        try reelSkipUnless(demuxer.shift != nil, "the stream was not taken as live")
        return (HybridEngine(demuxer: demuxer, options: EngineOptions(), info: demuxer.info), demuxer)
    }

    /// The fixture several times over as one stream: the packets are copied, nothing is encoded.
    private func repeated(_ file: URL, loops: Int) throws -> URL {
        let out = base.appendingPathComponent("long-" + file.lastPathComponent)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-y", "-stream_loop", "\(loops)", "-i", file.path, "-map", "0", "-c", "copy", "-f", "mpegts", out.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return out
    }

    /// A 608 channel and a 708 service of a live stream (found with Settings ▸ Subtitles ▸ Look for closed captions in streams) keep delivering after a
    /// seek back into the rewind buffer: the caption is there again, the picture and the clock go on, and no failure is reported.
    func testClosedCaptionsOfALiveStreamSurviveASeekBackIntoTheBuffer() throws {
        let prefs = Preferences.shared
        let saved = prefs.captionsInStreams
        defer { prefs.captionsInStreams = saved }
        prefs.captionsInStreams = true
        // Longer than the 12 s of stream the look for captions takes: a shorter one is fetched anew again and again, and its clock starts over each time.
        for (name, loops, channel, wanted) in [("cc-h264.ts", 3, "cc:1", try CaptionFixtureScript.load()[0].text), ("cc-708.ts", 1, "cc:s1", "HELLO 708 POP ON\nSECOND LINE")] {
            let (engine, _) = try liveEngine(name, speed: 3, loops: loops)
            defer { engine.shutdown() }
            engine.load()
            M7.spin(15) { engine.subtitleTracks.contains { $0.id == channel } }
            XCTAssertTrue(engine.subtitleTracks.contains { $0.id == channel }, "\(channel) was not found in the live stream of \(name)")
            engine.selectSubtitleTrack(channel)
            let track = try XCTUnwrap(engine.embeddedSubtitles)
            engine.play()
            M7.spin(25) { track.all.contains { $0.text == wanted } }
            let cue = try XCTUnwrap(track.all.first { $0.text == wanted }, "\(name): the caption never arrived")
            let middle = cue.start + 0.5   // a caption's end is open until the next one arrives
            M7.spin(25) { engine.currentTime > middle + 0.8 }
            let before = engine.currentTime
            engine.seek(to: max(0, middle - 0.5))
            M7.spin(3)
            if !engine.isPlaying { engine.play() }   // a short stream may have ended: a seek after the end leaves the player paused, as everywhere
            XCTAssertNil(engine.captions.failure, "\(name): the caption decoder failed after the seek")
            M7.spin(15) { engine.currentTime > middle + 0.2 }
            XCTAssertGreaterThan(engine.currentTime, middle, "\(name): the clock went on after the seek back (it was at \(before))")
            XCTAssertTrue(track.all.contains { $0.text == wanted && abs($0.start - cue.start) < 0.3 }, "\(name): the caption is there again")
        }
    }

    /// With the switch off (the default) nothing opens a second connection to a live stream; the rewind buffer does not change that.
    func testNoSecondConnectionToALiveStreamWithTheSwitchOff() throws {
        let prefs = Preferences.shared
        let saved = prefs.captionsInStreams
        defer { prefs.captionsInStreams = saved }
        prefs.captionsInStreams = false
        let (engine, _) = try liveEngine("cc-h264.ts", speed: 3)
        defer { engine.shutdown() }
        engine.load()
        XCTAssertNil(engine.captions.detection)
        M7.spin(2)
        XCTAssertFalse(engine.subtitleTracks.contains { $0.id.hasPrefix("cc:") })
    }

    /// A Teletext stream of a growing file is listed and keeps decoding after a seek back (the page scan reads a local file's first seconds, and
    /// the follower only extends the timeline).
    func testTeletextOfAGrowingFileSurvivesASeekBack() throws {
        let source = try M7.fixture("cc-teletext-pages.ts")
        let data = try Data(contentsOf: source)
        let url = base.appendingPathComponent("growing-teletext.ts")
        let first = (data.count * 7 / 10) / 188 * 188
        FileManager.default.createFile(atPath: url.path, contents: data.prefix(first))
        let writer = Thread {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            var offset = first
            while offset < data.count {
                let end = min(data.count, offset + 188 * 12)
                try? handle.write(contentsOf: data[offset..<end])
                offset = end
                Thread.sleep(forTimeInterval: 0.12)
            }
            try? handle.close()
        }
        let savedQuiet = GrowthFollower.quietSeconds
        GrowthFollower.quietSeconds = 1.5
        defer { GrowthFollower.quietSeconds = savedQuiet }
        writer.start()
        let demuxer = try Demuxer(url: url, follow: true)
        try reelSkipUnless(demuxer.growth != nil, "the follower did not take the file as growing")
        let engine = HybridEngine(demuxer: demuxer, options: EngineOptions(), info: demuxer.info)
        defer { engine.shutdown() }
        engine.load()
        let teletext = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") && $0.title.contains("Teletext") }, "the Teletext stream is missing from the menu")
        XCTAssertNil(teletext.disabledReason)
        engine.selectSubtitleTrack(teletext.id)
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        engine.play()
        M7.spin(20) { track.all.contains { ($0.text ?? "").contains("Hello from Teletext") } }
        XCTAssertTrue(track.all.contains { ($0.text ?? "").contains("Hello from Teletext") }, "the first page arrives while the file is followed")
        engine.seek(to: 2.0)
        M7.spin(3)
        engine.seek(to: 0.5)
        M7.spin(6) { !track.cues(at: 2.0).isEmpty }
        XCTAssertTrue(track.cues(at: 2.0).contains { ($0.text ?? "").contains("Hello from Teletext") }, "the page is shown again after the seek back")
    }

    /// The forced-subtitle rule only ever picks a stream track: not a 708 service, not a 608 channel, and not a Teletext page that is not flagged;
    /// a forced stream track still wins when it sits beside them. The second-subtitle rule keeps closed captions as the main track.
    func testTheForcedRuleLeavesCaptionChannelsAndTeletextAlone() {
        func pick(_ list: [TrackCandidate]) -> String? {
            ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "en", preferredAudio: "", system: "en", candidates: list)?.trackID
        }
        let service = TrackCandidate(id: "cc:s1", title: "Closed Captions (Service 1)", language: "eng")
        let channel = TrackCandidate(id: "cc:1", title: "Closed Captions (CC1)", language: "eng")
        let teletext = TrackCandidate(id: "s:5", title: "Teletext · page 888 · English", language: "eng")
        let forced = TrackCandidate(id: "s:6", title: "English Forced", language: "eng", isForced: true)
        XCTAssertNil(pick([service, channel, teletext]), "none of the three counts as a forced track")
        XCTAssertEqual(pick([service, channel, teletext, forced]), "s:6")
        let model = PlayerModel(preferences: M7.prefs()); defer { model.shutdown() }
        XCTAssertEqual(model.secondSubtitleUnavailableReason(for: "cc:s1"), "Closed captions can only be the main track")
    }
}

// MARK: - 3b. Caption carrying with the picture geometry, Deinterlace and the key-picture gap

final class MergeM7CarryingTests: XCTestCase {
    /// A conversion that Convert changes to a re-encode (a Deinterlace, a crop, a turn) reports the caption outcome of the encoder it will really use: a
    /// software encoder keeps the captions inside the picture, a hardware encoder drops them and asks for the sidecar.
    func testTheCaptionOutcomeFollowsTheEncoderThatGeometryAndDeinterlaceChoose() throws {
        let source = try M7.fixture("cc-h264.ts")
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("m7-x.mp4"), preset: .keepQuality)
        request.container = .mp4
        let copy = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertEqual(ConvertCaptions.videoPath(of: copy), .streamCopy)
        XCTAssertEqual(ConvertCaptions.plan(channels: [.cc(1)], info: info, convertPlan: copy).outcome, .kept)
        var sawHardware = false
        for preset in [ConvertPreset.appleHEVC, .appleH264, .smaller1080, .editing] {
            for change in ["plain", "deinterlace", "rotate"] {
                var changed = request
                changed.preset = preset
                if change == "deinterlace" { changed.deinterlace = true } else if change == "rotate" { changed.picture.rotationDegrees = 90 }
                let plan = ConvertPlanner.plan(info: info, request: changed, sourceBytes: nil)
                let path = try XCTUnwrap(ConvertCaptions.videoPath(of: plan), "\(preset) \(change)")
                XCTAssertNotEqual(path, .streamCopy, "\(preset) \(change) re-encodes the picture")
                let outcome = ConvertCaptions.plan(channels: [.cc(1)], info: info, convertPlan: plan).outcome
                switch path {
                case .hardwareEncode: XCTAssertEqual(outcome, .lostUseSidecar, "\(preset) \(change)"); sawHardware = true
                case .softwareEncode: XCTAssertNotEqual(outcome, .nothingToKeep, "\(preset) \(change)")
                case .streamCopy: break
                }
            }
        }
        XCTAssertTrue(sawHardware, "at least one preset uses the hardware encoder")
    }

    /// A video with a long wait between key pictures is converted instead of copied for a stream; the caption note then says the captions are gone
    /// (the encoder writes none), while a copy says they stay inside the picture.
    func testAKeyPictureGapTurnsACopyIntoAConversionAndTheCaptionNoteFollows() throws {
        let info = try MediaProbe.probe(try M7.fixture("cc-h264.ts"))
        let plain = StreamPlan.make(info: info)
        try reelSkipUnless(plain.video == .copy, "this fixture is not copyable as it is")
        XCTAssertTrue(plain.captionNote(hasClosedCaptions: true)?.contains("stay inside the picture") == true)
        let gap = KeyPictureGap.Result(longestGap: 40, keyPictures: 3, scannedSeconds: 120)
        let converted = StreamPlan.make(info: info, keyGap: gap)
        if case .encode(_, let reason) = converted.video { XCTAssertTrue(reason.contains("key picture"), reason) } else { XCTFail("not converted") }
        XCTAssertTrue(converted.captionNote(hasClosedCaptions: true)?.contains("hardware encoder drops them") == true)
        let small = StreamPlan.make(info: info, keyGap: KeyPictureGap.Result(longestGap: 2, keyPictures: 60, scannedSeconds: 120))
        XCTAssertEqual(small.video, .copy, "a short gap is no reason to convert")
    }
}

// MARK: - 4. Spatial video and 3D View modes with the rewind buffer, the software path, exports and the Mini Player

@MainActor
final class MergeM7SpatialTests: XCTestCase {
    /// A 3D layout (side-by-side) shown through the projection counts as projected for every export: the turn, crop and sliders of the window are not
    /// applied there, exactly as for a 360° picture, and flat again they are.
    func testExportsFollowTheProjectedRuleForA3DLayoutToo() throws {
        let model = PlayerModel(preferences: M7.prefs()); model.volume = 0
        defer { model.shutdown() }
        model.open(try M7.fixture("fp-sbs-h264.mp4"), autoplay: false)
        M7.spin(30) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not open")
        model.projection.choose(layout: .mono)
        M7.spin(2) { !model.projection.isActive }
        model.look.geometry.turns = 1
        model.look.picture.brightness = 0.3
        XCTAssertEqual(model.convertPicture.rotationDegrees, 90)
        XCTAssertNotNil(model.convertAdjustments)
        model.projection.choose(layout: .sideBySide)
        model.projection.choose(view: .anaglyphRedCyan)
        M7.spin(3) { model.projection.isActive }
        try reelSkipUnless(model.projection.isActive, "the 3D view did not turn on")
        XCTAssertEqual(model.convertPicture.rotationDegrees, 0, "3D shown: the turn is not applied to an export")
        XCTAssertTrue(PictureGeometry.isWhole(model.convertPicture.crop))
        XCTAssertNil(model.convertAdjustments)
        model.projection.choose(layout: .mono)
        M7.spin(3) { !model.projection.isActive }
        XCTAssertEqual(model.convertPicture.rotationDegrees, 90, "flat again: the turn is back")
    }

    /// The remembered 3D choice of a stream is stored under the redacted address (no token, no login) and found again under the same address.
    func testTheRememberedStereoChoiceOfAStreamHasNoSecretInItsKey() throws {
        let defaults = MemoryDefaults()
        let saved = ProjectionMemory.defaults
        ProjectionMemory.defaults = defaults
        defer { ProjectionMemory.defaults = saved }
        let url = URL(string: "https://user:hunter2@media.example.test/live/3d.m3u8?token=SECRETTOKEN123&q=hd")!
        let key = ProjectionMemory.entryKey(for: url)
        for secret in ["hunter2", "SECRETTOKEN123", "user:"] { XCTAssertFalse(key.contains(secret), key) }
        XCTAssertTrue(key.contains("media.example.test"))
        for value in (defaults.dictionary(forKey: ProjectionMemory.key) ?? [:]).keys { for secret in ["hunter2", "SECRETTOKEN123"] { XCTAssertFalse(value.contains(secret)) } }
    }

    /// The software picture path (4:4:4, which VideoToolbox does not take) hands the projection its pictures when a 3D view mode is chosen, and the
    /// statistics name the path.
    func testTheSoftwarePathFeedsA3DViewMode() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("m7-444-sbs.mkv", ["-c:v", "libx265", "-x265-params", "log-level=none:keyint=15", "-pix_fmt", "yuv444p12le", "-an"], seconds: 3)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.setProjectionCapture(true)
        engine.load()
        engine.play()
        M7.spin(20) { engine.projectionRing.picturesNoted >= 5 }
        try reelSkipUnless(engine.projectionRing.picturesNoted > 0, "no picture came from this Mac's decoder")
        XCTAssertNotNil(engine.statistics().softwareConversion)
        let frame = try XCTUnwrap(engine.projectionFrame() ?? engine.projectionRing.frame(at: 0))
        XCTAssertGreaterThan(CVPixelBufferGetWidth(frame.buffer), 0)
        XCTAssertNil(engine.projectionUnavailableReason)
    }

    /// The Mini Video Player with a picture shown through the projection (a 3D layout here): entering and leaving keep the 3D setup, and the window
    /// is in its limits.
    func testTheMiniVideoPlayerKeepsA3DSetup() throws {
        let model = PlayerModel(preferences: M7.prefs())
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        defer { model.shutdown(); controller.window?.close() }
        model.open(try M7.fixture("fp-sbs-h264.mp4"), autoplay: false)
        M7.spin(30) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not open")
        model.projection.choose(layout: .sideBySide)
        model.projection.choose(view: .leftEye)
        M7.spin(2)
        let setup = model.projection.setup
        controller.enterMiniPlayer(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertTrue(controller.isMini)
        M7.spin(0.8)
        XCTAssertEqual(model.projection.setup, setup, "entering the Mini Player changes nothing of the 3D setup")
        let window = try XCTUnwrap(controller.window)
        XCTAssertGreaterThanOrEqual(window.frame.width, MiniPlayerLayout.minimumWidth - 1)
        controller.exitMiniPlayer()
        M7.spin(0.5)
        XCTAssertFalse(controller.isMini)
        XCTAssertEqual(model.projection.setup, setup)
    }
}

// MARK: - 5. Library round 2 with the live machinery, donation and automation

@MainActor
final class MergeM7LibraryTests: XCTestCase {
    /// No file of the Library (list view, smart folders, offline folders, facts) touches the rewind buffer, the growth follower, share mounting,
    /// programs, automation or the activity donation; and the donation holds only the one file the window plays.
    func testTheLibraryNeverBuffersFollowsMountsOrDonates() throws {
        let folder = M7.root.appendingPathComponent("Sources/Reel/Library")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 10)
        let banned = ["GrowthFollower", "TimeShift", "ShiftPolicy", "ShareMount", "selectProgram", "selectVideoTrack", "chosenVideoIndex", "selectedProgram", "ExternalControl",
                      "ActivityDonation", "OpenRequest", "ReelLink", "NSUserActivity", "CSSearchableItem", "follow: true"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in banned { XCTAssertFalse(text.contains(word), "\(file.lastPathComponent) mentions \(word)") }
        }
        let donation = try M7.source("Sources/Reel/Integration/ActivityDonation.swift")
        XCTAssertFalse(donation.contains("Library"), "the donation reads the playing file only")
        XCTAssertTrue(donation.contains("url.isFileURL"), "a stream is never donated (its address could hold a login)")
    }

    /// The automation answers and the Spotlight/Handoff donation only name what the menus name: the playing file's own name, never an address with a
    /// secret and never a folder of the Library.
    func testTheDonationAndTheLinkParserRefuseWhatTheMenusWouldRedact() {
        let secret = URL(string: "https://user:hunter2@media.example.test/live.ts?token=SECRETTOKEN123")!
        XCTAssertNil(ActivityDonation.payload(url: secret, title: "x", position: 0, duration: 60, isLive: false), "a stream is not donated")
        let link = URL(string: "reel://play?url=https://user:hunter2@media.example.test/live.ts")!
        if case .failure(let refusal) = ReelLink.parse(link) {
            XCTAssertFalse(refusal.reason.contains("hunter2") || refusal.reason.contains("media.example.test"), refusal.reason)
        } else { XCTFail("a link with a login in the address must be refused") }
    }
}

// MARK: - 6. Launch options, links and the clipboard

@MainActor
final class MergeM7LaunchTests: XCTestCase {
    /// A reel:// link takes exactly three options (file, url, t): a launch option name (crop, rotate, deinterlace, no-video, no-audio, start, stop...) is
    /// refused, so a link cannot change what a window shows.
    func testALinkCannotCarryALaunchOption() {
        for option in ["crop=16:9", "rotate=90", "deinterlace=on", "no-video=1", "no-audio=1", "stop=10", "fullscreen=1", "audio-track=2"] {
            let url = URL(string: "reel://open?file=/Users/me/Movies/a.mkv&\(option)")!
            guard case .failure(let refusal) = ReelLink.parse(url, home: "/Users/me") else { return XCTFail("\(option) was accepted") }
            XCTAssertTrue(refusal.reason.contains("options Reel does not know"), refusal.reason)
        }
    }

    /// The Open from Clipboard command and automation share one validator: the same text gets the same verdict, and a crop or rotation launch option
    /// reaches the export geometry only through the window's own Video menu state (convertPicture), flat pictures only.
    func testLaunchCropAndRotateReachTheExportGeometryAndTheClipboardUsesTheOneValidator() throws {
        XCTAssertEqual(try M7.source("Sources/Reel/Services/ClipboardOpen.swift").components(separatedBy: "OpenRequest.resolve(").count - 1, 2, "both paths use the validator")
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let model = PlayerModel(preferences: M7.prefs()); model.volume = 0
        defer { model.shutdown() }
        model.open(try Fixtures.make("m7-launch.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3), autoplay: false)
        M7.spin(20) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not open")
        var options = LaunchOptions()
        options.crop = "1:1"; options.rotate = 90
        var notes: [String] = []
        model.applyLaunchVideoOptions(options, notes: &notes)
        let size = model.naturalSize
        XCTAssertEqual(model.convertPicture.rotationDegrees, 90)
        XCTAssertFalse(PictureGeometry.isWhole(model.convertPicture.crop), "the launch crop is part of the export picture")
        let shown = PictureGeometry.shownSize(width: Int(size.width), height: Int(size.height), picture: model.convertPicture)
        XCTAssertEqual(shown.width, shown.height, accuracy: 1, "a 1:1 crop shows a square, also after the quarter turn")
        XCTAssertLessThan(shown.width, Double(max(size.width, size.height)))
    }
}

// MARK: - 7. Isolation, scenes, Media Info and the log

@MainActor
final class MergeM7ReportTests: XCTestCase {
    /// Every headless flag of the project and of both sides' lanes is in StateIsolation (so a debug run never reads the owner's settings), and the two
    /// scene lists carry the scenes of both sides.
    func testFlagsAndScenesOfBothSidesAreListed() throws {
        let isolation = try M7.source("Sources/Reel/Services/StateIsolation.swift")
        for flag in ["--shift-report", "--follow-report", "--disc-report", "--control-report", "--control-host", "--forced-subtitle-report", "--program-report", "--video-track-report",
                     "--clipboard-report", "--quit-test", "--audio-stage-report", "--captions", "--teletext-report", "--export-captions", "--spatial-report", "--info-report",
                     "--library-snapshot", "--stress", "--convert", "--stream-test"] {
            XCTAssertTrue(isolation.contains("\"\(flag)\""), "\(flag) is not in StateIsolation")
        }
        let dump = try M7.source("Sources/Reel/Debug/AccessibilityDump.swift")
        for scene in ["player window as the Mini Player", "End of playlist notice", "subtitle choices with a Teletext stream", "Library window", "player window showing a closed caption", "Keyboard Shortcuts"] {
            XCTAssertTrue(dump.contains("\"\(scene)"), scene)
        }
        let names = HDRWholeInterface.scenes.map(\.name)
        for scene in ["Live edge button", "Control bar (live)", "Stream sheet (TV tab)", "Library list rows", "End of playlist notice"] { XCTAssertTrue(names.contains(scene), scene) }
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(names.count, 37)
        for name in names { XCTAssertLessThanOrEqual(name.count, 30, name) }
    }

    /// Media Info JSON lists the programs of a broadcast capture (with the one playing), the chosen picture among several, the caption services and the
    /// projection rows together, and neither it nor the text report carries an address secret.
    func testMediaInfoJSONHasProgramsVideoTrackCaptionsAndProjectionTogether() throws {
        let url = URL(fileURLWithPath: "/Users/someone/Movies/capture.ts")
        func video(_ i: Int) -> StreamInfo { var s = StreamInfo(index: i, kind: .video, codecName: "h264"); s.width = 1920; s.height = 1080; return s }
        var info = MediaInfo(url: url, container: "mpegts", containerLongName: "MPEG-TS", duration: 60, bitRate: 0, title: nil, streams: [video(0), video(1)], chapters: [])
        info.programs = [ProgramInfo(number: 1, name: "Channel One", provider: "Provider", streamIndexes: [0]), ProgramInfo(number: 2, name: nil, provider: nil, streamIndexes: [1])]
        info.selectedProgram = 2
        info.chosenVideoIndex = 1
        let json = try JSONSerialization.jsonObject(with: try MediaInfoReport.json(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil)) as? [String: Any]
        let programs = try XCTUnwrap(json?["programs"] as? [[String: Any]])
        XCTAssertEqual(programs.count, 2)
        XCTAssertEqual(programs.first { ($0["number"] as? Int) == 2 }?["playing"] as? Bool, true)
        XCTAssertEqual(programs.first { ($0["number"] as? Int) == 2 }?["title"] as? String, "Program 2")
        XCTAssertEqual((json?["playback"] as? [String: Any])?["videoTrack"] as? Int, 1)
        XCTAssertEqual((json?["streams"] as? [[String: Any]])?.count, 2)
        // A plain file has none of it.
        let plain = MediaInfo(url: url, container: "mov", containerLongName: "MOV", duration: 1, bitRate: 0, title: nil, streams: [video(0)], chapters: [])
        let plainJSON = try JSONSerialization.jsonObject(with: try MediaInfoReport.json(info: plain, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil)) as? [String: Any]
        XCTAssertNil(plainJSON?["programs"])
        XCTAssertNil((plainJSON?["playback"] as? [String: Any])?["videoTrack"])
    }

    /// Export Log without file names removes the names and paths the new lanes' code paths can put in the log (rewind-buffer folders, mounted shares,
    /// disc volumes, TV addresses), and none of their files writes a log line that names a file itself.
    func testExportLogCoversTheLinesOfTheLiveNetworkAndPictureLanes() throws {
        let now = Date()
        let samples = [
            ("FFmpeg", "[mpegts @ 0x1] Could not read '/private/var/folders/xx/T/ReelTimeShift/run-123-ABCD/seg-4.bin'"),
            ("Network", "Mounted 'smb://nas.example.test/Private Share' at /Volumes/Private Share"),
            ("FFmpeg", "[dvdnav @ 0x1] Error reading '/Volumes/PRIVATE DISC/VIDEO_TS/VTS_01_1.VOB'"),
            ("Stream", "The TV answered for http://192.168.1.77:9000/tv/Private%20Film.mp4?token=SECRETTOKEN123"),
        ]
        let lines = samples.enumerated().map { LogLine(id: $0.offset, time: now, level: .info, subsystem: $0.element.0, message: $0.element.1) }
        let text = LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: false, header: "H", now: now)
        for secret in ["SECRETTOKEN123", "ABCD", "Private Share", "PRIVATE DISC"] { XCTAssertFalse(text.contains(secret), "\(secret) leaked:\n\(text)") }
        let with = LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: true, header: "H", now: now)
        XCTAssertFalse(with.contains("SECRETTOKEN123"), "the token is hidden even when file names are kept")
        for name in ["Shift/TimeShiftBuffer.swift", "Shift/TimeShiftStore.swift", "Growth/GrowthFollower.swift", "Integration/ExternalControl.swift", "Integration/ReelServices.swift", "Integration/ActivityDonation.swift",
                     "Optical/OpticalMedia.swift", "Network/ShareMount.swift", "Stream/DLNA/DLNARenderer.swift", "Stream/KeyPictureGap.swift", "Export/PictureGeometry.swift",
                     "Services/ClipboardOpen.swift", "Player/PlayerModel+Programs.swift", "Engine/AudioEffects.swift"] {
            let source = try M7.source("Sources/Reel/\(name)")
            for line in source.split(separator: "\n") where line.contains("ReelLog.") {
                XCTAssertFalse(line.contains("url") || line.contains(".path") || line.contains("lastPathComponent"), "\(name) logs a file name: \(line)")
            }
        }
    }

    /// The lanes' preferences are read through the isolated defaults and a damaged stored value reads as the default: nothing crashes and the next
    /// save replaces it.
    func testDamagedStoredValuesOfTheNewSettingsReadAsDefaults() {
        let defaults = MemoryDefaults()
        defaults.set(Data([1, 2, 3]), forKey: "audioEffects")
        defaults.set("not a number", forKey: "timeShiftMinutes")
        defaults.set(Data([9]), forKey: "forcedSubtitleRule")
        defaults.set(Data([9]), forKey: "captionsInStreams")
        let audio = AudioSettings(defaults: defaults)
        XCTAssertEqual(audio.effects, AudioEffectsSettings())
        XCTAssertEqual(TimeShiftSettings(defaults: defaults).choice, .five)
        let prefs = Preferences(defaults: defaults)
        XCTAssertTrue(prefs.forcedSubtitleRule)
        XCTAssertFalse(prefs.captionsInStreams)
    }
}
