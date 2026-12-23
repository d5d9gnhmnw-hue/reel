import AppKit
import ScreenCaptureKit

/// `Reel --hdr-pattern-snapshot OUT.png`: opens the real test pattern window, waits, captures it, exits.
@MainActor
enum HDRPatternSnapshot {
    static func run(to url: URL) {
        NSApp.setActivationPolicy(.regular)
        HDRPatternWindow.show()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            await capture(HDRPatternWindow.window, to: url)
            exit(0)
        }
    }

    private static func capture(_ window: NSWindow?, to url: URL) async {
        guard let window else { print("no window"); return }
        let id = CGWindowID(window.windowNumber)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let sc = content.windows.first(where: { $0.windowID == id }) else { print("window \(id) not in shareable content"); return }
            let config = SCStreamConfiguration()
            config.width = Int(sc.frame.width * window.backingScaleFactor)
            config.height = Int(sc.frame.height * window.backingScaleFactor)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
            if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try data.write(to: url)
                print("wrote \(url.path) (\(image.width)×\(image.height))")
            }
        } catch { print("capture failed: \(error)") }
    }
}
