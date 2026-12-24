import AppKit
import AVFoundation
import CFFmpeg
import CoreMedia
import SwiftUI
import XCTest
@testable import Reel

/// Bug hunt 15 (0.1.16): findings of the random-action soak (`Reel --stress`).
@MainActor
class BugHunt15Case: XCTestCase {
    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func makePrefs() -> Preferences {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = false
        return prefs
    }

    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }
}

/// An interrupted read leaves the demuxer able to read again once the interrupt is lowered and the file repositioned.
/// (Found by the soak: a session stopped while its reader was inside a read; the next session's reader then got
/// "Immediate exit requested" 21 times in a row and the file was reported as failed.)
final class BugHunt15InterruptTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// Reads until the interrupt, raised near the end of the file (the last buffer, where a later seek stays inside
    /// what is already buffered), makes a read fail.
    private func readUntilInterrupted(_ demuxer: Demuxer, token: IOInterruptToken) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: demuxer.url.path)[.size] as? Int) ?? 0
        for _ in 0..<20000 {
            if let pb = demuxer.context.pointee.pb, Int(avio_tell(pb)) >= size - 4_000 { token.cancel() }
            switch demuxer.readPacket() {
            case .packet: continue
            case .failure(let code): return code == -1_414_092_869   // AVERROR_EXIT
            case .endOfStream: return false
            }
        }
        return false
    }

    private func check(_ name: String, rewindWith seek: (Demuxer) throws -> Void) throws {
        let token = IOInterruptToken()
        let demuxer = try Demuxer(url: fixture(name), interrupt: token)
        guard readUntilInterrupted(demuxer, token: token) else { throw reelSkip("\(name): the interrupted read did not happen (nothing to test)") }
        token.reset()
        try seek(demuxer)
        var packets = 0, failures = 0
        for _ in 0..<40 {
            switch demuxer.readPacket() {
            case .packet: packets += 1
            case .failure: failures += 1
            case .endOfStream: break
            }
            if failures > 3 { break }
        }
        XCTAssertGreaterThan(packets, 0, "\(name): no packet after an interrupted read")
        XCTAssertEqual(failures, 0, "\(name): \(failures) failed reads after an interrupted read (\(packets) packets)")
    }

    func testTransportStreamReadsAgainAfterAnInterruptedReadAndASeekToTheStart() throws {
        try check("interlaced-mpeg2-tff.ts") { try $0.seek(to: 0) }
    }

    func testTransportStreamReadsAgainAfterAnInterruptedReadAndASeekToTheMiddle() throws {
        try check("interlaced-mpeg2-tff.ts") { try $0.seek(to: 1.9) }
    }

    func testMatroskaReadsAgainAfterAnInterruptedRead() throws {
        try check("pattern-h264-aac.mkv") { try $0.seek(to: 0) }
    }
}

