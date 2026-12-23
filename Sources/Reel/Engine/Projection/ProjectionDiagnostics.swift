import CoreGraphics
import Foundation
import Metal

/// Counters of the projection layer views and what the last drawing was made from, for `--projection-stress` and the tests that count leaks.
/// The layer view bumps them from the main thread; nothing here is read on the hot path except two integer additions under a lock.
final class ProjectionDiagnostics: @unchecked Sendable {
    static let shared = ProjectionDiagnostics()

    struct Drawing: Equatable {
        var serial = -1
        var setup = ProjectionSetup.flat
        var look = ProjectionLook.home
        var width = 0
        var height = 0
        var pixelFormat = MTLPixelFormat.invalid
        var hdr = false
        /// The engine whose picture the textures came from (nil before the first one).
        var textureEngine: ObjectIdentifier?
        /// The engine that was playing when the drawing was made.
        var currentEngine: ObjectIdentifier?
    }

    struct Counts: Equatable {
        var viewsCreated = 0, viewsFreed = 0
        var linksStarted = 0, linksInvalidated = 0
        var ticks = 0, draws = 0
        /// Ticks that wanted to draw and got no drawable (a window that is not on screen), and ticks that left the link running with nothing to do.
        var noDrawable = 0
        var renderersCreated = 0, renderersFreed = 0
        var liveViews: Int { viewsCreated - viewsFreed }
        var liveLinks: Int { linksStarted - linksInvalidated }
        var liveRenderers: Int { renderersCreated - renderersFreed }
    }

    private let lock = NSLock()
    private var counts = Counts()
    private var drawing = Drawing()
    private var history: [Drawing] = []
    private var layerFormat: (MTLPixelFormat, Bool, CGColorSpace?)?
    /// When set, the layer view keeps its drawable readable and hands the pixels of each drawing to `onPixels` (the stress run compares them with a reference).
    var readback = false
    var onPixels: (@Sendable (Drawing, [UInt8]) -> Void)?

    var snapshot: Counts { lock.lock(); defer { lock.unlock() }; return counts }
    var lastDrawing: Drawing { lock.lock(); defer { lock.unlock() }; return drawing }
    var lastLayerFormat: (pixelFormat: MTLPixelFormat, extendedRange: Bool, colorSpace: CGColorSpace?)? {
        lock.lock(); defer { lock.unlock() }
        return layerFormat.map { (pixelFormat: $0.0, extendedRange: $0.1, colorSpace: $0.2) }
    }

    func bump(_ change: (inout Counts) -> Void) { lock.lock(); change(&counts); lock.unlock() }
    func noteDrawing(_ d: Drawing) {
        lock.lock(); drawing = d; counts.draws += 1
        if keepHistory { history.append(d); if history.count > 20000 { history.removeFirst(5000) } }
        lock.unlock()
    }
    /// Every drawing since `startHistory()`, for runs that look for a wrong one in between.
    var keepHistory = false
    func startHistory() { lock.lock(); history = []; keepHistory = true; lock.unlock() }
    func takeHistory() -> [Drawing] { lock.lock(); defer { lock.unlock() }; let h = history; history = []; return h }
    func noteLayer(pixelFormat: MTLPixelFormat, extendedRange: Bool, colorSpace: CGColorSpace?) {
        lock.lock(); layerFormat = (pixelFormat, extendedRange, colorSpace); lock.unlock()
    }
}
