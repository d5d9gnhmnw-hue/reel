import CFFmpeg
import SwiftUI
import XCTest
@testable import Reel

/// Lane Q: export, keeping captions in new files, the caption's own style, and the Teletext decoder.
enum CaptionExportReasonText { static let notCaptions = PlayerModel.CaptionExportReason.notCaptions }

@MainActor
final class CaptionRoundQExportTests: CaptionCase {
    func scratch(_ name: String) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-q-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent(name)
    }

    // MARK: Export

    func testSubRipAndWebVTTTextAreExactAndEscaped() {
        let cues = [SubtitleCue(start: 1, end: 2.5, text: "A & B <i>\nsecond", bitmaps: [], canvasSize: nil),
                    SubtitleCue(start: 3, end: .infinity, text: "last", bitmaps: [], canvasSize: nil)]
        XCTAssertEqual(CaptionExport.render(cues, as: .srt),
                       "1\n00:00:01,000 --> 00:00:02,500\nA & B <i>\nsecond\n\n2\n00:00:03,000 --> 00:00:03,000\nlast\n\n".replacingOccurrences(of: "00:00:03,000\nlast", with: "00:00:03,000\nlast")
                        .replacingOccurrences(of: "--> 00:00:03,000\nlast", with: "--> \(SubtitleExport.srtTime(3 + CaptionFile.finalCaptionDuration))\nlast"))
        let vtt = CaptionExport.render(cues, as: .vtt)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.500\nA &amp; B &lt;i&gt;\nsecond\n"), vtt)
    }

    func testTypingFragmentsFoldIntoOneEntryButNewLinesAndGapsStay() {
        func cue(_ s: Double, _ e: Double, _ t: String) -> SubtitleCue { SubtitleCue(start: s, end: e, text: t, bitmaps: [], canvasSize: nil) }
        let growth = [cue(1.0, 1.2, "HEL"), cue(1.2, 1.4, "HELLO"), cue(1.4, 1.6, "HELLO WORLD"), cue(1.6, 3.0, "HELLO WORLD\nNEXT"), cue(1.8, 3.0, "HELLO WORLD\nNEXT LINE"),
                      cue(10, 11, "HELLO WORLD\nNEXT LINE AGAIN")]
        let entries = CaptionExport.entries(from: growth)
        XCTAssertEqual(entries.map(\.text), ["HELLO WORLD", "HELLO WORLD\nNEXT LINE", "HELLO WORLD\nNEXT LINE AGAIN"])
        XCTAssertEqual(entries[0].start, 1.0); XCTAssertEqual(entries[0].end, 1.6, accuracy: 0.001)
        XCTAssertEqual(CaptionExport.entries(from: [cue(1, 2, "A"), SubtitleCue.clear(at: 2)]).count, 1, "clear cues are dropped")
    }

    func testStyledExportWritesTagsOnlyWhenAsked() throws {
        let cues = try CaptionReader.read(url: fixture("cc-708.ts"), channel: .service(1)).cues
        let plain = CaptionExport.render(cues, as: .srt)
        XCTAssertFalse(plain.contains("<i>")); XCTAssertTrue(plain.contains("RED ITALIC AND PLAIN"))
        let styled = CaptionExport.render(cues, as: .srt, styled: true)
        XCTAssertTrue(styled.contains("<font color=\"#FF0000\"><i>RED ITALIC</i></font> AND PLAIN"), styled)
        XCTAssertTrue(CaptionExport.render(cues, as: .vtt, styled: true).contains("<c.red><i>RED ITALIC</i></c> AND PLAIN"))
    }

    func testExportWritesAFileFromAChannelAndFromAnSCCFile() throws {
        let target = scratch("out.srt")
        let count = try CaptionExport.export(url: fixture("cc-708.ts"), source: .channel(.service(2)), to: target)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("HOLA SERVICIO DOS"))
        let scc = fixture("cc-pop.scc")
        if FileManager.default.fileExists(atPath: scc.path) {
            let out = scratch("scc.vtt")
            XCTAssertGreaterThan(try CaptionExport.export(url: scc, source: .file(scc), to: out), 0)
            XCTAssertTrue(try String(contentsOf: out, encoding: .utf8).hasPrefix("WEBVTT"))
        }
        XCTAssertThrowsError(try CaptionExport.export(url: fixture("cc-708.ts"), source: .channel(.service(5)), to: scratch("none.srt")), "a channel with no text exports nothing")
    }

    func testExportRunsCancelledReturnsPromptlyAndReportsProgress() throws {
        var fractions: [Double] = []
        _ = try CaptionExport.collect(url: fixture("cc-708.ts"), source: .channel(.service(1)), progress: { fractions.append($0) })
        XCTAssertFalse(fractions.isEmpty); XCTAssertTrue(fractions.allSatisfy { $0 >= 0 && $0 <= 1 }); XCTAssertEqual(fractions, fractions.sorted())
        let target = scratch("never.srt")
        XCTAssertThrowsError(try CaptionExport.export(url: fixture("cc-708.ts"), source: .channel(.service(1)), to: target, isCancelled: { true })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "a cancelled export leaves no file")
    }

    func testCommandLineExportAndTheFlagsAreIsolated() throws {
        for flag in ["--export-captions", "--teletext-report", "--captions"] { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag) }
        let target = scratch("cli.srt")
        let (status, output) = try IntegrationLNTests.runReel(["--export-captions", fixture("cc-708.ts").path, target.path, "--channel", "s1"], timeout: 60)
        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(output.contains("exported 7 lines"), output)
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("ROLL ONE\nROLL TWO"))
    }

    func testMenuReasonsForExport() throws {
        let model = PlayerModel()
        XCTAssertEqual(model.captionExportUnavailableReason, MenuReasons.noVideo)
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("CaptionExportMenuItems(model: model)"))
    }

    /// Per-video memory: the service the viewer chose comes back on the next open of the same file, once the stream has been scanned (the late choice), and the export
    /// source follows the choice.
    func testChosenServiceIsRememberedPerVideoAndDrivesTheExportSource() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.rememberTracks = true; prefs.resumePlayback = false; prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        let file = fixture("cc-708.ts")
        model.open(file, autoplay: false)
        spin(10) { model.status == .ready }
        spin(8) { model.subtitleTracks.contains { $0.id == "cc:s2" } }
        XCTAssertEqual(model.captionExportUnavailableReason, CaptionExportReasonText.notCaptions, "nothing chosen yet: nothing to export")
        model.selectSubtitleTrack("cc:s2")
        XCTAssertEqual(model.captionExportSource, .channel(.service(2)))
        XCTAssertNil(model.captionExportUnavailableReason)
        model.open(file, autoplay: false)
        spin(10) { model.status == .ready }
        spin(10) { model.selectedSubtitleTrackID == "cc:s2" }
        XCTAssertEqual(model.selectedSubtitleTrackID, "cc:s2", "the remembered service came back")
        model.selectSubtitleTrack(nil)
    }

    // MARK: Keeping captions

    func testPlanTable() {
        typealias C = CaptionCarrying
        XCTAssertEqual(C.plan(sourceCarriesCaptions: false, videoCodec: "h264", outputContainer: "mp4", path: .hardwareEncode).outcome, .nothingToKeep)
        for container in ["mp4", "mov", "mkv", "ts"] { XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: container, path: .streamCopy).outcome, .kept, container) }
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "hevc", outputContainer: "mp4", path: .streamCopy).outcome, .kept)
        // Measured on this Mac (CaptionCarryingConvertTests matrix): the MPEG-2 user-data captions survive a copy into MP4 and MOV.
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "mpeg2video", outputContainer: "mp4", path: .streamCopy).outcome, .kept)
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "mpeg2video", outputContainer: "avi", path: .streamCopy).outcome, .lostUseSidecar)
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "avi", path: .streamCopy).outcome, .lostUseSidecar)
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "mp4", path: .softwareEncode(encoder: "libx264")).outcome, .kept)
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "mp4", path: .softwareEncode(encoder: "libx265")).outcome, .lostUseSidecar)
        XCTAssertEqual(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "mp4", path: .hardwareEncode).outcome, .lostUseSidecar)
        XCTAssertNotNil(C.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "mp4", path: .hardwareEncode).note)
    }

    func testStreamCopyKeepsEveryChannelInEveryContainer() throws {
        let source = fixture("cc-708.ts")
        let expected = CaptionCarrying.channels(of: source)
        XCTAssertEqual(expected, [.service(1), .service(2), .service(3), .cc(1)])
        for ext in ["mp4", "mkv", "mov", "ts"] {
            let out = scratch("copy.\(ext)")
            try CaptionCarrying.remux(input: source, output: out)
            XCTAssertTrue(CaptionCarrying.verify(output: out, expected: expected), "captions survived the copy into .\(ext): \(CaptionCarrying.channels(of: out))")
            XCTAssertEqual(texts(try CaptionReader.read(url: out, channel: .service(1)).cues).first, "HELLO 708 POP ON\nSECOND LINE", ext)
        }
        XCTAssertFalse(CaptionCarrying.verify(output: fixture("pattern-h264-aac.mkv"), expected: [.cc(1)]), "a file without captions fails the check")
    }

    func testHardwareReencodeDropsCaptionsAndTheSidecarKeepsThem() throws {
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg.path), "Homebrew ffmpeg needed to re-encode")
        let big = scratch("big.mp4")
        // 640x360 so the VideoToolbox encoder accepts it.
        let p = Process(); p.executableURL = ffmpeg
        p.arguments = ["-hide_banner", "-v", "error", "-y", "-i", fixture("cc-708.ts").path, "-map", "0:v", "-vf", "scale=640:360", "-c:v", "hevc_videotoolbox", "-t", "5", big.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0 && FileManager.default.fileExists(atPath: big.path), "this Mac's hardware encoder did not run")
        XCTAssertEqual(CaptionCarrying.channels(of: big), [], "measured: the VideoToolbox HEVC encoder writes no caption data")
        let sidecar = try XCTUnwrap(CaptionCarrying.writeSidecar(source: fixture("cc-708.ts"), beside: big))
        XCTAssertEqual(sidecar.pathExtension, "srt")
        XCTAssertTrue(try String(contentsOf: sidecar, encoding: .utf8).contains("HELLO 708 POP ON"))
        XCTAssertNil(try CaptionCarrying.writeSidecar(source: fixture("pattern-h264-aac.mkv"), beside: big), "no captions, no sidecar")
    }

    func testSoftwareX264ReencodeKeepsCaptions() throws {
        let ffmpeg = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg.path), "Homebrew ffmpeg needed to re-encode")
        let out = scratch("x264.mp4")
        let p = Process(); p.executableURL = ffmpeg
        p.arguments = ["-hide_banner", "-v", "error", "-y", "-i", fixture("cc-708.ts").path, "-map", "0:v", "-c:v", "libx264", "-t", "8", out.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "this ffmpeg has no libx264")
        XCTAssertTrue(CaptionCarrying.verify(output: out, expected: [.service(1), .cc(1)]))
    }

    func texts(_ cues: [SubtitleCue]) -> [String] { cues.filter { !$0.isClear }.compactMap(\.text) }

    // MARK: Style

    func testStyleIsOffByDefaultAndPlainTextIgnoresRuns() throws {
        XCTAssertFalse(Preferences(defaults: MemoryDefaults()).captionOwnStyle)
        XCTAssertFalse(SubtitleStyle().useCaptionStyle)
        let cue = try XCTUnwrap(try CaptionReader.read(url: fixture("cc-708.ts"), channel: .service(1)).cues.first { $0.runs != nil })
        XCTAssertEqual(SubtitleOverlay.runs(of: [cue])?.map(\.text).joined(), "RED ITALIC AND PLAIN")
        XCTAssertNil(SubtitleOverlay.runs(of: [SubtitleCue(start: 0, end: 1, text: "plain", bitmaps: [], canvasSize: nil)]), "other subtitles carry no runs")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.captionOwnStyle = true
        XCTAssertTrue(prefs.subtitleStyle.useCaptionStyle)
    }

    func testAttributedRunsKeepColorItalicAndUnderlineAndNeverBrighten() {
        let runs = [CaptionRun(text: "RED", color: .red, italic: true, underline: true), CaptionRun(text: " PLAIN")]
        let text = StyledSubtitleText.attributed(runs, fontSize: 20)
        XCTAssertEqual(String(text.characters), "RED PLAIN")
        let first = text.runs.first
        XCTAssertNotNil(first?.foregroundColor); XCTAssertEqual(first?.underlineStyle, .single); XCTAssertNotNil(first?.font)
        XCTAssertNil(text.runs.last?.foregroundColor, "uncolored text follows the viewer's own color")
        let source = (try? String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/SubtitleStyle.swift"), encoding: .utf8)) ?? ""
        XCTAssertFalse(source.contains("hdr"), "the caption's colors are plain sRGB, never boosted in HDR")
        let settings = (try? String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/SettingsView.swift"), encoding: .utf8)) ?? ""
        XCTAssertTrue(settings.contains("Use the caption's own style"))
    }

    // MARK: Teletext

    func testHammingTableAgreesWithTheParityEquationsAndCorrectsOneBit() {
        func encode(_ d: Int) -> UInt8 {
            let d1 = d & 1, d2 = (d >> 1) & 1, d3 = (d >> 2) & 1, d4 = (d >> 3) & 1
            let p1 = 1 ^ d1 ^ d3 ^ d4, p2 = 1 ^ d1 ^ d2 ^ d4, p3 = 1 ^ d1 ^ d2 ^ d3
            let p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4
            return UInt8([p1, d1, p2, d2, p3, d3, p4, d4].enumerated().reduce(0) { $0 | ($1.element << $1.offset) })
        }
        for d in 0..<16 {
            let code = encode(d)
            XCTAssertEqual(TeletextHamming.decode(code), d)
            for bit in 0..<8 { XCTAssertEqual(TeletextHamming.decode(code ^ UInt8(1 << bit)), d, "one wrong bit is corrected") }
            for a in 0..<8 { for b in (a + 1)..<8 { XCTAssertNil(TeletextHamming.decode(code ^ UInt8(1 << a) ^ UInt8(1 << b)), "two wrong bits are detected") } }
        }
    }

    func testTeletextFixtureDecodesToTheScriptedPages() throws {
        let lines = CaptionReport.teletextLines(for: fixture("cc-teletext-pages.ts"))
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture("cc-teletext-pages-expected.json"))) as? [String: Any])
        XCTAssertTrue(lines.contains("page: 888"), "\(lines)")
        let cues = try XCTUnwrap(expected["cues"] as? [[String: Any]])
        for cue in cues {
            let text = (cue["text"] as! String).replacingOccurrences(of: "\n", with: " / ")
            XCTAssertTrue(lines.contains { $0.hasSuffix(text) && $0.contains(String(format: "%8.3f", cue["start"] as! Double)) }, "\(text) missing in \(lines)")
        }
        XCTAssertFalse(lines.contains { $0.contains("OTHER PAGE") }, "another page of the stream must not show")
    }

    func testTeletextThroughTheEngineShowsTheSubtitleStream() throws {
        let engine = try HybridEngine(url: fixture("cc-teletext-pages.ts"), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") })
        XCTAssertNil(track.disabledReason)
        engine.selectSubtitleTrack(track.id)
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(10) { store.count >= 3 }
        XCTAssertEqual(store.cues(at: 2.0).compactMap(\.text), ["Hello from Teletext\nsecond line"])
        XCTAssertTrue(store.cues(at: 3.5).isEmpty, "the erased page shows nothing")
        XCTAssertEqual(store.cues(at: 5.0).compactMap(\.text), ["Große ÄÖÜ äöü"])
    }

    func testTeletextDamageNeverCrashesAndParityErrorsAreCounted() {
        let decoder = TeletextDecoder(page: TeletextPageSelection(magazine: 8, page: 0x88))
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt8 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) }
        for round in 0..<3000 {
            var packet: [UInt8] = [0x10]
            for _ in 0..<(1 + round % 4) {
                packet += [0x03, UInt8(round % 7 == 0 ? Int(next()) : 0x2C)] + (0..<44).map { $0 == 1 ? (round % 3 == 0 ? 0xE4 : next()) : next() }
            }
            if round % 5 == 0 { packet.removeLast(Int(next()) % packet.count) }
            _ = packet.withUnsafeBufferPointer { decoder.decode(packet: $0, at: Double(round) / 10) }
        }
        _ = decoder.finish(at: 400)
        XCTAssertGreaterThan(decoder.statistics.hammingErrors, 0)
    }

    func testTeletextSelectionFromTheDescriptor() {
        XCTAssertEqual(TeletextPageSelection.firstSubtitlePage(inDescriptor: [0x10, 0x88]), TeletextPageSelection(magazine: 8, page: 0x88))
        XCTAssertEqual(TeletextPageSelection.firstSubtitlePage(inDescriptor: [0x09, 0x00, 0x11, 0x77]), TeletextPageSelection(magazine: 1, page: 0x77), "the initial page entry is skipped")
        XCTAssertNil(TeletextPageSelection.firstSubtitlePage(inDescriptor: [0x09, 0x00]))
        XCTAssertNil(TeletextPageSelection.firstSubtitlePage(inDescriptor: []))
    }
}
