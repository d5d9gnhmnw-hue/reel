import AppKit
import Foundation

/// `Reel --video-adjust-report FILE [--adjust SPEC] [--geometry SPEC] [--deinterlace SPEC] [--seconds N]`: plays the file headlessly with that look on and
/// prints which stages are active, which path the frames take (untouched hardware path or the GPU stage), and the measured cost: frames delivered,
/// dropped and late, CPU as a share of one core, and the GPU stage's time per frame. SPEC forms are in VideoLookParsing.swift.
@MainActor
enum VideoAdjustReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--video-adjust-report"), i + 1 < args.count else { return false }
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let url = URL(fileURLWithPath: args[i + 1])
        let seconds = value("--seconds").flatMap(Double.init) ?? 6
        let look = VideoLook.parse(adjust: value("--adjust"), geometry: value("--geometry"), deinterlace: value("--deinterlace"))
        run(url, look: look, seconds: seconds)
        return true
    }

    static func run(_ url: URL, look: VideoLook, seconds: Double) {
        PlayerModel.debugLookOverride = look
        Preferences.shared.queueNextEpisodes = false
        Preferences.shared.autoAdvance = false
        let model = PlayerModel()
        model.open(url, autoplay: true)
        let monitor = SystemMonitor()
        let started = Date()
        var ticks = 0
        var finishing = false
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                ticks += 1
                if ticks == 2 { _ = monitor.sample() }
                let elapsed = Date().timeIntervalSince(started)
                guard elapsed >= seconds, !finishing else { return }
                finishing = true
                timer.invalidate()
                Task { @MainActor in
                    await model.engine?.settleStatistics()
                    let st = model.engine?.statistics()
                    let sys = monitor.sample()
                    print("file: \(url.lastPathComponent)")
                    print("engine: \(model.engineKind?.rawValue ?? "-") · decoder: \(st?.decoder ?? "-") · pixel format: \(st?.pixelFormat ?? "-")")
                    print("look: adjustments=\(look.picture.isNeutral ? "none" : look.picture.summary) · on=\(look.pictureOn) · geometry=\(look.geometry.isDefault ? "none" : "turns \(look.geometry.turns) flipH \(look.geometry.flipHorizontal) flipV \(look.geometry.flipVertical) crop \(look.geometry.crop.preset.rawValue)") · deinterlace=\(look.deinterlace.mode.rawValue)/\(look.deinterlace.method.rawValue)")
                    var stages: [String] = []
                    if look.activePicture?.hasColor == true { stages.append("color (brightness/contrast/saturation/hue/gamma, one GPU pass)") }
                    if look.activePicture?.hasFilters == true { stages.append("filters (sharpen/denoise/deband, same pass)") }
                    if !look.geometry.isDefault { stages.append("geometry (layer transform and clip, no pixels touched)") }
                    if look.deinterlace.mode != .automatic { stages.append("deinterlace \(look.deinterlace.mode.rawValue) \(look.deinterlace.method.rawValue) (software filter)") }
                    print("active stages: \(stages.isEmpty ? "none" : stages.joined(separator: "; "))")
                    let reason = model.pictureUnavailableReason
                    let path: String
                    if look.activePicture == nil { path = "untouched (decoder output goes to the display layer as is)" }
                    else if let reason { path = "not processed: \(reason)" }
                    else { path = "processed (Metal compute on the decoded pixel buffer, IOSurface in and out)" }
                    print("picture path: \(path)")
                    print("video processing row: \(model.videoProcessingStatisticsText)")
                    if let hybrid = model.engine as? HybridEngine {
                        let r = hybrid.pictureStage.report
                        print("gpu stage: processed=\(r.processedFrames) skipped=\(r.skippedFrames) last=\(String(format: "%.3f", r.lastGPUMilliseconds)) ms average=\(String(format: "%.3f", r.averageGPUMilliseconds)) ms note=\(r.lastNote.isEmpty ? "-" : r.lastNote)")
                        if let report = hybrid.deinterlaceReport { print("interlace: \(report.debugLine)") }
                    }
                    print("frames: delivered=\(st?.framesDelivered.map(String.init) ?? "-") dropped=\(st?.droppedFrames.map(String.init) ?? "-") late=\(st?.lateFrames.map(String.init) ?? "-")")
                    print(String(format: "process cpu: %.0f%% of one core · gpu: %@ · clock reached %.2f s", sys.processCPU, sys.gpuUtilization.map { String(format: "%.0f%%", $0) } ?? "n/a", model.currentTime))
                    print("hdr: \(st?.hdr.summary ?? "-")")
                    exit(model.status == .ready ? 0 : 1)
                }
            }
        }
    }
}
