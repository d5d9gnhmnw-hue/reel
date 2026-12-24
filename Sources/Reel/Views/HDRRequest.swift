import AppKit
import Metal
import QuartzCore

// How a window asks the display for extended range, with or without a film.
//
// A color above 1.0 in a layer is not a request: every layer SwiftUI makes asks for "standard" range, and on such a layer the value is simply cut off
// at the display's SDR white. The display only raises its range while some visible layer asks for it. A playing film did that for the whole screen, so
// the interface looked bright with a film and plain without one. Each window therefore holds a small layer of its own that asks (Core Animation:
// "Metal layers may request extended range content … Set `wantsExtendedDynamicRangeContent`"). `HDRInterfaceReader` puts it in every window that has
// Reel's interface, so there is one place for all windows; `HDRDisplayWatcher` decides when it is there.
//
// It costs nothing while nothing changes: a picture of a few pixels, drawn once and again only when the brightness asked for, the step, the scale or
// the display changes or the Mac wakes. No display link, no timer of its own.

/// How strongly a window asks. The window starts with the first and goes on only when the display does not answer (see `HDRRequestCheck`).
enum HDRRequestStep: Int, CaseIterable, Sendable {
    /// Two points, almost transparent: nobody sees it.
    case quiet
    /// With a second, fully transparent layer over the whole window (what a film does): another window lying on the corner cannot cover it. Nobody sees it either.
    case whole
    /// The two points opaque and at the brightness asked for as well. This one can be seen, so it is the last.
    case solid

    var next: HDRRequestStep? { HDRRequestStep(rawValue: rawValue + 1) }

    var label: String {
        switch self {
        case .quiet: "small and nearly transparent"
        case .whole: "over the whole window"
        case .solid: "over the whole window with a visible point"
        }
    }
}

/// The view in the corner of a window that holds the request. It takes no clicks and draws nothing anybody notices.
@MainActor
final class HDRRequestView: NSView {
    /// Tells the watcher which window the view is in.
    var onWindow: (@MainActor (NSWindow?) -> Void)?

    static let side: CGFloat = 2
    /// How far the request stays from the window's edges, clear of the round corners (their radius is 26 points at most).
    static let inset: CGFloat = 14
    /// What the quiet request lets through: above 1/255, so it counts as something visible.
    static let quietOpacity: Float = 0.008
    /// How bright the quiet request's own pixels are (above white, but no brighter than needed: nearly nothing of it shows).
    static let quietPeak = 1.25

    private(set) var peak: Double?
    private(set) var step = HDRRequestStep.quiet
    /// Pictures drawn since the view was made (a test proves that nothing is drawn while nothing changes).
    private(set) var draws = 0

