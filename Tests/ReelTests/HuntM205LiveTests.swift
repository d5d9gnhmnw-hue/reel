import AVFoundation
import XCTest
@testable import Reel

/// Next Frame and then Play on a stream that can only be read once, forward (a broadcast without a rewind buffer): what was already read must not be thrown away.
@MainActor
final class HuntM205LiveTests: XCTestCase {
    private var scratch: URL!
    private var windows: [NSWindow] = []
    private var live: StubServer?
    private var engine: HybridEngine?
    override func setUpWithError() throws { scratch = try X5.scratch("m205") }
    override func tearDownWithError() throws {
        engine?.shutdown(); engine = nil
        live?.stop(); live = nil
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: scratch)
    }

    private func opened(sound: String) throws -> HybridEngine {
        engine?.shutdown(); live?.stop()
        let url = scratch.appendingPathComponent("live-\(sound).ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=40", "-f", "lavfi", "-i", "sine=frequency=440:duration=40", "-vf", N205.numbering,
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-bf", "2", "-pix_fmt", "yuv420p", "-c:a", sound, "-y", url.path])
        let data = try Data(contentsOf: url)
        let stub = try StubServer()
        live = stub
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true; b.chunk = 9400; b.pace = 9400 / (Double(data.count) / 40 * 3)
        stub.serve("/live.ts", data: data, b)
        let e = HybridEngine(demuxer: try Demuxer(url: stub.base("/live.ts")), options: EngineOptions())
        engine = e
        e.volume = 0
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        e.layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        window.contentView?.layer?.addSublayer(e.layer)
        window.orderBack(nil)
        windows.append(window)
        e.load()
        e.play()
        K6.spin(10) { e.currentTime > 3 }
        return e
    }

    func testPlayAfterStepsGoesOnWithWhatWasRead() throws {
        for sound in ["aac", "ac3"] {
            for presses in [1, 5, 12, 30] {
                let e = try opened(sound: sound)
                XCTAssertGreaterThan(e.currentTime, 3)
                e.pause()
                K6.spin(0.6)
                let first = try XCTUnwrap(N205.shown(e))
                for i in 1...presses {
                    e.stepFrame(forward: true)
                    K6.spin(1) { N205.shown(e) == first + i }
                }
                XCTAssertEqual(N205.shown(e), first + presses, "\(sound), \(presses) presses")
                let at = e.currentTime, begun = Date()
                e.play()
                K6.spin(6) { e.currentTime > at + 0.02 }
                let waited = Date().timeIntervalSince(begun)
                K6.spin(0.8)
                let clock = e.currentTime
                e.pause()
                K6.spin(0.4)
                let shown = N205.shown(e) ?? -1
                let wanted = first + presses + Int(((e.currentTime - at) * 25).rounded())
                print("LIVE \(sound) \(presses): from \(at) waited \(waited), clock \(clock), window \(shown), wanted \(wanted)")
                XCTAssertLessThan(waited, 0.5 + Double(presses) / 25, "\(sound), \(presses) presses: the stream stood")
                XCTAssertEqual(Double(shown), Double(wanted), accuracy: 1, "\(sound), \(presses) presses: pictures were lost")
            }
        }
    }
}
