import AppKit
import QuartzCore

/// What the main thread did, frame by frame, while somebody looks: the statistics panel and `--plex-bench`. Nothing exists while neither asks.
@MainActor
final class PlexFrameMeter: NSObject {
    struct Reading: Sendable {
        /// Seconds of work on the main thread in each frame of the display.
        var frames: [Double] = []
        /// Frames the display had to show again, because the main thread did not come back in time.
        var repeated = 0
        /// The longest stretch without the main thread going back to sleep.
        var longest = 0.0
        /// How often it woke.
        var wakes = 0
        var hertz = 0.0

        var percentile99: Double {
            let sorted = frames.sorted()
            return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.99).rounded(.up)) - 1)]
        }
        var worst: Double { frames.max() ?? 0 }
    }

    private(set) var reading = Reading()
    /// Called once a frame, before that frame's work is counted to the next one.
    var onFrame: (() -> Void)?
    private var link: CADisplayLink?
    private var observers: [CFRunLoopObserver] = []
    private var awake: Double?
    private var busy = 0.0
    private var lastFrame: Double?

    var isRunning: Bool { link != nil }

    func start(on view: NSView) {
        stop()
        reading = Reading()
        busy = 0
        lastFrame = nil
        awake = CACurrentMediaTime()
        // The first after waking, the last before sleeping: Core Animation's commit is inside.
        add(.afterWaiting, order: CFIndex.min) { meter in meter.awake = CACurrentMediaTime(); meter.reading.wakes += 1 }
        add(.beforeWaiting, order: CFIndex.max) { meter in meter.close(CACurrentMediaTime()); meter.awake = nil }
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @discardableResult
    func stop() -> Reading {
        link?.invalidate()
        link = nil
        observers.forEach { CFRunLoopRemoveObserver(CFRunLoopGetMain(), $0, .commonModes) }
        observers = []
        return reading
    }

    private func add(_ activity: CFRunLoopActivity, order: CFIndex, _ body: @escaping @MainActor (PlexFrameMeter) -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, _ in
            MainActor.assumeIsolated { if let self { body(self) } }
        }!
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        observers.append(observer)
    }

    private func close(_ now: Double) {
        guard let awake else { return }
        busy += now - awake
        reading.longest = max(reading.longest, now - awake)
    }

    @objc private func frame(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        // Work since the last frame, the stretch that is going on included.
        close(now)
        awake = now
        let span = link.targetTimestamp - link.timestamp
        if span > 0 { reading.hertz = (1 / span).rounded() }
        if let lastFrame {
            reading.frames.append(busy)
            if span > 0 { reading.repeated += max(0, Int(((link.timestamp - lastFrame) / span).rounded()) - 1) }
        }
        lastFrame = link.timestamp
        busy = 0
        onFrame?()
    }
}