/// Subtitle delay of 60 s combined with seeks, on text subtitles that live inside the file (extended engine).
@MainActor
final class BugHunt15SubtitleDelayTests: BugHunt15Case {
    /// 30 s clip, key frame every 0.5 s, embedded cues "EARLY" at 2-4 s and "LATE" at 20-22 s.
    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available)
        let srt = Fixtures.dir.appendingPathComponent("bh15-delay.srt")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try """
        1
        00:00:02,000 --> 00:00:04,000
        EARLY

        2
        00:00:20,000 --> 00:00:22,000
        LATE
        """.write(to: srt, atomically: true, encoding: .utf8)
        return try Fixtures.make("bh15-delay.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast",
                                                   "-g", "15", "-c:a", "aac", "-c:s", "srt"], seconds: 30)
    }

    private func model(for url: URL) -> PlayerModel {
        let prefs = makePrefs()
        prefs.engineMode = .extended
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    private func texts(_ model: PlayerModel) -> [String] { model.activeCues.compactMap(\.text) }

    /// Plays from `time` and reports whether a cue with `word` showed up within `wait` seconds.
    private func showsCue(_ model: PlayerModel, _ word: String, seekingTo time: Double, wait: Double = 2.5) -> Bool {
        model.seek(to: time)
        model.play()
        spin(wait) { self.texts(model).contains { $0.contains(word) } }
        let shown = texts(model).contains { $0.contains(word) }
        model.pause()
        return shown
    }

    /// A cue shifted 16 s earlier than it is stored: LATE (20 s) shows at 4 s. The file's own packets for it are 16 s ahead of
    /// anything the playing session has read.
    func testEmbeddedCueShowsWhenTheDelayPullsItEarlierThanTheSessionReads() throws {
        let url = try clip()
        let m = model(for: url)
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready)
        m.selectSubtitleTrack(m.subtitleTracks.first?.id)
        m.setSubtitleDelay(-16)
        XCTAssertTrue(showsCue(m, "LATE", seekingTo: 4.5), "LATE (20 s) with a delay of -16 s should show at 4.5 s; cues now: \(texts(m))")
    }

    /// A cue shifted 8 s later: EARLY (2-4 s) shows at 10-12 s. After a seek to 10.5 the session starts reading at 10 s.
    func testEmbeddedCueShowsWhenTheDelayPushesItPastASeek() throws {
        let url = try clip()
        let m = model(for: url)
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready)
        m.selectSubtitleTrack(m.subtitleTracks.first?.id)
        m.setSubtitleDelay(8)
        XCTAssertTrue(showsCue(m, "EARLY", seekingTo: 10.5), "EARLY (2 s) with a delay of +8 s should show at 10.5 s; cues now: \(texts(m))")
    }

    /// The look-ahead reads only as far as the delay needs (plus a margin), not the whole file, and stops with the file.
    func testLookaheadStaysWithinTheDelayAndEndsWithTheFile() throws {
        let url = try clip()
        let m = model(for: url)
        try reelSkipUnless(m.status == .ready)
        m.selectSubtitleTrack(m.subtitleTracks.first?.id)
        guard let hybrid = m.engine as? HybridEngine, let track = hybrid.embeddedSubtitles else { return XCTFail("no extended engine") }
        m.setSubtitleDelay(-3)   // needs 3 s ahead, reads up to 13 s ahead of the clock at most; LATE starts at 20 s
        spin(1.0)
        XCTAssertTrue(track.cues(at: 20.5).isEmpty, "the look-ahead ran far past what a 3 s delay needs")
        m.setSubtitleDelay(-16)
        spin(2.0) { !track.cues(at: 20.5).isEmpty }
        XCTAssertFalse(track.cues(at: 20.5).isEmpty, "a 16 s delay did not bring the cue at 20 s into the store")
        m.shutdown()
    }

    /// Several delays beyond what the session reads on its own, at several positions, each from a seek.
    func testNegativeDelaysOfFiveToNineteenSecondsShowTheirCues() throws {
        let url = try clip()
        let m = model(for: url)
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready)
        m.selectSubtitleTrack(m.subtitleTracks.first?.id)
        // LATE is stored at 20-22 s; a delay of -d shows it from 20-d s.
        for delay in [-5.0, -12.0, -19.0] {
            m.setSubtitleDelay(delay)
            let at = 20 + delay + 0.5
            XCTAssertTrue(showsCue(m, "LATE", seekingTo: at), "delay \(delay): LATE should show at \(at) s; cues: \(texts(m))")
        }
    }
}

/// `--decode-test` with REEL_SEEK_SOAK: the end-of-run clock check must agree with a healthy run.
final class BugHunt15SoakCheckTests: XCTestCase {
    func testClockThatPlayedSevenAndAHalfSecondsAfterTheLastSeekPasses() {
        // REEL_SEEK_INTERVAL=5: the last seek, then 5 s of waiting, then 2.5 s of settling.
        XCTAssertTrue(DebugCommands.soakClockAdvanced(clock: 100 + 7.4, lastTarget: 100, sinceLastSeek: 7.5, duration: 600))
    }

    func testClockStuckAtTheSeekTargetFailsOnceEnoughTimeHasPassed() {
        XCTAssertFalse(DebugCommands.soakClockAdvanced(clock: 100.0, lastTarget: 100, sinceLastSeek: 3.7, duration: 600))
    }

