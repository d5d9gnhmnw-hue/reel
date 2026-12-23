import AVFoundation
import AppKit
import Foundation

/// `--snapshot DIR FILE --framing-only`: View ▸ Fit, Fill, a zoom step, a larger zoom and an aspect override on one video, in a
/// 960×600 window (16:10) with a subtitle on screen, one PNG each named `0.1.19-framing-*.png`. The window's own
/// aspect lock is lifted for the first four so the shapes differ the way they do in full screen on a 16:10 display.
extension DebugCommands {
    static func captureFraming(into dir: URL, file: URL?) async {
        guard let file else { print("framing: needs a video FILE"); return }
        let controller = WindowManager.shared.newWindow()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(2.5))
        let model = controller.model
        if let sub = model.subtitleTracks.first { model.selectSubtitleTrack(sub.id) }
        model.pause()
        model.seek(to: 1.2)
        try? await Task.sleep(for: .seconds(1.0))
        func shape(_ window: NSWindow?) {
            window?.contentAspectRatio = .zero
            window?.setContentSize(NSSize(width: 960, height: 600))
            window?.center()
        }
        shape(controller.window)
        try? await Task.sleep(for: .seconds(0.8))

        func report(_ name: String) {
            let size = controller.window?.contentView?.bounds.size ?? .zero
            let layer = model.engine?.layer
            let gravity = (layer as? AVPlayerLayerGravity)?.gravityName ?? "-"
            print("framing \(name): window=\(Int(size.width))×\(Int(size.height)) layer frame=\(layer.map { NSStringFromRect($0.frame) } ?? "-") gravity=\(gravity) · stats: \(model.framingStatisticsText) · cues=\(model.activeCues.compactMap(\.text))")
        }
        func shot(_ name: String) async {
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.7))
            report(name)
            await capture(controller.window, to: dir.appendingPathComponent("0.1.19-framing-\(name).png"))
        }

        await shot("fit")
        model.setFramingMode(.fill)
        await shot("fill")
        model.setFramingMode(.fit)
        for _ in 0..<4 { model.zoomFramingIn() }
        await shot("zoom-in-120")
        for _ in 0..<12 { model.zoomFramingIn() }
        await shot("zoom-in-180")
        model.resetFraming()
        model.setAspectOverride(.r4x3)
        try? await Task.sleep(for: .seconds(0.5))
        await shot("aspect-4x3")
        model.resetFraming()
        model.showsStatistics = true
        model.setFramingMode(.fill)
        shape(controller.window)
        await shot("fill-statistics")
        controller.window?.close()
    }
}

/// Reads the gravity of the two layer kinds the engines host.
protocol AVPlayerLayerGravity { var gravityName: String { get } }
extension AVPlayerLayer: AVPlayerLayerGravity { var gravityName: String { videoGravity.rawValue } }
extension AVSampleBufferDisplayLayer: AVPlayerLayerGravity { var gravityName: String { videoGravity.rawValue } }

/// `--snapshot DIR FILE --video-only [--prefix NAME]`: the Video menu on one video that has black bars and a subtitle: the Video Adjustments panel
/// (neutral, adjusted, bypassed), rotate and flip, every Crop preset including Remove Black Bars, and a color adjustment on the picture. With
/// REEL_SNAPSHOT_INTERLACED=PATH it also captures that interlaced file with Deinterlace Off and On. PNGs are named `<prefix>-video-*.png`.
extension DebugCommands {
    static func captureVideo(into dir: URL, file: URL?, prefix: String) async {
        guard let file else { print("video: needs a video FILE"); return }
        let controller = WindowManager.shared.newWindow()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(2.5))
        let model = controller.model
        if let sub = model.subtitleTracks.first { model.selectSubtitleTrack(sub.id) }
        model.pause()
        model.seek(to: 1.2)
        try? await Task.sleep(for: .seconds(1.0))
        func shape(_ size: NSSize = NSSize(width: 960, height: 600)) {
            controller.window?.contentAspectRatio = .zero
            controller.window?.setContentSize(size)
            controller.window?.center()
        }
        shape()
        try? await Task.sleep(for: .seconds(0.8))
        func shot(_ name: String) async {
            model.noteActivity()
            try? await Task.sleep(for: .seconds(0.8))
            print("video \(name): engine=\(model.engineKind?.rawValue ?? "-") look=\(model.look.isDefault ? "neutral" : "set") framed=\(Int(model.framedNaturalSize.width))×\(Int(model.framedNaturalSize.height)) row=\(model.videoProcessingStatisticsText)")
            await capture(controller.window, to: dir.appendingPathComponent("\(prefix)-video-\(name).png"))
        }
        func reset() { model.resetGeometry(); model.resetPicture(); controller.window?.contentAspectRatio = NSSize(width: 16, height: 9); controller.window?.setContentSize(NSSize(width: 960, height: 540)) }

