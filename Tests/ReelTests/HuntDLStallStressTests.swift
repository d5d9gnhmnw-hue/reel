import AVFoundation
import CoreMedia
import Synchronization
import XCTest
@testable import Reel

/// Lane DL: the stall monitor's look at a renderer against the renderer's own "room again" call, on many ports at once.
///
/// Until 1.0.3 the look began by canceling the task suspended in `receiver.enqueue`; when room was freed in the same few microseconds the two
/// waited for each other's lock, with the main thread behind them (a full run hung for 54 minutes). One port meets that moment once in many
/// thousand looks. Here dozens of ports are looked at as often as the monitor can, at several speeds, with samples due just when their look is.
@MainActor
final class HuntDLStallStressTests: XCTestCase {
    /// What one port has done. Atomics only: when a port hangs, its locks are held.
    private final class Lane: Sendable {
        let accepted = Atomic<Int>(0), other = Atomic<Int>(0), probes = Atomic<Int>(0)
        let lastMove = Atomic<UInt64>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        let finished = Atomic<Bool>(false)
        let name: String
        init(_ name: String) { self.name = name }
        func note(_ outcome: EnqueueOutcome, probes count: Int) {
            if case .accepted = outcome { accepted.add(1, ordering: .relaxed) } else { other.add(1, ordering: .relaxed) }
            probes.store(count, ordering: .relaxed)
            lastMove.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .releasing)
        }
        var stillFor: Double {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), last = lastMove.load(ordering: .acquiring)
            return finished.load(ordering: .acquiring) || last > now ? 0 : Double(now - last) / 1e9
        }
    }

    /// Longer in a full run, where the Mac is crowded, than in a soak of its own.
    private nonisolated static let limit = ProcessInfo.processInfo.environment["REEL_STALL_STRESS"] == nil ? 20.0 : 6.0

    /// A plain thread that ends the process when one lane has not moved for `limit` seconds (the slowest healthy wait here is a quarter of a second),
    /// and says how many looks it took to get there.
    private func watch(_ lanes: [Lane], started: UInt64, over: AtomicFlag) {
        let thread = Thread {
            while !over.isSet {
                usleep(50_000)
                guard let stuck = lanes.first(where: { $0.stillFor > Self.limit }), !over.isSet else { continue }
                let looks = lanes.reduce(0) { $0 + $1.probes.load(ordering: .relaxed) }
                let samples = lanes.reduce(0) { $0 + $1.accepted.load(ordering: .relaxed) }
                let still = lanes.filter { $0.stillFor > 1 }.count
                let seconds = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e9 - stuck.stillFor
                HangWatchdog.leave("STALLSTRESS HUNG after \(String(format: "%.1f", seconds)) s, \(looks) looks, \(samples) samples: \(stuck.name) stands still, and \(still) of \(lanes.count) ports with it")
            }
        }
        thread.name = "test-hang-watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func testLooksLandingOnRoomBeingFreedNeverHangOnManyPorts() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seconds = Double(environment["REEL_STALL_STRESS"] ?? "") ?? 3
        let videoPorts = Int(environment["REEL_STALL_PORTS"] ?? "") ?? 32
        let soundPorts = Int(environment["REEL_STALL_SOUND_PORTS"] ?? "") ?? 6
        let deadline = Date().addingTimeInterval(seconds)
        let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var lanes: [Lane] = []
        var video: [(VideoPort, AVSampleBufferRenderSynchronizer, AVSampleBufferDisplayLayer)] = []
        var sound: [(AudioPort, AVSampleBufferRenderSynchronizer)] = []
        for i in 0..<videoPorts {
            let rate = [1.0, 0.5, 2.0, 1.5, 3.0, 4.0][i % 6]
            let layer = AVSampleBufferDisplayLayer()
            let synchronizer = AVSampleBufferRenderSynchronizer()
            let port = VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer) { _ in }
            video.append((port, synchronizer, layer))
            let lane = Lane("video \(i) at \(rate)x")
            lanes.append(lane)
            // Room is freed about every tenth of a second of wall time, a little different on each port, so the moment walks across the
            // monitor's 50 ms polls. (A renderer holds five pictures, and a sample due more than 1.25 s ahead is not looked at.)
            let step = min(rate * (0.1 + Double(i % 11) * 0.0037), 0.22)
            synchronizer.setRate(Float(rate), time: .zero)
            Task.detached {
                var t = 0.0, n = 0
                while Date() < deadline {
                    port.setStallWindow(rate * (0.001 + Double(n % 7) * 0.02))
                    let outcome = await port.enqueue(HuntDLSamples.frame(at: t, duration: step))
                    lane.note(outcome, probes: port.stallProbes)
                    t += step; n += 1
                }
                lane.finished.store(true, ordering: .releasing)
            }
        }
        for i in 0..<soundPorts {
            let renderer = AVSampleBufferAudioRenderer()
            renderer.isMuted = true
            let synchronizer = AVSampleBufferRenderSynchronizer()
            let port = AudioPort(synchronizer: synchronizer, renderer: renderer, onFailure: { _ in }, onAutomaticFlush: {})
            port.expectCompressedAudio(true)
            sound.append((port, synchronizer))
            let lane = Lane("sound \(i)")
            lanes.append(lane)
            synchronizer.setRate(1, time: .zero)
            Task.detached {
                var t = 0.0
                while Date() < deadline {
                    let outcome = await port.enqueue(HuntDLSamples.pcm(at: t))
                    lane.note(outcome, probes: port.stallProbes)
                    t += 0.02
                }
                lane.finished.store(true, ordering: .releasing)
            }
        }
        let over = AtomicFlag()
        watch(lanes, started: started, over: over)
        // Meanwhile the main thread does what the app's does: it reads the counts and changes speed, both under the monitor's lock.
        var turn = 0
        while !lanes.allSatisfy({ $0.finished.load(ordering: .acquiring) }) {
            try await Task.sleep(for: .milliseconds(5))
            let (port, synchronizer, _) = video[turn % video.count]
            _ = port.stallProbes
            if turn % 40 == 39 { synchronizer.rate = synchronizer.rate }
            turn += 1
        }
        over.set()
        let looks = lanes.map { $0.probes.load(ordering: .relaxed) }
        let accepted = lanes.reduce(0) { $0 + $1.accepted.load(ordering: .relaxed) }, other = lanes.reduce(0) { $0 + $1.other.load(ordering: .relaxed) }
        print("STALLSTRESS \(Int(seconds)) s, \(videoPorts) video + \(soundPorts) sound ports: \(looks.reduce(0, +)) looks (per port \(looks)), \(accepted) accepted, \(other) other, no hang")
        XCTAssertGreaterThan(looks.reduce(0, +), Int(seconds) * videoPorts / 2, "the ports were hardly looked at: this run proves nothing")
        XCTAssertEqual(other, 0, "a healthy renderer lost or refused samples")
        for (port, synchronizer, _) in video { await port.detach(from: synchronizer) }
        for (port, synchronizer) in sound { await port.detach(from: synchronizer) }
    }
}

/// Samples for the ports of these tests.
enum HuntDLSamples {
    static func frame(at seconds: Double, duration: Double = 0.1) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 36, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: duration, preferredTimescale: 60_000),
                                        presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 60_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    static func sound(at seconds: Double, format asbd: AudioStreamBasicDescription, frames: Int, bytes: Int, packets: [AudioStreamPacketDescription]? = nil) -> CMSampleBuffer {
        var asbd = asbd
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames,
                                                              presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: packets, sampleBufferOut: &sample)
        return sample!
    }

    static func pcm(at seconds: Double, frames: Int = 960) -> CMSampleBuffer {
        sound(at: seconds, format: AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
                                                               mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0), frames: frames, bytes: frames * 8)
    }

    /// One packet that claims to be AAC and is not (the shape of a rejected Dolby format, see DolbyAudioFormat.makeFormatDescription).
    static func rejected(at seconds: Double) -> CMSampleBuffer {
        sound(at: seconds, format: AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1536,
                                                               mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0),
              frames: 1, bytes: 768, packets: [AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: 768)])
    }
}
