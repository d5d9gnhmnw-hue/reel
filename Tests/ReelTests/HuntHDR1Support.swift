import AppKit
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import XCTest
@testable import Reel

// Lane HDR1. What a real window draws, read above SDR white, and the layer in it that asks the display for extended range. Nothing here needs an HDR
// display: the headroom is simulated and the window's own layers are drawn by Core Animation into a half-float picture.

/// One read of a window's content: linear light, 1.0 = SDR white, one pixel per point.
struct HDR1Picture {
    let width: Int
    let height: Int
    let pixels: [Float]

    func top(_ i: Int) -> Float { max(pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2]) }
    var peak: Float { peak(except: []) }
    func peak(except: [CGRect]) -> Float {
        (0..<(width * height)).reduce(0) { best, i in
            let light = top(i)
            return light > best && !except.contains(where: { $0.contains(CGPoint(x: i % width, y: i / width)) }) ? light : best
        }
    }
}

/// Two reads of the same window, with the interface off and on.
struct HDR1Comparison {
    var marks = 0
    var raised = 0
    /// Marks far above what was asked for: something raised them twice.
    var over = 0
    var peak: Float = 0
    /// Where marks were left behind (in points from the top left), for the message of a failing test.
    var left: [CGPoint] = []
    var share: Double { marks == 0 ? 1 : Double(raised) / Double(marks) }

    /// A mark is a pixel at least half as bright as SDR white with the interface off; raised means it follows the gain (four fifths of it at least).
    /// `floor` is how bright a pixel must be to be a mark.
    init(off: HDR1Picture, on: HDR1Picture, gain: Float, floor: Float = 0.5, except: [CGRect] = []) {
        peak = on.peak
        guard off.width == on.width, off.height == on.height else { return }
        for y in 0..<off.height {
            for x in 0..<off.width {
                let i = y * off.width + x, light = off.top(i)
                guard light >= floor, !except.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) else { continue }
                marks += 1
                // Ordinary text is drawn by the system as white at 85 % (0.69 of its light) and has the whole brightness with the interface on (the owner's
                // wish, Dec 24 2026): up to 1.45 times its share, never above the level itself. Raised twice is 1.6 times its share or more.
                let share = gain * light
                if on.top(i) > 1.5 * share + 0.03 || (on.top(i) > 1.25 * share + 0.1 && on.top(i) > 1.03 * gain) { over += 1 }
                if on.top(i) >= 0.8 * gain * light { raised += 1 } else { left.append(CGPoint(x: x, y: y)) }
            }
        }
    }

    /// The marks left behind as a few boxes: "x 20…180, y 300…312 (210)".
    var leftBehind: String {
        var boxes: [(CGRect, Int)] = []
        for p in left {
            let r = CGRect(x: p.x, y: p.y, width: 1, height: 1)
            if let i = boxes.firstIndex(where: { $0.0.insetBy(dx: -14, dy: -6).intersects(r) }) { boxes[i] = (boxes[i].0.union(r), boxes[i].1 + 1) } else { boxes.append((r, 1)) }
        }
        return boxes.sorted { $0.1 > $1.1 }.prefix(8).map { "x \(Int($0.0.minX))…\(Int($0.0.maxX)), y \(Int($0.0.minY))…\(Int($0.0.maxY)) (\($0.1))" }.joined(separator: "; ")
    }
}

@MainActor
enum HDR1Light {
    private static let device = MTLCreateSystemDefaultDevice()
    private static let queue = device?.makeCommandQueue()

    /// Draws the window's content the way the window server composites it (values in extended sRGB, half float) and returns linear light.
    /// The content view leaves the window for this (a layer can be in one tree only), so the window is finished afterward: close it.
    static func read(_ window: NSWindow) throws -> HDR1Picture {
        let view = try XCTUnwrap(window.contentView)
        return try draw(view, of: window) { window.contentView = NSView(frame: view.frame) }
    }

    /// The same for the title bar with everything in it: the title and the window buttons lie outside the content. The window is finished afterward.
    static func readTitleBar(_ window: NSWindow) throws -> HDR1Picture {
        let bar = try XCTUnwrap(window.standardWindowButton(.closeButton)?.superview?.superview, "no title bar")
        return try draw(bar, of: window) { bar.removeFromSuperview() }
    }

