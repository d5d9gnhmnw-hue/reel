import AppKit
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

/// Reads back how bright a SwiftUI view really renders, in linear light where 1.0 is SDR white. `ImageRenderer` in
/// `.extendedLinear` keeps values above 1.0, so this proves what a view's colors reach, with no display needed.
@MainActor
enum HDRInterfaceProbe {
    /// The brightest linear component of any pixel when `view` is drawn over black at `size`; nil if it could not be read.
    static func peak<V: View>(of view: V, size: CGSize = CGSize(width: 96, height: 96), hdr: HDRInterface = .off) -> Double? {
        let content = view
            .environment(\.hdrInterface, hdr)
            .frame(width: size.width, height: size.height)
            .background(Color.black)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        renderer.colorMode = .extendedLinear
        guard let image = renderer.cgImage else { return nil }
        return maxLinear(image)
    }

    /// The brightest and the dimmest linear component of every pixel (row by row) when `view` is drawn over black at `size`.
    static func pixelPeaks<V: View>(of view: V, size: CGSize, hdr: HDRInterface) -> (width: Int, height: Int, peaks: [Float], floors: [Float])? {
        let content = view
            .environment(\.colorScheme, .dark)
            // ImageRenderer cannot draw Liquid Glass (it draws nothing for the whole view), so the panels are drawn with their
            // solid look (the Reduce Transparency one); the marks drawn on them are the same.
            .environment(\.reelA11y, ReelA11y(reduceTransparency: true))
            .environment(\.hdrInterface, hdr)
            .frame(width: size.width, height: size.height)
            .background(Color.black)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        renderer.colorMode = .extendedLinear
        guard let image = renderer.cgImage, let pixels = halfFloatPixels(image) else { return nil }
        var peaks = [Float](repeating: 0, count: image.width * image.height)
        var floors = peaks
        for i in 0..<peaks.count {
            let r = Float(pixels[i * 4]), g = Float(pixels[i * 4 + 1]), b = Float(pixels[i * 4 + 2])
            peaks[i] = max(r, g, b)
            floors[i] = min(r, g, b)
        }
        return (image.width, image.height, peaks, floors)
    }

    /// The image as half-float extended linear sRGB, premultiplied RGBA.
    static func halfFloatPixels(_ image: CGImage) -> [Float16]? {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let w = image.width, h = image.height
        var pixels = [Float16](repeating: 0, count: w * h * 4)
        let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: space, bitmapInfo: info) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? pixels : nil
    }

    /// Draws the image into half-float extended linear sRGB and returns the largest red, green or blue value.
    static func maxLinear(_ image: CGImage) -> Double? {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let w = image.width, h = image.height
        var pixels = [Float16](repeating: 0, count: w * h * 4)
        let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: space, bitmapInfo: info) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var maxValue = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) { maxValue = max(maxValue, Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2])) }
        return maxValue
    }
}

/// `--hdr-ui-report`: what the interface's HDR highlights ask for, on this screen and on a simulated 8× screen.
@MainActor
enum HDRInterfaceReport {
    static let mechanism = "SwiftUI Color(.sRGBLinear) with components above 1.0 (extended range); every window holds a small Metal layer that asks the display for extended range while on"
    static let simulatedHeadroom = 8.0

    static func text() -> String {
        let a11y = ReelA11y.current
        let screen = EDR.display(of: NSScreen.main)
        var lines = [
            "Reel HDR interface report",
            "Setting now: \(Preferences.shared.interfaceHDR.label)",
            "Mechanism: \(mechanism)",
            "Video layers: unchanged (preferredDynamicRange stays \"\(videoRequest)\"; the interface never touches them)",
            "Does not turn it down: reduce motion \(a11y.reduceMotion), reduce transparency \(a11y.reduceTransparency), increase contrast \(a11y.increaseContrast); Low Power Mode \(ProcessInfo.processInfo.isLowPowerModeEnabled)",
            "",
        ]
        let windows = HDRWindowStatus.all
        lines.append("Open windows")
        lines += windows.isEmpty ? ["  none"] : windows.map { "  " + $0.line }
        lines.append("")
        let scenarios: [(String, Double)] = [("This screen: \(screen.name.isEmpty ? "Display" : screen.name)", screen.potentialHeadroom),
                                             ("Simulated screen", simulatedHeadroom)]
        for (title, headroom) in scenarios {
            lines.append("\(title) · headroom \(String(format: "%.2f×", headroom))")
            for strength in [InterfaceHDRStrength.subtle, .bright, .maximum] {
                let hdr = HDRInterface.resolve(strength: strength, displayHeadroom: headroom)
                let why = HDRInterface.offReasons(strength: strength, displayHeadroom: headroom)
                lines.append("  \(strength.label): interface peak \(String(format: "%.2f×", hdr.peak)) SDR white" + (hdr.isActive ? "" : " (off: \(why.joined(separator: ", ")))"))
                for element in HDRElement.allCases {
                    let requested = hdr.requestedPeak(for: element)
                    let swatch = HDRInterfaceProbe.peak(of: Rectangle().fill(hdr.color(element)), hdr: hdr)
                    let measured = swatch.map { String(format: "%.2f", $0) } ?? "n/a"
                    lines.append("    \(element.title.padding(toLength: 30, withPad: " ", startingAt: 0)) requested linear peak \(hdr.isActive ? String(format: "%.2f", requested) : "1.00 (SDR)") · rendered \(measured) · \(hdr.isActive ? "extended-range Color" : "plain SDR color")")
                }
            }
            lines.append("")
        }
        lines += HDRWholeInterface.reportLines(headroom: simulatedHeadroom)
        return lines.joined(separator: "\n")
    }

    static var videoRequest: String {
        let layer = CALayer()
        EDR.requestFullRange(on: layer)
        return layer.preferredDynamicRange.rawValue
    }
}

extension HDRInterfaceReport {
    /// Puts accents at the Bright peak in a real window (the same layer request the app makes) and reads the window back
    /// through ScreenCaptureKit. A display without headroom clamps the capture at SDR white; this says what came back.
    static func windowReadback() async -> [String] {
        let hdr = HDRInterface(peak: InterfaceHDRStrength.bright.requestedPeak)
        let swatch = Rectangle().fill(hdr.color(.timelineKnob)).environment(\.hdrInterface, hdr)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 120, width: 240, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.backgroundColor = .black
        window.contentView = NSHostingView(rootView: swatch)
        let request = HDRRequestView(frame: NSRect(x: 14, y: 14, width: HDRRequestView.side, height: HDRRequestView.side))
        window.contentView?.addSubview(request)
        request.ask(hdr.peak, step: .quiet)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try? await Task.sleep(for: .seconds(1.0))
        var lines = ["Window readback (ScreenCaptureKit, accent drawn at \(String(format: "%.2f×", hdr.requestedPeak(for: .timelineKnob))) with the layer request on; screen headroom \(String(format: "%.2f×", EDR.display(of: window.screen).currentHeadroom)))"]
        let format = HDRCapture.formats[0]
        for mode in [SCCaptureDynamicRange.SDR, .hdrLocalDisplay, .hdrCanonicalDisplay] {
            guard let frame = await HDRCapture.captureFrame(of: window, mode: mode, format: format) else {
                lines.append("  \(HDRCapture.modeName(mode)): no frame"); continue
            }
            let value = frame.relativeLight(x: frame.width / 2, y: frame.height / 2)
            lines.append("  \(HDRCapture.modeName(mode)): center pixel \(String(format: "%.3f", value))× SDR white")
        }
        return lines
    }
}
