import Foundation

/// The live-source rows of the statistics panel (Device, Format, Dropped, and who else receives the frames).
struct LiveStatistics: Equatable {
    var sourceKind: LiveSourceKind
    var device: String
    /// "1920 × 1080 · 30 fps · 420v", or "sound only".
    var format: String
    var droppedFrames = 0
    /// Frames the picture skipped because the view was paused (the device and any stream kept running).
    var pausedFrames = 0
    var elapsed = 0.0
    /// How many sinks (a stream, a recording) are taking the frames, and how many frames they have been handed.
    var sinkCount = 0
    var sinkFrames = 0

    var deviceText: String { "\(sourceKind.label) · \(device)" }

    var droppedText: String {
        var text = droppedFrames == 0 ? "none" : "\(droppedFrames) frame\(droppedFrames == 1 ? "" : "s") (the display or the device was too slow)"
        if pausedFrames > 0 { text += " · \(pausedFrames) held while paused" }
        return text
    }

    var outputText: String? {
        sinkCount == 0 ? nil : "\(sinkCount) receiving · \(sinkFrames) frames handed on"
    }
}
