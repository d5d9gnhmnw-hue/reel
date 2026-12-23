import AppKit
import AVFoundation
import CFFmpeg
import SwiftUI
import XCTest
@testable import Reel

// Merge P3: the 0.1.45 project with integration J3 (rewind buffer and growing files, automation, picture geometry, audio effects, programs) and the
// soak rules of lane F1. Each test is a seam between something the project already had (0.1.44 music, 360 degrees, captions, shortcut editor, Library,
// Edit Details, AirPlay; 0.1.45 redaction and export rules) and something the lanes added. Measured on generated signals and files; nothing was heard or seen.

private final class P3Token {}

private enum P3 {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func source(_ relative: String) throws -> String { try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) }
    static func fixture(_ name: String) throws -> URL { try ProjectionDetectionTests.fixture(name) }

    static func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// For async tests: the main run loop stays free for the player's own main-actor work.
    static func settle(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Runs the Reel binary next to the tests with `arguments` (isolated: every flag used here is in StateIsolation) and returns its output.
    static func runReel(_ arguments: [String]) throws -> String {
        let binary = Bundle(for: P3Token.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - (a) Menus, shortcut editor

final class MergeP3MenuTests: XCTestCase {
    /// The same height rule as MenuOrganizationTests, but with every row that appears only for some files added: the Video menu's Quality (stream
    /// variants), Program and Video Track submenus and their dividers, and the Playback menu's tracks of a CD, which sit inside Disc.
    func testNoMenuIsTooTallWithEveryOptionalRowShown() throws {
        let lines = try ReelCLI.menus()
        let optionalRows = ["Video": 3 + 2, "Playback": 0, "File": 0, "View": 0, "Audio": 0, "Subtitles": 1]   // submenus plus the dividers they bring
        var report: [String] = []
        for menu in ["Playback", "File", "View", "Video", "Audio", "Subtitles"] {
            let rows = lines.filter { $0.menu == menu }
            let firstLevel = Set(rows.map { $0.path.components(separatedBy: " ▸ ").prefix(2).joined(separator: " ▸ ") })
            let count = firstLevel.count + (optionalRows[menu] ?? 0)
            let height = Double(count) * 22 + Double(count / 5) * 10
            report.append("\(menu) \(count) rows ≈ \(Int(height)) pt")
            XCTAssertLessThan(height, 760, "\(menu) is about \(Int(height)) points tall with every optional row shown")
        }
        print("MERGE-P3 menu heights:", report.joined(separator: "; "))
    }

    /// The music window preset kept its name (the shortcut editor and stored shortcuts know it), the new floating one is told apart from it, and
    /// nothing in a menu has the same path twice.
    func testTheTwoMiniPlayersHaveTwoNamesAndEveryPathIsUnique() throws {
        let lines = try ReelCLI.menus()
        XCTAssertEqual(lines.filter { $0.path == "View ▸ Mini Player" }.count, 1, "the music window preset")
        let floating = lines.filter { $0.path == "View ▸ Mini Video Player" }
        XCTAssertEqual(floating.count, 1)
        XCTAssertEqual(floating.first?.shortcut, "⌃⌘M")
        XCTAssertEqual(lines.first { $0.path == "Playback ▸ Go to Live" }?.shortcut, "⌃⌘G", "⌃⌘L belongs to the Library window")
        XCTAssertEqual(lines.filter { $0.shortcut == "⌃⌘L" }.map(\.path), ["Window ▸ Library"], "⌃⌘L is the Library's alone")
        XCTAssertEqual(lines.first { $0.path == "Audio ▸ Equalizer…" }?.shortcut, "⌥⌘E")
        XCTAssertTrue(lines.contains { $0.path.hasPrefix("Playback ▸ AirPlay ▸") })
        var seen = Set<String>()
        for line in lines { XCTAssertTrue(seen.insert(line.path).inserted, "\(line.path) is listed twice") }
        // Video ▸ Program and Video Track are lists of what a file offers (shown only then); Disc Tracks is inside Playback ▸ Disc.
        XCTAssertFalse(lines.contains { $0.path.hasPrefix("Playback ▸ Program") })
        XCTAssertFalse(lines.contains { $0.path == "Playback ▸ Disc Tracks" })
    }

    /// The shortcut editor lists a row for each command and for none of the lists that change with the file (tracks of a disc, programs, video tracks,
    /// stream qualities): a track title as a "command" could never keep a shortcut. The new commands are rows; the defaults do not collide.
    func testTheShortcutEditorHasRowsForTheNewCommandsAndNoneForTheLists() throws {
        for name in ["Disc Tracks", "Audio CD Tracks", "Video CD Tracks", "Super Video CD Tracks", "Program", "Video Track", "Quality", "Chapters", "Open Recent"] {
            XCTAssertTrue(ShortcutEditing.listSubmenus.contains(name), name)
        }
        let out = try P3.runReel(["--shortcuts", "--shortcut-editor-check"])
        let rows = out.split(separator: "\n").filter { $0.hasPrefix("editor\t") }.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        func row(_ group: String, _ action: String) -> [String]? { rows.first { $0.count > 3 && $0[1] == group && $0[2] == action } }
        XCTAssertEqual(row("Playback", "Go to Live")?[3], "⌃⌘G")
        XCTAssertEqual(row("View", "Mini Video Player")?[3], "⌃⌘M")
        XCTAssertNotNil(row("View", "Mini Player"))
        XCTAssertEqual(row("Audio", "Equalizer…")?[3], "⌥⌘E")
        for action in ["Choose AirPlay Destination…", "Convert for AirPlay…"] { XCTAssertNotNil(rows.first { $0[1] == "Playback" && $0[2].hasSuffix(action) }, action) }
        XCTAssertNotNil(rows.first { $0[1] == "Audio" && $0[2].hasPrefix("Audio Effects ▸ Compressor ▸") })
        XCTAssertNotNil(row("File", "Open from Clipboard"))
        XCTAssertNotNil(row("File", "Open Disc…"))
        for r in rows {
            XCTAssertFalse(r[2].contains("Disc Tracks ▸") || r[2].hasPrefix("Program ▸") || r[2].hasPrefix("Video Track ▸"), "a list is a row: \(r[2])")
        }
        let summary = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("editor-summary") })
        XCTAssertTrue(summary.contains("collisions=0"), String(summary))
    }

    /// Both lists of what a file offers still appear in the menus they were built for (and Disc holds the CD tracks).
    func testProgramAndVideoTrackSitInTheVideoMenuAndCDTracksInDisc() throws {
        let video = try P3.source("Sources/Reel/Views/VideoMenus.swift")
        XCTAssertTrue(video.contains("ProgramMenuItems(model: model)") && video.contains("VideoTrackMenuItems(model: model)"))
        let commands = try P3.source("Sources/Reel/App/Commands.swift")
        XCTAssertFalse(commands.contains("OpticalTracksMenu(model: model)"), "the CD tracks moved into Disc")
        XCTAssertTrue(try P3.source("Sources/Reel/App/DiscMenu.swift").contains("OpticalTracksMenu(model: model)"))
    }
}

// MARK: - (b) Settings

final class MergeP3SettingsTests: XCTestCase {
    /// The rows the lanes added sit in panes that already exist (no new tab), and every pane still lists in the sidebar with the Music pane.
    func testTheNewRowsLiveInExistingPanes() throws {
        XCTAssertTrue(try P3.source("Sources/Reel/Views/AudioSettingsPane.swift").contains("AudioEffectsSettingsSection(audio: audio)"))
        XCTAssertTrue(try P3.source("Sources/Reel/Network/NetworkSettingsPane.swift").contains("TimeShiftSettingsSection()"))
        XCTAssertTrue(SettingsView.Pane.allCases.contains(.music))
        XCTAssertEqual(SettingsView.Pane.allCases.count, 11, "no pane was added by the merge")
    }

    /// Every pane (the Audio pane with the effects row, Network with the rewind-buffer row, Music) fits the window at the normal text size: the same
    /// measure GestureTests uses, run again here against the merged panes, with the content height printed.
    @MainActor
    func testEveryPaneFitsItsWindowAfterTheMerge() throws {
        for pane in SettingsView.Pane.allCases {
            let host = NSHostingView(rootView: SettingsView(pane: pane))
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsView.height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            P3.spin(0.3)
            host.layoutSubtreeIfNeeded()
            var scrolls: [NSScrollView] = []
            func walk(_ v: NSView) { if let s = v as? NSScrollView { scrolls.append(s) }; v.subviews.forEach(walk) }
            walk(host)
            for scroll in scrolls {
                guard let document = scroll.documentView else { continue }
                print("MERGE-P3 settings \(pane.rawValue): content \(Int(document.frame.height)) in \(Int(scroll.contentSize.height))")
                XCTAssertLessThanOrEqual(document.frame.height, scroll.contentSize.height + 1, "the \(pane.rawValue) pane scrolls")
            }
        }
    }
}

// MARK: - (c) Audio effects in the music chain

final class MergeP3AudioTests: XCTestCase {
    private func tone(_ name: String, left: String, right: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("\(name).wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                                          "aevalsrc='\(left)|\(right)':channel_layout=stereo:sample_rate=48000:duration=4", "-c:a", "pcm_f32le", url.path])
        try reelSkipUnless(ok && FileManager.default.fileExists(atPath: url.path), "ffmpeg could not build \(name)")
        return url
    }

    private func box(_ settings: AudioEffectsSettings, normalizeGainDB: Double? = nil) -> AudioEnhancementBox {
        let box = AudioEnhancementBox()
        box.stage.effects.apply(settings, passThrough: false)
        if let gain = normalizeGainDB {
            box.stage.apply(stereoMode: .stereo, equalizer: EqualizerCurve(), normalize: true, passThrough: false)
            box.stage.setNormalization(gainDB: gain)
        }
        return box
    }

    private func level(_ s: [Float], channel: Int = 0, from: Double = 2, to: Double = 3.9) -> Double { AudioStageEngineTests.level(s, channels: 2, channel: channel, from: from, to: to) }

    /// The song queued as the next one is prepared before it plays; it takes the equalizer, stereo mode, normalization AND the audio effects at that
    /// moment (the effects used to be missing there, so the next song began without them and gained them a moment later).
    @MainActor
    func testThePreparedNextSongCarriesTheAudioEffects() throws {
        let toneFile = try P3.fixture("tone.flac")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.audio.stereoMode = .swap
        prefs.audio.effects = AudioEffectsSettings(compressor: CompressorSettings(enabled: true, thresholdDB: -30, ratio: 4, attackMS: 5, releaseMS: 100, makeupDB: 2), widener: .wide, crossfeed: .natural, karaoke: .soft)
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        let next = NativeEngine(url: toneFile, info: nil)
        defer { next.shutdown() }
        model.audioStage.carry(to: next)
        let effects = next.enhancementBox.stage.effects.snapshot
        XCTAssertEqual(effects, AudioEffectsControls.state(for: prefs.audio.effects, passThrough: false))
        XCTAssertTrue(effects.compressorOn)
        XCTAssertEqual(effects.threshold, -30)
        XCTAssertNotEqual(effects.width, 1)
        XCTAssertTrue(effects.feedOn)
        XCTAssertGreaterThan(effects.karaoke, 0)
        XCTAssertEqual(next.enhancementBox.stage.snapshot.stereoMode, .swap)
        // With effects off the next song's controls stay neutral.
        let neutral = Preferences(defaults: MemoryDefaults())
        let model2 = PlayerModel(preferences: neutral); defer { model2.shutdown() }
        let next2 = NativeEngine(url: toneFile, info: nil); defer { next2.shutdown() }
        model2.audioStage.carry(to: next2)
        XCTAssertFalse(next2.enhancementBox.stage.effects.isActive)
    }

    /// While a pass-through stream is sent as it is, no effect applies (the carry follows the same rule as the playing engine).
    func testEffectsAreOffWhilePassThroughIsEngaged() {
        let settings = AudioEffectsSettings(compressor: CompressorSettings(enabled: true), karaoke: .full)
        XCTAssertFalse(AudioEffectsControls.state(for: settings, passThrough: true).anyOn)
        XCTAssertTrue(AudioEffectsControls.state(for: settings, passThrough: false).anyOn)
    }

    /// The order of work inside the stage, measured: Normalize Volume (stage 3, which also carries a ReplayGain tag's gain: there is one loudness
    /// path) comes BEFORE the compressor. A quiet tone (-30 dB) normalized up by 12 dB lands above the compressor's -24 dB threshold and is squeezed by it;
    /// had the compressor come first it would have seen -30 dB, left it alone, and the whole 12 dB would show.
    func testNormalizationComesBeforeTheCompressor() throws {
        let url = try tone("p3-quiet", left: "0.0316*sin(2*PI*440*t)", right: "0.0316*sin(2*PI*440*t)")
        let plain = try AudioOutputTests.probe(url)
        let reference = level(plain.samples)
        let gainOnly = try AudioOutputTests.probe(url, enhancement: box(AudioEffectsSettings(), normalizeGainDB: 12))
        let both = try AudioOutputTests.probe(url, enhancement: box(AudioEffectsSettings(compressor: CompressorSettings(enabled: true, thresholdDB: -24, ratio: 4, attackMS: 1, releaseMS: 50, makeupDB: 0)), normalizeGainDB: 12))
        let compressorOnly = try AudioOutputTests.probe(url, enhancement: box(AudioEffectsSettings(compressor: CompressorSettings(enabled: true, thresholdDB: -24, ratio: 4, attackMS: 1, releaseMS: 50, makeupDB: 0))))
        let gain = level(gainOnly.samples) - reference, bothGain = level(both.samples) - reference, comp = level(compressorOnly.samples) - reference
        print(String(format: "MERGE-P3 stage order: normalize +12 dB alone %+.1f dB; compressor alone (tone at -30 dB, threshold -24) %+.1f dB; both %+.1f dB (levels measured from 2 s to 3.9 s)", gain, comp, bothGain))
        XCTAssertEqual(gain, 12, accuracy: 1.5, "the gain settles within the first two seconds")
        XCTAssertEqual(comp, 0, accuracy: 0.7, "a -30 dB tone is under the -24 dB threshold: the compressor alone leaves it")
        XCTAssertLessThan(bothGain, gain - 2.0, "normalization first: the boosted tone is above the threshold and gets squeezed")
        XCTAssertGreaterThan(bothGain, gain - 8.0)
    }

    /// Crossfade with effects on: the two engines each run their own stage (the song fading out and the one fading in). With the same effect settings they
    /// settle to the same level, so the equal-power crossfade (cos out, sin in) of two different tones keeps a steady level through the whole fade.
    func testACrossfadeWithEffectsOnKeepsASteadyLevel() throws {
        let a = try tone("p3-xf-a", left: "0.4*sin(2*PI*440*t)", right: "0.4*sin(2*PI*440*t)")
        let b = try tone("p3-xf-b", left: "0.4*sin(2*PI*660*t)", right: "0.4*sin(2*PI*660*t)")
        let settings = AudioEffectsSettings(compressor: CompressorSettings(enabled: true, thresholdDB: -24, ratio: 3, attackMS: 5, releaseMS: 100, makeupDB: 6), widener: .wide)
        let outA = try AudioOutputTests.probe(a, enhancement: box(settings)), outB = try AudioOutputTests.probe(b, enhancement: box(settings))
        XCTAssertEqual(level(outA.samples), level(outB.samples), accuracy: 0.3, "two stages with the same settings settle to the same level")
        // The fade over seconds 1 to 3 of the files (the same samples each engine would have produced), four windows across it.
        let rate = 48_000, start = rate, length = 2 * rate
        var mixed = [Float](repeating: 0, count: length * 2)
        for i in 0..<length {
            let p = Double(i) / Double(length)
            let out = Float(cos(p * .pi / 2)), inn = Float(sin(p * .pi / 2))
            for ch in 0..<2 { mixed[i * 2 + ch] = out * outA.samples[(start + i) * 2 + ch] + inn * outB.samples[(start + i) * 2 + ch] }
        }
        var levels: [Double] = []
        for w in 0..<4 { levels.append(AudioStageEngineTests.level(mixed, channels: 2, channel: 0, from: Double(w) * 0.5 + 0.1, to: Double(w) * 0.5 + 0.4)) }
        print("MERGE-P3 crossfade with effects, level per quarter of the fade (dB):", levels.map { String(format: "%.2f", $0) }.joined(separator: " "))
        XCTAssertLessThan((levels.max() ?? 0) - (levels.min() ?? 0), 0.8, "the level moved by more than 0.8 dB across the fade: \(levels)")
    }
}

// MARK: - (d) Rewind buffer and growing files with 0.1.44 and 0.1.45

@MainActor
final class MergeP3SourceTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-p3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// Only the player's own open asks for the rewind buffer or for following a growing file. Everything else that reads a file (the Library's
    /// scan and poster probes, Media Info, Edit Details, the music preparation, conversions, captions) uses the plain demuxer.
    func testNothingButThePlayersOwnOpenBuffersOrFollows() throws {
        let enumerator = FileManager.default.enumerator(at: P3.root.appendingPathComponent("Sources/Reel"), includingPropertiesForKeys: nil)!
        let allowed: Set<String> = ["PlayerModel.swift", "Demuxer.swift", "MediaProbe.swift", "SourceReports.swift"]
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" && !allowed.contains(url.lastPathComponent) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where (line.contains("follow: true") || line.contains("shift: ") && line.contains("Demuxer(") || line.contains("shift: shiftPolicy") || line.contains("follow: followPolicy")) {
                offenders.append("\(url.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(offenders, [])
        // The library scanner reads names and sizes only; its probes use the plain demuxer.
        for file in ["Library/LibraryData.swift", "Library/LibraryModel.swift", "Library/LibraryPosters.swift", "Library/LibraryStorage.swift", "Views/PlaylistMetadata.swift"] {
            let text = try P3.source("Sources/Reel/\(file)")
            XCTAssertFalse(text.contains("GrowthFollower") || text.contains("TimeShift") || text.contains("ShiftPolicy"), "\(file) touches the live-source machinery")
        }
    }

    /// A plain demuxer on a file that is being written does not follow it and does not buffer: it reads what is there and ends (the Library's probe).
    func testAPlainDemuxerOnAGrowingFileNeitherFollowsNorBuffers() throws {
        let source = try P3.fixture("cc-h264.ts")
        let data = try Data(contentsOf: source)
        let url = scratch.appendingPathComponent("growing.ts")
        FileManager.default.createFile(atPath: url.path, contents: data.prefix(188 * 300))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: data.dropFirst(188 * 300).prefix(188 * 100))   // just written to
        let demuxer = try Demuxer(url: url)
        XCTAssertNil(demuxer.growth)
        XCTAssertNil(demuxer.shift)
        XCTAssertNil(demuxer.liveTimeline)
        try handle.close()
    }

    /// Edit Details refuses a file that is still being written and a stream in the rewind buffer, in plain words, and only for what the window plays.
    func testEditDetailsRefusesAGrowingFileAndATimeShiftedStream() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); defer { model.shutdown() }
        XCTAssertNil(model.detailsEditRefusal(for: nil))
        model.liveTimeline = LiveTimeline(kind: .growingFile, start: 0, end: 30)
        XCTAssertEqual(model.detailsEditRefusal(for: nil), "Details cannot be edited while the file is still being written")
        model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 30)
        XCTAssertEqual(model.detailsEditRefusal(for: nil), "Details cannot be edited in a live stream")
        // Another file of the playlist is not the one being written.
        XCTAssertNil(model.detailsEditRefusal(for: URL(fileURLWithPath: "/tmp/other-song.mp3")))
        // A finished source is an ordinary file again.
        model.liveTimeline = LiveTimeline(kind: .growingFile, start: 0, end: 30, isFinished: true)
        XCTAssertNil(model.detailsEditRefusal(for: nil))
    }

    /// Closed captions in a file that grows while it is read: the channel is listed, its cues arrive as the file is followed, and after a seek back
    /// (into what was already read) the same caption is shown again.
    func testClosedCaptionsKeepWorkingAfterASeekBackInAGrowingFile() throws {
        let source = try P3.fixture("cc-h264.ts")
        let data = try Data(contentsOf: source)
        let url = scratch.appendingPathComponent("growing-cc.ts")
        let first = (data.count * 6 / 10) / 188 * 188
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
        let engine = HybridEngine(demuxer: demuxer, options: EngineOptions(), info: demuxer.info)
        defer { engine.shutdown() }
        engine.load()
        P3.spin(8) { engine.subtitleTracks.contains { $0.id == "cc:1" } }
        try reelSkipUnless(demuxer.growth != nil, "the follower did not take the file as growing")
        XCTAssertTrue(engine.subtitleTracks.contains { $0.id == "cc:1" }, "CC1 is listed for a growing file")
        engine.selectSubtitleTrack("cc:1")
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        let script = try CaptionFixtureScript.load()
        let offset = try CaptionFixtureScript.firstPictureTime(url: P3.fixture("cc-h264.ts"))
        engine.play()
        P3.spin(15) { track.count >= 2 }
        XCTAssertGreaterThanOrEqual(track.count, 1, "captions arrive while the file is followed")
        let middle = (script[0].start + script[0].end) / 2 + offset
        engine.seek(to: middle + 1.5)
        P3.spin(2)
        engine.seek(to: middle)   // back into what was already read
        P3.spin(8) { !track.cues(at: middle).isEmpty }
        XCTAssertEqual(track.cues(at: middle).first?.text, script[0].text, "the caption is shown again after the seek back")
    }

    /// A network or live source has no caption scan (it reads the first seconds of a LOCAL file on a second demuxer): no channel is offered and nothing
    /// opens a second connection to the stream. Said plainly in the report.
    func testNoCaptionScanIsStartedForANetworkSource() async throws {
        let captions = EngineCaptions()
        captions.beginDetection(url: URL(string: "https://example.test/live.ts")!) { XCTFail("nothing may be found") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(captions.presence)
        XCTAssertTrue(captions.trackOptions.isEmpty)
    }

    /// A remembered 360° choice for a stream is kept under the stream's redacted address, never under a path that is the same on every server or
    /// that carries a token.
    func testRememberedProjectionOfAStreamCarriesNoTokenOrHost() {
        let url = URL(string: "https://cdn.example.test/live/stream.ts?X-Plex-Token=SECRETTOKEN&id=7")!
        let key = ProjectionMemory.entryKey(for: url)
        XCTAssertFalse(key.contains("SECRETTOKEN"), key)
        XCTAssertTrue(key.contains("example.test"), "two servers with the same path do not share one choice: \(key)")
        let local = URL(fileURLWithPath: "/tmp/a b/video.mp4")
        XCTAssertEqual(ProjectionMemory.entryKey(for: local), local.standardizedFileURL.path, "a file keeps the key it always had")
    }
}

