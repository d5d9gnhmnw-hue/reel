import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

/// Hunt SB209: subtitles as they are drawn and chosen. (Its support: HuntSB209Support.swift.)
@MainActor
final class HuntSB209Tests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { scratch = try X5.scratch("sb209t") }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ mode: EngineSelector.Mode = .automatic, size: CGSize = CGSize(width: 640, height: 360), _ change: (Preferences) -> Void = { _ in }) -> SB209.Room {
        let r = SB209.Room(mode, size: size, change); rooms.append(r); return r
    }
    private func leave(_ r: SB209.Room) { r.end(); rooms.removeAll { $0 === r } }

    // MARK: Pictures (PGS, VobSub, DVB)

    /// Where the overlay draws a picture of `box` on a page of `canvas` over a film that lies at `film` of a view.
    private func drawn(_ box: CGRect, canvas: CGSize = CGSize(width: 1920, height: 1080), film: CGRect, whole: CGRect? = nil, view: CGSize = CGSize(width: 960, height: 540), bar: CGFloat = 0) throws -> CGRect {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let cue = SubtitleCue(start: 0, end: 9, text: nil, bitmaps: [SubtitleCue.Bitmap(image: try XCTUnwrap(context.makeImage()), rect: box)], canvasSize: canvas)
        let host = NSHostingView(rootView: SubtitleOverlay(cues: [cue], videoRect: film, pictureRect: whole, scale: 1, bottomInset: bar).frame(width: view.width, height: view.height).background(Color.black))
        host.frame = CGRect(origin: .zero, size: view)
        host.layoutSubtreeIfNeeded()
        return try XCTUnwrap(XCTUnwrap(SB209.Drawn(host)).area { r, _, _, _ in r > 200 })
    }

    /// Blu-ray subtitles over a film whose black bars were cut off: a square stays a square, as large as it is on the disc.
    func testPicturesOverACutFilmKeepTheirShape() throws {
        // A square of 200 by 200 low on the page, in a window of 960 by 540: half the size of the disc's picture.
        let square = CGRect(x: 860, y: 850, width: 200, height: 200)
        for (what, film) in [("16:9", CGRect(x: 0, y: 0, width: 960, height: 540)), ("1920x800", CGRect(x: 0, y: 70, width: 960, height: 400)), ("1920x1040", CGRect(x: 0, y: 10, width: 960, height: 520)),
                             ("1440x1080", CGRect(x: 120, y: 0, width: 720, height: 540))] {
            let r = try drawn(square, film: film)
            SB209.say("SHAPE \(what): \(SB209.text(r))")
            XCTAssertEqual(r.width, 100, accuracy: 2, "\(what): \(SB209.text(r))")
            XCTAssertEqual(r.height, 100, accuracy: 2, "\(what): \(SB209.text(r))")
            XCTAssertEqual(r.midX, 480, accuracy: 2, what)
            XCTAssertLessThanOrEqual(r.maxY, 540, what)
        }
        // Fill: the film is larger than the window, and what lies below its edge comes inside.
        let filled = try drawn(square, film: CGRect(x: 0, y: 0, width: 960, height: 540), whole: CGRect(x: -168, y: 0, width: 1296, height: 540))
        XCTAssertEqual(filled.width, filled.height, accuracy: 2, "Fill: \(SB209.text(filled))"); XCTAssertLessThanOrEqual(filled.maxY, 540)
        // A DVD's page has no square pixels: 720 by 480 fills the picture it belongs to, whatever its shape.
        let dvd = try drawn(CGRect(x: 0, y: 400, width: 720, height: 40), canvas: CGSize(width: 720, height: 480), film: CGRect(x: 120, y: 0, width: 720, height: 540))
        XCTAssertEqual(dvd.width, 720, accuracy: 2); XCTAssertEqual(dvd.height, 45, accuracy: 2)
    }

    /// The same pictures written into a converted film.
    func testPicturesBurnedIntoACutFilmKeepTheirShape() throws {
        let sup = scratch.appendingPathComponent("burn.sup")
        try SB209.sup([(0.5, 5)], box: CGRect(x: 860, y: 850, width: 200, height: 200)).write(to: sup)
        let burner = try SubtitleBurner.load(url: sup, streamIndex: 0, style: ConvertSubtitleStyle(), interrupt: IOInterruptToken(), joined: false)
        for size in [CGSize(width: 1920, height: 1080), CGSize(width: 1920, height: 800), CGSize(width: 1280, height: 534)] {
            let image = try XCTUnwrap(burner.overlay(at: 2, size: size))
            let picture = try XCTUnwrap(CIContext().createCGImage(image, from: CGRect(origin: .zero, size: size)))
            let r = try XCTUnwrap(SB209.Drawn(rep: NSBitmapImageRep(cgImage: picture), points: size).area { _, _, _, a in a > 128 })
            SB209.say("BURN \(Int(size.width))x\(Int(size.height)): \(SB209.text(r))")
            XCTAssertEqual(r.width, 200 * size.width / 1920, accuracy: 3); XCTAssertEqual(r.height, r.width, accuracy: 3, "\(size)")
            XCTAssertLessThanOrEqual(r.maxY, size.height)
        }
    }

    /// The control bar lifts the pictures as it lifts text.
    func testPicturesStandAboveTheControlBar() throws {
        for (what, box, canvas) in [("Blu-ray", CGRect(x: 560, y: 930, width: 800, height: 90), CGSize(width: 1920, height: 1080)), ("DVD", CGRect(x: 200, y: 420, width: 320, height: 40), CGSize(width: 720, height: 480))] {
            let film = CGRect(x: 0, y: 0, width: 960, height: 540)
            let free = try drawn(box, canvas: canvas, film: film), under = try drawn(box, canvas: canvas, film: film, bar: ControlBarLayout.reservedHeight)
            SB209.say("BAR \(what): hidden \(SB209.text(free)); shown \(SB209.text(under)); the bar's upper edge is at \(540 - ControlBarLayout.barHeightAboveBottom)")
            XCTAssertLessThanOrEqual(under.maxY, 540 - ControlBarLayout.barHeightAboveBottom, "\(what) lies under the control bar")
            XCTAssertEqual(under.size.width, free.size.width, accuracy: 1); XCTAssertEqual(under.size.height, free.size.height, accuracy: 1)
            // What stands in the upper half stays where it is.
            let top = CGRect(x: box.minX, y: 60, width: box.width, height: box.height)
            XCTAssertEqual(try drawn(top, canvas: canvas, film: film).minY, try drawn(top, canvas: canvas, film: film, bar: ControlBarLayout.reservedHeight).minY, accuracy: 1)
        }
    }

    // MARK: Tracks inside an MP4

    /// An MP4 with English sound and an ordinary English text track: with "English" as the wish it is shown, as it is in the same film as an MKV.
    func testTheWishedLanguageIsShownInAnMP4() throws {
        for ending in ["mkv", "mp4"] {
            let film = try SB209.film(scratch, "Wish.\(ending)", seconds: 6, subtitles: [.init("inside")])
            let r = room { $0.preferredSubtitleLanguage = "en" }
            XCTAssertTrue(r.open(film, autoplay: true)); r.wait(3) { SB209.systemLines(r.model).isEmpty == false || !r.model.activeCues.isEmpty }
            let title = r.model.embeddedSubtitleTracks.first { $0.id == r.model.selectedEmbeddedSubtitleID }?.title ?? "none"
            SB209.say("WISH \(ending): chosen \(title) of \(r.model.embeddedSubtitleTracks.map(\.title)), why \(r.model.subtitleWhyLine ?? "-"), lines by the system \(SB209.systemLines(r.model).count), by Reel \(r.model.activeCues.count)")
            XCTAssertTrue(!SB209.systemLines(r.model).isEmpty || !r.model.activeCues.isEmpty, "\(ending): nothing is shown (chosen: \(title))")
            leave(r)
        }
    }

    /// With nothing set, an ordinary English track over English sound is not shown unasked (true before and after the cure: until now the empty twin hid it).
    func testNothingIsShownUnaskedOverSoundInTheViewersLanguage() throws {
        let film = try SB209.film(scratch, "Unasked.mp4", seconds: 6, subtitles: [.init("inside")])
        let r = room { $0.preferredAudioLanguage = "en" }
        XCTAssertTrue(r.open(film, autoplay: true)); r.wait(2.5)
        XCTAssertTrue(SB209.systemLines(r.model).isEmpty && r.model.activeCues.isEmpty, "shown: \(r.model.selectedSubtitleTrackID ?? "none")")
    }

    /// A file beside the MP4 is shown although the film has a track inside that nobody asked for.
    func testTheFileBesideAnMP4WithATrackInsideIsShown() throws {
        let film = try SB209.film(scratch, "Beside.mp4", seconds: 6, subtitles: [.init("inside")])
        try Data(SB209.lines("beside", 6).utf8).write(to: scratch.appendingPathComponent("Beside.srt"))
        let r = room()
        XCTAssertTrue(r.open(film, autoplay: true)); r.wait(3) { !r.model.activeCues.isEmpty }
        XCTAssertEqual(r.model.activeCues.first?.text?.prefix(6), "beside", "chosen: \(r.model.selectedSubtitleTrackID ?? "none")")
    }

    /// Tracks that do have forced lines (as Subler and HandBrake mark them, in the track's own flags) are still offered and chosen.
    func testTrulyForcedTracksOfAnMP4AreStillChosen() throws {
        for (flags, titles) in [(UInt32(0x4000_0000), ["English", "English Forced"]), (0xC000_0000, ["English Forced"])] {
            let film = try SB209.film(scratch, "Flags\(flags).mp4", seconds: 4, subtitles: [.init("inside")])
            try SB209.setTextFlags(film, flags)
            let r = room()
            XCTAssertTrue(r.open(film)); r.wait(0.5)
            XCTAssertEqual(r.model.embeddedSubtitleTracks.map(\.title), titles)
            XCTAssertEqual(r.model.embeddedSubtitleTracks.first { $0.id == r.model.selectedEmbeddedSubtitleID }?.title, "English Forced")
            leave(r)
        }
    }

    /// The lines inside an MP4 stand above the control bar (which stays while the film is paused), at every size of the window.
    func testTheLinesInsideAnMP4StandAboveTheControlBar() throws {
        let film = try SB209.film(scratch, "Bar.mp4", seconds: 6, size: "1280x720", subtitles: [.init("inside")])
        let r = room()
        XCTAssertTrue(r.open(film))
        r.model.selectSubtitleTrack(r.model.embeddedSubtitleTracks.first?.id)
        r.model.seek(to: 2.3)
        for size in [CGSize(width: 640, height: 360), CGSize(width: 960, height: 540), CGSize(width: 1280, height: 720), CGSize(width: 1900, height: 1000)] {
            r.resize(size)
            r.wait(3) { !SB209.systemLines(r.model).isEmpty || !r.model.activeCues.isEmpty }
            r.wait(0.5)
            let height = r.window.contentView!.bounds.height
            let lines = SB209.systemLines(r.model)
            SB209.say("UNDER \(Int(r.window.contentView!.bounds.width))x\(Int(height)): the system's lines \(lines.map { String(format: "%.0f pt high, %.0f to %.0f above the bottom", $0.height, $0.minY, $0.maxY) }), Reel's own \(r.model.activeCues.compactMap(\.text)); the bar covers 18 to \(Int(ControlBarLayout.barHeightAboveBottom))")
            XCTAssertTrue(lines.allSatisfy { $0.minY >= ControlBarLayout.barHeightAboveBottom }, "\(size): under the bar")
            XCTAssertTrue(!lines.isEmpty || !r.model.activeCues.isEmpty, "\(size): nothing is shown")
        }
    }

    /// Subtitles are off (or a file beside the film is shown): the first line inside the film does not stay on the picture for good.
    func testNoLineOfAnMP4StaysThatNobodyChose() throws {
        for beside in [false, true] {
            let folder = scratch.appendingPathComponent(beside ? "beside" : "off")
            let film = try SB209.film(folder, "First.mp4", seconds: 8, subtitles: [.init("inside")], audio: [("deu", "")])
            if beside { try Data(SB209.lines("beside", 8).utf8).write(to: folder.appendingPathComponent("First.srt")) }
            for round in 1...3 {
                let r = room { if !beside { $0.preferredSubtitleLanguage = "off" } }
                XCTAssertTrue(r.open(film, autoplay: true))
                r.wait(2.5) { (r.model.engine?.currentTime ?? 0) > 1.6 }
                XCTAssertEqual(SB209.systemLines(r.model).count, 0, "\(beside ? "a file beside" : "off"), \(round): a line stands; chosen \(r.model.selectedSubtitleTrackID?.prefix(4) ?? "none")")
                leave(r)
            }
        }
    }

    /// Two sound tracks of one language are told apart in the menu, as they are in the extended engine.
    func testTheSoundTracksOfAnMP4AreToldApart() throws {
        for ending in ["mkv", "mp4"] {
            let film = try SB209.film(scratch, "Sound.\(ending)", seconds: 4, audio: [("eng", "Surround"), ("eng", "Director's Commentary")])
            let r = room()
            XCTAssertTrue(r.open(film)); r.wait(0.3)
            let titles = r.model.audioTracks.map(\.title)
            SB209.say("SOUND \(ending): \(titles)")
            XCTAssertEqual(Set(titles).count, 2, "\(ending): \(titles)")
            leave(r)
        }
    }

    // MARK: The next episode

    /// Which of two full tracks of one language was watched is known in the next episode.
    func testTheTrackOfTheSameNameIsTakenInTheNextEpisode() throws {
        let kinds: [SB209.Inside] = [.init("songs", "eng", "Signs & Songs"), .init("dialogue", "eng", "Dialogue"), .init("latin", "spa", "Latin American"), .init("europe", "spa", "European")]
        let films = try (1...2).map { try SB209.film(scratch, "show/Show S01E0\($0).mkv", seconds: 5, subtitles: kinds) }
        for pick in kinds.indices {
            let r = room { $0.rememberTracks = true }
            XCTAssertTrue(r.open(films[0], autoplay: true)); r.wait(0.3)
            r.model.selectSubtitleTrack(r.model.embeddedSubtitleTracks[pick].id); r.wait(0.2)
            XCTAssertTrue(r.open(films[1], autoplay: true)); r.wait(3) { !r.model.activeCues.isEmpty }
            XCTAssertEqual(r.model.activeCues.first?.text?.split(separator: " ").first.map(String.init), kinds[pick].word, "picked \(kinds[pick].title)")
            leave(r)
        }
    }

    /// The same with files beside the films.
    func testTheFileOfTheSameKindIsTakenInTheNextEpisode() throws {
        let endings = ["en", "es-419", "es-ES", "pt-BR", "pt-PT", "zh-Hans", "zh-Hant"]
        let films = try (1...2).map { try SB209.film(scratch, "files/Other S01E0\($0).mkv", seconds: 5) }
        for film in films { for e in endings { try Data(SB209.lines(e, 5).utf8).write(to: film.deletingPathExtension().appendingPathExtension("\(e).srt")) } }
        for e in ["es-ES", "pt-BR", "pt-PT", "zh-Hant"] {
            let r = room { $0.rememberTracks = true }
            XCTAssertTrue(r.open(films[0], autoplay: true)); r.wait(3) { r.model.externalSubtitles.count == endings.count }
            r.model.selectSubtitleTrack("ext:" + (try XCTUnwrap(r.model.externalSubtitles.first { $0.url.lastPathComponent.contains(".\(e).srt") }?.id))); r.wait(0.2)
            XCTAssertTrue(r.open(films[1], autoplay: true)); r.wait(3) { !r.model.activeCues.isEmpty }
            XCTAssertEqual(r.model.activeCues.first?.text?.split(separator: " ").first.map(String.init), e, "picked \(e)")
            leave(r)
        }
    }
}
