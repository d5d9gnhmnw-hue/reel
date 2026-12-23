import AppKit
import AVFoundation
import CFFmpeg
import CoreImage
import CoreMedia
import SwiftUI
import XCTest
@testable import Reel

/// Bug hunt 14 (0.1.15). The playlist panel in a small window: it must keep room for rows, whether or not a cue shows.
@MainActor
final class BugHunt14PlaylistPanelTests: XCTestCase {
    /// The layout area starts under the 32 pt title bar (measured: a 320 pt window has a 288 pt contentLayoutRect).
    private static let titleBar: CGFloat = 32

    private func video(in size: CGSize, aspect: Double = 16.0 / 9) -> CGRect {
        let fitted = min(size.width, size.height * aspect)
        return CGRect(x: (size.width - fitted) / 2, y: (size.height - fitted / aspect) / 2, width: fitted, height: fitted / aspect)
    }

    private func textHeight(lines: Int, fontSize: CGFloat) -> CGFloat {
        let text = Array(repeating: "Reel plays everything.", count: lines).joined(separator: "\n")
        let host = NSHostingView(rootView: StyledSubtitleText(text: text, fontSize: fontSize, style: SubtitleStyle()))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        return host.fittingSize.height
    }

    private struct Result {
        var panel: CGRect
        var placement: SubtitleLayout.Placement
        var overlay: SubtitleOverlay
        var panelPadding: CGFloat
    }

