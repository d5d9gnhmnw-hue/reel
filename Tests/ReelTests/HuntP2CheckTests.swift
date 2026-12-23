import AVFoundation
import XCTest
@testable import Reel

/// Added by the check of lane P2: what can be done with a recording of a still screen afterwards, and a film joined from parts.
final class HuntP2CheckTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("p2check") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func ticks(_ url: URL) throws -> (ticks: [Int64], seconds: [Double]) {
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var found: [Int64] = []
        while case .packet(let packet) = demuxer.readPacket() { if packet.streamIndex == index { found.append(packet.pointer.pointee.pts) } }
        found.sort()
        return (found, found.map { FFmpeg.seconds($0, demuxer.timeBase(index)) ?? .nan })
    }

    /// A page that changes for a moment, or once, or never, and stands still for two seconds: the film can be copied and converted, and is as long as the recording.
    func testARecordingOfAStillScreenCanBeCopiedAndConverted() async throws {
        for changes in [8, 2, 1] { try await record(changes: changes) }
    }

    private func record(changes: Int) async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "page", audioOnly: false)
        recorder.sourceStandsStill = true
        let clock = ContinuousClock(), began = clock.now
        for n in 0..<changes {
            let picture = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 320, height: 180, index: n * 20))
            recorder.liveSource(didOutputVideo: try XCTUnwrap(SyntheticMedia.videoSample(picture, time: CMClockGetTime(CMClockGetHostTimeClock()))))
            try await clock.sleep(until: began + .milliseconds(33 * (n + 1)))
        }
        try await Task.sleep(for: .seconds(2))
        let result = await withCheckedContinuation { done in recorder.stop { done.resume(returning: $0) } }
        let page = try result.get().url
        let length = try await AVURLAsset(url: page).load(.duration).seconds
        XCTAssertGreaterThan(length, 2)
        let info = try MediaProbe.probe(page)
        for (preset, from) in [(ConvertPreset.keepQuality, nil), (.keepQuality, 0.1), (.appleHEVC, nil)] as [(ConvertPreset, Double?)] {
            var request = ConvertRequest(source: page, destination: scratch.appendingPathComponent("made-\(UUID().uuidString.prefix(6)).mp4"), preset: preset)
            request.container = .mp4
            if let from { request.from = from; request.to = length; request.isClip = true }
            let made = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
            let last = try ticks(made).seconds.last ?? 0, whole = try await AVURLAsset(url: made).load(.duration).seconds
            XCTAssertEqual(last, length, accuracy: 0.15, "\(preset), \(changes) pictures: the still end is missing")
            // (Convert gives the last picture a length by the film's average rate: with one picture a second up to half a second.)
            XCTAssertEqual(whole, length, accuracy: 0.6, "\(preset), \(changes) pictures: the last picture lasts too long")
        }
    }

    /// Nothing changes for eight seconds and Reel is gone: what was recorded can be opened all the same. A clip out of the middle has its picture too.
    func testAStillRecordingIsOnDiskWhileItRuns() async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "slide", audioOnly: false)
        recorder.sourceStandsStill = true
        let picture = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 320, height: 180, index: 0))
        recorder.liveSource(didOutputVideo: try XCTUnwrap(SyntheticMedia.videoSample(picture, time: CMClockGetTime(CMClockGetHostTimeClock()))))
        try await Task.sleep(for: .seconds(8))
        let left = scratch.appendingPathComponent("left.mov")
        try FileManager.default.copyItem(at: recorder.outputURL, to: left)
        let result = await withCheckedContinuation { done in recorder.stop { done.resume(returning: $0) } }
        let onDisk = (try? await AVURLAsset(url: left).load(.duration).seconds) ?? 0
        XCTAssertGreaterThan(onDisk, 2, "nothing of a still recording is on disk before it is stopped")
        let page = try result.get().url, info = try MediaProbe.probe(page)
        var request = ConvertRequest(source: page, destination: scratch.appendingPathComponent("part.mp4"), preset: .appleHEVC)
        request.container = .mp4; request.from = 2.5; request.to = 6; request.isClip = true
        let part = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
        XCTAssertLessThan(try ticks(part).seconds.first ?? 9, 1.1, "the clip begins without a picture")
    }

    /// Copied, a clip can only begin at a key picture. Where the pictures are a second apart, one key picture in sixty would put its start up to a minute too early (and the
    /// check of the new file would say that its length is wrong). The pictures come with the times of 26 seconds, but at once.
    func testACopiedClipOutOfAStillStretchBeginsNearTheChosenTime() async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "slides", audioOnly: false)
        recorder.sourceStandsStill = true
        let picture = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 320, height: 180, index: 0)), start = CMClockGetTime(CMClockGetHostTimeClock())
        for n in 0..<26 {
            recorder.liveSource(didOutputVideo: try XCTUnwrap(SyntheticMedia.videoSample(picture, time: start + CMTime(value: Int64(n), timescale: 1))))
            for _ in 0..<500 where recorder.videoFrames <= n { try await Task.sleep(for: .milliseconds(10)) }
        }
        let result = await withCheckedContinuation { done in recorder.stop { done.resume(returning: $0) } }
        let page = try result.get().url, info = try MediaProbe.probe(page)
        var request = ConvertRequest(source: page, destination: scratch.appendingPathComponent("copied.mp4"), preset: .keepQuality)
        request.container = .mp4; request.from = 24; request.to = 25; request.isClip = true
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let made = try MediaConverter(request: request, info: info, plan: plan).run()
        let length = try await AVURLAsset(url: made.url).load(.duration).seconds
        XCTAssertLessThan(length, LiveFileRecorder.stillKeySeconds + 2, "the copied clip begins long before the chosen time")
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: made.url, measuredSeconds: made.mediaSeconds)
        XCTAssertEqual(checks.filter { !$0.passed }.map(\.name), [])
    }

    /// Two parts of 23.976, joined with a distance that is no whole number of pictures: even before the join and after it.
    func testAJoinedFilmComesOutEven() throws {
        let film = scratch.appendingPathComponent("joined.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24000/1001", "-frames:v", "400", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-enc_time_base", "1:90000",
                       "-bsf:v", "setts=ts='if(lt(N\\,100)\\,N*1001/24000\\,0.017+N*1001/24000)/TB'", "-y", film.path])
        let info = try MediaProbe.probe(film)
        var request = ConvertRequest(source: film, destination: scratch.appendingPathComponent("made.mov"), preset: .appleH264)
        request.container = .mov
        var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        for i in plan.tracks.indices { if case .encodeVideo(var encode) = plan.tracks[i].action { encode.encoder = "libx264"; plan.tracks[i].action = .encodeVideo(encode) } }
        let made = try ticks(MediaConverter(request: request, info: info, plan: plan).run().url)
        XCTAssertEqual(made.ticks.count, 400)
        XCTAssertEqual(Set(zip(made.ticks.dropFirst(), made.ticks).map { $0 - $1 }).count, 2, "one length for all pictures, and the join")
        XCTAssertLessThan(zip(made.seconds, try ticks(film).seconds).map { abs($0 - $1) }.max() ?? 9, 0.0011)
    }
}