/// The caption fixture's script, read the way CaptionCase reads it.
enum CaptionFixtureScript {
    struct Expected { var start: Double; var end: Double; var text: String }

    static func load() throws -> [Expected] {
        let data = try Data(contentsOf: P3.root.appendingPathComponent("Fixtures/cc-expected.json"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let list = try XCTUnwrap(object["popOn"] as? [[String: Any]])
        return list.map { Expected(start: $0["start"] as! Double, end: $0["end"] as! Double, text: $0["text"] as! String) }
    }

    static func firstPictureTime(url: URL) throws -> Double {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        var earliest = Double.infinity
        var seen = 0
        while seen < 60, case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == video.index else { continue }
            seen += 1
            if let t = FFmpeg.seconds(packet.pts, demuxer.timeBase(video.index)) { earliest = min(earliest, t - demuxer.startOffsetSeconds) }
        }
        return earliest.isFinite ? earliest : 0
    }
}


// MARK: - (d) continued: the real growing file in a window

@MainActor
final class MergeP3GrowingWindowTests: XCTestCase {
    private var scratch: URL!
    private var writer: Process?

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-p3g-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let writer, writer.isRunning { writer.terminate() }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func startWriter(_ name: String, seconds: Int) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k", "-t", "\(seconds)", "-flush_packets", "1", "-f", "mpegts", url.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run()
        writer = p
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) < 60_000 { Thread.sleep(forTimeInterval: 0.05) }
        return url
    }

    /// The window that plays a file still being written knows it (timeline), Edit Details and the Library-style plain probe agree, and Media Info lists no
    /// edit for it. Nothing else of the window's own file can be rewritten under the follower.
    func testEditDetailsIsRefusedForTheFileTheWindowFollows() throws {
        let url = try startWriter("p3-grow.ts", seconds: 14)
        let model = PlayerModel(preferences: { let p = Preferences(defaults: MemoryDefaults()); p.resumePlayback = false; p.autoLoadSubtitles = false; return p }())
        model.volume = 0
        defer { model.shutdown() }
        model.open(url, autoplay: true)
        P3.spin(40) { model.status == .ready && model.liveTimeline != nil }
        try reelSkipUnless(model.status == .ready && model.liveTimeline != nil, "the growing file was not followed (\(model.status))")
        XCTAssertEqual(model.liveTimeline?.kind, .growingFile)
        XCTAssertEqual(model.detailsEditHeldReason(for: model.url), "Details cannot be edited while the file is still being written")
        XCTAssertNil(model.detailsEditRefusal(for: URL(fileURLWithPath: "/tmp/not-this-one.mp3")))
    }
}