    func testClockBeforeTheTargetOrFarAheadOfPlayingFails() {
        XCTAssertFalse(DebugCommands.soakClockAdvanced(clock: 99.0, lastTarget: 100, sinceLastSeek: 3.7, duration: 600))
        XCTAssertFalse(DebugCommands.soakClockAdvanced(clock: 140, lastTarget: 100, sinceLastSeek: 3.7, duration: 600))
    }

    func testPlayingToTheEndOfAShortFileCounts() {
        XCTAssertTrue(DebugCommands.soakClockAdvanced(clock: 59.95, lastTarget: 52, sinceLastSeek: 9, duration: 60))
    }

    func testFastRandomIntervalsStillPass() {
        XCTAssertTrue(DebugCommands.soakClockAdvanced(clock: 100 + 3.0, lastTarget: 100, sinceLastSeek: 3.4, duration: 600))
    }
}

/// Canceling a suspended enqueue deadlocked against the renderer's "room again" notification in 0.1.15, when a seek did it, and again in
/// 1.0.2, when the stall monitor did; since then nobody cancels it (see `WatchedRenderer`). Here the monitor's look is made to land
/// right when room frees up: window and frame spacing are equal, at several clock rates. HuntDLStallStressTests does it on many ports at once.
@MainActor
final class BugHunt15StallCancelTests: BugHunt15Case {
    private func frame(at seconds: Double) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 36, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: 0.1, preferredTimescale: 600), presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 600), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var accepted = 0, cancelled = 0, finished = false
        func note(_ outcome: EnqueueOutcome) { lock.lock(); defer { lock.unlock() }; if case .accepted = outcome { accepted += 1 } else { cancelled += 1 } }
        func finish() { lock.lock(); finished = true; lock.unlock() }
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
        var counts: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (accepted, cancelled) }
    }

    private func pcm(at seconds: Double, frames: Int = 960) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
                                               mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let bytes = frames * 8
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames,
                                                              presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }

    func testAudioProbesLandingOnRoomBeingFreedNeverHang() async throws {
        let seconds = Double(ProcessInfo.processInfo.environment["REEL_STALL_SOAK"] ?? "") ?? 1.5
        // The time limits below need the main thread, which a deadlock here holds too: this one does not.
        let watchdog = HangWatchdog(name, limit: seconds + 30)
        defer { watchdog.disarm() }
        let renderer = AVSampleBufferAudioRenderer()
        renderer.isMuted = true
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let port = AudioPort(synchronizer: synchronizer, renderer: renderer, onFailure: { _ in }, onAutomaticFlush: {})
        port.expectCompressedAudio(true)   // the shortest window (0.2 s): probes come often
        let tally = Tally()
        let deadline = Date().addingTimeInterval(seconds)
        synchronizer.setRate(1, time: .zero)
        _ = Task.detached { [port] in
            var t = 0.0
            while Date() < deadline {
                tally.note(await port.enqueue(self.pcm(at: t)))
                t += 0.02
            }
            tally.finish()
        }
        let end = Date().addingTimeInterval(seconds + 6)
        while !tally.isFinished, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        let (accepted, cancelled) = tally.counts
        print("STALLCANCEL audio: \(accepted) accepted, \(cancelled) cancelled, probes \(port.stallProbes), finished \(tally.isFinished)")
        XCTAssertTrue(tally.isFinished, "the audio feeding task hung (\(accepted) accepted, \(port.stallProbes) probes)")
        if tally.isFinished { await port.detach(from: synchronizer) }
    }

    func testProbesLandingOnRoomBeingFreedNeverHang() async throws {
        let seconds = Double(ProcessInfo.processInfo.environment["REEL_STALL_SOAK"] ?? "") ?? 1.5
        let watchdog = HangWatchdog(name, limit: 3 * (seconds + 6) + 30)
        defer { watchdog.disarm() }
        for rate in [1.0, 2.0, 4.0] {
            let layer = AVSampleBufferDisplayLayer()
            let synchronizer = AVSampleBufferRenderSynchronizer()
            let port = VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer) { _ in }
            for window in [0.1, 0.15, 0.2] { _ = window }
            let tally = Tally()
            let deadline = Date().addingTimeInterval(seconds)
            synchronizer.setRate(Float(rate), time: .zero)
            let feeding = Task.detached { [port] in
                var t = 0.0
                var i = 0
                while Date() < deadline {
                    // Spacing walks through the window so the probe lands before, on and after the moment room frees.
                    port.setStallWindow(0.08 + Double(i % 7) * 0.02)
                    tally.note(await port.enqueue(self.frame(at: t)))
                    t += 0.1
                    i += 1
                }
                tally.finish()
            }
            let end = Date().addingTimeInterval(seconds + 6)
            while !tally.isFinished, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
            let (accepted, cancelled) = tally.counts
            print("STALLCANCEL rate \(rate)x: \(accepted) accepted, \(cancelled) cancelled, probes \(port.stallProbes), finished \(tally.isFinished)")
            XCTAssertTrue(tally.isFinished, "rate \(rate)x: the feeding task hung (\(accepted) accepted, \(cancelled) cancelled, \(port.stallProbes) probes)")
            if !tally.isFinished { return }
            feeding.cancel()
            await port.detach(from: synchronizer)
        }
    }
}

