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

    /// The window's content layer goes back to what it was when the watcher moves to another window while accents are on.
    func testMovingToAnotherWindowRestoresTheFirstWindowsLayer() throws {
        func makeWindow() -> (NSWindow, CALayer) {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Color.black)
            window.contentView = host
            return (window, host.layer!)
        }
        let (first, firstLayer) = makeWindow()
        let (second, secondLayer) = makeWindow()
        defer { first.close(); second.close() }
        let original = firstLayer.preferredDynamicRange
        let watcher = HDRDisplayWatcher()
        watcher.attach(first)
        watcher.applyWindowRequest(wanted: true)
        XCTAssertEqual(firstLayer.preferredDynamicRange, .high)
        watcher.attach(second)
        XCTAssertEqual(firstLayer.preferredDynamicRange, original, "the first window kept the extended range request")
        XCTAssertEqual(secondLayer.preferredDynamicRange, .high)
    }

    /// Off (or no headroom) never touches the layer, and turning accents off puts back whatever the layer asked for
    /// before, not a fixed value. (Written with the fix for the test above.)
    func testTheWindowLayerIsRestoredToWhatItWasNotToAFixedValue() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Color.black)
        window.contentView = host
        let layer = try XCTUnwrap(host.layer)
        defer { window.close() }
        layer.preferredDynamicRange = .constrainedHigh
        let watcher = HDRDisplayWatcher()
        watcher.attach(window)
        watcher.applyWindowRequest(wanted: false)
        XCTAssertEqual(layer.preferredDynamicRange, .constrainedHigh, "Off must leave the layer alone")
        watcher.applyWindowRequest(wanted: true)
        XCTAssertEqual(layer.preferredDynamicRange, .high)
        watcher.applyWindowRequest(wanted: false)
        XCTAssertEqual(layer.preferredDynamicRange, .constrainedHigh, "back to what it was")
    }

    /// A watcher that goes away while accents are on gives the window's layer back.
    func testALayerIsGivenBackWhenTheWatcherGoesAway() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Color.black)
        window.contentView = host
        let layer = try XCTUnwrap(host.layer)
        defer { window.close() }
        var watcher: HDRDisplayWatcher? = HDRDisplayWatcher()
        watcher?.attach(window)
        watcher?.applyWindowRequest(wanted: true)
        XCTAssertEqual(layer.preferredDynamicRange, .high)
        watcher = nil
        XCTAssertEqual(layer.preferredDynamicRange, .standard)
    }
}

import SwiftUI
