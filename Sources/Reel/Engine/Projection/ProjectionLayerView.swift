import AppKit
import CoreImage
import CoreVideo
import Metal
import QuartzCore

/// The view that shows a projected picture: a Metal layer over the engine's own layer, drawn on the display's refresh whenever there is a new
/// picture, the viewer moved the view, or the window changed. It exists only while a video is projected; flat videos never create it.
///
/// Hardware path: the decoder's pixel buffer is wrapped by `CVMetalTextureCache` (no copy), the fragment shader reads its luma and chroma planes
/// and draws straight into the layer's drawable. The layer is tagged with the frame's own color encoding, and HDR frames (PQ, HLG) are drawn
/// into a 16-bit float layer that asks for extended range, so the system, not Reel, maps them to the display.
@MainActor
final class ProjectionLayerView: NSView {
    private let metalLayer = CAMetalLayer()
    private(set) var renderer: ProjectionRenderer?
    private weak var controller: ProjectionController?
    private var link: CADisplayLink?
    private var lastSerial = -1
    private var lastBuffer: CVPixelBuffer?
    private var lastSecond: CVPixelBuffer?
    private var textures: ProjectionTextures?
    private var format: ProjectionFrameFormat?
    /// A change that needs a new drawing also wakes the display link, which sleeps while the picture is paused and nothing moves.
    private var dirty = true { didSet { if dirty { resumeLink() } } }
    private var idleTicks = 0
    private var lastTick = 0.0
    private let flight = FlightCounter()
    private var waitingSince: Double?
    private var nudged = false
    /// When the seek now on its way was first seen.
    private var seekSince: Double?
    /// How long a seek may keep a paused link awake; one that never delivers must not cost wakeups for good.
    nonisolated(unsafe) static var longestSeekWait = 60.0
    private var configuredFormat: ProjectionFrameFormat?
    private var lastDrawableSize = CGSize.zero
    /// The engine the held textures belong to.
    private var textureEngine: ObjectIdentifier?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = metalLayer
        metalLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = !ProjectionDiagnostics.shared.readback
        metalLayer.maximumDrawableCount = 3
        metalLayer.pixelFormat = .bgra8Unorm
        EDR.requestFullRange(on: metalLayer)
        layerContentsRedrawPolicy = .never
        ProjectionDiagnostics.shared.bump { $0.viewsCreated += 1 }
    }

    /// A closed window drops the view without ever calling `detach`, so the link is ended here too.
    isolated deinit {
        if let link { link.invalidate(); ProjectionDiagnostics.shared.bump { $0.linksInvalidated += 1 } }
        ProjectionDiagnostics.shared.bump { $0.viewsFreed += 1 }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(to controller: ProjectionController) {
        self.controller = controller
        do {
            let renderer = try ProjectionRenderer()
            self.renderer = renderer
            metalLayer.device = renderer.device
        } catch {
            controller.rendererFailed("\(error)")
            return
        }
        controller.onLookChange = { [weak self] in self?.dirty = true }
        controller.onWake = { [weak self] in self?.resumeLink() }
        controller.viewSnapshot = { [weak self] wantsHDRData in self?.renderedFrame(wantsHDRData: wantsHDRData) }
        dirty = true
        lastSerial = -1
        waitingSince = nil
        nudged = false
        seekSince = nil
        startLink()
    }

    func detach() {
        if link != nil { ProjectionDiagnostics.shared.bump { $0.linksInvalidated += 1 } }
        link?.invalidate()
        link = nil
        controller?.onLookChange = nil
        controller?.onWake = nil
        controller?.viewSnapshot = nil
        textures = nil
        lastBuffer = nil
        lastSecond = nil
        controller = nil
    }

    private func startLink() {
        guard link == nil else { return }
        // A display link holds its target until it is invalidated, so it gets a stand-in that holds the view weakly.
        let l = displayLink(target: ProjectionLinkTarget(self), selector: #selector(ProjectionLinkTarget.tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        ProjectionDiagnostics.shared.bump { $0.linksStarted += 1 }
        lastTick = ProcessInfo.processInfo.systemUptime
    }

    /// The engine started, a seek or a step is under way, or the view changed: tick again.
    private func resumeLink() {
        idleTicks = 0
        // Something new was asked for: a seek pending from before (a step that brings no picture) gets its full wait again.
        seekSince = nil
        if link?.isPaused == true { link?.isPaused = false; lastTick = ProcessInfo.processInfo.systemUptime }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dirty = true
    }

    override func layout() {
        super.layout()
        dirty = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        dirty = true
    }

    fileprivate func tick(_ link: CADisplayLink) {
        ProjectionDiagnostics.shared.bump { $0.ticks += 1 }
        guard let controller, let renderer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(now - lastTick, 0.1)
        lastTick = now
        if controller.isGliding { controller.glide(by: dt) }
        guard controller.isActive else { return }
        let seeking = controller.engine?.projectionSource?.projectionSeekPending == true
        if !seeking { seekSince = nil } else if seekSince == nil { seekSince = now }
        let awaitingSeek = seekSince.map { now - $0 < Self.longestSeekWait } ?? false
        // The newest picture the engine has for this moment.
        if let frame = controller.engine?.projectionSource?.projectionFrame() {
            waitingSince = nil
            if frame.serial != lastSerial {
                lastSerial = frame.serial
                textureEngine = controller.engine.map { ObjectIdentifier($0) }
                lastBuffer = frame.buffer
                lastSecond = frame.second
                guard let described = ProjectionFrameFormat.describe(frame.buffer) else {
                    controller.rendererFailed("this picture format cannot be projected")
                    return
                }
                format = described
                textures = renderer.textures(for: frame.buffer, second: frame.second, format: described)
                if textures == nil { controller.rendererFailed("the GPU could not read this picture"); return }
                controller.runtime.noteDraw(serial: frame.serial, format: described, copied: textures?.copied ?? false)
                dirty = true
            }
        } else if waitingSince == nil {
            waitingSince = now
        } else if !nudged, !awaitingSeek, let since = waitingSince, now - since > 0.4, controller.engine?.isPlaying == false {
            // Paused on a picture the renderer never saw (the video opened before projection started): ask the engine to show it again.
            nudged = true
            controller.engine?.seek(to: controller.engine?.currentTime ?? 0)
        }
        // Paused on a drawn picture with nothing moving: stop ticking (a paused 360 video then costs what a paused flat one does).
        if !awaitingSeek, Self.mayStopTicking(dirty: dirty && textures != nil, gliding: controller.isGliding, playing: controller.engine?.isPlaying != false, drewAPicture: lastSerial >= 0,
                               waitingFor: waitingSince.map { now - $0 }, nudged: nudged) {
            idleTicks += 1
            if idleTicks > 30 { idleTicks = 0; link.isPaused = true }
        } else { idleTicks = 0 }
        guard dirty, let format, let textures else { return }
        // Two pictures on the GPU are enough; a third waits (counted, so a slow GPU shows in the statistics).
        if flight.count >= 2 { controller.runtime.noteBusy(); return }
        draw(controller: controller, renderer: renderer, format: format, textures: textures)
    }

    /// Whether a paused projected video can let the display link sleep: nothing to redraw, nothing moving, not playing. A picture the
    /// engine never delivers (a file that fails to decode, nudged once without result) must not keep the link at 60 wakeups a second
    /// forever: after the nudge and a few seconds of silence the link sleeps anyway, and `resumeLink` wakes it when anything happens.
    nonisolated static func mayStopTicking(dirty: Bool, gliding: Bool, playing: Bool, drewAPicture: Bool, waitingFor: Double?, nudged: Bool) -> Bool {
        guard !dirty, !gliding, !playing else { return false }
        if let waitingFor { return nudged && waitingFor > 3 }
        return drewAPicture
    }

    private func configureLayer(for format: ProjectionFrameFormat) {
        guard configuredFormat != format else { return }
        configuredFormat = format
        metalLayer.pixelFormat = format.outputPixelFormat
        metalLayer.colorspace = format.layerColorSpace
        metalLayer.wantsExtendedDynamicRangeContent = format.isHDR
        ProjectionDiagnostics.shared.noteLayer(pixelFormat: metalLayer.pixelFormat, extendedRange: metalLayer.wantsExtendedDynamicRangeContent, colorSpace: metalLayer.colorspace)
    }

    /// What this drawing was made from, for the counters (and, when a run asks, the pixels the drawable ended up with).
    private func recordDrawing(controller: ProjectionController, format: ProjectionFrameFormat, drawable: CAMetalDrawable, command: MTLCommandBuffer?) {
        let diagnostics = ProjectionDiagnostics.shared
        let drawing = ProjectionDiagnostics.Drawing(serial: lastSerial, setup: controller.setup, look: controller.look, width: drawable.texture.width,
                                                    height: drawable.texture.height, pixelFormat: drawable.texture.pixelFormat, hdr: format.isHDR, textureEngine: textureEngine, currentEngine: controller.engine.map { ObjectIdentifier($0) })
        diagnostics.noteDrawing(drawing)
        guard diagnostics.readback, let command, let handler = diagnostics.onPixels else { return }
        command.waitUntilCompleted()
        let texture = drawable.texture
        let bytesPerPixel = format.isHDR ? 8 : 4
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * bytesPerPixel)
        bytes.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * bytesPerPixel, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0) }
        handler(drawing, bytes)
    }

    private func draw(controller: ProjectionController, renderer: ProjectionRenderer, format: ProjectionFrameFormat, textures: ProjectionTextures) {
        let scale = window?.backingScaleFactor ?? 2
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        if size != lastDrawableSize { metalLayer.drawableSize = size; lastDrawableSize = size }
        configureLayer(for: format)
        guard bounds.width > 1, let drawable = metalLayer.nextDrawable() else { ProjectionDiagnostics.shared.bump { $0.noDrawable += 1 }; return }
        flight.add(1)
        let runtime = controller.runtime
        let flight = self.flight
        let ok = renderer.draw(textures: textures, format: format, setup: controller.setup, look: controller.look, into: drawable.texture, present: drawable) { ms in
            if let ms { runtime.noteGPU(ms) }
            flight.add(-1)
        }
        if ok == nil { flight.add(-1) }
        dirty = false
        recordDrawing(controller: controller, format: format, drawable: drawable, command: ok)
    }

    /// The view as it is on screen now, drawn again into memory at the window's size (Save Frame and Copy Frame while a video is projected).
    func snapshot(width: Int, height: Int) -> ProjectionRenderer.Image? {
        guard let controller, let renderer, let buffer = lastBuffer else { return nil }
        return renderer.renderImage(of: buffer, second: lastSecond, setup: controller.setup, look: controller.look, width: width, height: height)
    }

    /// The same as a picture to save, on the flat picture's terms: an 8-bit SDR image (HDR tone-mapped), and for an HDR video, when asked, a
    /// 10-bit PQ HEIC of the view as the save panel's HDR choice promises.
    func renderedFrame(wantsHDRData: Bool = false) -> RenderedFrame? {
        let scale = window?.backingScaleFactor ?? 2
        let w = Int(min(3840, max(2, (bounds.width * scale).rounded()))), h = Int(max(2, (CGFloat(w) * bounds.height / max(bounds.width, 1)).rounded()))
        guard let image = snapshot(width: w, height: h), let format, let cg = image.cgImage(colorSpace: format.layerColorSpace) else { return nil }
        guard format.isHDR, let buffer = lastBuffer else { return RenderedFrame(image: cg, hdrHEIC: nil, isHDR: false, time: nil) }
        let picture = CIImage(cgImage: cg)
        var heic: Data?
        if wantsHDRData, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            heic = try? FrameImaging.context.heif10Representation(of: picture, colorSpace: pq, options: [:])
        }
        let mapped = picture.applyingFilter("CIToneMapHeadroom", parameters: [
            "inputSourceHeadroom": FrameImaging.peakHeadroom(buffer), "inputTargetHeadroom": 1.0,
        ])
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let sdr = FrameImaging.context.createCGImage(mapped, from: picture.extent, format: .RGBA8, colorSpace: srgb) else { return nil }
        return RenderedFrame(image: sdr, hdrHEIC: heic, isHDR: true, time: nil)
    }
}

@MainActor
private final class ProjectionLinkTarget: NSObject {
    private weak var view: ProjectionLayerView?
    init(_ view: ProjectionLayerView) { self.view = view }
    @objc func tick(_ link: CADisplayLink) { view?.tick(link) }
}

/// Pictures the GPU has been handed and not yet finished.
final class FlightCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func add(_ n: Int) { lock.lock(); value += n; lock.unlock() }
}
