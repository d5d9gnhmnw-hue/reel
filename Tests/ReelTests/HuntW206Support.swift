import Accelerate
import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// Lane W206: the seams (next film, track and speed changes, loops, the end). The film, window and noise pieces are W205's (HuntX205Support.swift).
@MainActor
enum W206 {
    /// The engine's clock, looked at every millisecond from a thread of its own.
    final class Clock: @unchecked Sendable {
        struct Look { let at: Double; let clock: Double; let rate: Float }
        private let lock = NSLock()
        private var _looks: [Look] = []
        private var over = false
        let began = ProcessInfo.processInfo.systemUptime
        var looks: [Look] { lock.withLock { _looks } }
        convenience init(_ s: AVSampleBufferRenderSynchronizer) {
            let sync = UncheckedSendable(s)
            self.init(time: { sync.value.currentTime().seconds }, rate: { sync.value.rate })
        }
        /// Either engine's.
        @MainActor convenience init(_ e: any PlaybackEngine) {
            if let h = e as? HybridEngine { self.init(W206.synchronizer(h)); return }
            let base = UncheckedSendable((e as! NativeEngine).item!.timebase!)
            self.init(time: { CMTimebaseGetTime(base.value).seconds }, rate: { Float(CMTimebaseGetRate(base.value)) })
        }
        init(time: @escaping @Sendable () -> Double, rate: @escaping @Sendable () -> Float) {
            Thread.detachNewThread { [weak self] in
                while true {
                    guard let self, !self.lock.withLock({ self.over }) else { return }
                    let rate = rate(), c = time(), at = ProcessInfo.processInfo.systemUptime - self.began
                    self.lock.withLock { self._looks.append(Look(at: at, clock: c, rate: rate)) }
                    usleep(800)
                }
            }
        }
        func stop() { lock.withLock { over = true } }
        /// Every time the clock stood for more than 8 ms or did not go on as its rate says by more than 5 ms: when, how long, from where to where.
        func seams() -> [(at: Double, stood: Double, from: Double, to: Double)] {
            let l = looks
            var all: [(at: Double, stood: Double, from: Double, to: Double)] = []
            var i = 1
            while i < l.count {
                let d = l[i].clock - l[i - 1].clock, t = l[i].at - l[i - 1].at
                if d == 0 {
                    var j = i
                    while j < l.count, l[j].clock == l[i - 1].clock || l[j].rate == 0 { j += 1 }
                    if j < l.count, l[j].at - l[i - 1].at > 0.008 { all.append((l[i - 1].at, l[j].at - l[i - 1].at, l[i - 1].clock, l[j].clock)) }
                    else if j == l.count { all.append((l[i - 1].at, l[j - 1].at - l[i - 1].at, l[i - 1].clock, -1)) }
                    i = j + 1
                    continue
                }
                if l[i].rate > 0, l[i - 1].rate == l[i].rate, abs(d - t * Double(l[i].rate)) > 0.005 + t * 0.2 { all.append((l[i - 1].at, 0, l[i - 1].clock, l[i].clock)) }
                i += 1
            }
            return all
        }
        static func text(_ s: [(at: Double, stood: Double, from: Double, to: Double)]) -> String {
            s.map { String(format: "at %.3f stood %.0f ms, %.3f -> %.3f (%+.0f ms)", $0.at, $0.stood * 1000, $0.from, $0.to, ($0.to - $0.from) * 1000) }.joined(separator: "; ")
        }
    }

    static func synchronizer(_ e: HybridEngine) -> AVSampleBufferRenderSynchronizer {
        Mirror(reflecting: e).children.first { $0.label == "synchronizer" }!.value as! AVSampleBufferRenderSynchronizer
    }
    static func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }
}