/// Subtitle Style at its extremes (largest size, margin at its maximum) in small windows with the control bar shown.
@MainActor
final class BugHunt15StyleExtremeTests: XCTestCase {
    private static let titleBar: CGFloat = 32

    /// Draws the real overlay and returns the first and last pixel rows (from the top) that carry any ink, nil when nothing is drawn.
    private func inkRows(window: CGSize, scale: Double, lines: Int, style: SubtitleStyle) -> (first: Int, last: Int, height: Int)? {
        let size = CGSize(width: window.width, height: window.height - Self.titleBar)
        let fitted = min(size.width, size.height * 16 / 9)
        let rect = CGRect(x: (size.width - fitted) / 2, y: (size.height - fitted * 9 / 16) / 2, width: fitted, height: fitted * 9 / 16)
        let text = Array(repeating: "Reel plays everything.", count: lines).joined(separator: "\n")
        let cue = SubtitleCue(start: 0, end: 10, text: text)
        let overlay = SubtitleOverlay(cues: [cue], videoRect: rect, scale: scale, bottomInset: ControlBarLayout.reservedHeight, style: style)
        let host = NSHostingView(rootView: overlay.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        var first: Int?, last = 0
        for y in 0..<rep.pixelsHigh {
            var ink = false
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink = true; break }
            if ink { if first == nil { first = y }; last = y }
        }
        return first.map { ($0, last, rep.pixelsHigh) }
    }

    func testTextNeverLeavesTheWindowAtTheLargestSizeAndMaximumMargin() throws {
        var style = SubtitleStyle()
        style.bottomMargin = SubtitleStyle.marginRange.upperBound
        var problems: [String] = []
        var drawn = 0
        for window in [CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 480, height: 320)] {
            for scale in [1.0, 1.8] {
                for lines in 1...3 {
                    guard let rows = inkRows(window: window, scale: scale, lines: lines, style: style) else { continue }
                    drawn += 1
                    // Ink on row 0 means the box runs off the top (its own top edge is rounded and padded, never on the first row).
                    if rows.first <= 0 { problems.append("\(Int(window.width))x\(Int(window.height)) scale \(scale) \(lines) line(s): the text box is cut off at the top") }
                    if rows.last >= rows.height - 1 { problems.append("\(Int(window.width))x\(Int(window.height)) scale \(scale) \(lines) line(s): the text box is cut off at the bottom") }
                }
            }
        }
        try reelSkipIf(drawn == 0, "the overlay could not be drawn off screen here")
        XCTAssertEqual(problems, [], problems.joined(separator: "\n"))
    }
}

/// Saved frames: HDR as PNG (tone-mapped sRGB) and as 10-bit HEIC (PQ), and odd pixel formats and sizes.
@MainActor
final class BugHunt15FrameExportTests: BugHunt15Case {
    /// Brightness of the PNG at three places (red channel, 0...1).
    private func pngLevels(_ image: CGImage) -> [Double] {
        let w = image.width, h = image.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return [w / 6, w / 2, w * 5 / 6].map { Double(raw[((h / 2) * w + $0) * 4]) / 255 }
    }