    private func layout(_ size: CGSize, barShown: Bool) -> Result {
        let rect = video(in: size)
        let probe = SubtitleOverlay(cues: [], videoRect: rect, scale: 1)
        let placement = PlayerLayout.subtitlePlacement(in: size, videoMinX: rect.minX, barShown: barShown, subtitleFontSize: probe.fontSize)
        let overlay = SubtitleOverlay(cues: [], videoRect: rect, scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0,
                                      trailingInset: placement.trailingInset, abovePanel: placement.abovePanel)
        let pad = PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize, subtitlesAbovePanel: placement.abovePanel)
        return Result(panel: PlayerLayout.panelFrame(in: size, bottomPadding: pad), placement: placement, overlay: overlay, panelPadding: pad)
    }

    /// 480 x 320 is the reported case: the panel showed only its header and footer.
    func testPanelKeepsTwoFullRowsInAnyWindowFrom320PointsUp() {
        for width in [480.0, 520.0, 640.0, 960.0] {
            for height in [320.0, 340.0, 360.0, 420.0, 540.0] {
                for barShown in [true, false] {
                    let size = CGSize(width: width, height: height - Self.titleBar)
                    let r = layout(size, barShown: barShown)
                    XCTAssertGreaterThanOrEqual(r.panel.height, PlayerLayout.panelMinimumHeight - 0.5, "\(size), bar \(barShown): panel is \(r.panel.height) pt tall")
                }
            }
        }
    }

    func testPanelNeverReachesTheControlBar() {
        for width in [480.0, 520.0, 640.0, 960.0] {
            for height in [270.0, 320.0, 360.0, 420.0, 540.0] {
                let size = CGSize(width: width, height: height - Self.titleBar)
                guard !PlayerLayout.insetsControls(in: size) else { continue }
                let r = layout(size, barShown: true)
                XCTAssertLessThanOrEqual(r.panel.maxY, size.height - ControlBarLayout.barHeightAboveBottom + 0.5, "\(size): panel ends at \(r.panel.maxY), bar starts at \(size.height - ControlBarLayout.barHeightAboveBottom)")
            }
        }
    }

    func testSmallestWindowStillShowsAListArea() {
        for size in [CGSize(width: 480, height: 270 - Self.titleBar), CGSize(width: 480, height: 300 - Self.titleBar)] {
            let r = layout(size, barShown: true)
            let listArea = r.panel.height - PlaylistPanel.headerHeight - PlaylistPanel.footerHeight
            XCTAssertGreaterThanOrEqual(listArea, PlaylistRow.height - 4, "\(size): \(listArea) pt for the rows")
        }
    }

    func testSubtitleNeverCoversThePanelOrItsFooter() {
        for width in [480.0, 520.0, 560.0, 640.0] {
            for height in [270.0, 320.0, 360.0, 380.0, 420.0, 540.0] {
                for barShown in [true, false] {
                    let size = CGSize(width: width, height: height - Self.titleBar)
                    let r = layout(size, barShown: barShown)
                    let lineCounts = [1, 2]
                    for lines in lineCounts {
                        let block = textHeight(lines: lines, fontSize: r.overlay.fontSize)
                        let textTop = r.overlay.bottomPadding + block
                        if r.placement.abovePanel {
                            XCTAssertLessThanOrEqual(textTop, r.panelPadding + 0.5, "\(lines) lines in \(size), bar \(barShown): text reaches \(textTop), panel ends \(r.panelPadding)")
                        } else if r.placement.trailingInset > 0 {
                            // Beside the panel: the text's free width ends where the panel (12 pt margin) begins.
                            XCTAssertGreaterThanOrEqual(r.placement.trailingInset, r.panel.width + 12, "\(size)")
                        }
                        if barShown {
                            XCTAssertGreaterThanOrEqual(r.overlay.bottomPadding, ControlBarLayout.barHeightAboveBottom, "text above the bar in \(size)")
                        }
                    }
                }
            }
        }
    }

    func testRoomyWindowsKeepTheOldSubtitleAbovePanelPlacement() {
        // 480 x 420 has room for the panel with two rows and a two-line cue above the bar.
        let r = layout(CGSize(width: 480, height: 420 - Self.titleBar), barShown: true)
        XCTAssertTrue(r.placement.abovePanel)
        // Wide windows still put the text beside the panel.
        let wide = layout(CGSize(width: 960, height: 540 - Self.titleBar), barShown: true)
        XCTAssertFalse(wide.placement.abovePanel)
        XCTAssertEqual(wide.placement.trailingInset, PlaylistPanel.width + 24)
    }

    func testPanelKeepsItsUsualTopEdgeWhenThereIsRoom() {
        let size = CGSize(width: 960, height: 540 - Self.titleBar)
        XCTAssertEqual(PlayerLayout.panelFrame(in: size, bottomPadding: PlayerLayout.panelBottomPadding(in: size, barShown: true)).minY, 44)
    }

    func testMinimumPanelHeightIsHeaderFooterDividersAndTwoRows() {
        XCTAssertEqual(PlayerLayout.panelMinimumHeight, PlaylistPanel.headerHeight + PlaylistPanel.footerHeight + 2 * PlaylistRow.height + 2)
    }
}

/// Seek then Play right away on a native file that has played to its end. `--decode-test` on a 4 s file showed the
/// clock landing near 1 s instead of the 2.4 s target in 7 of 12 runs (0 of 12 after the fix).
final class BugHunt14NativeEndTests: XCTestCase {
    func testPlayAtTheEndStartsOverOnlyWhenNoSeekIsOnItsWay() {
        XCTAssertTrue(NativeEngine.playStartsOver(pendingSeek: nil, current: 4.0, duration: 4.0))
        XCTAssertTrue(NativeEngine.playStartsOver(pendingSeek: nil, current: 3.97, duration: 4.0))
        XCTAssertFalse(NativeEngine.playStartsOver(pendingSeek: 2.4, current: 4.0, duration: 4.0), "the seek to 2.4 must not be thrown away")
        XCTAssertTrue(NativeEngine.playStartsOver(pendingSeek: 4.0, current: 1.0, duration: 4.0), "a seek to the end then Play starts over")
        XCTAssertFalse(NativeEngine.playStartsOver(pendingSeek: nil, current: 1.0, duration: 4.0))
        XCTAssertFalse(NativeEngine.playStartsOver(pendingSeek: nil, current: 0, duration: 0))
    }
}

