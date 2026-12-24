import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import XCTest
@testable import Reel
import CFFmpeg

/// Hunt 11: the system Dolby Vision path (CompressedVideoPath, DolbyVision.swift, the fallback to libavcodec, the Settings
/// switch), HDR10+ T.35 attachments on decoded frames, and the HDR interface highlights (HDRAccent.swift).
@MainActor
final class BugHunt11Tests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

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

    // MARK: - HEVC scanning of malformed samples

    private func lengthPrefixed(_ units: [[UInt8]], lengthSize: Int = 4) -> [UInt8] {
        var out: [UInt8] = []
        for unit in units {
            for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) { out.append(UInt8((unit.count >> shift) & 0xff)) }
            out += unit
        }
        return out
    }

    /// A zero-length NAL unit (padding in a muxed sample) must not hide the Dolby Vision RPU behind it: the statistics
    /// said "RPU frames seen 0" and the stream looked like it had none.
    func testAnEmptyNALUnitDoesNotHideTheRPUAfterIt() {
        let rpu: [UInt8] = [UInt8(HEVCStream.rpuNALType << 1), 0x01, 0x19, 0x08, 0x01]
        let slice: [UInt8] = [0x26, 0x01, 0xaf, 0x00]
        let sample = lengthPrefixed([slice, [], rpu])
        XCTAssertTrue(HEVCStream.scan(Data(sample), lengthSize: 4).hasRPU)
        XCTAssertTrue(HEVCStream.scan(Data(lengthPrefixed([[], rpu], lengthSize: 2)), lengthSize: 2).hasRPU)
    }

    // MARK: - HDR10+ payload from a frame

    /// A frame whose HDR10+ side data is all zeros (a decoder that found the SEI but no windows) must produce nothing,
    /// not a trap.
    func testHDR10PlusSideDataOfAllZerosIsHandled() throws {
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame) }
        let f = try XCTUnwrap(frame)
        let size = MemoryLayout<AVDynamicHDRPlus>.size
        let sd = try XCTUnwrap(av_frame_new_side_data(f, AV_FRAME_DATA_DYNAMIC_HDR_PLUS, size))
        memset(sd.pointee.data, 0, size)
        let payload = DynamicHDRPayload.hdr10Plus(from: f)
        if let payload { XCTAssertTrue(HDR10PlusSEI.isHDR10Plus(payload)) }
    }

    // MARK: - The Settings switch

    private func play(_ name: String, options: EngineOptions, seconds: Double = 4) throws -> (HybridEngine, Events) {
        let events = Events()
        let engine = try HybridEngine(url: fixture(name), options: options)
        engine.delegate = events
        engine.load()
        engine.play()
        spin(seconds) { events.ends > 0 || events.failure != nil }
        return (engine, events)
    }

    /// Settings ▸ Playback ▸ "Use the macOS Dolby Vision decoder" off: the stream is decoded by libavcodec and the
    /// statistics say why.
    func testSettingOffKeepsDolbyVisionOnTheDecodingPath() throws {
        var options = EngineOptions()
        options.systemDolbyVision = false
        let (engine, events) = try play("dv-p81-rpu.mkv", options: options)
        XCTAssertNil(events.failure)
        let status = engine.hdrStatus
        XCTAssertNotEqual(status.dynamic.path, .systemDolbyVision)
        XCTAssertFalse(status.dynamic.fellBack, "turning it off is not a fallback")
        XCTAssertEqual(status.dynamic.systemSamples, 0)
        XCTAssertNotNil(status.dynamic.pathNote)
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 0)
        engine.shutdown()
    }

    func testHardwareDecodingOffKeepsDolbyVisionOnTheDecodingPath() throws {
        var options = EngineOptions()
        options.hardwareDecoding = false
        let (engine, _) = try play("dv-p81-rpu.mkv", options: options)
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .software)
        XCTAssertEqual(engine.hdrStatus.dynamic.systemSamples, 0)
        engine.shutdown()
    }

    // MARK: - Seeks, replays and track switches on the system path

    /// Seeking all over a Dolby Vision file is not a reason to give up the system decoder: decode failures that come
    /// from landing mid-stream are not "the system cannot take this stream".
    func testManySeeksOnTheSystemPathNeverFallBack() throws {
        let events = Events()
        let engine = try HybridEngine(url: fixture("dv-p81-rpu.mkv"), options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.play()
        var generator = SystemRandomNumberGenerator()
        for i in 0..<40 {
            engine.seek(to: Double.random(in: 0...max(0.1, engine.duration - 0.2), using: &generator))
            spin(i % 3 == 0 ? 0.35 : 0.08)
        }
        spin(1.0)
        XCTAssertNil(events.failure)
        XCTAssertNil(engine.systemVideoFallbackReason, "a seek was taken for a stream the system cannot decode")
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        engine.shutdown()
    }

    /// Playing to the end and starting again (seek to 0, play) must show pictures again on the system path.
    func testReplayAfterTheEndOnTheSystemPath() throws {
        let events = Events()
        let engine = try HybridEngine(url: fixture("dv-p81-rpu.mkv"), options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(6) { events.ends > 0 }
        XCTAssertEqual(events.ends, 1)
        engine.seek(to: 0)
        engine.play()
        spin(6) { events.ends > 1 }
        XCTAssertEqual(events.ends, 2, "the second pass never reached the end")
        XCTAssertNil(engine.systemVideoFallbackReason)
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        engine.shutdown()
    }

    /// Switching the audio track rebuilds the decoders; the video stays on the system path and plays on.
    func testSwitchingAudioOnTheSystemPathKeepsItAndKeepsPlaying() throws {
        try reelSkipUnless(Fixtures.available)
        let out = Fixtures.dir.appendingPathComponent("bh11-dv-two-audio.mkv")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: out.path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
            process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-i", fixture("dv-p81-rpu.mkv").path,
                                 "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
                                 "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "copy", "-c:a", "aac", "-t", "2", out.path]
            try process.run(); process.waitUntilExit()
            try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build the two-audio Dolby Vision file")
        }
        let events = Events()
        let engine = try HybridEngine(url: out, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(5) { engine.currentTime > 0.5 }
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        XCTAssertEqual(engine.audioTracks.count, 2)
        engine.selectAudioTrack(engine.audioTracks[1].id)
        spin(6) { events.ends > 0 }
        XCTAssertNil(events.failure)
        XCTAssertEqual(events.ends, 1)
        XCTAssertNil(engine.systemVideoFallbackReason)
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        engine.shutdown()
    }

    // MARK: - HDR interface highlights

    // Until 1.0.8 the watcher raised the content view's own layer and had to put it back. It now asks through a view of its own, so the window's layer
    // must stay untouched whatever happens, and the request must go with its view.

    private func makeWindow() -> (NSWindow, NSView, CALayer) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        host.wantsLayer = true
        window.contentView = host
        window.orderFrontRegardless()
        return (window, host, host.layer!)
    }

    private func wait(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The request moves with its view: the window that is left keeps nothing of it.
    func testMovingToAnotherWindowTakesTheRequestAlong() throws {
        let (first, firstHost, firstLayer) = makeWindow()
        let (second, secondHost, secondLayer) = makeWindow()
        defer { first.close(); second.close() }
        firstLayer.preferredDynamicRange = .constrainedHigh
        let request = HDRRequestView(frame: NSRect(x: 14, y: 14, width: 2, height: 2))
        let watcher = HDRDisplayWatcher()
        watcher.request = request
        watcher.want(4)
        firstHost.addSubview(request)
        wait { !HDR1Light.requests(in: first).isEmpty && watcher.window === first }
        XCTAssertFalse(HDR1Light.requests(in: first).isEmpty)
        secondHost.addSubview(request)
        wait { !HDR1Light.requests(in: second).isEmpty && watcher.window === second }
        XCTAssertTrue(HDR1Light.requests(in: first).isEmpty, "the first window kept the extended range request")
        XCTAssertFalse(HDR1Light.requests(in: second).isEmpty)
        XCTAssertTrue(watcher.window === second)
        XCTAssertEqual(firstLayer.preferredDynamicRange, .constrainedHigh, "the window's own layer is never touched")
        XCTAssertEqual(secondLayer.preferredDynamicRange, .standard)
    }

    /// Off takes the request away and leaves the window's layer alone.
    func testTheWindowLayerIsNeverTouched() throws {
        let (window, host, layer) = makeWindow()
        defer { window.close() }
        layer.preferredDynamicRange = .constrainedHigh
        let request = HDRRequestView(frame: NSRect(x: 14, y: 14, width: 2, height: 2))
        host.addSubview(request)
        let watcher = HDRDisplayWatcher()
        watcher.request = request
        for peak in [nil, 4, nil] as [Double?] {
            watcher.want(peak)
            wait { HDR1Light.requests(in: window).isEmpty == (peak == nil) }
            XCTAssertEqual(HDR1Light.requests(in: window).isEmpty, peak == nil)
            XCTAssertEqual(layer.preferredDynamicRange, .constrainedHigh)
        }
    }

    /// A window whose content goes away keeps no request.
    func testTheRequestGoesWithTheContent() throws {
        let (window, host, _) = makeWindow()
        defer { window.close() }
        let request = HDRRequestView(frame: NSRect(x: 14, y: 14, width: 2, height: 2))
        host.addSubview(request)
        var watcher: HDRDisplayWatcher? = HDRDisplayWatcher()
        watcher?.request = request
        watcher?.want(4)
        wait { request.isAlive }
        XCTAssertTrue(request.isAlive)
        request.removeFromSuperview()
        watcher = nil
        XCTAssertFalse(request.isAlive)
        XCTAssertTrue(HDR1Light.requests(in: window).isEmpty)
    }
}

import SwiftUI