    /// The fixture has three gray vertical bands whose luma codes at 1 s are 573, 723 and 855 (10-bit, limited range). The
    /// 10-bit HEIC must hold the same levels (full range: (Y - 64) / 876 * 1023 = 581, 752, 903 ... within a few codes), tagged
    /// PQ with BT.2020 primaries, not clipped or darkened. (Core Graphics tone-maps PQ when it draws it, so the HEIC is read
    /// back with FFmpeg's decoder, which returns the stored codes.)
    func testHDRFrameAsHEICKeepsTheSourceLevelsAndPNGIsTaggedSRGB() async throws {
        try reelSkipUnless(Fixtures.available)
        let url = fixture("bands-hdr10.mkv")
        let info = try MediaProbe.probe(url)
        let frame = try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 1, wantsHDRData: true)
        XCTAssertTrue(frame.isHDR)
        let heic = try XCTUnwrap(frame.hdrHEIC)
        let file = Fixtures.dir.appendingPathComponent("bh15-bands.heic")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try heic.write(to: file)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(heic as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(props?[kCGImagePropertyDepth] as? Int, 10)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-i", file.path, "-pix_fmt", "gray10le", "-f", "rawvideo", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let w = 1920, h = 1080
        try reelSkipIf(data.count != w * h * 2, "this ffmpeg cannot read the HEIC grid back (\(data.count) bytes)")
        let codes = [w / 6, w / 2, w * 5 / 6].map { x -> Int in
            let i = ((h / 2) * w + x) * 2
            return Int(data[data.startIndex + i]) | Int(data[data.startIndex + i + 1]) << 8
        }
        for (code, luma) in zip(codes, [573.0, 723.0, 855.0]) {
            XCTAssertEqual(Double(code), (luma - 64) / 876 * 1023, accuracy: 8, "HEIC codes \(codes): a level was changed or clipped")
        }
        // PNG: tone-mapped to sRGB and tagged as such; the dim band stays below white and the bands never invert.
        let png = try XCTUnwrap(FrameExporter.pngData(frame.image))
        let pngSource = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let pngImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
        XCTAssertEqual(pngImage.colorSpace?.name as String?, CGColorSpace.sRGB as String, "the PNG must carry the sRGB profile")
        let levels = pngLevels(pngImage)
        XCTAssertLessThan(levels[0], 0.95, "PNG: the dimmest band is already white: \(levels)")
        XCTAssertLessThanOrEqual(levels[0], levels[1], "PNG bands out of order: \(levels)")
        XCTAssertLessThanOrEqual(levels[1], levels[2], "PNG bands out of order: \(levels)")
    }

    private func luminance(_ image: CGImage) -> (mean: Double, spread: Double) {
        let w = 16, h = 16
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (0, 0) }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let values = stride(from: 0, to: raw.count, by: 4).map { 0.2126 * Double(raw[$0]) + 0.7152 * Double(raw[$0 + 1]) + 0.0722 * Double(raw[$0 + 2]) }
        let mean = values.reduce(0, +) / Double(values.count)
        return (mean, (values.max() ?? 0) - (values.min() ?? 0))
    }

    /// Save Frame from 4:2:0, 4:2:2 and 4:4:4 (8 and 10 bit) and from odd-sized pictures: the right size, the same picture.
    func testSavedFramesFromFourTwoTwoFourFourFourAndOddSizesMatchTheReference() async throws {
        try reelSkipUnless(Fixtures.available)
        let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "15", "-c:a", "aac"]
        let reference = try Fixtures.make("bh15-ref-420.mkv", x264 + ["-pix_fmt", "yuv420p", "-vf", "scale=320:180"], seconds: 2)
        let refInfo = try MediaProbe.probe(reference)
        let ref = try await FrameExporter.render(url: reference, info: refInfo, engine: .extended, seconds: 1)
        let refLuma = luminance(ref.image)
        let cases: [(String, String, Int, Int)] = [
            ("bh15-422.mkv", "yuv422p", 320, 180), ("bh15-422-10.mkv", "yuv422p10le", 320, 180),
            ("bh15-444.mkv", "yuv444p", 320, 180), ("bh15-444-10.mkv", "yuv444p10le", 320, 180),
            ("bh15-444-odd.mkv", "yuv444p", 321, 181), ("bh15-444-odd-10.mkv", "yuv444p10le", 319, 179),
        ]
        var problems: [String] = []
        for (name, format, width, height) in cases {
            let url = try Fixtures.make(name, x264 + ["-pix_fmt", format, "-vf", "scale=\(width):\(height),setsar=1"], seconds: 2)
            let info = try MediaProbe.probe(url)
            for engine in [EngineKind.extended, .native] {
                do {
                    let frame = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: 1)
                    if frame.image.width != width || frame.image.height != height { problems.append("\(name) via \(engine): \(frame.image.width)x\(frame.image.height), expected \(width)x\(height)") }
                    let l = luminance(frame.image)
                    if l.spread < 20 { problems.append("\(name) via \(engine): the picture is flat (spread \(Int(l.spread)))") }
                    if abs(l.mean - refLuma.mean) > 12 { problems.append("\(name) via \(engine): mean luminance \(Int(l.mean)) against \(Int(refLuma.mean)) for the 4:2:0 reference") }
                    if let png = FrameExporter.pngData(frame.image) { if png.count < 100 { problems.append("\(name): empty PNG") } } else { problems.append("\(name) via \(engine): no PNG") }
                } catch {
                    problems.append("\(name) via \(engine): \(error.localizedDescription)")
                }
            }
        }
        XCTAssertEqual(problems, [], problems.joined(separator: "\n"))
    }
}