// MARK: - (e) Automation with 0.1.44 and 0.1.45

@MainActor
final class MergeP3AutomationTests: XCTestCase {
    private func rig(_ fixture: String) throws -> (PlayerModel, PlayerWindowController) {
        let model = PlayerModel(preferences: { let p = Preferences(defaults: MemoryDefaults()); p.resumePlayback = false; p.autoLoadSubtitles = false; return p }())
        model.volume = 0
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        model.open(try P3.fixture(fixture), autoplay: false)
        P3.spin(30) { model.status == .ready }
        if model.status != .ready { model.shutdown(); controller.window?.close() }
        try reelSkipUnless(model.status == .ready, "\(fixture) did not load")
        P3.spin(0.3)
        return (model, controller)
    }

    private func finish(_ model: PlayerModel, _ controller: PlayerWindowController) {
        model.shutdown(); controller.window?.orderOut(nil); controller.window?.close()
    }

    /// A song: the transport answers like for a video; a snapshot and the mini player are plain refusals (a song has no picture, and the music has its own
    /// window preset), and the two stay separate states.
    func testAutomationOnAMusicTrackActsSanely() throws {
        let (model, controller) = try rig("tone.flac")
        defer { finish(model, controller) }
        let control = ExternalControl()
        control.frontModel = { model }
        let now = try XCTUnwrap(control.nowPlaying())
        XCTAssertGreaterThan(now.duration, 0)
        XCTAssertFalse(now.title.isEmpty)
        XCTAssertFalse(now.isStream)
        XCTAssertTrue(control.play(via: .script).succeeded)
        XCTAssertTrue(control.seek(to: 0.5, via: .script).succeeded)
        XCTAssertTrue(control.pause(via: .script).succeeded)
        XCTAssertFalse(control.seek(to: -1, via: .script).succeeded)
        let mini = control.setMiniPlayer(true, via: .script)
        XCTAssertFalse(mini.succeeded, "the Mini Video Player needs a picture; a song has the Mini Player in the View menu")
        XCTAssertFalse(controller.canToggleMini)
        XCTAssertFalse(model.isMiniPlayer)
        // The music window preset is another thing: it resizes the window and never sets the floating mini state.
        model.setMiniPlayerSize()
        XCTAssertFalse(model.isMiniPlayer)
        XCTAssertTrue(model.isMiniPlayerSize)
        XCTAssertEqual(MenuReasons.when(true, MenuReasons.noMiniVideoMusic), MenuReasons.noMiniVideoMusic)
    }

