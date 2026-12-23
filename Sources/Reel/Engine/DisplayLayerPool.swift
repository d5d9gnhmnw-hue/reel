import AVFoundation
import AppKit
import Foundation

/// Hands the extended engine a display layer and takes it back when the file closes.
///
/// Every `AVSampleBufferDisplayLayer` that shows a frame makes CoreMedia start a `videomediaconverter` thread that lives
/// as long as the process (measured: 300 opens took the app from about 20 to about 320 threads, with no Reel code on
/// those threads). Reusing one layer for every file keeps the count flat. A layer comes back only after its renderer was
/// detached from the old synchronizer and flushed with its displayed image removed, so the next file never shows a
/// frame of the previous one. A layer whose renderer failed, or that picture-in-picture still holds, is not reused.
@MainActor
final class DisplayLayerPool {
    static let shared = DisplayLayerPool()
    /// Off with REEL_DISPLAY_LAYER_REUSE=0 (measures the old behavior; tests only).
    static var reuseEnabled = ProcessInfo.processInfo.environment["REEL_DISPLAY_LAYER_REUSE"] != "0"

    private var free: [AVSampleBufferDisplayLayer] = []
    /// Layers ever created (tests and diagnostics).
    private(set) var created = 0
    var freeCount: Int { free.count }
    /// Clearings in progress, by token: layers handed back whose picture is still being cleared (they join the free list when that finishes).
    private var pending: [Int: Date] = [:]
    /// Clearings a waiting file gave up on. They finish later (or never); their layer is dropped, not reused.
    private var abandoned: Set<Int> = []
    private var nextToken = 1
    var pendingReleases: Int { pending.count }
    /// Clearings a file gave up on that have not ended (diagnostics and tests; it stays zero while clearings end on their own).
    var abandonedCount: Int { abandoned.count }
    /// How long each finished clearing took, in seconds (diagnostics and tests; the newest 400).
    private(set) var clearDurations: [Double] = []
    /// Off in tests that measure the 0.1.38 behavior (no wait at all).
    static var waitsForRelease = true

    /// An engine started clearing its layer. A file opened before it ends would not find the layer and would make a second one
    /// (and CoreMedia keeps a thread for every layer that ever showed a frame), so the window's next engine waits for `settled(_:)`.
    /// The token names this clearing: a window waits only for its own, never for another window's.
    func beginRelease() -> Int {
        let token = nextToken
        nextToken += 1
        pending[token] = Date()
        return token
    }

    /// The clearing finished; the layer is recycled unless it must not be reused (or a waiting file already gave up on it).
    func endRelease(_ token: Int, layer: AVSampleBufferDisplayLayer, reusable: Bool) {
        if let began = pending.removeValue(forKey: token) {
            clearDurations.append(Date().timeIntervalSince(began))
            if clearDurations.count > 400 { clearDurations.removeFirst(200) }
        }
        if abandoned.remove(token) != nil { return }
        if reusable { recycle(layer) }
    }

    /// Which of these clearings are still going on.
    func stillPending(_ tokens: Set<Int>) -> Set<Int> { tokens.filter { pending[$0] != nil } }

    /// Returns once none of `tokens` is being cleared, or after `limit` seconds. A clearing that did not end by then is
    /// abandoned: the next file takes a new layer, later files do not wait for it again, and its layer is never handed out.
    func settled(_ tokens: Set<Int>, limit: Double = 1.0) async {
        guard Self.waitsForRelease else { return }
        let deadline = Date().addingTimeInterval(limit)
        while !stillPending(tokens).isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        for token in stillPending(tokens) {
            pending[token] = nil
            abandoned.insert(token)
        }
    }

    /// A layer ready for a new file: a recycled one when there is one, else a new one.
    func acquire() -> AVSampleBufferDisplayLayer {
        let layer: AVSampleBufferDisplayLayer
        if Self.reuseEnabled, let recycled = free.popLast() {
            layer = recycled
            layer.removeFromSuperlayer()
        } else {
            layer = AVSampleBufferDisplayLayer()
            created += 1
        }
        configure(layer)
        return layer
    }

    /// The layer's look is the same for every file. HDR files play at the display's full range (see EDR); never lowered.
    private func configure(_ layer: AVSampleBufferDisplayLayer) {
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        EDR.requestFullRange(on: layer)
    }

    /// Drops a layer that became unusable after it was handed back (picture-in-picture took it, its renderer failed).
    func discard(_ layer: AVSampleBufferDisplayLayer) {
        free.removeAll { $0 === layer }
    }

    /// Takes a layer back once its picture is cleared. Called after the renderer has been flushed and detached.
    func recycle(_ layer: AVSampleBufferDisplayLayer) {
        guard Self.reuseEnabled, !free.contains(where: { $0 === layer }) else { return }
        // One spare is all a player needs; a second window's layer is simply dropped.
        if free.count >= 1 { return }
        free.append(layer)
    }
}