/// A stream that switches between interlaced and progressive pictures in the middle (a broadcast capture that joins a
/// film to a studio segment): the deinterlacer follows each picture's own flag, nothing is dropped, seeks land in either part.
@MainActor
final class BugHunt15InterlaceSwitchTests: BugHunt15Case {
    private final class Events: PlaybackEngineDelegate {
        var ends = 0
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends += 1 }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func ffmpeg(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build the switching stream") }
    }

    /// 1 s interlaced (top field first, 25 frames), 1 s progressive (25 frames), 1 s interlaced, MPEG-2 in MPEG-TS.
    private func switchingStream() throws -> URL {
        try reelSkipUnless(Fixtures.available)
        let dir = Fixtures.dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("bh15-switch.ts")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let codec = ["-c:v", "mpeg2video", "-b:v", "700k", "-maxrate", "900k", "-bufsize", "1800k"]
        let i = dir.appendingPathComponent("bh15-i.ts").path, p = dir.appendingPathComponent("bh15-p.ts").path
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=50:duration=1,format=yuv420p", "-vf", "tinterlace=interleave_top"] + codec + ["-flags", "+ildct+ilme", i])
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=1,format=yuv420p"] + codec + [p])
        let list = dir.appendingPathComponent("bh15-list.txt")
        try "file '\(i)'\nfile '\(p)'\nfile '\(i)'\n".write(to: list, atomically: true, encoding: .utf8)
        try ffmpeg(["-f", "concat", "-safe", "0", "-i", list.path, "-c", "copy", "-f", "mpegts", out.path])
        return out
    }

    func testStreamThatSwitchesBetweenInterlacedAndProgressivePlaysThroughAndSeeksIntoBothParts() throws {
        let url = try switchingStream()
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(10) { events.ends > 0 }
        XCTAssertEqual(events.ends, 1, "the end of the stream must be reported once")
        XCTAssertNil(events.failure)
        let report = try XCTUnwrap(engine.deinterlaceReport)
        print("BH15 SWITCH \(report.debugLine)")
        XCTAssertFalse(report.failed)
        XCTAssertGreaterThan(report.deinterlacedFrames, 30, "the interlaced parts were not deinterlaced: \(report.debugLine)")
        XCTAssertLessThan(report.interlacedFrames, report.decodedFrames - 10, "the progressive part was flagged interlaced: \(report.debugLine)")
        // Interlaced frames come out as two pictures, progressive ones as one.
        let expected = report.deinterlacedFrames * 2 + (report.decodedFrames - report.deinterlacedFrames)
        XCTAssertEqual(Double(report.outputFrames), Double(expected), accuracy: Double(expected) * 0.06, "frames were lost or doubled across the switches: \(report.debugLine)")
        XCTAssertEqual(engine.statistics().droppedFrames ?? 0, 0)
        // Seeks land in the progressive middle and in the last interlaced part and show a picture.
        for target in [1.5, 2.5, 0.5] {
            engine.seek(to: target)
            spin(3) { engine.firstFrameSpan.map { $0.start <= target + 0.001 && $0.end > target } ?? false }
            let span = try XCTUnwrap(engine.firstFrameSpan, "no picture after a seek to \(target)")
            XCTAssertLessThanOrEqual(span.start, target + 0.001)
            XCTAssertGreaterThan(span.end, target, "the first picture after a seek to \(target) ends before it")
        }
        engine.shutdown()
    }
}