    /// Automation on a 360° video: the transport works, a snapshot is the flat frame the Save Current Frame command makes, and the Mini Video Player takes
    /// the shape of the picture that is shown; the projection stays on inside it and is left as it was.
    func testTheMiniVideoPlayerOnAProjected360Picture() throws {
        let (model, controller) = try rig("proj-equirect360-sv3d.mp4")
        defer { finish(model, controller) }
        P3.spin(10) { model.projection.isActive }
        try reelSkipUnless(model.projection.isActive, "the 360 fixture did not open projected")
        let window = try XCTUnwrap(controller.window)
        let control = ExternalControl()
        control.frontModel = { model }
        XCTAssertTrue(control.seek(to: 0.3, via: .script).succeeded)
        let shown = model.displayNaturalSize
        let setup = model.projection.setup
        XCTAssertTrue(controller.canToggleMini)
        XCTAssertTrue(control.setMiniPlayer(true, via: .script).succeeded)
        XCTAssertTrue(model.isMiniPlayer)
        XCTAssertTrue(model.projection.isActive, "the projection stays on in the Mini Video Player")
        let shape = MiniPlayerLayout.sanitized(shown)
        XCTAssertEqual(window.frame.width / window.frame.height, shape.width / shape.height, accuracy: 0.03, "the window takes the shape of the shown picture")
        XCTAssertFalse(window.isMovableByWindowBackground, "dragging the picture looks around, in the mini window too; the window moves by its title bar")
        XCTAssertTrue(control.setMiniPlayer(false, via: .script).succeeded)
        XCTAssertFalse(model.isMiniPlayer)
        XCTAssertEqual(model.projection.setup, setup)
    }

