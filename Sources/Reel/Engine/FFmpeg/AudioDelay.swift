import CoreMedia
import Foundation

/// The audio delay the extended engine applies, shared between the main thread (which changes it) and the
/// audio decode thread (which reads it for every buffer). Positive means the sound plays later than the picture.
final class AudioDelayBox: @unchecked Sendable {
    /// The range the menu offers (±5 s); anything beyond is clamped.
    static let limit = 5.0
    private let lock = NSLock()
    private var _seconds: Double = 0

    init(_ seconds: Double = 0) { _seconds = Self.clamped(seconds) }

    var seconds: Double {
        get { lock.lock(); defer { lock.unlock() }; return _seconds }
        set { lock.lock(); _seconds = Self.clamped(newValue); lock.unlock() }
    }

    static func clamped(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        return min(max(seconds, -limit), limit)
    }
}

extension AudioDecoder.Output {
    /// The same audio with every timestamp moved by `seconds`. The synchronizer plays a buffer when the clock reaches
    /// its presentation time, so a later timestamp is a later sound: this is how the delay really reaches the speakers.
    /// The shift is rounded to the buffer's own timescale (the sample rate), so it is exact to a sample.
    func shifted(by seconds: Double) -> AudioDecoder.Output {
        guard seconds != 0, start.isNumeric else { return self }
        let scale = start.timescale
        let delta = CMTime(value: Int64((seconds * Double(scale)).rounded()), timescale: scale)
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return self }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in timing.indices {
            if timing[i].presentationTimeStamp.isNumeric { timing[i].presentationTimeStamp = timing[i].presentationTimeStamp + delta }
            if timing[i].decodeTimeStamp.isNumeric { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp + delta }
        }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleTimingEntryCount: count,
                                                    sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr, let copy else { return self }
        return AudioDecoder.Output(sampleBuffer: copy, start: start + delta, end: end + delta)
    }
}