/// A hover preview still being made when the file is closed or replaced must not show up later.
@MainActor
final class BugHunt15ThumbnailRaceTests: BugHunt15Case {
    func testPreviewRequestedJustBeforeCloseOrReplacementNeverAppears() throws {
        for (name, other) in [("pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"), ("interlaced-mpeg2-tff.ts", "pattern-h264-aac.mp4")] {
            for round in 0..<4 {
                let model = PlayerModel(preferences: makePrefs())
                model.isMuted = true
                model.open(fixture(name), autoplay: false)
                spin(10) { model.status == .ready }
                guard model.status == .ready else { return XCTFail("\(name) did not load") }
                // Requests the provider has not answered yet, on distinct preview positions.
                for i in 0..<4 { model.hoverTimeline(at: 0.3 + Double(i) * 0.9 + Double(round) * 0.05) }
                spin(Double(round) * 0.03)
                if round % 2 == 0 {
                    model.close()
                    XCTAssertNil(model.thumbnailProvider, "\(name): a provider outlived the close")
                } else {
                    model.open(fixture(other), autoplay: false)
                }
                XCTAssertNil(model.hoverThumbnail, "\(name) round \(round): a preview of the old file was set during the switch")
                spin(0.5)
                XCTAssertNil(model.hoverThumbnail, "\(name) round \(round): a preview of the old file appeared after the switch")
                model.shutdown()
            }
        }
    }
}