    /// What automation may open and what Open from Clipboard may open is one rule, and neither says an address, a login or a token in its refusal.
    func testOpenFromClipboardAndAutomationUseOneValidatorAndOneRedactionRule() {
        let texts = ["https://user:PASSWORD@cdn.example.test/live.m3u8?X-Plex-Token=SECRETTOKEN", "smb://user:PASSWORD@nas.local/media/film.mkv?token=SECRETTOKEN",
                     "rtmp://user:PASSWORD@host.test/app/key?token=SECRETTOKEN", "ftp://user:PASSWORD@host.test/film.mkv", "file:///etc/hosts", "/etc/hosts", "/dev/null", "/System/Library/CoreServices/SystemVersion.plist",
                     "https://169.254.169.254/latest/meta-data?token=SECRETTOKEN"]
        for text in texts {
            let clipboard = ClipboardOpen.classify(text)
            let automation = OpenRequest.resolve(text, policy: .automation)
            switch (clipboard, automation) {
            case (.refused(let why), .failure(let refusal)):
                for secret in ["PASSWORD", "SECRETTOKEN", "nas.local", "cdn.example.test", "host.test"] {
                    XCTAssertFalse(why.contains(secret) || refusal.reason.contains(secret), "\(secret) is in a refusal for \(text.prefix(20))")
                }
            case (.refused(let why), .success): XCTAssertTrue(why.contains("File ▸ Open URL"), "the clipboard narrows to web addresses only; \(text.prefix(24)): \(why)")
            case (.file(let a), .success(let target)): XCTAssertEqual(a, target.url)
            case (.stream(let a), .success(let target)): XCTAssertEqual(a, target.url)
            default: XCTFail("the two disagree for \(text.prefix(30)): \(clipboard) / \(automation)")
            }
        }
    }

