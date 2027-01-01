import AVFoundation
import AppKit
import CFFmpeg
import QuickLookPoster
import XCTest
@testable import Reel

/// Hunt PC210: the picture is right. Colors, shapes, edges and fields of made films, read as numbers from what is handed to the layer and from what
/// every other way out of Reel makes of the same film.
@MainActor
final class HuntPC210Tests: XCTestCase {
    private func settled(_ room: U206Room, _ seconds: Double = 0.4) {
        room.watch(seconds)
        room.watch(5) { !(room.hybrid?.isSeekWaitingForItsPicture ?? false) }
        room.watch(0.1)
    }

    /// A film that does not name its colors looks in the window as in Save Frame, the preview and the system's player: the layer itself takes BT.601 at
    /// every size when it is told nothing.
    func testFilmsWithoutColorTagsHaveOneLook() throws {
        for c in [PC210.Chart(name: "u-hd", w: 1280, h: 720, tagged: false), .init(name: "u-scope", w: 1280, h: 534, tagged: false), .init(name: "u-sd", w: 640, h: 480, matrix: .m601, tagged: false),
                  .init(name: "u-hd-full", w: 1280, h: 720, full: true, tagged: false), .init(name: "u-hd10", w: 1280, h: 720, depth: 10, tagged: false, encoder: PC210.x265)] {
            let url = try PC210.film(c), info = try MediaProbe.probe(url), room = U206Room(.extended)
            PC210.open(url, room, at: 1)
            settled(room)
            let buffer = try XCTUnwrap(PC210.shown(room), c.name), window = try PC210.draw(buffer)
            let saved = PC210.read(try PC210.wait { try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 1) }.image)
            let d = PC210.apart(window, saved)
            XCTAssertLessThanOrEqual(d.0, 3, "\(c.name): the window shows \(PC210.text(window)), a saved frame \(PC210.text(saved)); handed over \(PC210.tags(buffer))")
            room.end()
        }
    }

    /// The colors stand only in the container (an MKV made from pictures that do not name them): the same look as a film whose pictures name them.
    func testColorsOnlyTheContainerNames() throws {
        let unnamed = "colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2"
        for (c, codec) in [(PC210.Chart(name: "c-hd", w: 1280, h: 720), "h264"), (.init(name: "c-sd", w: 640, h: 480, matrix: .m601), "h264"), (.init(name: "c-pq", w: 1280, h: 720, matrix: .m2020, depth: 10, trc: "smpte2084", encoder: PC210.x265), "hevc"),
                           (.init(name: "c-hlg", w: 1280, h: 720, matrix: .m2020, depth: 10, trc: "arib-std-b67", encoder: PC210.x265), "hevc")] {
            let named = try PC210.film(c), only = PC210.folder.appendingPathComponent(c.name + "-only.mkv")
            try X5.ffmpeg(["-i", named.path, "-c", "copy", "-bsf:v", "\(codec)_metadata=\(unnamed)", "-y", only.path])
            var looks: [(PC210.Colors, String)] = []
            for url in [named, PC210.aged(only)] {
                let room = U206Room(.extended)
                PC210.open(url, room, at: 1)
                settled(room)
                let b = try XCTUnwrap(PC210.shown(room))
                looks.append((try PC210.draw(b), PC210.tags(b)))
                room.end()
            }
            XCTAssertLessThanOrEqual(PC210.apart(looks[0].0, looks[1].0).0, 3, "\(c.name): named by the pictures \(PC210.text(looks[0].0)) \(looks[0].1), only by the container \(PC210.text(looks[1].0)) \(looks[1].1)")
        }
    }

    /// RGB films keep being shown as they are (only their matrix is named).
    func testRGBFilmsStayAsTheyAre() throws {
        let url = try PC210.film(.init(name: "u-png", w: 640, h: 360, encoder: ["-c:v", "png", "-pix_fmt", "rgb24"], rgb: "rgb24")), room = U206Room(.extended)
        PC210.open(url, room, at: 1)
        settled(room)
        let window = try PC210.draw(try XCTUnwrap(PC210.shown(room)))
        XCTAssertLessThanOrEqual(PC210.apart(window, PC210.patches.map { $0.map(Int.init) }).0, 2, PC210.text(window))
        room.end()
    }

    private func film(_ name: String, _ args: [String], copy: [String]? = nil, before: [String] = []) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = PC210.folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let copy else { try X5.ffmpeg(args + ["-y", url.path]); return PC210.aged(url) }
        let first = PC210.folder.appendingPathComponent("first-" + name)
        try X5.ffmpeg(args + ["-y", first.path])
        try X5.ffmpeg(before + ["-i", first.path, "-c", "copy"] + copy + ["-y", url.path])
        try? FileManager.default.removeItem(at: first)
        return PC210.aged(url)
    }
    private static let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "20", "-pix_fmt", "yuv420p"]
    private func pattern(_ size: String, _ rate: String = "25", _ seconds: Int = 2) -> [String] { ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=\(rate):duration=\(seconds)"] }

    /// A pixel shape that only the container states (VP9 and AV1 have no other place for it, and a wrong flag is corrected there) holds everywhere.
    func testThePixelShapeOfTheContainer() throws {
        let wide = 16.0 / 9
        let films: [(String, URL)] = [
            ("VP9", try film("shape-vp9.mkv", pattern("720x480") + ["-vf", "setsar=32/27", "-c:v", "libvpx-vp9", "-b:v", "1M", "-cpu-used", "8", "-deadline", "realtime"])),
            ("H.264, MKV says it", try film("shape-only.mkv", pattern("720x480") + Self.x264, copy: ["-aspect", "16:9"])),
            ("H.264, MP4 says it", try film("shape-only.mp4", pattern("720x480") + Self.x264, copy: ["-aspect", "16:9"])),
            ("H.264 says 4:3, MKV 16:9", try film("shape-other.mkv", pattern("720x480") + ["-vf", "setsar=8/9"] + Self.x264, copy: ["-aspect", "16:9"])),
        ]
        for (name, url) in films {
            let info = try MediaProbe.probe(url)
            func check(_ way: String, _ shape: Double) { XCTAssertEqual(shape, wide, accuracy: 0.008, "\(name): \(way)") }
            for mode in [EngineSelector.Mode.extended, .native] where mode == .extended || EngineSelector.decideAutomatically(info) {
                let room = U206Room(mode)
                PC210.open(url, room)
                settled(room)
                let place = try XCTUnwrap(PC210.place(room)), model = room.model
                check("the \(mode) window", place.whole.width / place.whole.height)
                check("the \(mode) model", model.naturalSize.width / model.naturalSize.height)
                room.end()
            }
            check("a saved frame", try { Double($0.width) / Double($0.height) }(PC210.wait { try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 1) }.image))
            check("the Finder's picture", try { Double($0.width) / Double($0.height) }(PosterExtractor.poster(for: url).image))
            check("an animated GIF", try { Double($0.width) / Double($0.height) }(PC210.gif(url)))
        }
    }

    /// Both fields of an interlaced film in one picture show teeth at every moving edge: Automatic plays such a file in the engine that takes them apart.
    func testInterlacedFilesAreTakenApart() throws {
        let url = try film("fields.mp4", pattern("720x576", "50", 3) + ["-vf", "format=yuv420p,tinterlace=interleave_top", "-c:v", "libx264", "-preset", "veryfast", "-crf", "16", "-flags", "+ildct+ilme", "-x264-params", "tff=1"])
        let plain = try film("no-fields.mp4", pattern("720x576", "25", 3) + Self.x264)
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(plain)), .native, "a film of whole pictures stays with the system")
        let room = U206Room(.automatic)
        PC210.open(url, room)
        var teeth: [Double] = []
        for t in [0.8, 1.2, 1.6] { room.model.seek(to: t); settled(room, 0.5); teeth.append(PC210.comb(PC210.luma(try XCTUnwrap(PC210.shown(room))))) }
        XCTAssertLessThan(teeth.max()!, 1, "teeth, percent of the points, in the \(room.model.engineKind.map { "\($0)" } ?? "?") engine: \(teeth)")
        XCTAssertNil(room.model.deinterlaceUnavailableReason)
        room.end()
    }

    /// Remove Black Bars ends at the picture, not up to ten rows beside it, and sees the narrow bars of a 1.85:1 film.
    func testBlackBarsEndAtThePicture() throws {
        for (w, h, pw, ph) in [(1920, 1080, 1920, 804), (1920, 1080, 1920, 1038), (1920, 1080, 1440, 1080), (1280, 720, 1280, 536)] {
            let url = try film("bars-\(pw)x\(ph).mkv", pattern("\(pw)x\(ph)", "10", 6) + ["-vf", "pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2:black"] + Self.x264)
            let room = U206Room(.automatic)
            PC210.open(url, room)
            room.model.setCrop(.blackBars)
            room.watch(30) { room.model.barDetection != .working && room.model.barDetection != .idle }
            if let r = room.model.look.geometry.crop.detected {
                let top = Double((h - ph) / 2), left = Double((w - pw) / 2)
                for (side, black) in [("top", top - r.y * Double(h)), ("bottom", (r.y + r.height) * Double(h) - top - Double(ph)), ("left", left - r.x * Double(w)), ("right", (r.x + r.width) * Double(w) - left - Double(pw))] {
                    XCTAssertEqual(black, 0, accuracy: 1.01, "\(pw)x\(ph) in \(w)x\(h), \(side): rows of black left (plus) or of picture cut (minus)")
                }
            } else { XCTFail("\(pw)x\(ph) in \(w)x\(h): \(room.model.barDetection)") }
            room.end()
        }
    }

    /// A film with pixels that are not square and a turn in the file.
    func testATurnedFilmWithPixelShape() throws {
        let url = try film("turned.mp4", pattern("720x576") + ["-vf", "setsar=64/45"] + Self.x264, copy: [], before: ["-display_rotation", "90"])
        for mode in [EngineSelector.Mode.extended, .native] {
            let room = U206Room(mode)
            PC210.open(url, room)
            settled(room)
            let p = try XCTUnwrap(PC210.place(room)).whole
            XCTAssertEqual(p.width / p.height, 9.0 / 16, accuracy: 0.005, "\(mode)")
            room.end()
        }
    }

    /// The system's player goes to the nearest key picture when a video output is added to what it plays, or taken off: the film stays where it is when
    /// Playback Statistics opens, closes, and over a pause with the panel open. (Key pictures 10.4 s apart, as most encoders make them.)
    func testTheFilmStaysWhereItIsWithTheStatisticsPanel() throws {
        let url = try film("long-keys.mp4", pattern("1280x720", "24", 20) + ["-g", "250"] + Self.x264), room = U206Room(.native)
        PC210.open(url, room)
        func clock() -> Double { room.model.engine?.currentTime ?? -1 }
        /// How far the film is from where it would be, a moment after `change`.
        func jump(_ seconds: Double = 0.8, playing: Bool = true, _ change: () -> Void) -> Double {
            let t = room.now, c = clock()
            change(); room.watch(seconds)
            return clock() - c - (playing ? room.now - t : 0)
        }
        room.model.play(); room.watch(3)
        XCTAssertEqual(jump { room.model.showsStatistics = true }, 0, accuracy: 0.35, "the panel opens")
        room.watch(0.7)
        XCTAssertEqual(jump(playing: false) { room.model.pause() }, 0, accuracy: 0.15, "a pause with the panel open")
        XCTAssertEqual(jump(1.3) { room.model.play() }, 0, accuracy: 0.5, "and on again")
        XCTAssertEqual(jump { room.model.showsStatistics = false }, 0, accuracy: 0.35, "the panel closes")
        room.model.showsStatistics = true; room.watch(0.3)
        XCTAssertEqual(jump { room.model.projection.choose(kind: .equirect360) }, 0, accuracy: 0.35, "a 360° view chosen")
        XCTAssertEqual(jump { room.model.projection.choose(kind: .flat) }, 0, accuracy: 0.35, "and left")
        room.model.seek(to: 15); room.watch(0.05); room.model.showsStatistics = false; room.watch(1)
        XCTAssertEqual(clock(), 15.8, accuracy: 0.8, "a jump of the viewer's own, and the panel closed in the middle of it")
        room.end()
    }

    /// Paused in the moment after a slider moved: the picture that stands there has the change.
    func testASliderMovedRightBeforeThePause() throws {
        let url = try PC210.film(.init(name: "pause-after", frames: 60)), room = U206Room(.extended)
        PC210.open(url, room)
        func gray() throws -> Int { try PC210.draw(try XCTUnwrap(PC210.shown(room)))[2][0] }
        room.model.play(); room.watch(1)
        var a = PictureAdjustments(); a.brightness = 0.2
        room.model.setPicture(a); room.model.pause()
        room.watch(4) { ((try? gray()) ?? 0) > 148 }
        XCTAssertEqual(try gray(), 154, accuracy: 3, "139 is the picture without the change")
        room.end()
    }

    /// The outermost lines of a hover preview, a Library picture and a saved frame are the film's color, not half see-through.
    func testSmallPicturesAreWholeToTheEdge() throws {
        for (name, size, filter) in [("edge-854.mkv", "854x478", "null"), ("edge-1920.mkv", "1920x800", "null"), ("edge-dvd.mkv", "720x480", "setsar=32/27")] {
            let url = try film(name, ["-f", "lavfi", "-i", "color=c=0xC81414:size=\(size):rate=10:duration=2", "-vf", filter] + Self.x264), info = try MediaProbe.probe(url)
            for (way, image) in [("preview", try PC210.wait { try await FrameExporter.thumbnail(url: url, info: info, engine: .extended, seconds: 1) }.image),
                                 ("saved frame", try PC210.wait { try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 1) }.image)] {
                let w = image.width, h = image.height
                var px = [UInt8](repeating: 0, count: w * h * 4)
                CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                    .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                func off(_ x: Int, _ y: Int) -> Int { (0..<4).map { abs(Int(px[(y * w + x) * 4 + $0]) - Int(px[(h / 2 * w + w / 2) * 4 + $0])) }.max()! }
                XCTAssertLessThanOrEqual(max(off(0, h / 2), off(w - 1, h / 2), off(w / 2, 0), off(w / 2, h - 1)), 3, "\(name) \(way) \(w)x\(h): left \(off(0, h / 2)), right \(off(w - 1, h / 2)), top \(off(w / 2, 0)), bottom \(off(w / 2, h - 1)) steps off")
            }
        }
    }
}
