import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Lane N5: the two producers of Stream to Network. A stuck encoder is imitated by holding the producer's own queue or thread.
final class HuntN5ProducerTests: XCTestCase {
    /// A camera that changes to a smaller picture: what goes to the encoder must still be the encoder's size. The encoder here is never opened.
    func testAPictureOfAnotherSizeIsScaledToTheEncodersSize() throws {
        let producer = LiveStreamProducer(store: StreamStore())
        let context = try XCTUnwrap(avcodec_alloc_context3(nil))
        context.pointee.width = 1920
        context.pointee.height = 1080
        producer.encoder = context
        defer { producer.stop() }
        for format in [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
            let small = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 1280, height: 720, index: 0, format: format))
            let out = try producer.nv12(small)
            XCTAssertEqual(CVPixelBufferGetWidth(out), 1920)
            XCTAssertEqual(CVPixelBufferGetHeight(out), 1080)
        }
        let own = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 1920, height: 1080, index: 0, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        XCTAssertTrue(try producer.nv12(own) === own, "a picture of the right size goes through untouched")
    }

    func testStoppingALiveStreamDoesNotWaitForAStuckEncoder() {
        let producer = LiveStreamProducer(store: StreamStore())
        let gate = DispatchSemaphore(value: 0)
        producer.holdQueue { gate.wait() }
        let returned = expectation(description: "stop returns")
        DispatchQueue.global().async { producer.stop(); returned.fulfill() }
        wait(for: [returned], timeout: 4)
        XCTAssertFalse(StreamTeardown.wait(limit: 0.1), "quit can still tell that it is not finished")
        gate.signal()
        XCTAssertTrue(StreamTeardown.wait(limit: 5))
    }

    func testStoppingAFileStreamHardlyWaitsForAStuckReadOrEncoder() throws {
        let url = X5.fixture("pattern-h264-aac.mp4")
        let producer = FileStreamProducer(url: url, plan: StreamPlan.make(info: try Demuxer(url: url).info), store: StreamStore())
        XCTAssertTrue(StreamPlan.make(info: try Demuxer(url: url).info).isCopy, "no encoder is involved")
        let gate = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        producer.beforeEachPacket = { entered.signal(); gate.wait(); gate.signal() }
        producer.start()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let started = Date()
        producer.stop()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(StreamTeardown.wait(limit: 0.1))
        gate.signal()
        XCTAssertTrue(StreamTeardown.wait(limit: 5))
    }

    /// The first sound arrives after the stream began without it (a slow microphone): the stream goes on, without sound.
    /// One short hardware encode (a few pictures).
    func testSoundThatComesTooLateIsLeftOutInsteadOfEndingTheStream() throws {
        let store = StreamStore()
        let producer = LiveStreamProducer(store: store, expectsAudio: true)
        func picture(_ n: Int) throws {
            let pixels = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 320, height: 240, index: n, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
            var format: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMTime(value: CMTimeValue(n), timescale: 30), decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample)
            producer.liveSource(didOutputVideo: try XCTUnwrap(sample))
            Thread.sleep(forTimeInterval: 0.05)
        }
        try picture(0)
        Thread.sleep(forTimeInterval: 1.6)
        for n in 1...5 { try picture(n) }
        for i in 0..<20 { producer.liveSource(didOutputAudio: try tone(at: 0.2 + Double(i) * 1024 / 48_000)) }
        for n in 6...10 { try picture(n) }
        producer.stop()
        XCTAssertNil(producer.stats.failure)
        XCTAssertGreaterThan(producer.stats.framesEncoded, 0)
    }

    private func tone(at seconds: Double) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 2048, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 2048, flags: 0, blockBufferOut: &block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: 2048)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(format), sampleCount: 1024,
                                                             presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }
}
