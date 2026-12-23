import AVFoundation
import XCTest
@testable import Reel

// MARK: - Normalize Volume across a seek (audit ENGINES 5)

final class HuntE1NormalizeTests: XCTestCase {
    private func wav() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("e1-tone.wav", ["-vn", "-c:a", "pcm_s16le", "-ac", "2"], seconds: 12)
    }

    private func box() -> AudioEnhancementBox {
        let box = AudioEnhancementBox()
        box.stage.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false)
        box.stage.setNormalization(gainDB: -10)
        return box
    }

    private func decoder(_ demuxer: Demuxer, _ box: AudioEnhancementBox) throws -> AudioDecoder {
        try AudioDecoder(parameters: demuxer.codecParameters(0), timeBase: demuxer.timeBase(0),
                         startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: false, enhancement: box)
    }

    /// The level (RMS) of each buffer decoded from the next `seconds` of packets.
    private func levels(_ demuxer: Demuxer, _ decoder: AudioDecoder, seconds: Double) -> [Double] {
        var result: [Double] = []
        var decoded = 0.0
        while decoded < seconds, case .packet(let packet) = demuxer.readPacket() {
            _ = decoder.send(packet)
            while case .sample(let output) = decoder.receive() {
                decoded += (output.end - output.start).seconds
                guard let block = CMSampleBufferGetDataBuffer(output.sampleBuffer) else { continue }
                let count = CMBlockBufferGetDataLength(block) / 4
                var floats = [Float](repeating: 0, count: count)
                _ = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!) }
                result.append(sqrt(floats.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(count, 1))))
            }
        }
        return result
    }

    /// After a seek (flush) the sound is at the level it had reached, not back at 0 dB.
    func testASeekKeepsTheReachedGain() throws {
        let demuxer = try Demuxer(url: try wav())
        let box = box()
        let d = try decoder(demuxer, box)
        let before = levels(demuxer, d, seconds: 3)
        d.flush()
        let after = levels(demuxer, d, seconds: 1)
        XCTAssertEqual(after.first ?? 0, before.last ?? 1, accuracy: (before.last ?? 1) * 0.1, "first after \(after.first ?? 0), last before \(before.last ?? 0)")
    }

    /// A decoder rebuilt for the same file (an equalizer or effect change) goes on at the reached gain too.
    func testARebuiltDecoderKeepsTheReachedGain() throws {
        let demuxer = try Demuxer(url: try wav())
        let box = box()
        let first = try decoder(demuxer, box)
        let before = levels(demuxer, first, seconds: 3)
        let second = try decoder(demuxer, box)
        let after = levels(demuxer, second, seconds: 1)
        XCTAssertEqual(after.first ?? 0, before.last ?? 1, accuracy: (before.last ?? 1) * 0.1)
    }

    /// A new file (a new engine, so a new box) starts from 0 dB as before.
    func testANewFileStartsAtZero() throws {
        let demuxer = try Demuxer(url: try wav())
        let level = levels(demuxer, try decoder(demuxer, box()), seconds: 0.2).first ?? 0
        let plain = levels(demuxer, try decoder(demuxer, AudioEnhancementBox()), seconds: 0.2).first ?? 0
        XCTAssertEqual(level, plain, accuracy: plain * 0.1)
    }
}

// MARK: - An audio renderer that fails (audit ENGINES 11)

@MainActor
final class HuntE1AudioFailureTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        var notices: [String] = []
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, hdrNotice text: String) { notices.append(text) }
    }

    private struct Refused: Error {}

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func playing(_ url: URL, _ events: Events) throws -> HybridEngine {
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(5) { engine.currentTime > 0.7 }
        return engine
    }

    private func film() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("e1-film.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
    }

    private func song() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("e1-song.flac", ["-vn", "-c:a", "flac"], seconds: 20)
    }

    /// One failure: a fresh renderer takes over and the sound goes on.
    func testOneFailureKeepsTheSound() throws {
        for url in [try film(), try song()] {
            let events = Events()
            let engine = try playing(url, events)
            defer { engine.shutdown() }
            let old = engine.audioRenderer
            engine.audioRendererFailed(Refused())
            spin(1.5)
            XCTAssertNotEqual(ObjectIdentifier(old), ObjectIdentifier(engine.audioRenderer), url.pathExtension)
            XCTAssertNotNil(engine.audioDecoder, "\(url.pathExtension): sound goes on")
            XCTAssertNotNil(engine.currentAudioStreamIndex)
            XCTAssertGreaterThan(engine.diagnostics.audioBuffers, 0)
            XCTAssertNil(events.failure)
            XCTAssertFalse(events.reachedEnd)
        }
    }

    /// A renderer that fails again and again: a song says so instead of "ending" (the playlist would run through every song).
    func testASongWithNoWorkingOutputFailsVisibly() throws {
        let events = Events()
        let engine = try playing(try song(), events)
        defer { engine.shutdown() }
        engine.audioRendererFailed(Refused())
        spin(0.5)
        engine.audioRendererFailed(Refused())
        spin(3) { events.failure != nil || events.reachedEnd }
        XCTAssertNotNil(events.failure)
        XCTAssertFalse(events.reachedEnd, "a song that cannot be heard is not a finished song")
    }

    /// A film goes on without sound, says so, and gets its sound back when the track is chosen again or the outputs change.
    func testAFilmGoesOnSilentSaysSoAndRecovers() throws {
        for byDevice in [false, true] {
            let events = Events()
            let engine = try playing(try film(), events)
            defer { engine.shutdown() }
            let track = try XCTUnwrap(engine.selectedAudioTrackID)
            engine.audioRendererFailed(Refused())
            spin(0.5)
            engine.audioRendererFailed(Refused())
            spin(1)
            XCTAssertNil(engine.audioDecoder)
            XCTAssertNil(events.failure)
            XCTAssertFalse(events.notices.isEmpty, "the viewer is told why the sound stopped")
            if byDevice { engine.handleAudioDevicesChanged() } else { engine.selectAudioTrack(track) }
            spin(1.5)
            XCTAssertNotNil(engine.audioDecoder, byDevice ? "a device change" : "choosing the track")
            XCTAssertGreaterThan(engine.diagnostics.audioBuffers, 0)
        }
    }
}

// MARK: - A slow audio output (audit ENGINES 16)

@MainActor
final class HuntE1SlowOutputTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// A flush that takes longer than the prebuffer waits must not leave a "playing" window with a stopped clock.
    func testALateFlushDoesNotStopTheClock() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("e1-slow.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { AudioPort.simulatedFlushSeconds = 0; engine.shutdown() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        AudioPort.simulatedFlushSeconds = 2.2
        engine.play()
        engine.seek(to: 5)
        spin(5) { engine.isPlaying }
        spin(2)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.clockRate, 1, "the clock runs")
        let at = engine.currentTime
        spin(1)
        XCTAssertGreaterThan(engine.currentTime, at + 0.5)
    }

    /// A pause made while the flush is still out stays a pause.
    func testAPauseDuringALateFlushStays() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("e1-slow.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { AudioPort.simulatedFlushSeconds = 0; engine.shutdown() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        AudioPort.simulatedFlushSeconds = 2.2
        engine.play()
        engine.seek(to: 5)
        spin(1.7)
        engine.pause()
        spin(1.5)
        XCTAssertEqual(engine.clockRate, 0)
    }
}