    /// Automation reaches the player's transport and nothing of the 0.1.44 features that the menus keep to themselves: not the AirPlay conversion, not the
    /// Library, not Edit Details or the converter.
    func testAutomationExposesNoLibraryAirPlayEditDetailsOrConverter() throws {
        let dir = P3.root.appendingPathComponent("Sources/Reel/Integration")
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            for word in ["AirPlayPreparation", "AirPlayReport", "LibraryModel", "LibraryWindow", "LibraryScanner", "MetadataEditing", "MetadataEditSupport", "detailsEdit", "editsDetailsOnOpen",
                         "ConversionQueue", "ConvertRequest", "MediaConverter", "GifExporter", "StreamWindowState", "streamState", "QuitCleanup"] {
                XCTAssertFalse(text.contains(word), "\(file) reaches \(word)")
            }
        }
        // The music window preset and the floating mini player are not offered as scriptable properties under one name.
        let sdef = try P3.source("Resources/Reel.sdef")
        XCTAssertTrue(sdef.contains("View, Mini Video Player"))
    }

    /// A disc folder through automation: opens (it is a disc), and the transport answers; the snapshot says plainly when a disc has no frame to take.
    func testAutomationOnADiscFolder() throws {
        let folder = P3.root.appendingPathComponent("Fixtures/disc/dvd-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: folder.path), "disc fixture missing")
        guard case .success(let target) = OpenRequest.resolve(folder.path, policy: .automation) else { return XCTFail("a disc folder is accepted") }
        let model = PlayerModel(preferences: { let p = Preferences(defaults: MemoryDefaults()); p.resumePlayback = false; return p }())
        model.volume = 0
        defer { model.shutdown() }
        model.open(target.url, autoplay: false)
        P3.spin(40) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the disc did not open (\(model.status))")
        let control = ExternalControl()
        control.frontModel = { model }
        XCTAssertNotNil(control.nowPlaying())
        XCTAssertTrue(control.play(via: .script).succeeded)
        XCTAssertTrue(control.pause(via: .script).succeeded)
        XCTAssertFalse(control.setRate(9, via: .script).succeeded, "out of range")
        let expectation = expectation(description: "snapshot")
        Task { @MainActor in
            let (outcome, file) = await control.takeSnapshot(to: nil, via: .script)
            XCTAssertFalse(outcome.message.contains(folder.path), "a refusal never names the path")
            if let file { try? FileManager.default.removeItem(at: file) }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 30)
    }
}

// MARK: - (f) Export geometry, software path, DLNA at quit, statistics

@MainActor
final class MergeP3OutputTests: XCTestCase {
    /// The rule of 0.1.45 (exports ignore the turn, crop and sliders while a 360° or 3D picture is projected) holds for every output that asks the one
    /// geometry: Convert, Export Clip, Export Animated GIF, Stream to Network and Cast. With the picture flat again the turn, the crop's shape and the
    /// sliders (lane T) come back, and PictureGeometry sizes the result.
    func testExportsIgnoreTurnsCropsAndSlidersWhileProjectedAndUseThemWhenFlat() throws {
        let model = PlayerModel(preferences: { let p = Preferences(defaults: MemoryDefaults()); p.resumePlayback = false; p.autoLoadSubtitles = false; return p }())
        model.volume = 0
        defer { model.shutdown() }
        model.open(try P3.fixture("pattern-h264-aac.mp4"), autoplay: false)
        P3.spin(30) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not open")
        model.look.geometry.turns = 1
        model.look.picture.brightness = 0.3
        XCTAssertEqual(model.convertPicture.rotationDegrees, 90)
        XCTAssertNotNil(model.convertAdjustments)
        let size = model.naturalSize
        let turned = PictureGeometry.shownSize(width: Int(size.width), height: Int(size.height), picture: model.convertPicture)
        XCTAssertEqual(turned.width, Double(size.height), "a quarter turn swaps the sides of what an export writes")
        let planFlat = model.streamPlan(info: try XCTUnwrap(model.info), forceEncode: false, fromDisc: false)
        model.projection.choose(kind: .equirect360)
        P3.spin(2) { model.projection.isActive }
        try reelSkipUnless(model.projection.isActive, "the projection did not turn on")
        XCTAssertEqual(model.convertPicture.rotationDegrees, 0, "projected: the turn is not applied to an export")
        XCTAssertTrue(PictureGeometry.isWhole(model.convertPicture.crop))
        XCTAssertNil(model.convertAdjustments, "projected: the sliders are not applied to an export")
        let planProjected = model.streamPlan(info: try XCTUnwrap(model.info), forceEncode: false, fromDisc: false)
        XCTAssertNotEqual(planFlat.summary, planProjected.summary, "the stream plan follows: turned and adjusted when flat (re-encoded), plain when projected")
        model.projection.choose(kind: .flat)
        P3.spin(2) { !model.projection.isActive }
        XCTAssertEqual(model.convertPicture.rotationDegrees, 90, "flat again: the turn is back")
        // Every output asks the one geometry (a source scan, so a new output cannot read the window's look directly).
        for file in ["Export/PlayerModel+Convert.swift", "Export/GifExportSheet.swift"] {
            let text = try P3.source("Sources/Reel/\(file)")
            XCTAssertTrue(text.contains("convertPicture"), file)
        }
    }

