import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// Films whose pictures carry their number (ten blocks of 32 columns in the top 40 lines, black or white), and what the window shows of them.
@MainActor
enum N205 {
    static let numbering = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    private static let images = CIContext()
    static func number(_ image: CGImage) throws -> Int {
        let w = 320, h = 180
        var px = [UInt8](repeating: 0, count: w * h * 4)
        try px.withUnsafeMutableBytes { raw in
            let c = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (0..<10).reduce(0) { $0 | (px[(18 * w + $1 * 32 + 16) * 4] > 128 ? 1 << $1 : 0) }
    }

    /// The number of the picture the layer shows, nil when it does not say. (It says only while the clock stands and the layer is in a window.)
    static func shown(_ e: HybridEngine) -> Int? {
        // Once in many thousand questions macOS gives no answer although the picture stands (Dec 31 2026: 1 of about 7,700 presses, there again 0.7 ms later):
        // no answer is asked for again for a moment. A wrong picture is an answer.
        var buffer = e.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
        for _ in 0..<20 where buffer == nil {
            K6.spin(0.01)
            buffer = e.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
        }
        guard let buffer else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return images.createCGImage(image, from: image.extent).flatMap { try? number($0) }
    }

    /// An engine for `url`, paused at its start in a window off the screen.
    static func open(_ url: URL, windows: inout [NSWindow], options: EngineOptions = EngineOptions()) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: options)
        e.volume = 0
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        e.layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        window.contentView?.layer?.addSublayer(e.layer)
        window.orderBack(nil)
        windows.append(window)
        e.load()
        K6.spin(8) { e.diagnostics.videoFrames > 0 }
        K6.spin(0.5)
        return e
    }
}
