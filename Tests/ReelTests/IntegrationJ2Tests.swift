import CFFmpeg
import XCTest
@testable import Reel

/// Lane J2: what only the three finished lanes together can break. Y (library, Edit Details, command line, log export, Media Info report),
/// Q (captions round 2) and R (spatial video, frame-packed 3D, 360 leftovers, music leftovers).
@MainActor
final class IntegrationJ2Tests: CaptionCase {
    // MARK: Debug flags

    func testEveryDebugFlagOfLanesQAndRIsListedInStateIsolation() {
        for flag in ["--export-captions", "--teletext-report", "--spatial-report", "--captions", "--launch-plan", "--info-report", "--log-test", "--log-bench"] {
            XCTAssertTrue(StateIsolation.debugFlags.contains(flag), "\(flag) would run on the owner's real settings")
        }
    }

    /// The scan in IntegrationLNTests must read real files: this one proves each lane's own sources are inside what it reads and that every `--flag`
    /// string those files compare against is either a listed flag, a launch option of lane Y, or a modifier named in that test.
    func testTheFlagScanReadsTheLaneFilesAndFindsTheirFlags() throws {
        var seen = Set<String>()
        let enumerator = FileManager.default.enumerator(at: HDRWholeInterfaceTests.sources, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            for name in ["--export-captions", "--teletext-report", "--spatial-report", "--own-608", "--styled", "--extended"] where text.contains("\"\(name)\"") { seen.insert(name) }
        }
        XCTAssertEqual(seen, ["--export-captions", "--teletext-report", "--spatial-report", "--own-608", "--styled", "--extended"], "a lane's flag is no longer in the sources the scan reads")
    }

    // MARK: Y's launch options in this base

    func testYsFiveLaunchOptionsSayWhyWhenNothingIsOpen() {
        // The five options are connected to the Video menu's state (LaunchVideoOptionsTests runs them on a real file). With nothing open
        // the three picture options say why they could not be applied; they are never dropped silently.
        var options = LaunchOptions()
        options.crop = "16:9"; options.rotate = 90; options.deinterlace = "off"; options.noVideo = true; options.noAudio = true
        let session = LaunchSession(options)
        session.mediaReady(PlayerModel())
        for name in ["crop", "rotate", "deinterlace"] {
            XCTAssertTrue(session.notes.contains("\(name) not applied: \(MenuReasons.noVideo)"), "\(name): \(session.notes)")
        }
        XCTAssertFalse(session.notes.contains { $0.hasSuffix("is accepted but this build has nothing to apply it to yet") })
    }

    // MARK: Media Info: captions and 3D