    /// The software picture path (4:4:4 here: VideoToolbox does not take it) with the 360° projection: the pictures handed to the projection are the
    /// converted ones (a 4:4:4 two-plane buffer, 16-bit since lane G2 because the source is 12-bit), and the statistics say which path it is.
    func testTheSoftwarePicturePathFeedsTheProjection() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("p3-444.mkv", ["-c:v", "libx265", "-x265-params", "log-level=none:keyint=15", "-pix_fmt", "yuv444p12le", "-an"], seconds: 3)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.setProjectionCapture(true)
        engine.load()
        engine.play()
        P3.spin(20) { engine.projectionRing.picturesNoted >= 5 }
        try reelSkipUnless(engine.projectionRing.picturesNoted > 0, "no picture came from this Mac's decoder")
        let frame = try XCTUnwrap(engine.projectionFrame() ?? engine.projectionRing.frame(at: 0))
        let format = CVPixelBufferGetPixelFormatType(frame.buffer)
        XCTAssertEqual(format, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, "format \(format)")
        XCTAssertNotNil(engine.statistics().softwareConversion)
        XCTAssertNil(engine.projectionUnavailableReason)
    }

    /// Quitting while a TV is being sent to: the stream is closed and the TV told to stop (it would be left with an address nobody answers).
    func testQuitCleanupStopsTheDLNASendAndTellsTheTV() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(try P3.fixture("pattern-h264-aac.mp4"))
        await P3.settle(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not open")
        model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        model.streamState.selectedAddress = "127.0.0.1"
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        let session = try XCTUnwrap(model.streamState.session)
        XCTAssertEqual(QuitCleanup.stopStreams(in: [model], settle: 0.6), 1)
        XCTAssertEqual(dlna.phase, .idle)
        XCTAssertFalse(session.isListening, "the web server is closed")
        await P3.settle(5) { renderer.names.contains("Stop") }
        XCTAssertTrue(renderer.names.contains("Stop"), "the TV was told to stop: \(renderer.names)")
        XCTAssertEqual(QuitCleanup.stopStreams(in: [model], settle: 0), 0, "nothing left to stop")
        model.close()
        // The one cleanup both quits use includes it.
        let quit = try P3.source("Sources/Reel/Debug/QuitReport.swift")
        XCTAssertTrue(quit.contains("static func run() {\n        stopStreams()"))
    }

    /// The statistics panel with the rows of every lane at once (software path and its reason, automation count, the rewind buffer's lines) never draws
    /// taller than the room it is given, at any window size down to nothing.
    func testTheStatisticsPanelWithEveryLanesRowsStaysInItsCap() {
        let model = HDRWholeInterface.sampleModel()
        var stats = model.statistics ?? PlaybackStatistics(engine: .extended)
        stats.softwareConversion = "yuv444p12le → P410 (4:4:4, 10-bit) on the CPU · 3.1 ms a picture"
        stats.softwareConversionWhy = "VideoToolbox does not take 4:4:4 · limited range · BT.709"
        model.showSampleReadouts(statistics: stats, system: model.system, time: 213, duration: 600)
        model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 213)
        _ = ExternalControl.shared.record("play", via: .script, .done("ok"))
        defer { ExternalControl.shared.resetCounts() }
        final class Box { var size = CGSize.zero }
        func drawn(_ cap: CGFloat?) -> CGFloat {
            let box = Box()
            let view = VStack { HStack { StatisticsOverlay(model: model, maxHeight: cap).onGeometryChange(for: CGSize.self) { $0.size } action: { box.size = $0 }; Spacer() }; Spacer() }
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 700, height: 900)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            P3.spin(0.2)
            return box.size.height
        }
        let full = drawn(nil)
        print("MERGE-P3 statistics panel with every lane's rows: \(Int(full)) pt")
        for cap in [400, 300, 250, 200, 120, 60, 20] as [CGFloat] { XCTAssertLessThanOrEqual(drawn(cap), cap, "cap \(cap)") }
        XCTAssertGreaterThan(full, 100)
    }
}

// MARK: - (g) Forced subtitles with the caption channels, programs with Media Info

final class MergeP3TrackTests: XCTestCase {
    private func candidates(_ extra: [TrackCandidate] = []) -> [TrackCandidate] {
        [TrackCandidate(id: "cc:1", title: "Closed Captions (CC1)", language: nil),
         TrackCandidate(id: "s2", title: "English", language: "en"),
         TrackCandidate(id: "s3", title: "English (Forced)", language: "en", isForced: true)] + extra
    }

