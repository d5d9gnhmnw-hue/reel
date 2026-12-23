import CoreMedia
import Foundation

/// The hook between the extended engine's decoder and its display layer. With nothing set it hands the very same sample buffer back (one lock and
/// a nil check per frame): the hardware path, zero-copy, is untouched. With adjustments set the frame goes through `PictureProcessor` on the GPU.
final class PictureStage: @unchecked Sendable {
    private let lock = NSLock()
    private var adjustments: PictureAdjustments?
    private var processor: PictureProcessor?
    private var untouchedFrames = 0

    /// Called from the main thread; the next frame the feeder takes uses it.
    func set(_ new: PictureAdjustments?) {
        lock.lock(); defer { lock.unlock() }
        adjustments = new
        if new != nil, processor == nil { processor = PictureProcessor() }
    }

    var current: PictureAdjustments? { lock.lock(); defer { lock.unlock() }; return adjustments }

    func apply(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        lock.lock()
        guard let a = adjustments, let processor else { untouchedFrames += 1; lock.unlock(); return sample }
        lock.unlock()
        return processor.process(sample, a)
    }

    /// What the statistics row and `--video-adjust-report` say about this stage.
    var summary: String {
        lock.lock(); defer { lock.unlock() }
        guard let a = adjustments, let processor else { return "Untouched · hardware frames go straight to the display" }
        let r = processor.report
        var text = "GPU · \(a.activeNames)"
        if !r.format.isEmpty { text += " · \(r.format)" }
        if r.processedFrames > 0 { text += String(format: " · %.2f ms/frame", r.averageGPUMilliseconds) }
        if !r.lastNote.isEmpty { text += " · not applied: \(r.lastNote)" }
        return text
    }

    var report: PictureProcessor.Report { lock.lock(); defer { lock.unlock() }; return processor?.report ?? PictureProcessor.Report() }
}
