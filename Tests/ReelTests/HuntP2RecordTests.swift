import AVFoundation
import XCTest
@testable import Reel

/// Lane P2: Record on a screen or window. ScreenCaptureKit sends a picture only when something changed, so a page that stands still sends one and then nothing.
/// The source is made up; the movie file is the real one.
@MainActor
final class HuntP2RecordTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("p2rec")
        ExportPreferences.shared.chooseRecordingFolder(scratch)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// A screen that sends what the test tells it to, on the Mac's own clock.
    private final class StillScreen: LiveCaptureBackend, @unchecked Sendable {
        private weak var handler: LiveBackendHandler?
        private let sound: Bool, size: CGSize
        init(sound: Bool = false, size: CGSize = CGSize(width: 320, height: 180)) { self.sound = sound; self.size = size }
        func start(handler: LiveBackendHandler) async throws -> LiveStartInfo {
            self.handler = handler
            return LiveStartInfo(title: "Page", kind: .screen, size: size, formatText: "", hasVideo: true, hasAudio: sound, audioText: sound ? "System sound" : nil, playsAudio: false)
        }
        func stop() { handler = nil }
        func setMonitor(volume: Float, muted: Bool) {}
        static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
        /// `index` moves the marker in the picture.
        func change(_ index: Int, at time: CMTime = StillScreen.now) {
            guard let picture = SyntheticMedia.pixelBuffer(width: Int(size.width), height: Int(size.height), index: index), let sample = SyntheticMedia.videoSample(picture, time: time) else { return }
            handler?.backend(didOutputVideo: sample)
        }
        /// So much sound in pieces of 20 ms, the first one now.
        func play(seconds: Double) {
            let start = Self.now
            for n in 0..<Int(seconds * 50) { play(piece: n, from: start) }
        }
        func play(piece n: Int, from start: CMTime) {
            guard let piece = SyntheticMedia.audioSample(frames: 960, time: start + CMTime(value: Int64(n), timescale: 50)) else { return }
            handler?.backend(didOutputAudio: piece)
        }
    }

    private func waitUntil(_ timeout: Double = 8, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// Opens the screen, lets it show a picture, records while `act` runs, and gives the finished file.
    private func record(_ screen: StillScreen, _ act: () async -> Void) async throws -> URL {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.startLive(backend: screen, request: LiveRequest(kind: .screen, title: "Page"))
        await waitUntil { model.status == .ready && model.isPlaying }
        screen.change(0)
        await pause(0.3)
        let registry = RecordingRegistry.shared, before = registry.lastRecording
        registry.start(model)
        XCTAssertTrue(registry.isRecording(model))
        await act()
        registry.stop(model)
        await waitUntil(10) { registry.lastRecording != before }
        return try XCTUnwrap(registry.lastRecording == before ? nil : registry.lastRecording, "nothing was recorded")
    }

    private func pictures(_ url: URL) throws -> [Double] {
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        while case .packet(let packet) = demuxer.readPacket() { if packet.streamIndex == index { times.append(FFmpeg.seconds(packet.pts, demuxer.timeBase(index)) ?? .nan) } }
        return times.sorted()
    }

    private func seconds(_ url: URL, _ type: AVMediaType) async throws -> Double {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: type).first
        return try await XCTUnwrap(track, "no such track").load(.timeRange).duration.seconds
    }

    func testAPageThatNeverChangesIsRecordedForAsLongAsItWas() async throws {
        // Longer than one of the pieces the file is written in.
        let long = LiveFileRecorder.fragmentSeconds + 1.5
        let file = try await record(StillScreen()) { await pause(long) }
        let length = try await seconds(file, .video)
        XCTAssertEqual(length, long, accuracy: 0.3)
    }

    func testTheTimeBeforeTheFirstChangeAndAfterTheLastIsInTheFilm() async throws {
        let screen = StillScreen()
        let file = try await record(screen) {
            await pause(1)
            screen.change(10)
            await pause(0.5)
            screen.change(20)
            await pause(1.5)
        }
        let length = try await seconds(file, .video)
        XCTAssertEqual(length, 3, accuracy: 0.3)
        let times = try pictures(file)
        XCTAssertGreaterThanOrEqual(times.count, 3)
        XCTAssertEqual(times.first ?? -1, 0, accuracy: 0.05)
        XCTAssertTrue(times.contains { abs($0 - 1) < 0.2 } && times.contains { abs($0 - 1.5) < 0.25 }, "the changes come when they came: \(times)")
    }

    /// With the Mac's sound: the picture waits for the first sound and is not lost by that.
    func testTheStillPictureWaitsForTheSound() async throws {
        let screen = StillScreen(sound: true)
        let file = try await record(screen) {
            await pause(0.5)
            screen.play(seconds: 0.4)
            await pause(1.5)
        }
        let picture = try await seconds(file, .video), sound = try await seconds(file, .audio)
        XCTAssertEqual(picture, 2, accuracy: 0.3)
        XCTAssertGreaterThan(sound, 0.3)
    }

    /// A slide that stays while somebody talks: one picture, and sound all the time. The writer must not hold the sound back until a picture comes.
    func testTheSoundIsWholeWhileThePictureStandsStill() async throws {
        let screen = StillScreen(sound: true)
        let file = try await record(screen) {
            let start = StillScreen.now, clock = ContinuousClock(), began = clock.now
            for n in 0..<400 {
                screen.play(piece: n, from: start)
                try? await clock.sleep(until: began + .milliseconds(20 * (n + 1)))
            }
        }
        let picture = try await seconds(file, .video)
        XCTAssertEqual(picture, 8, accuracy: 0.4)
        let demuxer = try Demuxer(url: file)
        let index = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        var times: [Double] = []
        while case .packet(let packet) = demuxer.readPacket() { if packet.streamIndex == index { times.append(FFmpeg.seconds(packet.pts, demuxer.timeBase(index)) ?? .nan) } }
        times.sort()
        XCTAssertGreaterThan(Double(times.count) * 1024 / 48_000, 7.6, "sound is missing")
        XCTAssertLessThan(zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 9, 0.05, "there is a hole in the sound")
    }

    /// Sound was asked for and never comes.
    func testTheStillPictureDoesNotWaitForeverForTheSound() async throws {
        let long = try await record(StillScreen(sound: true)) { await pause(2.2) }
        let length = try await seconds(long, .video)
        XCTAssertEqual(length, 2.2, accuracy: 0.3)
        // Stopped while it still waits.
        let short = try await record(StillScreen(sound: true)) { await pause(0.8) }
        let part = try await seconds(short, .video)
        XCTAssertEqual(part, 0.8, accuracy: 0.3)
    }

    /// A picture taken just before the recording began arrives after the one the recording begins with: its time lies before that one.
    func testAPictureThatArrivesLateDoesNotEndTheRecording() async throws {
        let screen = StillScreen()
        let file = try await record(screen) {
            await pause(0.05)
            screen.change(10, at: StillScreen.now - CMTime(value: 1, timescale: 10))
            await pause(0.5)
            screen.change(20)
            await pause(0.5)
        }
        let length = try await seconds(file, .video), count = try pictures(file).count
        XCTAssertEqual(length, 1.05, accuracy: 0.3)
        XCTAssertGreaterThanOrEqual(count, 4, "the late picture is what the screen shows: it is in the film")
    }

    /// A 24-inch iMac's screen, a few pictures: above 4096 across only HEVC is made by the video chip.
    func testALargeScreenIsWrittenByTheVideoChip() async throws {
        let screen = StillScreen(size: CGSize(width: 4480, height: 2520))
        let file = try await record(screen) {
            await pause(0.2)
            screen.change(10)
            await pause(0.2)
        }
        let track = try await AVURLAsset(url: file).loadTracks(withMediaType: .video).first
        let formats = try await XCTUnwrap(track).load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(formats[0]), kCMVideoCodecType_HEVC)
        XCTAssertEqual(CMVideoFormatDescriptionGetDimensions(formats[0]).width, 4480)
    }
}