        controller.window?.contentAspectRatio = NSSize(width: 16, height: 9)
        controller.window?.setContentSize(NSSize(width: 960, height: 540))
        try? await Task.sleep(for: .seconds(0.5))
        await shot("original")
        for (name, preset) in [("crop-16x9", CropChoice.Preset.r16x9), ("crop-4x3", .r4x3), ("crop-185", .r185), ("crop-239", .r239), ("crop-square", .square)] {
            model.setCrop(preset)
            // The window takes the cropped picture's shape (width kept), as it does for a viewer.
            await shot(name)
        }
        model.setCrop(.none)
        model.setCrop(.blackBars)
        for _ in 0..<80 where model.barDetection == .working { try? await Task.sleep(for: .milliseconds(250)) }
        print("video bars: \(model.barDetection) crop=\(model.look.geometry.crop)")
        await shot("crop-black-bars")
        reset()

        model.rotate(right: true); controller.window?.contentAspectRatio = .zero; shape(NSSize(width: 600, height: 760))
        await shot("rotate-right")
        model.rotate(right: true); controller.window?.contentAspectRatio = .zero; shape()
        await shot("rotate-180")
        model.rotate(right: true); controller.window?.contentAspectRatio = .zero; shape(NSSize(width: 600, height: 760))
        await shot("rotate-left")
        reset()
        model.flip(horizontal: true); await shot("flip-horizontal")
        model.flip(horizontal: true); model.flip(horizontal: false); await shot("flip-vertical")
        model.flip(horizontal: true); model.rotate(right: true); controller.window?.contentAspectRatio = .zero; shape(NSSize(width: 600, height: 760))
        await shot("flip-both-rotated")
        reset()

        VideoAdjustmentsWindow.show()
        try? await Task.sleep(for: .seconds(0.8))
        let panel = VideoAdjustmentsWindow.current
        panel?.setFrameOrigin(NSPoint(x: (controller.window?.frame.maxX ?? 900) + 12, y: (controller.window?.frame.maxY ?? 800) - VideoAdjustmentsView.size.height))
        await shot("window-with-panel-neutral")
        await capture(panel, to: dir.appendingPathComponent("\(prefix)-video-panel-neutral.png"))
        var adjusted = PictureAdjustments(); adjusted.brightness = 0.1; adjusted.contrast = 1.25; adjusted.saturation = 1.5; adjusted.hue = -20; adjusted.gamma = 1.2; adjusted.sharpen = 0.4
        model.setPicture(adjusted)
        try? await Task.sleep(for: .seconds(2.0))
        await shot("window-with-panel-adjusted")
        await capture(panel, to: dir.appendingPathComponent("\(prefix)-video-panel-adjusted.png"))
        model.setPictureOn(false)
        try? await Task.sleep(for: .seconds(1.5))
        await shot("window-with-panel-bypassed")
        await capture(panel, to: dir.appendingPathComponent("\(prefix)-video-panel-bypassed.png"))
        var gray = PictureAdjustments(); gray.saturation = 0
        model.setPicture(gray)
        try? await Task.sleep(for: .seconds(1.5))
        await shot("picture-gray")
        model.showsStatistics = true
        try? await Task.sleep(for: .seconds(0.8))
        await shot("statistics-row")
        model.showsStatistics = false
        VideoAdjustmentsWindow.close()
        reset()

        if let path = ProcessInfo.processInfo.environment["REEL_SNAPSHOT_INTERLACED"] {
            model.open(URL(fileURLWithPath: path), autoplay: true)
            try? await Task.sleep(for: .seconds(2.0))
            model.pause(); model.seek(to: 0.9)
            try? await Task.sleep(for: .seconds(1.2))
            shape()
            var off = DeinterlaceChoice(); off.mode = .off
            model.setDeinterlace(off)
            try? await Task.sleep(for: .seconds(2.5))
            await shot("deinterlace-off")
            var on = DeinterlaceChoice(); on.mode = .automatic
            model.setDeinterlace(on)
            try? await Task.sleep(for: .seconds(2.5))
            await shot("deinterlace-on")
        }
        controller.window?.close()
    }
}