/// Found by the soak: play pressed or a seek made between "will sleep" and "did wake". The wake used to restart at the
/// position the Mac went to sleep at and only play if it had been playing then, which left the player claiming to play with the
/// clock stopped (stuck for good) or threw the viewer's seek away.
@MainActor
final class BugHunt15SleepWakeTests: BugHunt15Case {
    private func engine(_ name: String) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 2 }
        return engine
    }

    func testPlayPressedAfterWillSleepStillPlaysAfterWake() throws {
        for name in ["interlaced-mpeg2-tff.ts", "pattern-h264-aac.mkv"] {
            let engine = try engine(name)
            engine.handleSystemWillSleep()
            engine.play()
            engine.handleSystemDidWake()
            let start = engine.currentTime
            spin(3) { engine.currentTime > start + 0.4 }
            XCTAssertTrue(engine.isPlaying, "\(name): the engine stopped claiming to play")
            XCTAssertGreaterThan(engine.currentTime, start + 0.3, "\(name): playing, but the clock stands at \(engine.currentTime)")
            engine.shutdown()
        }
    }

    func testSeekAfterWillSleepIsNotUndoneByTheWake() throws {
        let engine = try engine("pattern-h264-aac.mkv")
        engine.play()
        spin(2) { engine.currentTime > 0.3 }
        engine.handleSystemWillSleep()
        engine.seek(to: 3.0)
        engine.handleSystemDidWake()
        spin(0.5)
        XCTAssertFalse(engine.isPlaying, "a film stands after the wake")
        XCTAssertEqual(engine.currentTime, 3.0, accuracy: 0.1)
        engine.play()
        spin(3) { engine.currentTime > 3.0 }
        XCTAssertGreaterThanOrEqual(engine.currentTime, 2.9, "the wake sent the player back to where it went to sleep")
        XCTAssertTrue(engine.isPlaying)
        engine.shutdown()
    }

    /// The soak's exact sequence: playing, will-sleep, pause, seek, flush request, wake, play.
    func testPauseThenSeekDuringSleepThenWakeThenPlayKeepsTheClockMoving() throws {
        for name in ["interlaced-mpeg2-tff.ts", "pattern-h264-aac.mkv"] {
            for round in 0..<3 {
                let engine = try engine(name)
                engine.play()
                spin(2) { engine.currentTime > 0.2 }
                engine.handleSystemWillSleep()
                engine.pause()
                engine.seek(to: 1.0 + Double(round) * 0.1)
                engine.handleVideoRendererRequiresFlush()
                engine.handleSystemDidWake()
                spin(0.3)
                engine.play()
                let start = engine.currentTime
                spin(4) { engine.currentTime > start + 0.5 }
                XCTAssertGreaterThan(engine.currentTime, start + 0.4, "\(name) round \(round): the clock stands at \(engine.currentTime) (playing=\(engine.isPlaying)) \(engine.traceLine)")
                engine.shutdown()
            }
        }
    }

    /// Seeded sequences of rate changes, seeks, pauses and plays on the interlaced stream; after each one the clock must move.
    func testRandomSeekRatePauseSequencesNeverLeaveTheClockStuck() throws {
        var rng = SplitMix64(seed: UInt64(ProcessInfo.processInfo.environment["REEL_SEQ_SEED"] ?? "") ?? 7)
        let rounds = Int(ProcessInfo.processInfo.environment["REEL_SEQ_ROUNDS"] ?? "") ?? 4
        let engine = try engine("interlaced-mpeg2-tff.ts")
        var log: [String] = []
        for round in 0..<rounds {
            for _ in 0..<Int(rng.next() % 6) + 1 {
                switch rng.next() % 6 {
                case 0: let t = Double(rng.next() % 190) / 100; log.append("seek \(t)"); engine.seek(to: t)
                case 1: let r = [0.5, 1, 1.5, 2, 4][Int(rng.next() % 5)]; log.append("rate \(r)"); engine.rate = Float(r)
                case 2: log.append("pause"); engine.pause()
                case 3: log.append("play"); engine.play()
                case 4: log.append("will sleep"); engine.handleSystemWillSleep()
                default: log.append("wake"); engine.handleSystemDidWake()
                }
                spin(Double(rng.next() % 300) / 1000)
            }
            engine.handleSystemDidWake()
            engine.seek(to: 0.2)
            spin(0.3)
            engine.play()
            let start = engine.currentTime
            spin(4) { engine.currentTime > start + 0.3 || engine.currentTime >= 1.9 }
            log.append("check at \(start)")
            XCTAssertTrue(engine.currentTime > start + 0.3 || engine.currentTime >= 1.9, "round \(round): clock stuck at \(engine.currentTime) playing=\(engine.isPlaying) \(engine.traceLine)\n\(log.suffix(14).joined(separator: "\n"))")
            if engine.currentTime <= start + 0.3 && engine.currentTime < 1.9 { break }
        }
        engine.shutdown()
    }

    func testNormalSleepAndWakeStillResumesWhereItWasAndOnlyIfItWasPlaying() throws {
        let engine = try engine("pattern-h264-aac.mkv")
        engine.play()
        spin(3) { engine.currentTime > 1.0 }
        engine.handleSystemWillSleep()
        let slept = engine.currentTime
        spin(0.5)
        XCTAssertEqual(engine.currentTime, slept, accuracy: 0.05, "the clock ran during sleep")
        engine.handleSystemDidWake()
        spin(0.5)
        XCTAssertFalse(engine.isPlaying, "a film stands after the wake")
        XCTAssertEqual(engine.currentTime, slept, accuracy: 0.1)
        engine.play()
        spin(3) { engine.currentTime > slept + 0.4 }
        XCTAssertGreaterThan(engine.currentTime, slept + 0.3)
        // Paused before sleep stays paused after wake.
        engine.pause()
        engine.handleSystemWillSleep()
        engine.handleSystemDidWake()
        spin(1.0)
        XCTAssertFalse(engine.isPlaying)
        let still = engine.currentTime
        spin(0.7)
        XCTAssertEqual(engine.currentTime, still, accuracy: 0.05)
        engine.shutdown()
    }
}