    /// Where the window buttons, and the picture of the file, are in a picture of the title bar (they have colors of their own).
    static func buttons(_ window: NSWindow) -> CGRect {
        let all = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton, .documentIconButton].compactMap { window.standardWindowButton($0)?.frame.maxX }
        return CGRect(x: 0, y: 0, width: (all.max() ?? 0) + 2, height: 200)
    }

    private static func draw(_ view: NSView, of window: NSWindow, takeOut: () -> Void) throws -> HDR1Picture {
        guard let device, let queue else { throw reelSkip("no Metal device") }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        CATransaction.flush()
        let layer = try XCTUnwrap(view.layer), size = view.bounds.size
        // The system colors of a sheet are only right under its own appearance.
        var background = NSColor.black
        window.effectiveAppearance.performAsCurrentDrawingAppearance { background = window.backgroundColor.usingColorSpace(.sRGB) ?? .black }
        takeOut()
        let w = Int(size.width), h = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace as String: CGColorSpace(name: CGColorSpace.extendedSRGB)!, kCARendererMetalCommandQueue as String: queue])
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.isGeometryFlipped = true      // row 0 of the picture is the top
        root.backgroundColor = CGColor(srgbRed: background.redComponent, green: background.greenComponent, blue: background.blueComponent, alpha: 1)
        root.addSublayer(layer)
        layer.position = CGPoint(x: layer.anchorPoint.x * size.width, y: layer.anchorPoint.y * size.height)
        renderer.layer = root
        renderer.bounds = root.frame
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        buffer.commit()
        buffer.waitUntilCompleted()
        var half = [Float16](repeating: 0, count: w * h * 4)
        texture.getBytes(&half, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        renderer.layer = nil
        layer.removeFromSuperlayer()
        var linear = [Float](repeating: 1, count: half.count)
        for i in 0..<half.count where i % 4 != 3 { linear[i] = Float(HDRMath.extendedSRGBToLinear(Double(half[i]))) }
        return HDR1Picture(width: w, height: h, pixels: linear)
    }

    /// A line of numbers, kept beside the pictures (a passing test's own output is not shown).
    static func note(_ text: String) {
        print("HDR1 " + text)
        guard let folder = ProcessInfo.processInfo.environment["REEL_HDR1_OUT"] else { return }
        let url = URL(fileURLWithPath: folder).appendingPathComponent("numbers.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + text + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Saves a read as a PNG when REEL_HDR1_OUT names a folder (for looking at a failure; 1.0 of the picture is `peak`).
    static func save(_ picture: HDR1Picture, _ name: String, peak: Float) {
        guard let folder = ProcessInfo.processInfo.environment["REEL_HDR1_OUT"] else { return }
        var bytes = [UInt8](repeating: 255, count: picture.pixels.count)
        for i in 0..<bytes.count where i % 4 != 3 { bytes[i] = UInt8(max(0, min(255, pow(Double(min(1, picture.pixels[i] / peak)), 1 / 2.4) * 255))) }
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let image = context.makeImage() else { return }
            let file = URL(fileURLWithPath: folder).appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + ".png")
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
        }
    }

    // MARK: The request

    /// Every Metal layer in the window that asks for extended range (the pictures of a film are not Metal layers of this kind: see `isRequest`).
    static func requests(in window: NSWindow) -> [CAMetalLayer] {
        guard let root = window.contentView?.layer else { return [] }
        var found: [CAMetalLayer] = [], queue: [CALayer] = [root]
        while let layer = queue.popLast() {
            if let metal = layer as? CAMetalLayer, metal.wantsExtendedDynamicRangeContent, max(metal.bounds.width, metal.bounds.height) <= 8 { found.append(metal) }
            queue.append(contentsOf: layer.sublayers ?? [])
        }
        return found
    }

    /// Why the window server would not count `layer` as a request for extended range, or nil when it would.
    static func fault(of layer: CAMetalLayer, in window: NSWindow) -> String? {
        guard let content = window.contentView, let root = content.layer else { return "the window has no content" }
        if layer.pixelFormat != .rgba16Float { return "not half float" }
        if layer.colorspace?.name != CGColorSpace.extendedLinearSRGB { return "not extended linear sRGB" }
        if layer.preferredDynamicRange != .high { return "asks for \(layer.preferredDynamicRange.rawValue)" }
        if layer.contentsHeadroom <= 1 { return "contents headroom \(layer.contentsHeadroom)" }
        if layer.bounds.width < 1 || layer.bounds.height < 1 { return "no size" }
        if layer.drawableSize.width < 1 || layer.drawableSize.height < 1 { return "no picture" }
        var current: CALayer? = layer, opacity: Float = 1
        while let l = current {
            if l.isHidden { return "hidden" }
            opacity *= l.opacity
            if l === root { break }
            // Nothing opaque may lie over it.
            if let siblings = l.superlayer?.sublayers, let at = siblings.firstIndex(of: l) {
                let frame = layer.convert(layer.bounds, to: l.superlayer)
                for above in siblings[(at + 1)...] where above.zPosition >= l.zPosition && !above.isHidden && above.isOpaque && above.frame.intersects(frame) { return "covered" }
            }
            current = l.superlayer
        }
        if current == nil { return "not in the window" }
        if opacity <= 0.004 { return "opacity \(opacity)" }
        // Inside the content, and inside the round corners (26 points at most).
        let frame = layer.convert(layer.bounds, to: root)
        if !root.bounds.contains(frame) { return "outside the window: \(frame)" }
        let dx = min(frame.midX, root.bounds.width - frame.midX), dy = min(frame.midY, root.bounds.height - frame.midY)
        if dx < 26, dy < 26, hypot(26 - dx, 26 - dy) > 25 { return "cut off by the round corner: \(frame)" }
        return nil
    }

    /// The requests that count.
    static func living(in window: NSWindow) -> [CAMetalLayer] { requests(in: window).filter { fault(of: $0, in: window) == nil } }
}