/// An FLV written without a keyframe index (what ffmpeg makes by default) has nothing to seek by: a seek to the start
/// landed on a later keyframe, so playback and every replay skipped the first second or more of the file.
final class BugHunt14FlvStartTests: XCTestCase {
    func testSeekToTheStartOfAnUnindexedFlvReturnsTheFirstFrame() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh14-unindexed.flv", ["-c:v", "flv", "-g", "12", "-c:a", "libmp3lame"], seconds: 4)
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let base = demuxer.timeBase(video.index)
        func firstVideoSeconds() -> Double? {
            for _ in 0..<500 {
                guard case .packet(let p) = demuxer.readPacket() else { return nil }
                if p.streamIndex == video.index { return Double(p.pts) * Double(base.num) / Double(base.den) - demuxer.startOffsetSeconds }
            }
            return nil
        }
        // Read ahead first so the demuxer is mid-file, as it is after playing for a while.
        for _ in 0..<80 { _ = demuxer.readPacket() }
        try demuxer.seek(to: 0)
        let first = try XCTUnwrap(firstVideoSeconds())
        XCTAssertLessThan(first, 0.1, "seek(0) resumed at \(first) s")
        try demuxer.seek(to: 1.0)
        let mid = try XCTUnwrap(firstVideoSeconds())
        XCTAssertLessThanOrEqual(mid, 1.0 + 0.001)
        XCTAssertGreaterThan(mid, 0.5)
    }
}

/// Subtitle files in awkward shapes. Written against `SubtitleFile.load` and `SubtitleTrack`, the way the player uses them.
final class BugHunt14SubtitleTests: XCTestCase {
    private func write(_ name: String, _ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("bh14-\(UUID().uuidString.prefix(6))-\(name)")
        try data.write(to: url)
        return url
    }

    private func load(_ name: String, _ text: String) throws -> [SubtitleCue] {
        try SubtitleFile.load(write(name, Data(text.utf8)))
    }

    private func track(_ cues: [SubtitleCue]) -> SubtitleTrack { let t = SubtitleTrack(); t.add(cues); return t }

    func testZeroAndNegativeLengthCuesDoNotStayOnScreen() throws {
        let cues = try load("zero.srt", "1\n00:00:01,000 --> 00:00:01,000\nzero length\n\n2\n00:00:05,000 --> 00:00:04,000\nnegative\n\n3\n00:00:20,000 --> 00:00:21,000\nnormal\n\n")
        let t = track(cues)
        for cue in cues { XCTAssertLessThan(cue.end, .infinity, "\(cue.text ?? "") never ends"); XCTAssertGreaterThanOrEqual(cue.end, cue.start) }
        XCTAssertFalse(t.cues(at: 12).contains { $0.text == "zero length" }, "a zero-length cue is still showing 11 s later")
        XCTAssertFalse(t.cues(at: 22).contains { $0.text == "negative" }, "a backwards cue outlives the cue that follows it")
        XCTAssertEqual(t.cues(at: 20.5).compactMap(\.text), ["normal"])
    }

    func testOverlappingCuesAreShownTogetherInOrder() throws {
        let cues = try load("overlap.srt", "1\n00:00:01,000 --> 00:00:05,000\nfirst\n\n2\n00:00:02,000 --> 00:00:03,000\nsecond\n\n3\n00:00:02,500 --> 00:00:06,000\nthird\n\n")
        let t = track(cues)
        XCTAssertEqual(t.cues(at: 2.7).compactMap(\.text), ["first", "second", "third"])
        XCTAssertEqual(t.cues(at: 4).compactMap(\.text), ["first", "third"])
        XCTAssertEqual(t.cues(at: 5.5).compactMap(\.text), ["third"])
    }