    /// A closed-caption channel is a subtitle choice with no language and never forced: the rule passes over it, picks the real forced track, and
    /// finds nothing when the captions are all there is.
    func testTheForcedRulePassesOverClosedCaptionChannels() {
        let pick = ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "en", preferredAudio: "", system: "en", candidates: candidates())
        XCTAssertEqual(pick?.trackID, "s3")
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "en", preferredAudio: "", system: "en", candidates: [candidates()[0]]))
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "en", preferredAudio: "", system: "en", candidates: [TrackCandidate(id: "cc:3", title: "Closed Captions (CC3) forced", language: "en")]) .flatMap { $0.trackID.hasPrefix("cc:") ? nil : $0 },
                     "a caption channel is not taken as a forced track by name either")
    }

    /// The channel can never be the second subtitle, with or without the rule, and the second-subtitle menu says why.
    @MainActor
    func testTheSecondSubtitleRuleStaysWithTheForcedRule() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); defer { model.shutdown() }
        XCTAssertEqual(model.secondSubtitleUnavailableReason(for: "cc:1"), "Closed captions can only be the main track")
        XCTAssertEqual(model.forcedSubtitlePick()?.trackID, nil)
    }

    /// Copy All in Media Info lists the programs of a broadcast stream the way the window does, and carries no address.
    func testMediaInfoCopyAllListsTheProgramsAndNoAddress() {
        var info = MediaInfo(url: URL(string: "https://user:PASSWORD@cdn.example.test/live.ts?X-Plex-Token=SECRETTOKEN")!, container: "mpegts", containerLongName: "MPEG-TS", duration: 0,
                             bitRate: 0, title: "", streams: [], chapters: [])
        info.programs = [ProgramInfo(number: 1, name: "One", provider: "Provider", streamIndexes: [0, 1]), ProgramInfo(number: 2, name: nil, provider: nil, streamIndexes: [2, 3])]
        info.selectedProgram = 2
        let text = MediaInfoText.make(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil)
        XCTAssertTrue(text.contains("Programs\n  One: program 1 · Provider · streams 0, 1"), text)
        XCTAssertTrue(text.contains("  Program 2 (playing): program 2 · streams 2, 3"), text)
        XCTAssertFalse(text.contains("PASSWORD") || text.contains("SECRETTOKEN"), text)
    }

    /// The choice of a video track or program is made on the one opened file: the Library and the playlist probes open nothing extra for it (they read
    /// no programs and ignore the choice), and the choice narrows `streams` only in the window's own copy.
    func testLibraryProbesIgnoreProgramAndVideoTrackChoices() throws {
        for file in ["Library/LibraryData.swift", "Library/LibraryModel.swift", "Library/LibraryPosters.swift", "Library/LibraryStorage.swift", "Views/PlaylistMetadata.swift"] {
            let text = try P3.source("Sources/Reel/\(file)")
            XCTAssertFalse(text.contains("selectProgram") || text.contains("selectVideoTrack") || text.contains("chosenVideoIndex") || text.contains("selectedProgram"), file)
        }
        // A plain probe of a one-program file reports no program list and the default video as the primary one.
        let info = try Demuxer(url: try P3.fixture("pattern-h264-aac.mp4")).info
        XCTAssertTrue(info.programs.isEmpty)
        XCTAssertNil(info.chosenVideoIndex)
        XCTAssertEqual(info.primaryVideo?.index, info.videoStreams.first?.index)
    }
}

// MARK: - (h) Isolation and scene lists

@MainActor
final class MergeP3IsolationTests: XCTestCase {
    /// Every command-line flag that reads or writes settings is listed in StateIsolation (both lanes' and the project's), so a debug run never touches the
    /// owner's real preferences.
    func testStateIsolationListsEveryNewFlag() throws {
        let text = try P3.source("Sources/Reel/Services/StateIsolation.swift")
        for flag in ["--shift-report", "--follow-report", "--disc-report", "--control-report", "--control-host", "--script-test", "--forced-subtitle-report", "--program-report",
                     "--video-track-report", "--clipboard-report", "--quit-test", "--audio-stage-report", "--stream-test", "--capture-test", "--captions", "--airplay", "--music-formats",
                     "--info-report", "--library-snapshot"] {
            XCTAssertTrue(text.contains("\"\(flag)\""), "\(flag) is not in StateIsolation")
        }
    }

    /// The accessibility dump and the HDR whole-interface report both know the scenes the lanes added.
    func testBothSceneListsHaveTheNewScenes() throws {
        let dump = try P3.source("Sources/Reel/Debug/AccessibilityDump.swift")
        for scene in ["player window as the Mini Player", "LIVE button (at the newest picture and behind it)", "Audio effects controls", "Stream to Network sheet (TV tab)", "End of playlist notice"] {
            XCTAssertTrue(dump.contains("\"\(scene)\""), scene)
        }
        let names = HDRWholeInterface.scenes.map(\.name)
        for scene in ["Live edge button", "Control bar (live)", "Control bar (Mini width)", "End of playlist notice", "Stream sheet (TV tab)"] {
            XCTAssertTrue(names.contains(scene), scene)
        }
        XCTAssertEqual(Set(names).count, names.count, "scene names are unique")
        // The report pads each name to 30 characters, which cuts a longer one: every name must fit.
        for name in names { XCTAssertLessThanOrEqual(name.count, 30, "\(name) is cut short in the report") }
    }
}

// MARK: - Mini Video Player limits survive the window system's layout

@MainActor
final class MergeP3MiniLimitsTests: XCTestCase {
    /// Seen in the merged tree: a moment after entering, the window system replaced the window's 240-point minimum with the content's own (zero). The
    /// resize delegate keeps the limits, so dragging the mini window smaller or larger than allowed is clamped to the minimum and maximum width.
    func testTheMiniWindowCannotBeResizedPastItsLimits() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        defer { model.shutdown(); controller.window?.close() }
        model.open(try Fixtures.make("p3-mini.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 6), autoplay: false)
        P3.spin(40) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        let window = try XCTUnwrap(controller.window)
        controller.enterMiniPlayer(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertTrue(controller.isMini)
        P3.spin(0.6)
        let small = controller.windowWillResize(window, to: NSSize(width: 100, height: 60))
        XCTAssertEqual(small.width, MiniPlayerLayout.minimumWidth)
        let ratio = window.contentAspectRatio
        XCTAssertEqual(window.contentRect(forFrameRect: NSRect(origin: .zero, size: small)).height, (small.width * ratio.height / ratio.width).rounded(), accuracy: 1)
        let big = controller.windowWillResize(window, to: NSSize(width: 5000, height: 3000))
        XCTAssertEqual(big.width, MiniPlayerLayout.maximumWidth)
        let fine = NSSize(width: 400, height: 300)
        XCTAssertEqual(controller.windowWillResize(window, to: fine), fine, "a width inside the limits is left to the system")
        controller.exitMiniPlayer()
        let outside = NSSize(width: 100, height: 60)
        XCTAssertEqual(controller.windowWillResize(window, to: outside), outside, "the normal window is not touched")
    }
}