/// Lets every window look like the one in front (accent colors in switches, default buttons and selections) without taking the front from anybody:
/// while `isOn`, a window says that it is key and main. Tests only.
@MainActor
enum HDR1Front {
    private static var kept: [(Method, IMP)] = []
    static var isOn: Bool { !kept.isEmpty }

    static func set(_ on: Bool) {
        for (method, old) in kept { method_setImplementation(method, old) }
        kept = []
        guard on else { return }
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for name in ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveAppearance", "_hasActiveControls"] {
            for type: AnyClass in [NSWindow.self, NSPanel.self] {
                guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)), !kept.contains(where: { $0.0 == method }) else { continue }
                kept.append((method, method_setImplementation(method, imp_implementationWithBlock(yes))))
            }
        }
    }

    static func tell(_ window: NSWindow) {
        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        window.contentView?.needsDisplay = true
    }
}

/// A test case on a simulated HDR display that puts everything back.
@MainActor
class HDR1Case: XCTestCase {
    static let headroom = 4.0
    private var saved = InterfaceHDRStrength.maximum

    override func setUp() async throws {
        _ = NSApplication.shared
        saved = Preferences.shared.interfaceHDR
        HDRInterface.simulatedHeadroom = Self.headroom
        // (A window that another test left in a size of its own would open once in that size and once in the usual one, and the two pictures could not be compared.)
        for name in ["ReelLibraryWindow", "ReelLogWindow", "ReelConversionsWindow"] { NSWindow.removeFrame(usingName: name) }
        Preferences.shared.interfaceHDR = .maximum
    }

    override func tearDown() async throws {
        Preferences.shared.interfaceHDR = saved
        HDRInterface.simulatedHeadroom = nil
        ReelA11y.forced = ReelA11y()
        HDR1Front.set(false)
    }

    func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    @discardableResult
    func wait(upTo seconds: Double = 10, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return done()
    }

    /// The display's headroom changed (what the system says when a window or a display changes).
    func displayChanged(to headroom: Double) {
        HDRInterface.simulatedHeadroom = headroom
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    }

    func model() -> PlayerModel { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }

