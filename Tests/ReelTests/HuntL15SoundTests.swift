import CoreAudio
import XCTest
@testable import Reel

/// Lane L15: Normalize Volume after a damaged spot, and surround channels named one by one.
final class HuntL15SoundTests: XCTestCase {
    private let rate = 48_000.0

    private func sine(seconds: Double) -> [Float] {
        let frames = Int(rate * seconds)
        var out = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            let v = 0.3 * Float(sin(2 * Double.pi * 440 * Double(f) / rate))
            out[2 * f] = v
            out[2 * f + 1] = v
        }
        return out
    }

    /// One frame of 1,024 samples at 100 and more times full scale, as a decoder gives after a damaged spot.
    private func burst(_ samples: inout [Float], at frame: Int) {
        for f in frame..<(frame + 1024) { for c in 0..<2 { samples[2 * f + c] = f % 2 == 0 ? 1000 : -1000 } }
    }

    private func blocks(of samples: [Float]) -> [Float] {
        let collector = LoudnessCollector()
        let meter = LoudnessMeter(sampleRate: rate, roles: .stereo(2), sink: collector)
        var copy = samples
        copy.withUnsafeMutableBufferPointer { buffer in
            let table = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
            defer { table.deallocate() }
            table[0] = buffer.baseAddress!
            table[1] = buffer.baseAddress! + 1
            meter.process(table: table, frameStride: 2, frames: buffer.count / 2)
        }
        return collector.blocks
    }

    func testOneLoudBurstDoesNotDecideTheLoudnessOfTheFile() throws {
        var samples = sine(seconds: 60)
        let clean = try XCTUnwrap(Loudness.integrated(blocks(of: samples)))
        burst(&samples, at: 1_440_000)
        let damaged = try XCTUnwrap(Loudness.integrated(blocks(of: samples)))
        XCTAssertEqual(damaged, clean, accuracy: 1)
    }

    func testOneSampleThatIsNotANumberDoesNotStopTheMeter() {
        var samples = sine(seconds: 60)
        samples[2 * 1_440_000] = .nan
        XCTAssertEqual(blocks(of: samples).filter { $0 > -70 }.count, 597)
    }

    /// The scan ahead feeds the meter itself, past the audio stage.
    func testTheScanAheadIsNotFooledByALoudBurst() throws {
        var samples = sine(seconds: 60)
        let clean = try scanned(samples)
        burst(&samples, at: 1_440_000)
        XCTAssertEqual(try scanned(samples), clean, accuracy: 1)
    }

    private func scanned(_ samples: [Float]) throws -> Double {
        var data = Data()
        func text(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func word(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func half(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 4)
        text("RIFF"); word(36 + bytes); text("WAVE")
        text("fmt "); word(16); half(3); half(2); word(48_000); word(48_000 * 8); half(8); half(32)
        text("data"); word(bytes)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-l15-\(UUID().uuidString).wav")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try LoudnessScanner(url: url, streamIndex: nil).run()
        return try XCTUnwrap(Loudness.integrated(result.blocks))
    }

    // MARK: Channel labels

    private func labels(named: [UInt32], count: Int, room: Int) -> [Int]? {
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let stride = MemoryLayout<AudioChannelDescription>.stride
        let size = offset + room * stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let layout = raw.bindMemory(to: AudioChannelLayout.self, capacity: 1)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mNumberChannelDescriptions = UInt32(count)
        for (n, label) in named.enumerated() {
            raw.storeBytes(of: label, toByteOffset: offset + n * stride, as: UInt32.self)
        }
        return AudioDynamicsTap.channelLabels(layout: layout, size: size)
    }

    func testChannelsNamedOneByOneAreAllRead() throws {
        let file: [UInt32] = [1, 3, 2, 5, 6, 4]   // L C R Ls Rs LFE
        let found = try XCTUnwrap(labels(named: file, count: 6, room: 6))
        XCTAssertEqual(found, file.map { Int($0) })
        let roles = AudioChannelRoles.full(labels: found)
        XCTAssertEqual(roles.center, 1)
        XCTAssertEqual(roles.lfe, 5)
    }

    func testMoreChannelsThanTheLayoutHoldsAreNotRead() {
        XCTAssertNil(labels(named: [1, 3, 2, 5, 6, 4], count: 7, room: 6))
    }
}