    func testCuePastTheEndOfTheFileIsHarmless() throws {
        let cues = try load("late.srt", "1\n00:00:01,000 --> 00:00:02,000\nearly\n\n2\n99:59:59,000 --> 99:59:59,500\nway later\n\n")
        let t = track(cues)
        XCTAssertEqual(t.cues(at: 1.5).compactMap(\.text), ["early"])
        XCTAssertEqual(t.cues(at: 10).count, 0)
    }

    func testHundredThousandCuesLoadAndLookUpFast() throws {
        var text = ""
        text.reserveCapacity(8_000_000)
        for i in 0..<100_000 {
            let s = Double(i) * 0.5
            func stamp(_ t: Double) -> String { String(format: "%02d:%02d:%02d,%03d", Int(t) / 3600, Int(t) / 60 % 60, Int(t) % 60, Int((t - floor(t)) * 1000)) }
            text += "\(i + 1)\n\(stamp(s)) --> \(stamp(s + 0.4))\nLine number \(i)\n\n"
        }
        let url = try write("huge.srt", Data(text.utf8))
        let started = Date()
        let cues = try SubtitleFile.load(url)
        let loaded = Date().timeIntervalSince(started)
        XCTAssertEqual(cues.count, 100_000)
        XCTAssertLessThan(loaded, 8, "loading took \(loaded) s")
        let t = SubtitleTrack()
        let addStart = Date()
        t.add(cues)
        XCTAssertLessThan(Date().timeIntervalSince(addStart), 3, "adding the cues took \(Date().timeIntervalSince(addStart)) s")
        let lookup = Date()
        for i in 0..<2000 { _ = t.cues(at: Double(i) * 25.1) }
        XCTAssertLessThan(Date().timeIntervalSince(lookup), 0.5)
        XCTAssertEqual(t.cues(at: 1000.1).compactMap(\.text), ["Line number 2000"])
    }

    func testUTF16WithByteOrderMarkLoads() throws {
        let body = "1\n00:00:01,000 --> 00:00:02,000\nCafé — naïve ☃\n\n"
        var le = Data([0xFF, 0xFE]); le.append(body.data(using: .utf16LittleEndian)!)
        var be = Data([0xFE, 0xFF]); be.append(body.data(using: .utf16BigEndian)!)
        for (name, data) in [("le.srt", le), ("be.srt", be)] {
            let cues = try SubtitleFile.load(write(name, data))
            XCTAssertEqual(cues.first?.text, "Café — naïve ☃", name)
        }
    }

    func testLatin1FileKeepsItsAccents() throws {
        let data = "1\n00:00:01,000 --> 00:00:02,000\nCafé crème\n\n".data(using: .isoLatin1)!
        XCTAssertEqual(try SubtitleFile.load(write("latin.srt", data)).first?.text, "Café crème")
    }

    /// A UTF-8 file with a single stray byte (a bad paste) must not turn every other line into mojibake.
    func testOneBrokenUTF8ByteDoesNotRuinTheRestOfTheFile() throws {
        var data = Data("1\n00:00:01,000 --> 00:00:02,000\nПривет, мир\n\n2\n00:00:03,000 --> 00:00:04,000\nCafé crème\n\n3\n00:00:05,000 --> 00:00:06,000\nbad ".utf8)
        data.append(0xFF)
        data.append(Data(" byte\n\n".utf8))
        let cues = try SubtitleFile.load(write("stray.srt", data))
        XCTAssertEqual(cues.count, 3)
        XCTAssertEqual(cues.first?.text, "Привет, мир")
        XCTAssertEqual(cues.dropFirst().first?.text, "Café crème")
    }

    func testRightToLeftTextArrivesIntact() throws {
        let cues = try load("rtl.srt", "1\n00:00:01,000 --> 00:00:02,000\nשלום עולם\n\n2\n00:00:03,000 --> 00:00:04,000\nمرحبا بالعالم 123\n\n")
        XCTAssertEqual(cues.compactMap(\.text), ["שלום עולם", "مرحبا بالعالم 123"])
    }