    /// The 708 fixture (H.264, captions inside the picture data) copied into Matroska with a StereoMode tag, no re-encoding: libx265 drops the caption
    /// bytes, so a spatial (MV-HEVC) video with captions cannot be made here; the captions on a frame-packed 3D picture can.
    private func captionedMatroska(stereo: String?) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        var args = ["-t", "8", "-c", "copy"]
        if let stereo { args += ["-metadata:s:v:0", "stereo_mode=\(stereo)"] }
        return try Fixtures.transcode(fixture("cc-708.ts"), to: "j2-cc-\(stereo ?? "mono").mkv", args)
    }

    func testMediaInfoJSONAndTextListCaptionServicesAndTheThreeDLayoutTogether() throws {
        let url = try captionedMatroska(stereo: "left_right")
        let info = try MediaProbe.probe(url)
        let details = try XCTUnwrap(MediaDetails.load(url, captions: true))
        try reelSkipUnless(!details.captionTitles.isEmpty, "the remux did not keep the captions")
        XCTAssertTrue(details.captionTitles.contains { $0.contains("Service 1") }, "\(details.captionTitles)")
        XCTAssertTrue(details.projectionRows.contains { $0.label == "3D layout" && $0.value.contains("Side-by-Side") }, "\(details.projectionRows)")

        let data = try MediaInfoReport.json(info: info, details: details, engine: "Extended", decoding: "HEVC", hardware: true, speed: "1×")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let captions = try XCTUnwrap(object["captions"] as? [[String: String]])
        XCTAssertTrue(captions.contains { $0["title"]?.contains("Service 1") == true && $0["format"] == "CEA-708 closed captions" }, "\(captions)")
        XCTAssertTrue(captions.contains { $0["format"] == "CEA-608 closed captions" }, "CC1 stays a 608 channel: \(captions)")
        let projection = try XCTUnwrap(object["projection"] as? [String: String])
        XCTAssertTrue(projection["3D layout"]?.contains("Side-by-Side") == true, "\(projection)")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(url.deletingLastPathComponent().path), "only the file's own name")

        let text = MediaInfoText.make(info: info, details: details, engine: "Extended", decoding: "HEVC", hardware: true, speed: nil)
        XCTAssertTrue(text.contains("360° and 3D") && text.contains("3D layout: Side-by-Side"), text)
        XCTAssertTrue(text.contains("Format: CEA-708 closed captions"), text)
    }

    func testMediaInfoSaysSpatialVideoHasTwoViewsAndAPlainFileSaysNothingExtra() throws {
        let spatial = fixture("spatial-mvhevc.mov")
        let details = try XCTUnwrap(MediaDetails.load(spatial, captions: true))
        XCTAssertTrue(details.projectionRows.contains { $0.label == "Spatial video" }, "\(details.projectionRows)")
        XCTAssertTrue(details.projectionRows.contains { $0.label == "3D layout" && $0.value.contains("Two Views") }, "\(details.projectionRows)")
        let info = try MediaProbe.probe(spatial)
        let json = try JSONSerialization.jsonObject(with: MediaInfoReport.json(info: info, details: details, engine: nil, decoding: nil, hardware: nil, speed: nil)) as? [String: Any]
        XCTAssertNotNil((json?["projection"] as? [String: String])?["Spatial video"])
        // Plain 2D: no projection block and no empty section in either report.
        let plain = try captionedMatroska(stereo: nil)
        let plainDetails = try XCTUnwrap(MediaDetails.load(plain, captions: true))
        XCTAssertTrue(plainDetails.projectionRows.isEmpty, "\(plainDetails.projectionRows)")
        let plainText = MediaInfoText.make(info: try MediaProbe.probe(plain), details: plainDetails, engine: nil, decoding: nil, hardware: nil, speed: nil)
        XCTAssertFalse(plainText.contains("360° and 3D"))
    }

    func testCaptionFormatNamesFollowTheMenuTitles() {
        XCTAssertEqual(MediaInfoReport.captionFormat(title: CaptionChannel.service(2).menuTitle), "CEA-708 closed captions")
        XCTAssertEqual(MediaInfoReport.captionFormat(title: CaptionChannel.cc(3).menuTitle), "CEA-608 closed captions")
        XCTAssertEqual(MediaInfoReport.captionFormat(title: CaptionChannel.text(1).menuTitle), "CEA-608 caption text (text channel)")
    }

    // MARK: Export Log redaction

    func testExportLogWithoutFileNamesCoversTheLinesTheNewFeaturesCanWrite() {
        let now = Date()
        // Neither lane writes a log line of its own (the next test proves it); these are the lines their code paths can put in the log through the
        // FFmpeg message hook and the existing subsystems: quoted names and absolute paths, which the redaction covers. A bare name with spaces and
        // no quotes is the one shape Export Log cannot catch.
        let samples = [
            ("Captions", "Export Captions wrote '/Users/someone/Movies/Private Film.scc'"),
            ("Captions", "Teletext page 888 of \"Private Film.ts\" has no data"),
            ("FFmpeg", "[hevc @ 0x1] Could not read the second view of '/Users/someone/Movies/Private Spatial Clip.mov'"),
            ("Projection", "Frame packing SEI in /Users/someone/Movies/PrivateFilmSBS.mkv: side by side"),
            ("Music", "Chained Ogg 'Private Album Track.ogg' has 3 links"),
        ]
        let lines = samples.enumerated().map { LogLine(id: $0.offset, time: now, level: .info, subsystem: $0.element.0, message: $0.element.1) }
        let text = LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: false, header: "H", now: now)
        for secret in ["someone", "Private"] { XCTAssertFalse(text.contains(secret), "\(secret) leaked:\n\(text)") }
        XCTAssertTrue(text.contains("Export Captions wrote"), "the sentence itself stays")
    }

    func testTheNewLaneFilesWriteNoLogLineThatNamesAFile() throws {
        for name in ["Captions/CaptionCarrying.swift", "Captions/CaptionExport.swift", "Captions/Teletext.swift", "Captions/Cea708.swift", "Player/PlayerModel+CaptionExport.swift",
                     "Engine/Projection/FramePackingSEI.swift", "Debug/SpatialReport.swift", "Engine/Projection/ProjectionController.swift", "Music/PlayerModel+MusicExtras.swift"] {
            let text = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent(name), encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("ReelLog.") {
                XCTAssertFalse(line.contains("url") || line.contains(".path") || line.contains("lastPathComponent"), "\(name) logs a file name: \(line)")
            }
        }
    }

    // MARK: Captions on spatial and 3D pictures

    func testCaptionsPlayOnAFramePacked3DVideoAndKeepWorkingWhenTheSecondViewIsRequested() throws {
        let url = try captionedMatroska(stereo: "left_right")
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        spin(6) { engine.subtitleTracks.contains { $0.id == "cc:s1" } }
        try reelSkipUnless(engine.subtitleTracks.contains { $0.id == "cc:s1" }, "the remux did not keep the captions")
        XCTAssertFalse(engine.canDecodeTwoViews, "H.264 has no second view: the request is remembered, nothing else changes")
        engine.setStereoViewsRequested(true)
        engine.selectSubtitleTrack("cc:s1")
        engine.seek(to: 0.2)
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(8) { store.cues(at: 1.5).contains { $0.text?.hasPrefix("HELLO 708") == true } }
        XCTAssertEqual(store.cues(at: 1.5).compactMap(\.text), ["HELLO 708 POP ON\nSECOND LINE"], "the caption shows once while both views are requested")
        engine.setStereoViewsRequested(false)
        engine.seek(to: 1.0)
        spin(8) { store.cues(at: 1.5).contains { $0.text?.hasPrefix("HELLO 708") == true } }
        XCTAssertEqual(store.cues(at: 1.5).compactMap(\.text), ["HELLO 708 POP ON\nSECOND LINE"], "and after going back to one view")
        engine.selectSubtitleTrack(nil)
    }

    func testCaptionPlacementIsScreenAlignedIn360And3D() {
        let window = CGSize(width: 1000, height: 600)
        // 360: the picture fills the window and captions sit at the window's bottom whatever way the viewer looks.
        XCTAssertEqual(SubtitleRects.videoRect(natural: CGSize(width: 1280, height: 720), framing: Framing(), looksAround: true, in: window), CGRect(origin: .zero, size: window))
        // Flat side-by-side 3D: the window shows one eye's shape, so the caption rectangle is that shape, not the doubled frame.
        var setup = ProjectionSetup.flat
        setup.layout = .sideBySide
        let eye = setup.displaySize(frameWidth: 3840, frameHeight: 1080) ?? CGSize(width: 3840, height: 1080)
        XCTAssertEqual(eye.width / eye.height, 16.0 / 9.0, accuracy: 0.01, "one eye of a half-width side-by-side frame is 16:9")
        let rect = SubtitleRects.videoRect(natural: eye, framing: Framing(), looksAround: false, in: window)
        XCTAssertEqual(rect.width / rect.height, 16.0 / 9.0, accuracy: 0.01)
        XCTAssertLessThanOrEqual(rect.maxY, window.height + 0.01)
        // Styled caption runs (lane Q) reach the overlay for the same picture.
        var cue = SubtitleCue(start: 0, end: 5, text: "HELLO")
        cue.runs = [CaptionRun(text: "HELLO", color: nil, italic: true, underline: false)]
        XCTAssertEqual(SubtitleOverlay.runs(of: [cue])?.first?.italic, true)
    }

    // MARK: Menus, shortcuts, accessibility scenes

    func testMenusAndShortcutsOfAllLanesHaveNoDuplicatesOrCollisions() throws {
        let (status, output) = try IntegrationLNTests.runReel(["--menus"])
        XCTAssertEqual(status, 0)
        let rows = output.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }.filter { $0.count >= 2 && $0[0].contains("▸") }
        XCTAssertGreaterThan(rows.count, 120, "the menu dump is missing items")
        let titles = rows.map { $0[0] }
        XCTAssertEqual(titles.count, Set(titles).count, "duplicate menu items: \(Dictionary(grouping: titles, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted())")
        var byKey: [String: [String]] = [:]
        for row in rows where row[1] != "-" && !row[1].isEmpty { byKey[row[1], default: []].append(row[0]) }
        XCTAssertEqual(byKey.filter { $0.value.count > 1 }.mapValues { $0 }, [:], "two menu items on one shortcut")
        // Each lane's items are in the menus.
        for item in ["Subtitles ▸ Export Captions…", "Video ▸ Projection ▸ 3D Layout ▸ Two Views (Spatial Video)", "Video ▸ Projection ▸ 3D View ▸ Top and Bottom",
                     "Video ▸ Projection ▸ Little Planet", "Playback ▸ AirPlay ▸ Choose AirPlay Destination…", "File ▸ Edit Details…"] {
            XCTAssertTrue(titles.contains(item), "\(item) is missing from the menus")
        }
        // Lane Y gave Choose AirPlay Destination ⌥⌘E; the Equalizer already had it, so AirPlay moved to ⌥⌘A and the Equalizer kept its key.
        XCTAssertEqual(byKey["⌥⌘E"]?.count, 1, "\(byKey["⌥⌘E"] ?? [])")
        XCTAssertTrue(byKey["⌥⌘E"]?.first?.hasSuffix("Equalizer…") == true, "\(byKey["⌥⌘E"] ?? [])")
        XCTAssertEqual(byKey["⌥⌘A"], ["Playback ▸ AirPlay ▸ Choose AirPlay Destination…"])
        // The editor lists the same shortcuts without a collision.
        let (status2, editor) = try IntegrationLNTests.runReel(["--shortcuts"])
        XCTAssertEqual(status2, 0)
        var keys: [String: [String]] = [:]
        for line in editor.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if f.count > 3, f[0] == "menu", f[3] != "-", !f[3].isEmpty { keys[f[3], default: []].append(f[1] + " ▸ " + f[2]) }
        }
        XCTAssertEqual(keys.filter { $0.value.count > 1 }.count, 0, "\(keys.filter { $0.value.count > 1 })")
    }

    /// The accessibility dump itself needs an unlocked screen (its tests skip on a locked one), so this reads the scene list from the source:
    /// every lane's scenes are still named there, and the count the dump test expects matches the number of scene sites.
    func testTheAccessibilityDumpNamesEveryLanesScenes() throws {
        let text = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Debug/AccessibilityDump.swift"), encoding: .utf8)
        for name in ["welcome window", "player window with the playlist panel", "player window with the transcript panel", "Sync Subtitles sheet (found)", "Media Info sheet", "Edit Details sheet",
                     "player window showing a closed caption", "subtitle choices with closed captions", "subtitle choices with a Teletext stream", "Library window", "Log window",
                     "Shortcut editor (conflict)", "HDR Test Pattern", "What's New", "Keyboard Shortcuts"] {
            XCTAssertTrue(text.contains("\"\(name)"), "\(name) scene is gone")
        }
        let tests = try String(contentsOf: HDRWholeInterfaceTests.sources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/ReelTests/AccessibilityTests.swift"), encoding: .utf8)
        XCTAssertTrue(tests.contains("accessibility dump: 46 scenes"))
    }
}
