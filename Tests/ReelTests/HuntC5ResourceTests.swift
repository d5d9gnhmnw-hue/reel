import CoreGraphics
import XCTest
@testable import Reel

/// Things left behind or never let go of.
final class HuntC5LeftoverTests: XCTestCase {
    private var scratch: URL!
    private var saved: UserDefaults!

    override func setUpWithError() throws {
        scratch = try X5.scratch("c5left")
        saved = PartialFiles.defaults
        PartialFiles.defaults = MemoryDefaults()
    }
    override func tearDown() {
        PartialFiles.defaults = saved
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func file(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    func testTheNextStartRemovesOnlyListedPartialFilesOfProcessesThatAreGone() throws {
        let gone = try file(".Film.mp4.reel-partial-0A1B2C3D"), mine = try file(".Other.mp4.reel-partial-99999999"), owners = try file("Film.mp4")
        let unlisted = try file(".Else.mp4.reel-partial-11111111")
        PartialFiles.add(gone, process: 999_999)
        PartialFiles.add(mine)
        PartialFiles.add(owners, process: 999_999)   // never a file of this name, whatever the list says
        PartialFiles.sweep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: owners.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unlisted.path))
        XCTAssertEqual(PartialFiles.paths, [mine.path])
    }

    func testAConversionListsItsHiddenFileWhileItWritesAndNotAfter() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let source = X5.fixture("pattern-mpeg2-mp2.ts")
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("copy.mkv"), preset: .keepQuality)
        request.container = .matroska
        let info = try MediaProbe.probe(source, sharesNetworkSession: false)
        let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        nonisolated(unsafe) var during: [String] = []
        converter.stageHook = { stage in if stage == .beforeTrailer { during = PartialFiles.paths } }
        _ = try converter.run()
        XCTAssertEqual(during.count, 1)
        XCTAssertTrue(during.first.map { PartialFiles.isPartialName(URL(fileURLWithPath: $0).lastPathComponent) } ?? false, "\(during)")
        XCTAssertEqual(PartialFiles.paths, [])
    }

    func testPictureSubtitlesLongGoneAreLetGo() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let track = SubtitleTrack()
        for start in [10.0, 500, 1000] {
            var cue = SubtitleCue(start: start, end: start + 2, text: nil)
            cue.bitmaps = [SubtitleCue.Bitmap(image: image, rect: CGRect(x: 0, y: 0, width: 4, height: 4))]
            track.add([cue])
        }
        track.add([SubtitleCue(start: 5, end: 6, text: "words stay")])
        track.dropPictures(endedBefore: 600)
        XCTAssertEqual(track.all.map(\.start), [5, 1000])
    }

    func testTheRewindBufferHoldsFewFilesOpen() throws {
        let policy = try XCTUnwrap(ShiftPolicy.fromSettings())
        XCTAssertLessThanOrEqual(policy.maxBytes / policy.segmentBytes, 64)
        XCTAssertGreaterThanOrEqual(policy.segmentBytes, 8 << 20)
    }
}

@MainActor
final class HuntC5SecondSubtitleTests: XCTestCase {
    private final class Watch: @unchecked Sendable {
        private let lock = NSLock(); private var started = 0, stopped = 0
        func start() { lock.lock(); started += 1; lock.unlock() }
        func stop() { lock.lock(); stopped += 1; lock.unlock() }
        var counts: (started: Int, stopped: Int) { lock.lock(); defer { lock.unlock() }; return (started, stopped) }
    }

    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testTheReadBehindTheSecondTrackStopsWhenNobodyWaitsForIt() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let srt = Fixtures.dir.appendingPathComponent("c5-sub.srt")
        try "1\n00:00:00,500 --> 00:00:02,000\nHello\n".write(to: srt, atomically: true, encoding: .utf8)
        let url = try Fixtures.make("c5-second.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt"], seconds: 6)
        let watch = Watch()
        let real = PlayerModel.loadSecondCues
        defer { PlayerModel.loadSecondCues = real }
        PlayerModel.loadSecondCues = { _, _, interrupt in
            watch.start()
            let end = Date().addingTimeInterval(12)
            while !interrupt.isCancelled, Date() < end { Thread.sleep(forTimeInterval: 0.02) }
            if interrupt.isCancelled { watch.stop() }
            throw ConvertError.cancelled
        }
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        await waitUntil { model.status == .ready }
        let track = try XCTUnwrap(model.embeddedSubtitleTracks.first)
        model.selectSubtitleTrack(nil)
        model.selectSecondSubtitleTrack(track.id)
        await waitUntil { watch.counts.started == 1 }
        model.selectSecondSubtitleTrack(nil)
        await waitUntil(3) { watch.counts.stopped == 1 }
        XCTAssertEqual(watch.counts.stopped, 1, "Off left the read going")
        model.selectSecondSubtitleTrack(track.id)
        await waitUntil { watch.counts.started == 2 }
        model.close()
        await waitUntil(3) { watch.counts.stopped == 2 }
        XCTAssertEqual(watch.counts.stopped, 2, "closing the video left the read going")
    }
}