    func testAssOverrideTagsNeverReachTheScreen() {
        let lines = [
            "0,0,Default,,0,0,0,,{\\an8}Top line",
            "0,0,Default,,0,0,0,,{\\fad(200,200)\\pos(320,50)\\c&H00FFFF&}Colored{\\r} and plain",
            "0,0,Default,,0,0,0,,{\\i1}Nested {\\b1}bold{\\b0} {\\i0}text",
            "0,0,Default,,0,0,0,,{\\an8\\pos(1,2)\\clip(m 0 0 l 10 0 10 10)}Clipped",
            "0,0,Default,,0,0,0,,Line one\\NLine two\\nLine three",
            "0,0,Default,,0,0,0,,{\\an8}{\\fs40}{\\fnArial}{\\1c&H0000FF&}Many {\\3c&H000000&}blocks",
            "0,0,Default,,0,0,0,,Text with {\\k25}kara{\\k30}oke",
        ]
        for line in lines {
            let text = SubtitleText.plainText(fromASSLine: line)
            XCTAssertFalse(text.contains("{") || text.contains("}") || text.contains("\\"), "\(line) → \(text)")
        }
        XCTAssertEqual(SubtitleText.plainText(fromASSLine: lines[4]), "Line one\nLine two\nLine three")
    }

    func testWebVTTMarkupAndSettingsAreStripped() throws {
        let vtt = """
        WEBVTT - some title

        NOTE this is a comment
        that spans lines

        STYLE
        ::cue { color: red }

        intro
        00:00:01.000 --> 00:00:03.000 align:start position:10% line:90%
        <v Roger>Hello <c.yellow>there</c> <i>friend</i>
        and <00:00:02.000>more

        00:00:04.000 --> 00:00:05.000
        fish &amp; chips <b>bold</b>

        """
        let cues = try load("a.vtt", vtt)
        XCTAssertEqual(cues.count, 2)
        for cue in cues {
            let text = cue.text ?? ""
            XCTAssertFalse(text.contains("<c") || text.contains("<v") || text.contains("<00") || text.contains("align:"), text)
        }
        XCTAssertTrue((cues.first?.text ?? "").contains("Hello"))
        XCTAssertEqual(cues.last?.text, "fish & chips bold")
    }

    func testAssFileEventsLoadWithTheirTimes() throws {
        let ass = """
        [Script Info]
        ScriptType: v4.00+

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\an8}Top, with a comma
        Dialogue: 0,0:00:02.00,0:00:02.00,Default,,0,0,0,,zero
        Dialogue: 0,0:00:05.00,0:00:04.00,Default,,0,0,0,,backwards
        Dialogue: 0,0:00:06.00,0:00:07.00,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0}Drawn
        """
        let cues = try load("a.ass", ass)
        let t = track(cues)
        XCTAssertEqual(t.cues(at: 1.5).compactMap(\.text), ["Top, with a comma"])
        for cue in cues { XCTAssertLessThan(cue.end, .infinity, "\(cue.text ?? "") never ends") }
        XCTAssertEqual(t.cues(at: 6.5).compactMap(\.text), ["Drawn"])
        XCTAssertFalse(t.cues(at: 30).contains { $0.text == "zero" || $0.text == "backwards" })
    }
}

