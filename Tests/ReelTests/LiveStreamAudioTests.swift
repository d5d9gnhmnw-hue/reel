import AVFoundation
import XCTest
@testable import Reel

/// A live source's sound goes out in the stream, as AAC, on the same clock as its pictures. The fake capture flashes the picture white and beeps at
/// the same instant once a second; AVFoundation (the judge a Mac or iPhone viewer would use) reads the stream back and the two are compared.
// The reader API this reads back with is deprecated in favor of providers that need an async context; the judge stays the simple one.
@available(macOS, deprecated: 27.0)
final class LiveStreamAudioTests: XCTestCase {
    @MainActor
    private func stream(_ backend: FakeCaptureBackend, seconds: Double) async throws -> (data: URL, session: StreamSession, state: StreamWindowState, model: PlayerModel) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.startLive(backend: backend, request: LiveRequest(kind: backend.kind, title: backend.title))
        let ready = Date().addingTimeInterval(5)
        while !(model.status == .ready && model.isPlaying), Date() < ready { try await Task.sleep(for: .milliseconds(10)) }
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        let session = try XCTUnwrap(state.session, state.failure ?? "no session")
        try await Task.sleep(for: .seconds(seconds))
        let store = session.store
        var file = try XCTUnwrap(store.initializationData)
        XCTAssertEqual(store.retainedCount, store.segmentCount, "every segment is still held, so the file starts at the beginning")
        for i in 0..<store.segmentCount { if let s = store.segment(i) { file.append(s) } }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-audio-\(UUID().uuidString).mp4")
        try file.write(to: url)
        return (url, session, state, model)
    }

    private func readBack(_ url: URL) async throws -> (flashes: [Double], onsets: [Double], hasAudio: Bool, hasVideo: Bool, audioFormat: String) {
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        var flashes: [Double] = [], onsets: [Double] = []
        var audioFormat = ""
        if let video {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(out)
            reader.startReading()
            var wasWhite = false
            var firstVideoPTS: Double?
            while let sample = out.copyNextSampleBuffer() {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                if firstVideoPTS == nil { firstVideoPTS = CMSampleBufferGetPresentationTimeStamp(sample).seconds; }
                CVPixelBufferLockBaseAddress(pixels, .readOnly)
                let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(pixels)
                let x = CVPixelBufferGetWidth(pixels) - 3, y = 4
                let white = base[y * stride + x * 4 + 1] > 200
                CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
                if white, !wasWhite { flashes.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
                wasWhite = white
            }
        }
        if let audio {
            if let d = try await audio.load(.formatDescriptions).first { audioFormat = fourCC(CMFormatDescriptionGetMediaSubType(d)) }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                                                              AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48_000])
            reader.add(out)
            reader.startReading()
            var lastLoud = -10.0
            while let sample = out.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                data.withUnsafeBytes { raw in
                    let samples = raw.bindMemory(to: Int16.self)
                    for i in 0..<samples.count {
                        let level = abs(Double(samples[i])) / 32768
                        guard level > 0.05 else { continue }
                        let time = start + Double(i) / 48_000
                        if time - lastLoud > 0.3 { onsets.append(time) }
                        lastLoud = time
                    }
                }
            }
        }
        return (flashes, onsets, audio != nil, video != nil, audioFormat)
    }

    private func fourCC(_ v: FourCharCode) -> String { String(bytes: [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)], encoding: .ascii) ?? "" }

    @MainActor
    func testTheSoundOfACameraGoesOutAsAACWithinFortyMillisecondsOfThePicture() async throws {
        let backend = FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: true, title: "Test Camera", kind: .camera, beepAndFlash: true)
        let (url, session, state, model) = try await stream(backend, seconds: 9.5)
        defer { try? FileManager.default.removeItem(at: url) }
        let stats = session.productionStats
        XCTAssertNil(stats.failure)
        let result = try await readBack(url)
        XCTAssertTrue(result.hasVideo && result.hasAudio, "the stream carries both")
        XCTAssertEqual(result.audioFormat, "aac ")
        XCTAssertGreaterThanOrEqual(result.flashes.count, 4)
        XCTAssertGreaterThanOrEqual(result.onsets.count, 4)
        var worst = 0.0
        for flash in result.flashes {
            guard let beep = result.onsets.min(by: { abs($0 - flash) < abs($1 - flash) }) else { continue }
            worst = max(worst, abs(beep - flash))
        }
        print("LIVE-STREAM-SYNC flashes=\(result.flashes.map { String(format: "%.3f", $0) }) beeps=\(result.onsets.map { String(format: "%.3f", $0) }) worst=\(String(format: "%.1f", worst * 1000)) ms")
        XCTAssertLessThan(worst, 0.040, "the beep and the flash are \(worst * 1000) ms apart in the stream")
        model.close()
        _ = state
    }

    @MainActor
    func testSoundAndPictureStayInStepWhenTheFirstPicturesNeverArrive() async throws {
        let backend = FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: true, title: "Test Camera", kind: .camera, beepAndFlash: true, videoStartsAtFrame: 7)
        let (url, session, state, model) = try await stream(backend, seconds: 9.5)
        defer { try? FileManager.default.removeItem(at: url) }
        let stats = session.productionStats
        XCTAssertNil(stats.failure)
        let result = try await readBack(url)
        XCTAssertTrue(result.hasVideo && result.hasAudio, "the stream carries both")
        XCTAssertEqual(result.audioFormat, "aac ")
        XCTAssertGreaterThanOrEqual(result.flashes.count, 4)
        XCTAssertGreaterThanOrEqual(result.onsets.count, 4)
        var worst = 0.0
        for flash in result.flashes {
            guard let beep = result.onsets.min(by: { abs($0 - flash) < abs($1 - flash) }) else { continue }
            worst = max(worst, abs(beep - flash))
        }
        print("LIVE-STREAM-SYNC flashes=\(result.flashes.map { String(format: "%.3f", $0) }) beeps=\(result.onsets.map { String(format: "%.3f", $0) }) worst=\(String(format: "%.1f", worst * 1000)) ms")
        XCTAssertLessThan(worst, 0.040, "the beep and the flash are \(worst * 1000) ms apart in the stream")
        model.close()
        _ = state
    }

    @MainActor
    func testAMicrophoneAloneStreamsAsSoundOnly() async throws {
        let backend = FakeCaptureBackend(frameRate: 30, withAudio: true, title: "Test Microphone", kind: .microphone, beepAndFlash: true)
        let (url, session, _, model) = try await stream(backend, seconds: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(session.productionStats.failure)
        let result = try await readBack(url)
        XCTAssertTrue(result.hasAudio)
        XCTAssertFalse(result.hasVideo)
        XCTAssertGreaterThanOrEqual(result.onsets.count, 3, "the beeps are in the stream")
        model.close()
    }

    @MainActor
    func testACameraWithoutSoundStaysPicturesOnly() async throws {
        let backend = FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: false, title: "Test Camera", kind: .camera)
        let (url, session, _, model) = try await stream(backend, seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(session.productionStats.failure)
        let result = try await readBack(url)
        XCTAssertTrue(result.hasVideo)
        XCTAssertFalse(result.hasAudio)
        model.close()
    }
}
