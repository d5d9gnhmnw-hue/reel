import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Lane DL: the stall monitor's look on the system's own renderers.
@MainActor
final class HuntDLRendererTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _accepted = 0, _other = 0, _failures = 0, _longest = 0.0, _ended = false
        private var last = Date()
        func note(_ outcome: EnqueueOutcome) {
            lock.withLock {
                if case .accepted = outcome { _accepted += 1 } else { _other += 1 }
                _longest = max(_longest, Date().timeIntervalSince(last)); last = Date()
            }
        }
        func fail() { lock.withLock { _failures += 1 } }
        func end() { lock.withLock { _ended = true } }
        var accepted: Int { lock.withLock { _accepted } }
        var other: Int { lock.withLock { _other } }
        var failures: Int { lock.withLock { _failures } }
        var longest: Double { lock.withLock { _longest } }
        var ended: Bool { lock.withLock { _ended } }
    }

    private var watchdog: HangWatchdog?
    override func setUp() async throws { watchdog = HangWatchdog(name, limit: 60) }
    override func tearDown() async throws { watchdog?.disarm(); watchdog = nil }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Sound the system rejects: the enqueue waits for ever, and the look finds the failure soon enough for the fallback to PCM.
    func testRejectedSoundIsFoundWhileAnEnqueueWaits() async {
        let renderer = AVSampleBufferAudioRenderer()
        renderer.isMuted = true
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let log = Log()
        let port = AudioPort(synchronizer: synchronizer, renderer: renderer, onFailure: { _ in log.fail() }, onAutomaticFlush: {})
        port.expectCompressedAudio(true)
        synchronizer.setRate(1, time: .zero)
        let started = Date()
        let feeding = Task.detached {
            var t = 0.0
            while !Task.isCancelled {
                let outcome = await port.enqueue(HuntDLSamples.rejected(at: t))
                log.note(outcome)
                if case .failed = outcome { log.end(); return }
                t += 0.032
            }
        }
        await wait(6) { log.ended }
        print("DLFACT rejected sound: failed after \(String(format: "%.2f", Date().timeIntervalSince(started))) s, \(log.accepted) taken before, looks \(port.stallProbes)")
        XCTAssertTrue(log.ended, "the failure was never found")
        XCTAssertEqual(log.failures, 1, "reported once")
        feeding.cancel()
        port.flush()
        await port.detach(from: synchronizer)
    }

    /// One of the renderer's own "room again" calls is lost, and nobody calls again: a system that forgets it. Playback goes on by itself after a moment.
    func testPlaybackGoesOnWhenTheSystemForgetsToSayThereIsRoom() async throws {
        for isVideo in [true, false] {
            let synchronizer = AVSampleBufferRenderSynchronizer()
            let log = Log()
            let layer = AVSampleBufferDisplayLayer()
            let sound = AVSampleBufferAudioRenderer()
            sound.isMuted = true
            let renderer: NSObject = isVideo ? layer.sampleBufferRenderer : sound
            let video = isVideo ? VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer) { _ in log.fail() } : nil
            let audio = isVideo ? nil : AudioPort(synchronizer: synchronizer, renderer: sound, onFailure: { _ in log.fail() }, onAutomaticFlush: {})
            let sink: any SampleSink = isVideo ? video! : audio!
            synchronizer.setRate(1, time: .zero)
            let feeding = Task.detached {
                var t = 0.0
                while !Task.isCancelled {
                    log.note(await sink.enqueue(isVideo ? HuntDLSamples.frame(at: t, duration: 0.04) : HuntDLSamples.pcm(at: t)))
                    t += isVideo ? 0.04 : 0.02
                }
                log.end()
            }
            await wait(1.5)
            let before = log.accepted, usual = log.longest
            let set = Selector(("_setReadyForMoreMediaDataHandler:")), get = Selector(("_readyForMoreMediaDataHandler"))
            try reelSkipUnless(renderer.responds(to: set) && renderer.responds(to: get), "this system has no such call to take away")
            let original = unsafeBitCast(renderer.perform(get).takeUnretainedValue(), to: (@convention(block) () -> Void).self)
            let calls = LiveCounter()
            let forgetful: @convention(block) () -> Void = {
                calls.increment()
                if calls.value > 1 { original() }   // the first one is lost, the ones after it arrive
            }
            _ = renderer.perform(set, with: unsafeBitCast(forgetful, to: AnyObject.self))
            await wait(4)
            let gained = log.accepted - before
            print("DLFACT forgotten call, \(isVideo ? "video" : "sound"): \(before) before, \(gained) after, longest wait \(String(format: "%.2f", log.longest)) s (usual \(String(format: "%.2f", usual)) s), looks \(isVideo ? video!.stallProbes : audio!.stallProbes), calls \(calls.value)")
            XCTAssertGreaterThan(calls.value, 1, "no call was lost: this proves nothing")
            XCTAssertGreaterThan(gained, isVideo ? 70 : 140, "\(isVideo ? "video" : "sound") never came back")
            XCTAssertEqual(log.failures, 0)
            feeding.cancel()
            let end = Date().addingTimeInterval(5)
            while !log.ended, Date() < end { sink.flush(); await wait(0.05) }
            XCTAssertTrue(log.ended)
            if let video { await video.detach(from: synchronizer) }
            if let audio { await audio.detach(from: synchronizer) }
        }
    }

    /// How the picture renderer really loses a call (seen about once in 50,000 pictures): its note "full" is written again just after the call was made, so no
    /// other call follows. Here that is done to it on purpose. The look makes it read its queue again: a short hitch, and no picture is dropped.
    func testAStaleFullNoteIsCuredWithoutDroppingAPicture() async throws {
        let synchronizer = AVSampleBufferRenderSynchronizer(), log = Log(), layer = AVSampleBufferDisplayLayer()
        let renderer = layer.sampleBufferRenderer as NSObject
        let set = Selector(("_setReadyForMoreMediaDataHandler:")), get = Selector(("_readyForMoreMediaDataHandler"))
        let port = VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer) { _ in log.fail() }
        try reelSkipUnless(renderer.responds(to: set) && renderer.responds(to: get) && class_getInstanceVariable(type(of: renderer), "_aboveHighWaterLevel") != nil,
                           "this system keeps no such note")
        synchronizer.setRate(1, time: .zero)
        let feeding = Task.detached {
            var t = 0.0
            while !Task.isCancelled { log.note(await port.enqueue(HuntDLSamples.frame(at: t, duration: 0.04))); t += 0.04 }
            log.end()
        }
        await wait(1.5)
        let before = log.accepted, looks = port.stallProbes
        let original = unsafeBitCast(renderer.perform(get).takeUnretainedValue(), to: (@convention(block) () -> Void).self)
        let calls = LiveCounter()
        let stale = UncheckedSendable(renderer)
        let forgetful: @convention(block) () -> Void = {
            calls.increment()
            if calls.value == 1 { stale.value.setValue(true, forKey: "aboveHighWaterLevel") } else { original() }
        }
        _ = renderer.perform(set, with: unsafeBitCast(forgetful, to: AnyObject.self))
        await wait(3)
        print("DLFACT stale note: \(before) before, \(log.accepted - before) after, longest wait \(String(format: "%.2f", log.longest)) s, looks \(port.stallProbes - looks), calls \(calls.value)")
        XCTAssertGreaterThan(calls.value, 1, "no call was lost, or none came again")
        XCTAssertGreaterThan(port.stallProbes - looks, 0, "nothing was lost: this proves nothing")
        XCTAssertLessThan(log.longest, 0.7, "the picture stood still for longer than it has to")
        XCTAssertEqual(log.other + log.failures, 0)
        feeding.cancel()
        let end = Date().addingTimeInterval(5)
        while !log.ended, Date() < end { port.flush(); await wait(0.05) }
        XCTAssertTrue(log.ended)
        await port.detach(from: synchronizer)
    }

    /// Being asked again and again costs no picture: as many are shown as without, and none is dropped or broken.
    func testAskingForRoomDropsNothing() async {
        var shown: [Int] = []
        for asking in [false, true] {
            let synchronizer = AVSampleBufferRenderSynchronizer(), layer = AVSampleBufferDisplayLayer(), renderer = layer.sampleBufferRenderer
            let port = VideoPort(synchronizer: synchronizer, renderer: renderer) { _ in }
            let feeding = Task.detached { for n in 0..<60 { _ = await port.enqueue(HuntDLSamples.frame(at: Double(n) * 0.05, duration: 0.05)) } }
            await wait(0.3)
            synchronizer.setRate(1, time: .zero)
            let like = UncheckedSendable(HuntDLSamples.frame(at: 0, duration: 0.05)), end = Date().addingTimeInterval(8)
            var asked = 0
            while synchronizer.currentTime().seconds < 3.2, Date() < end {
                if asking { port.askForRoom(like: like); asked += 1 }
                await wait(0.004)
            }
            let metrics = await renderer.videoPerformanceMetrics
            print("DLFACT asked \(asked) times: \(metrics?.totalNumberOfFrames ?? -1) pictures, \(metrics?.numberOfDroppedFrames ?? -1) dropped, \(metrics?.numberOfCorruptedFrames ?? -1) broken")
            shown.append(metrics?.totalNumberOfFrames ?? -1)
            XCTAssertEqual(metrics?.numberOfDroppedFrames, 0)
            XCTAssertEqual(metrics?.numberOfCorruptedFrames, 0)
            if asking { XCTAssertGreaterThan(asked, 100) }
            port.flush(); await feeding.value
            await port.detach(from: synchronizer)
        }
        XCTAssertGreaterThan(shown[0], 50, "nothing was counted: this proves nothing")
        XCTAssertEqual(shown[0], shown[1])
    }
}