/// Stopping a feeder whose enqueue is suspended waiting for room. A long soak froze the main thread inside a seek: stopping
/// cancelled the task suspended in the renderer's `enqueue`, whose cancellation handler and the renderer's "room again"
/// notification took the framework's locks in opposite orders. The suspended enqueue is now ended by a flush, never by a cancel.
final class BugHunt14FeederStopTests: XCTestCase {
    /// An enqueue that only a flush ends; cancelling its task does nothing, like a framework that is stuck in its own handler.
    private final class FlushOnlySink: SampleSink, @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var flushes = 0
        func enqueue(_ buffer: CMSampleBuffer) async -> EnqueueOutcome {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock(); waiting = c; lock.unlock()
            }
            return .cancelled
        }
        func flush() {
            lock.lock(); flushes += 1; let c = waiting; waiting = nil; lock.unlock()
            c?.resume()
        }
        var isWaiting: Bool { lock.lock(); defer { lock.unlock() }; return waiting != nil }
    }

    func testStopEndsASuspendedEnqueueByFlushing() throws {
        let sink = FlushOnlySink()
        let queue = BoundedQueue<SampleItem<Int>>(capacity: 4)
        let dummy = try CMSampleBuffer(dataBuffer: nil, formatDescription: nil, numSamples: 0, sampleTimings: [], sampleSizes: [])
        let feeder = Feeder<Int>(sink: sink, samples: queue, label: "test", sampleBuffer: { _ in dummy }, end: { _ in .zero })
        feeder.start()
        queue.push(.sample(1))
        feeder.kick()
        let deadline = Date().addingTimeInterval(3)
        while !sink.isWaiting, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(sink.isWaiting, "the enqueue never started")
        let started = Date()
        feeder.stop()
        let took = Date().timeIntervalSince(started)
        XCTAssertLessThan(took, 1.0, "stop took \(took) s: the suspended enqueue was not ended")
        XCTAssertGreaterThanOrEqual(sink.flushes, 1)
    }

    func testStopOfAnIdleFeederDoesNotFlush() throws {
        let sink = FlushOnlySink()
        let queue = BoundedQueue<SampleItem<Int>>(capacity: 4)
        let dummy = try CMSampleBuffer(dataBuffer: nil, formatDescription: nil, numSamples: 0, sampleTimings: [], sampleSizes: [])
        let feeder = Feeder<Int>(sink: sink, samples: queue, label: "idle", sampleBuffer: { _ in dummy }, end: { _ in .zero })
        feeder.start()
        Thread.sleep(forTimeInterval: 0.1)
        feeder.stop()
        XCTAssertEqual(sink.flushes, 0, "an audio flush takes tens of milliseconds; an idle feeder must not pay it")
    }
}