    /// A black film made here (software MPEG-4, no hardware encoder), open and ready in a player window: every mark in the window is then Reel's own.
    func play(_ model: PlayerModel, _ name: String = "hdr1-film.mkv") throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        model.open(try Fixtures.make(name, ["-c:v", "mpeg4", "-c:a", "aac", "-vf", "drawbox=color=black:t=fill", "-metadata", "title=Sample"], seconds: 20), autoplay: true)
        wait(upTo: 40) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the fixture did not load")
    }

    // MARK: Measuring

    /// The window of `kind` at one level, drawn with panels in their solid look: glass cannot be drawn outside the window server, and the marks on it are the same.
    func read(_ kind: Kind, _ strength: InterfaceHDRStrength, a11y: ReelA11y = ReelA11y(reduceTransparency: true)) throws -> HDR1Picture {
        ReelA11y.forced = a11y
        Preferences.shared.interfaceHDR = strength
        let window = try XCTUnwrap(try kind.open(self), "\(kind.name) did not open")
        defer { kind.close(); spin(0.05) }
        if HDR1Front.isOn { HDR1Front.tell(window) }
        spin(0.5)
        return try HDR1Light.read(window)
    }

    /// Every mark of every kind reaches the peak of `strength`, and none goes beyond it.
    func check(_ kinds: [Kind], at strength: InterfaceHDRStrength = .maximum, minimum: Double = 0.97, look: String = "") throws {
        let gain: Float = strength == .subtle ? 1.6 : strength == .bright ? 2.5 : Float(Self.headroom)
        for kind in kinds {
            try autoreleasepool {
                let name = kind.name + look
                let off = try read(kind, .off)
                let on = try read(kind, strength)
                HDR1Light.save(off, name + " off", peak: 1)
                HDR1Light.save(on, name + " on", peak: gain)
                let except = kind.pictures + (kind.backgrounds?(off) ?? [])
                let result = HDR1Comparison(off: off, on: on, gain: gain, except: except), dim = HDR1Comparison(off: off, on: on, gain: gain, floor: 0.15, except: except)
                HDR1Light.note("\(name) at \(strength): off peak \(off.peak), on peak \(on.peak), marks \(result.marks), raised \(String(format: "%.1f %%", result.share * 100)), over \(result.over), left: \(result.leftBehind)")
                HDR1Light.note("\(name) dim marks \(dim.marks), raised \(String(format: "%.1f %%", dim.share * 100)), over \(dim.over), left: \(dim.leftBehind)")
                XCTAssertGreaterThanOrEqual(result.marks, kind.least, "\(name): nothing to measure")
                XCTAssertGreaterThanOrEqual(result.share, minimum, "\(name): \(result.raised) of \(result.marks) marks follow the setting; left behind: \(result.leftBehind)")
                XCTAssertLessThanOrEqual(Double(result.over), max(12, Double(result.marks) * 0.01), "\(name): marks raised twice")
                // The accent color is a little outside of sRGB, where its blue counts as up to 1.24.
                XCTAssertLessThanOrEqual(off.peak(except: except), HDR1Front.isOn ? 1.25 : 1.05, "\(name): above white with Off")
                XCTAssertLessThanOrEqual(on.peak, gain * 1.05, "\(name): above what was asked for")
                XCTAssertGreaterThan(on.peak, gain * 0.65 * min(1, off.peak), "\(name): does not reach the peak")
            }
        }
    }

    // MARK: Every window

    /// A kind of window: how the app itself opens it, and how it goes away.
    struct Kind {
        let name: String
        let open: @MainActor (HDR1Case) throws -> NSWindow?
        let close: @MainActor () -> Void
        /// Parts that are pictures or subtitles, in points from the top left of the content.
        var pictures: [CGRect] = []
        /// More of them, found in the picture itself (drawn with Off).
        var backgrounds: (@MainActor (HDR1Picture) -> [CGRect])?
        /// Fewer bright pixels than this and there is nothing to measure.
        var least = 60
    }

    /// The window that `show` brings up and that was not there before.
    func newWindow(titled title: String? = nil, _ show: () -> Void) -> NSWindow? {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        show()
        var found: NSWindow?
        wait(upTo: 5) { found = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && (title == nil || $0.title == title) }; return found != nil }
        return found
    }

    private static var player: PlayerWindowController?
    private static var opened: NSWindow?
    private static func closePlayer() {
        if let sheet = player?.window?.attachedSheet { player?.window?.endSheet(sheet) }
        player?.model.shutdown()
        player?.window?.close()
        player = nil
    }

    private static func show(_ test: HDR1Case) -> PlayerWindowController {
        let controller = PlayerWindowController(model: test.model())
        player = controller
        controller.window?.orderFrontRegardless()
        test.spin(0.2)
        return controller
    }

    private static func sheet(_ name: String, film: Bool = false, _ open: @escaping @MainActor (PlayerModel) -> Void) -> Kind {
        Kind(name: name, open: { test in
            let controller = show(test)
            if film { try test.play(controller.model); controller.model.pause() }
            open(controller.model)
            test.wait { controller.window?.attachedSheet != nil }
            test.spin(0.3)
            return controller.window?.attachedSheet
        }, close: closePlayer)
    }

    private static func own(_ name: String, titled title: String? = nil, pictures: [CGRect] = [], least: Int = 60, _ open: @escaping @MainActor (HDR1Case) throws -> Void) -> Kind {
        Kind(name: name, open: { test in
            var thrown: Error?
            opened = test.newWindow(titled: title) { do { try open(test) } catch { thrown = error } }
            if let thrown { throw thrown }
            return opened
        }, close: { opened?.close(); opened = nil }, pictures: pictures, least: least)
    }

    /// A view in a window of its own (dark, unless it is said otherwise), for the parts and sheets that cannot be opened here (they look for devices, files or a stream).
    static func hosted(_ name: String, _ size: CGSize, dark: Bool = true, pictures: [CGRect] = [], least: Int = 60, _ make: @escaping @MainActor () -> AnyView) -> Kind {
        Kind(name: name, open: { test in
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = NSHostingView(rootView: make().frame(width: size.width, height: size.height).reelA11yEnvironment().reelHDREnvironment())
            window.setContentSize(size)
            opened = window
            window.orderFrontRegardless()
            return window
        }, close: { opened?.close(); opened = nil }, pictures: pictures, least: least)
    }

    /// Every window, sheet and panel the app opens by itself. (The camera sheet and the cast tabs look for real devices, so their views are read off screen.)
    static var kinds: [Kind] {
        var list: [Kind] = [
            Kind(name: "Player, welcome", open: { show($0).window }, close: closePlayer),
            Kind(name: "Mini Video Player", open: { test in
                let controller = show(test)
                try test.play(controller.model)
                controller.model.pause()
                controller.enterMiniPlayer(preferences: controller.model.preferences)
                test.spin(0.3)
                return controller.window
            }, close: closePlayer),
            Kind(name: "Player, film paused, with statistics", open: { test in
                let controller = show(test)
                try test.play(controller.model)
                controller.model.pause()
                controller.model.showsStatistics = true
                // The readouts settle first: both reads must show the same words.
                test.wait { (controller.model.statistics?.framesDelivered ?? 0) >= 5 && controller.model.statistics?.hardwareDecoding == false }
                test.spin(0.8)
                return controller.window
            }, close: closePlayer),
            sheet("Media Info", film: true) { $0.showsMediaInfo = true },
            sheet("Go to Time", film: true) { $0.showsGoToTime = true },
            sheet("Add Bookmark", film: true) { $0.showsBookmarkName = true },
            sheet("Generate Subtitles") { $0.showsGenerateSheet = true },
            sheet("Translate Subtitles") { $0.showsTranslateSheet = true },
            sheet("Sync Subtitles") { $0.showsSyncSheet = true },
            sheet("Find Subtitles Online") { $0.showsOnlineSearch = true },
            own("Library", titled: "Library") { _ in LibraryWindow.show(with: SampleWindows.libraryModelNow()) },
            own("Log", titled: "Reel Log") { _ in LogWindow.show() },
            own("Conversions", titled: "Conversions") { _ in ConversionsWindow.show() },
            own("Video Adjustments", titled: "Video Adjustments") { _ in VideoAdjustmentsWindow.show() },
            own("Equalizer", titled: "Equalizer") { test in EqualizerWindow.show(settings: test.model().preferences.audio) },
            own("What's New", titled: "What's New in Reel") { _ in WhatsNewWindow.show() },
            own("Acknowledgments", titled: "Acknowledgments") { _ in AcknowledgmentsWindow.show() },
            own("Podcasts", titled: "Podcasts", least: 0) { _ in PodcastWindow.show() },
            own("Network", titled: "Network") { _ in NetworkBrowserWindow.show() },
            own("Keyboard Shortcuts", titled: "Keyboard Shortcuts") { _ in KeyboardShortcutsWindow.show() },
            own("Reel Help", titled: "Reel Help") { _ in ReelHelpWindow.show() },
            own("HDR Test Pattern", titled: "HDR Test Pattern", pictures: [CGRect(x: 19, y: 66, width: 603, height: 230)]) { _ in HDRPatternWindow.show() },
        ]
        for pane in SettingsView.Pane.allCases {
            // The sample subtitle in the preview is a subtitle, not a part of the interface.
            list.append(own("Settings, \(pane.title)", pictures: pane == .style ? [CGRect(x: 238, y: 76, width: 545, height: 94)] : []) { _ in SettingsWindow.lastPane = pane; SettingsWindow.show() })
        }
        return list
    }
}