    /// Core Animation's own way to say it: a color that carries its headroom, on a layer that asks for all of it.
    private var tagged: CALayer?
    /// The layer that raises the display's range.
    private var metal: CAMetalLayer?
    private var wide: CAMetalLayer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let window = window
        if window != nil, peak != nil { redraw() }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onWindow?(window) } }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if peak != nil { redraw() }
    }

    override func layout() {
        super.layout()
        place()
    }

    /// The request is there and in a window.
    var isAlive: Bool { window != nil && peak != nil && metal?.superlayer != nil }

    /// Asks for `peak` times SDR white; nil takes the request away.
    func ask(_ peak: Double?, step: HDRRequestStep) {
        guard peak != self.peak || step != self.step else { return }
        // A stronger step gets fresh layers: whatever made the display overlook the old ones goes with them.
        let fresh = step != self.step
        self.peak = peak
        self.step = step
        if peak == nil || fresh { removeLayers() }
        if peak != nil { redraw() }
    }

    /// Draws the request's picture again (after waking, coming back from the Dock, or when an answer went away).
    func redraw() {
        guard let peak else { return }
        makeTagged(peak)
        HDRRequestPainter.shared.prepare { [weak self] device in
            guard let self, self.peak == peak, let device else { return }
            self.makeMetal(device, peak)
        }
    }

    private var value: Double { step == .solid ? (peak ?? 1) : min(peak ?? 1, Self.quietPeak) }
    private var opacity: Float { step == .solid ? 1 : Self.quietOpacity }
    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    private func makeTagged(_ peak: Double) {
        let layer = tagged ?? CALayer()
        unanimated {
            layer.preferredDynamicRange = .high
            layer.contentsHeadroom = peak
            layer.opacity = opacity
            layer.backgroundColor = CGColor(headroom: Float(peak), colorSpace: Self.space, red: value, green: value, blue: value, alpha: 1)
            if tagged == nil { self.layer?.addSublayer(layer); tagged = layer }
            place()
        }
    }

    private func makeMetal(_ device: MTLDevice, _ peak: Double) {
        let pixels = max(1, (Self.side * scale).rounded())
        unanimated {
            let layer = metal ?? Self.requestLayer(device)
            layer.contentsHeadroom = peak
            layer.opacity = opacity
            layer.isOpaque = step == .solid
            layer.contentsScale = scale
            layer.drawableSize = CGSize(width: pixels, height: pixels)
            if metal == nil { self.layer?.addSublayer(layer); metal = layer }
            if step != .quiet {
                let cover = wide ?? Self.requestLayer(device)
                cover.contentsHeadroom = peak
                cover.isOpaque = false
                cover.drawableSize = CGSize(width: 2, height: 2)
                if wide == nil { self.layer?.insertSublayer(cover, at: 0); wide = cover }
            }
            place()
        }
        if let metal { draws += 1; HDRRequestPainter.shared.paint(metal, value: value, alpha: 1) }
        if let wide { draws += 1; HDRRequestPainter.shared.paint(wide, value: 0, alpha: 0) }
    }

    private static let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private static func requestLayer(_ device: MTLDevice) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = space
        layer.wantsExtendedDynamicRangeContent = true
        layer.preferredDynamicRange = .high
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        return layer
    }

    /// Puts the layers where they belong (also after the window got another size).
    func place() {
        let box = CGRect(x: bounds.midX - Self.side / 2, y: bounds.midY - Self.side / 2, width: Self.side, height: Self.side)
        unanimated {
            tagged?.frame = box
            metal?.frame = box
            if let wide, let content = window?.contentView { wide.frame = convert(content.bounds, from: content) }
        }
    }

    private func removeLayers() {
        [tagged, metal, wide].forEach { $0?.removeFromSuperlayer() }
        tagged = nil
        metal = nil
        wide = nil
    }

    private func unanimated(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// Fills a request's picture with one color. Waiting for a drawable can take a moment, so it is done away from the main thread, one at a time.
private final class HDRRequestPainter: @unchecked Sendable {
    static let shared = HDRRequestPainter()

    private let queue = DispatchQueue(label: "reel.hdr-request", qos: .userInitiated)
    /// Used on `queue` only.
    private lazy var commands: MTLCommandQueue? = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
    @MainActor private var device: MTLDevice?

    /// Hands over the graphics device: at once when it is known, else a moment later (finding it the first time takes some milliseconds).
    @MainActor func prepare(_ use: @escaping @MainActor (MTLDevice?) -> Void) {
        if let device { use(device); return }
        queue.async { [self] in
            let found = commands?.device
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if found == nil { ReelLog.warning("Interface HDR", "This Mac has no graphics device that can ask for extended range") }
                self.device = found
                use(found)
            } }
        }
    }

    func paint(_ layer: CAMetalLayer, value: Double, alpha: Double) {
        queue.async { [self] in
            guard let drawable = layer.nextDrawable(), let buffer = commands?.makeCommandBuffer() else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: value, green: value, blue: value, alpha: alpha)
            buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

/// Looks whether the display answered a window's request, and asks more strongly when it did not: every step once, two seconds apart, then it is
/// quiet again until the display, the setting or the window changes. It never goes on by itself.
///
/// A display can also answer late (it wakes, or raises its range slowly), and then the credit would go to whatever step is active at that moment. So
/// after an answer to a stronger step the window goes back to the quiet one, once, and keeps the stronger one only when the display falls back.
@MainActor
final class HDRRequestCheck {
    enum Outcome: String, Sendable {
        case idle = "not asked", waiting = "waiting for the display", answered = "answered", unanswered = "no answer"
    }

    struct Reading {
        /// What the display gives right now, and the most it could.
        var live: Double
        var potential: Double
        /// Whether the window can be seen (nothing can be told about one that cannot).
        var isSeen: Bool
    }

    private(set) var step: HDRRequestStep
    private(set) var outcome = Outcome.idle
    /// How often the steps were begun again because an answer went away at once. An answer that lasted (a film was on) does not count.
    private(set) var restarts = 0
    static let maximumRestarts = 3
    private var answeredAt = Date.distantPast
    /// The stronger step that seemed to work, while the quiet one gets its second chance and after that.
    private var stronger: HDRRequestStep?
    /// The step that is needed in this run of Reel: other windows start with it.
    static var workingStep = HDRRequestStep.quiet

    private let delay: TimeInterval
    /// How long an answer must have lasted to be a real one.
    private let lasting: TimeInterval
    private let read: () -> Reading
    private let ask: (HDRRequestStep) -> Void
    /// Makes the request again although neither its step nor its brightness changes.
    private let redraw: () -> Void
    private var timer: Timer?

    static let threshold = 1.01

    init(delay: TimeInterval = 2, lasting: TimeInterval = 10, read: @escaping () -> Reading, ask: @escaping (HDRRequestStep) -> Void, redraw: @escaping () -> Void = {}) {
        self.delay = delay
        self.lasting = lasting
        self.read = read
        self.ask = ask
        self.redraw = redraw
        step = Self.workingStep
    }

    isolated deinit { timer?.invalidate() }

    /// The request was made, or the display, the setting or the window changed: from the start, and all steps may be tried again.
    func begin() {
        restarts = 0
        stronger = nil
        start(from: Self.workingStep)
    }

    /// The request was taken away.
    func end() {
        timer?.invalidate()
        timer = nil
        outcome = .idle
        stronger = nil
        step = Self.workingStep
    }

    /// Called whenever the display was read. It answers by itself when a film starts, and may stop answering when the film ends.
    func noteReading() {
        guard outcome != .idle else { return }
        let now = read()
        if now.live > Self.threshold {
            if outcome == .unanswered { answered() }   // something else raised the display; this window's own request did not
        } else if outcome == .answered, now.potential > Self.threshold, now.isSeen {
            // An answer that lasted was a real one: whatever ended it, the window starts again with the least it can. But when the quiet request loses
            // it, the display may only have been slow to fall: the stronger step is kept, or the steps would begin again for good.
            if Date().timeIntervalSince(answeredAt) >= lasting { restarts = 0; if step != .quiet { stronger = nil } } else { restarts += 1 }
            guard restarts <= Self.maximumRestarts else { return giveUp() }
            let first = stronger ?? step
            // The same request as before would change nothing in the window: its picture is drawn again.
            if first == step { redraw() }
            start(from: first)
        } else if outcome == .waiting, timer == nil, now.isSeen {
            arm()
        }
    }

    private func start(from first: HDRRequestStep) {
        outcome = .waiting
        go(to: first)
        arm()
    }

    private func go(to new: HDRRequestStep) {
        step = new
        ask(new)
    }

    private func arm() {
        timer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func look() {
        timer = nil
        guard outcome == .waiting else { return }
        let now = read()
        // An unseen window waits; `noteReading` goes on when it is back.
        guard now.isSeen, now.potential > Self.threshold else { return }
        if now.live > Self.threshold {
            if step == .quiet || step == stronger || step == Self.workingStep { return keep(now) }
            // A late answer to the quiet request looks the same: that one is tried once more.
            stronger = step
            go(to: .quiet)
            arm()
        } else if step == .quiet, let stronger {
            go(to: stronger)
            arm()
        } else if let next = step.next {
            ReelLog.warning("Interface HDR", "The display still gives normal white (it could give \(Self.times(now.potential))) to a request that is \(step.label); asking again, \(next.label)")
            go(to: next)
            arm()
        } else {
            ReelLog.warning("Interface HDR", "The display gives no extended range to any request of this window (it could give \(Self.times(now.potential))). Reel asks again when the display, the setting or the window changes")
            giveUp()
        }
    }

    /// The display answers the step that is active now, and nothing weaker is enough.
    private func keep(_ now: Reading) {
        answered()
        if step == .quiet, let stronger {
            ReelLog.info("Interface HDR", "The display answered late: a request that is \(step.label) is enough, not \(stronger.label) (\(Self.times(now.live)) SDR white of \(Self.times(now.potential)))")
        } else if step != .quiet, step != Self.workingStep {
            Self.workingStep = step
            ReelLog.info("Interface HDR", "The display answers only a request that is \(step.label) (\(Self.times(now.live)) SDR white of \(Self.times(now.potential)))")
        }
    }

    private func answered() {
        outcome = .answered
        answeredAt = Date()
    }

    private func giveUp() {
        outcome = .unanswered
        stronger = nil
        Self.workingStep = .quiet
        go(to: .quiet)
    }

    private static func times(_ v: Double) -> String { String(format: "%.1f×", v) }
}