/// A display matrix that mirrors the picture (some phones and editors write one). It used to be read as a plain rotation
/// of 180 degrees, so a mirrored clip was shown, thumbnailed and saved upside down instead of mirrored.
final class BugHunt14MirroredVideoTests: XCTestCase {
    /// Rewrites the video track's tkhd matrix of an MP4 to `a` (the x scale) and `d` (the y scale) of 16.16 values.
    private func mirrored(_ source: URL, a: Int32, d: Int32, name: String) throws -> URL {
        var data = try Data(contentsOf: source)
        var patched = 0
        var search = data.startIndex
        while let r = data.range(of: Data("tkhd".utf8), in: search..<data.endIndex) {
            let payload = r.upperBound
            guard data[payload] == 0 else { search = r.upperBound; continue }   // version 0 only
            let matrix = payload + 4 + 4 + 4 + 4 + 4 + 4 + 8 + 8
            let width = data[(matrix + 36)..<(matrix + 40)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } >> 16
            if width > 0 {
                func put(_ value: Int32, at offset: Int) {
                    let u = UInt32(bitPattern: value)
                    data.replaceSubrange(offset..<(offset + 4), with: [UInt8(u >> 24), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)])
                }
                put(a, at: matrix)
                put(d, at: matrix + 16)
                if a < 0 { put(Int32(width) << 16, at: matrix + 24) }
                patched += 1
            }
            search = r.upperBound
        }
        XCTAssertEqual(patched, 1)
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let out = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: out)
        return out
    }

    private var source: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
    }

    private func pixels(_ image: CGImage) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &buffer, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    /// Mean absolute difference of two same-sized images, with `second` mirrored left to right when asked.
    private func difference(_ first: CGImage, _ second: CGImage, mirrorSecond: Bool) -> Double {
        XCTAssertEqual(first.width, second.width); XCTAssertEqual(first.height, second.height)
        let a = pixels(first), b = pixels(second)
        var total = 0.0
        let w = first.width, h = first.height
        for y in 0..<h {
            for x in 0..<w {
                let bx = mirrorSecond ? w - 1 - x : x
                for c in 0..<3 { total += abs(Double(a[(y * w + x) * 4 + c]) - Double(b[(y * w + bx) * 4 + c])) }
            }
        }
        return total / Double(w * h * 3)
    }

    func testSavedFrameOfAMirroredVideoIsMirroredNotTurned() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path))
        let flipped = try mirrored(source, a: -0x10000, d: 0x10000, name: "bh14-hflip.mp4")
        let request = FrameRequest(seconds: 1, maxDimension: nil, exact: true)
        let plain = try FFmpegFrameGenerator(url: source).frame(request).image
        let result = try FFmpegFrameGenerator(url: flipped).frame(request).image
        let mirroredDiff = difference(result, plain, mirrorSecond: true)
        let sameDiff = difference(result, plain, mirrorSecond: false)
        XCTAssertLessThan(mirroredDiff, 3, "not the mirror image of the plain frame (mean difference \(mirroredDiff); unmirrored \(sameDiff))")
    }

    func testPlayerPictureOfAMirroredVideoIsMirrored() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path))
        let flipped = try mirrored(source, a: -0x10000, d: 0x10000, name: "bh14-hflip-decode.mp4")
        func firstFrame(_ url: URL) throws -> CGImage {
            let demuxer = try Demuxer(url: url)
            let video = try XCTUnwrap(demuxer.info.primaryVideo)
            demuxer.setActiveStreams([video.index])
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                           frameRate: demuxer.averageFrameRate(video.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                           hardware: false)
            while case .packet(let packet) = demuxer.readPacket() {
                guard packet.streamIndex == video.index else { continue }
                _ = decoder.send(packet)
                if case .frame(let output) = decoder.receive() {
                    let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(output.sampleBuffer))
                    let image = CIImage(cvPixelBuffer: buffer)
                    return try XCTUnwrap(FrameImaging.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)))
                }
            }
            throw reelSkip("no frame")
        }
        let plain = try firstFrame(source), result = try firstFrame(flipped)
        XCTAssertEqual(result.width, plain.width)
        let mirroredDiff = difference(result, plain, mirrorSecond: true)
        XCTAssertLessThan(mirroredDiff, 3, "the picture handed to the screen is not mirrored (mean difference \(mirroredDiff))")
    }

    func testEveryOrientationOfTheDisplayMatrixIsRead() throws {
        // (a, b, c, d) of the matrix and the expected (rotation CCW, flipped): the identity, a mirror, and a mirrored turn.
        let cases: [(Int32, Int32, Int32, Int32, Double, Bool)] = [
            (0x10000, 0, 0, 0x10000, 0, false), (-0x10000, 0, 0, 0x10000, 0, true), (0x10000, 0, 0, -0x10000, 180, true),
            (0, 0x10000, -0x10000, 0, -90, false),
        ]
        for (a, b, c, d, rotation, flipped) in cases {
            var matrix: [Int32] = [a, b, 0, c, d, 0, 0, 0, 0x40000000]
            let params = avcodec_parameters_alloc()!
            defer { var p: UnsafeMutablePointer<AVCodecParameters>? = params; avcodec_parameters_free(&p) }
            matrix.withUnsafeMutableBytes { raw in
                let side = av_packet_side_data_new(&params.pointee.coded_side_data, &params.pointee.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX, 36, 0)!
                memcpy(side.pointee.data, raw.baseAddress!, 36)
            }
            XCTAssertEqual(reel_par_flipped(params) != 0, flipped, "matrix \(a) \(b) \(c) \(d)")
            XCTAssertEqual(abs(reel_par_rotation(params)), abs(rotation), accuracy: 0.5, "matrix \(a) \(b) \(c) \(d)")
        }
    }
}
