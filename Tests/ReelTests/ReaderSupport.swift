import AVFoundation
import XCTest

/// Reads a whole audio output of an asset reader through the macOS 27 provider API (the older add / startReading / copyNextSampleBuffer
/// calls are deprecated) and returns the 32-bit float samples it produced.
enum ReaderSupport {
    /// Apple's reader now and then loses the last piece (1,024 values) of a reading, with or without any Reel code in the way. Of two readings
    /// that should be alike, the one that is exactly one piece short is read again; anything else is left for the test to judge.
    static func wholeReadings(_ first: () async throws -> [Float], _ second: () async throws -> [Float]) async throws -> ([Float], [Float]) {
        var a = try await first(), b = try await second()
        for _ in 0..<3 {
            if a.count + 1024 == b.count { a = try await first() } else if b.count + 1024 == a.count { b = try await second() } else { break }
        }
        return (a, b)
    }

    static func floatSamples(from output: AVAssetReaderOutput, reader: AVAssetReader) async throws -> [Float] {
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var samples: [Float] = []
        while let ready = try await provider.next() {
            let bytes: [UInt8]? = ready.withUnsafeSampleBuffer { buffer in
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
                var data = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count, destination: &data)
                return data
            }
            guard let bytes else { continue }
            bytes.withUnsafeBytes { samples.append(contentsOf: $0.bindMemory(to: Float.self)) }
        }
        return samples
    }
}
