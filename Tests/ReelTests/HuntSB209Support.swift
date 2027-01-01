import AppKit
import AVFoundation
import XCTest
@testable import Reel

/// Hunt SB209: subtitles and sound tracks as they are watched. The makers of films, lines and pages, and a player's window whose drawn views can be read.
@MainActor
enum SB209 {
    nonisolated static func say(_ text: String) { print("SB209 " + text) }

    // MARK: Lines

    nonisolated static func stamp(_ s: Double, _ mark: String = ",") -> String {
        let ms = Int((s * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, mark, ms % 1000)
    }
    nonisolated static func srt(_ lines: [(Double, Double, String)]) -> String {
        lines.enumerated().map { "\($0.offset + 1)\n\(stamp($0.element.0)) --> \(stamp($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n")
    }

    /// A Blu-ray picture stream. Each page is a full white box of `box` on a canvas of `canvas`.
    nonisolated static func sup(_ shows: [(from: Double, to: Double)], box: CGRect, canvas: CGSize = CGSize(width: 1920, height: 1080)) -> Data {
        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        var file: [UInt8] = [], number = 0
        let x = Int(box.minX), y = Int(box.minY), width = Int(box.width), height = Int(box.height), w = Int(canvas.width), h = Int(canvas.height)
        for show in shows {
            var rle: [UInt8] = []
            for _ in 0..<height { rle += (width > 63 ? [0x00, 0xC0 | UInt8(width >> 8), UInt8(width & 255), 0x01] : [0x00, 0x80 | UInt8(width), 0x01]) + [0x00, 0x00] }
            func segment(_ type: UInt8, _ time: Double, _ body: [UInt8]) { file += [0x50, 0x47] + be32(Int(time * 90_000)) + be32(0) + [type] + be(body.count) + body }
            segment(0x16, show.from, be(w) + be(h) + [0x10] + be(number) + [0x80, 0x00, 0x00, 0x01] + be(0) + [0x00, 0x00] + be(x) + be(y))
            segment(0x17, show.from, [0x01, 0x00] + be(x) + be(y) + be(width) + be(height))
            segment(0x14, show.from, [0x00, 0x00, 0x01, 0xEB, 0x80, 0x80, 0xFF])
            let length = rle.count + 4
            segment(0x15, show.from, be(0) + [0x00, 0xC0, UInt8(length >> 16 & 255), UInt8(length >> 8 & 255), UInt8(length & 255)] + be(width) + be(height) + rle)
            segment(0x80, show.from, [])
            segment(0x16, show.to, be(w) + be(h) + [0x10] + be(number + 1) + [0x00, 0x00, 0x00, 0x00])
            segment(0x17, show.to, [0x01, 0x00] + be(x) + be(y) + be(width) + be(height))
            segment(0x80, show.to, [])
            number += 2
        }
        return Data(file)
    }

    // MARK: The window

    /// A player in its real window (behind everything, no sound), and what its own views draw into a bitmap. The picture of the film is not in it: only what
    /// lies over it, on whatever the window has there.
    @MainActor
    final class Room {
        let prefs = Preferences(defaults: MemoryDefaults())
        let model: PlayerModel
        let controller: PlayerWindowController
        var window: NSWindow { controller.window! }
        init(_ mode: EngineSelector.Mode = .automatic, size: CGSize = CGSize(width: 960, height: 540), _ change: (Preferences) -> Void = { _ in }) {
            Preferences.shared.rememberWindow = false
            prefs.engineMode = mode
            prefs.resumePlayback = false
            prefs.queueNextEpisodes = false
            prefs.rememberTracks = false
            change(prefs)
            model = PlayerModel(preferences: prefs)
            model.isMuted = true
            controller = PlayerWindowController(model: model)
            window.setFrame(NSRect(origin: NSPoint(x: 40, y: 60), size: size), display: false)
            window.orderBack(nil)
            K6.spin(0.3)
        }
        func end() {
            window.orderOut(nil)
            window.close()
            K6.spin(0.2)
        }
        @discardableResult
        func wait(_ limit: Double, until: () -> Bool = { false }) -> Bool {
            let end = Date().addingTimeInterval(limit)
            while Date() < end { if until() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.004)) }
            return until()
        }
        @discardableResult
        func open(_ url: URL, autoplay: Bool = false) -> Bool {
            model.open(url, playlist: .explicit([url]), autoplay: autoplay)
            return wait(15) { model.status == .ready && (!autoplay || (model.engine?.currentTime ?? 0) > 0.05) }
        }
        func resize(_ size: CGSize) {
            window.contentAspectRatio = NSSize(width: 0, height: 0)
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
            wait(0.35)
        }
        func drawn() -> Drawn? { Drawn(window.contentView!) }
    }

    /// A view drawn into a bitmap, two pixels a point at most as the screen has it.
    struct Drawn {
        let rep: NSBitmapImageRep
        let points: CGSize
        init(rep: NSBitmapImageRep, points: CGSize) { self.rep = rep; self.points = points }
        @MainActor init?(_ view: NSView) {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            self.rep = rep; points = view.bounds.size
        }
        /// Where the pixels `test` likes lie, in points from the top left.
        func area(where test: (Int, Int, Int, Int) -> Bool) -> CGRect? {
            guard let data = rep.bitmapData else { return nil }
            let n = rep.samplesPerPixel, row = rep.bytesPerRow
            var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
            for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                let p = data + y * row + x * n
                if test(Int(p[0]), Int(p[1]), Int(p[2]), n > 3 ? Int(p[3]) : 255) { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
            } }
            guard x1 >= 0 else { return nil }
            let k = points.width / CGFloat(rep.pixelsWide)
            return CGRect(x: CGFloat(x0) * k, y: CGFloat(y0) * k, width: CGFloat(x1 - x0 + 1) * k, height: CGFloat(y1 - y0 + 1) * k)
        }
        func save(_ name: String) {
            let folder = X5.root.deletingLastPathComponent().appendingPathComponent("shots")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
        }
    }
    nonisolated static func text(_ r: CGRect?) -> String { r.map { String(format: "x %.0f y %.0f  %.0f x %.0f", $0.minX, $0.minY, $0.width, $0.height) } ?? "nothing" }

    // MARK: Films

    /// A text track inside a film: a line a second, "word 0", "word 1" and so on.
    struct Inside {
        var word: String, language: String, title: String
        init(_ word: String, _ language: String = "eng", _ title: String = "") { self.word = word; self.language = language; self.title = title }
    }
    nonisolated static func lines(_ word: String, _ seconds: Int) -> String { srt((0..<seconds).map { (Double($0), Double($0) + 0.9, "\(word) \($0)") }) }

    static func film(_ folder: URL, _ name: String, seconds: Int, size: String = "320x180", subtitles: [Inside] = [], audio: [(language: String, title: String)] = [("eng", "")]) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var args = ["-f", "lavfi", "-i", "color=c=0x204060:size=\(size):rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)"]
        for (i, one) in subtitles.enumerated() {
            let file = folder.appendingPathComponent("made-\(url.deletingPathExtension().lastPathComponent)-\(i).srt")
            try Data(lines(one.word, seconds).utf8).write(to: file)
            args += ["-i", file.path]
        }
        args += ["-map", "0:v"] + audio.flatMap { _ in ["-map", "1:a"] } + subtitles.indices.flatMap { ["-map", "\($0 + 2):s"] }
        args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", url.pathExtension == "mp4" ? "mov_text" : "srt", "-max_interleave_delta", "0"]
        for (i, a) in audio.enumerated() { args += ["-metadata:s:a:\(i)", "language=\(a.language)", "-metadata:s:a:\(i)", "title=\(a.title)"] }
        for (i, one) in subtitles.enumerated() { args += ["-metadata:s:s:\(i)", "language=\(one.language)", "-metadata:s:s:\(i)", "title=\(one.title)", "-disposition:s:\(i)", "0"] }
        try X5.ffmpeg(args + ["-y", url.path])
        return url
    }

    /// Writes `displayFlags` of the text tracks in an MP4 (ffmpeg always writes 0): 0x40000000 some lines are forced, 0x80000000 all are.
    static func setTextFlags(_ film: URL, _ flags: UInt32) throws {
        var data = try Data(contentsOf: film), at = data.startIndex, places = 0
        while let r = data.range(of: Data("tx3g".utf8), in: at..<data.endIndex) {
            for k in 0..<4 { data[r.upperBound + 8 + k] = UInt8(truncatingIfNeeded: flags >> UInt32(24 - 8 * k)) }
            places += 1; at = r.upperBound
        }
        XCTAssertEqual(places, 1)
        try data.write(to: film)
    }

    /// Where the system player draws lines over an MP4, in points from the bottom left of the picture's layer.
    static func systemLines(_ model: PlayerModel) -> [CGRect] {
        guard let root = model.engine?.layer else { return [] }
        func walk(_ layer: CALayer) -> [CGRect] {
            layer.isHidden || layer.opacity < 0.01 ? [] : (String(describing: type(of: layer)) == "FigFCRCALayerOutputNodeContentLayer" && layer.contents != nil ? [layer.convert(layer.bounds, to: root)] : []) + (layer.sublayers ?? []).flatMap(walk)
        }
        return walk(root).filter { $0.width > 1 && $0.height > 1 }
    }
}
