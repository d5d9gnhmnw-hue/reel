import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// View ▸ Fit, Fill, Zoom and Aspect Ratio: the geometry, what the layer host does with it (frame and gravity only; the
/// dynamic-range request is never touched), the subtitle layout against the visible picture, per-video memory (Fit for every
/// new video), and the menu.
@MainActor
final class FramingTests: XCTestCase {
    private let container = CGSize(width: 960, height: 568)
    private let scope = CGSize(width: 1912, height: 800)        // 2.39:1
    private let hd = CGSize(width: 1920, height: 1080)

    private func close(_ a: CGRect, _ b: CGRect, accuracy: CGFloat = 0.01, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.minX, b.minX, accuracy: accuracy, message, file: file, line: line)
        XCTAssertEqual(a.minY, b.minY, accuracy: accuracy, message, file: file, line: line)
        XCTAssertEqual(a.width, b.width, accuracy: accuracy, message, file: file, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: accuracy, message, file: file, line: line)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: Geometry

    func testFitMatchesAspectFitAndFillCoversTheWindowAndBothStayCentered() throws {
        let fit = try XCTUnwrap(Framing().pictureRect(natural: scope, in: container))
        let ratio = scope.width / scope.height
        close(fit, CGRect(x: 0, y: (568 - 960 / ratio) / 2, width: 960, height: 960 / ratio), accuracy: 0.001, "2.39:1 in 16:10 is letterboxed")
        let fill = try XCTUnwrap(Framing(mode: .fill).pictureRect(natural: scope, in: container))
        close(fill, CGRect(x: (960 - 568 * ratio) / 2, y: 0, width: 568 * ratio, height: 568), accuracy: 0.001, "crops the sides")
        XCTAssertGreaterThanOrEqual(fill.width, 960); XCTAssertEqual(fill.height, 568, accuracy: 0.001)
        // A picture narrower than the window fills by width and crops top and bottom.
        let tall = try XCTUnwrap(Framing(mode: .fill).pictureRect(natural: CGSize(width: 1000, height: 1000), in: container))
        XCTAssertEqual(tall.width, 960, accuracy: 0.001); XCTAssertEqual(tall.midY, 284, accuracy: 0.001)
        // Same shape as the window: both modes are the identity.
        let exact = CGSize(width: 960, height: 568)
        close(try XCTUnwrap(Framing(mode: .fill).pictureRect(natural: exact, in: container)), CGRect(origin: .zero, size: container), accuracy: 0.001)
    }

    func testZoomStepsGrowAndShrinkAroundTheCenterAndStayInRange() throws {
        var f = Framing()
        var previous = try XCTUnwrap(f.pictureRect(natural: hd, in: container))
        for step in 1...Framing.zoomRange.upperBound {
            f = Framing(zoomSteps: step)
            let r = try XCTUnwrap(f.pictureRect(natural: hd, in: container))
            XCTAssertGreaterThan(r.width, previous.width)
            XCTAssertEqual(r.midX, 480, accuracy: 0.001, "picture stays centered"); XCTAssertEqual(r.midY, 284, accuracy: 0.001)
            XCTAssertEqual(r.width / r.height, 16.0 / 9, accuracy: 0.0001, "zoom keeps the shape")
            previous = r
        }
        XCTAssertEqual(Framing(zoomSteps: 4).zoomPercent, 120)
        XCTAssertEqual(Framing(zoomSteps: -4).zoomPercent, 80)
        XCTAssertEqual(Framing(zoomSteps: 9999).zoomSteps, Framing.zoomRange.upperBound)
        XCTAssertEqual(Framing(zoomSteps: -9999).zoomSteps, Framing.zoomRange.lowerBound)
        let out = try XCTUnwrap(Framing(zoomSteps: -10).pictureRect(natural: hd, in: container))
        XCTAssertEqual(out.width, 0.5 * 960, accuracy: 0.001, "zooming out leaves bars all round")
        // Zoom is relative to the mode's own size.
        let filled = try XCTUnwrap(Framing(mode: .fill, zoomSteps: 2).pictureRect(natural: scope, in: container))
        XCTAssertEqual(filled.height, 568 * 1.1, accuracy: 0.001)
    }

    func testAspectOverrideReplacesTheFilesShape() throws {
        let cases: [(Framing.Aspect, Double)] = [(.r16x9, 16.0 / 9), (.r4x3, 4.0 / 3), (.r239, 2.39), (.r185, 1.85)]
        for (aspect, ratio) in cases {
            let r = try XCTUnwrap(Framing(aspect: aspect).pictureRect(natural: hd, in: container))
            XCTAssertEqual(r.width / r.height, ratio, accuracy: 0.0001, aspect.title)
            XCTAssertLessThanOrEqual(r.width, 960.0001); XCTAssertLessThanOrEqual(r.height, 568.0001)
        }
        XCTAssertNil(Framing.Aspect.original.ratio)
        XCTAssertEqual(Framing.Aspect.allCases.map(\.title), ["Default", "16:9", "4:3", "2.39:1", "1.85:1"])
        // The override works even before the file's size is known.
        XCTAssertNotNil(Framing(aspect: .r4x3).pictureRect(natural: .zero, in: container))
        XCTAssertNil(Framing().pictureRect(natural: .zero, in: container), "no shape known: nothing to compute, the layer simply fits")
        XCTAssertNil(Framing().pictureRect(natural: hd, in: .zero))
    }

    func testVisiblePartAndCroppedShare() throws {
        let fit = Framing()
        XCTAssertEqual(fit.croppedFraction(natural: scope, in: container), 0, accuracy: 1e-9)
        let fill = Framing(mode: .fill)
        let cropped = fill.croppedFraction(natural: scope, in: container)
        XCTAssertEqual(cropped, 1 - 960 / (568 * scope.width / scope.height), accuracy: 0.0001)
        close(fill.visiblePictureRect(natural: scope, in: container), CGRect(origin: .zero, size: container), accuracy: 0.001, "a filled window is all picture")
        // Fit shows the whole picture: the visible part is the letterboxed rectangle.
        let visible = fit.visiblePictureRect(natural: scope, in: container)
        XCTAssertEqual(visible.width, 960, accuracy: 0.001)
        XCTAssertLessThan(visible.height, 568)
        XCTAssertEqual(visible.midY, 284, accuracy: 0.001)
        // Zoomed out nothing is cropped; the visible part is the whole smaller picture.
        XCTAssertEqual(Framing(zoomSteps: -5).croppedFraction(natural: hd, in: container), 0, accuracy: 1e-9)
    }

    func testStatisticsText() {
        XCTAssertEqual(Framing().statisticsText(natural: hd, container: container), "Fit")
        XCTAssertEqual(Framing(mode: .fill).statisticsText(natural: scope, container: CGSize(width: 960, height: 600)), "Fill · 33% cropped")
        XCTAssertEqual(Framing(zoomSteps: 4).statisticsText(natural: hd, container: nil), "Fit · zoom 120%")
        XCTAssertEqual(Framing(aspect: .r239).statisticsText(natural: hd, container: nil), "Fit · 2.39:1 (file: 16:9)")
        XCTAssertEqual(Framing.ratioText(1.3333), "4:3")
        XCTAssertEqual(Framing.ratioText(2.2), "2.20:1")
    }

    // MARK: Storage

    func testStoredFramingSurvivesRoundTripsAndBadData() throws {
        let f = Framing(mode: .fill, zoomSteps: 6, aspect: .r239)
        let data = try JSONEncoder().encode(RememberedTracks(framing: f))
        XCTAssertEqual(try JSONDecoder().decode(RememberedTracks.self, from: data).framing, f)
        // An entry written before framing existed still reads, with no framing.
        let old = #"{"audioDelay":0.5}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(RememberedTracks.self, from: old)
        XCTAssertNil(decoded.framing); XCTAssertEqual(decoded.audioDelay, 0.5)
        // Hand-edited nonsense falls back to the default instead of losing the whole entry.
        let bad = #"{"audioDelay":1,"framing":{"mode":"sideways","zoomSteps":9999999,"aspect":"5:1"}}"#.data(using: .utf8)!
        let recovered = try JSONDecoder().decode(RememberedTracks.self, from: bad)
        XCTAssertEqual(recovered.audioDelay, 1)
        XCTAssertEqual(recovered.framing, Framing(mode: .fit, zoomSteps: Framing.zoomRange.upperBound, aspect: .original))
    }

    // MARK: The layer host

    func testHostLeavesTheDefaultLookAloneAndOnlyMovesTheFrameOtherwise() throws {
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 568)
        let plain = LayerHostView.placement(framing: Framing(), naturalSize: scope, in: bounds)
        XCTAssertEqual(plain.frame, bounds); XCTAssertEqual(plain.gravity, .resizeAspect)
        let noSize = LayerHostView.placement(framing: Framing(mode: .fill), naturalSize: .zero, in: bounds)
        XCTAssertEqual(noSize.frame, bounds); XCTAssertEqual(noSize.gravity, .resizeAspect, "shape unknown: fit")
        let fill = LayerHostView.placement(framing: Framing(mode: .fill), naturalSize: scope, in: bounds)
        XCTAssertEqual(fill.gravity, .resize)
        XCTAssertGreaterThan(fill.frame.width, 960)

        let view = LayerHostView(frame: NSRect(x: 0, y: 0, width: 960, height: 568))
        let layer = DisplayLayerPool.shared.acquire()
        let rangeBefore = layer.preferredDynamicRange
        XCTAssertTrue(EDR.requestsFullRange(layer))
        view.hostedLayer = layer
        view.setFraming(Framing(mode: .fill), naturalSize: scope)
        view.layoutSubtreeIfNeeded(); view.layout()
        XCTAssertEqual(layer.videoGravity, .resize)
        XCTAssertGreaterThan(layer.frame.width, 960)
        XCTAssertEqual(layer.frame.midX, 480, accuracy: 0.01)
        XCTAssertEqual(view.layer?.masksToBounds, true, "the overflow is cut at the view, so it cannot spill onto the title bar")
        XCTAssertEqual(layer.preferredDynamicRange, rangeBefore, "framing never touches the dynamic-range request: HDR stays HDR")
        XCTAssertTrue(EDR.requestsFullRange(layer))

        view.setFraming(Framing(), naturalSize: scope)
        view.layout()
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
        XCTAssertEqual(layer.frame, view.bounds)
        XCTAssertEqual(view.layer?.masksToBounds, false)
        // Resizing the window re-derives the frame (window resizing and full screen).
        view.setFraming(Framing(zoomSteps: 4), naturalSize: scope)
        view.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        view.layout()
        XCTAssertEqual(layer.frame.width, 1440 * 1.2, accuracy: 0.01)
        XCTAssertEqual(layer.frame.midY, 450, accuracy: 0.01)
        XCTAssertTrue(EDR.requestsFullRange(layer))
        layer.removeFromSuperlayer()
    }

    func testNativePlayerLayerGetsTheSameTreatment() {
        let view = LayerHostView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        let layer = AVPlayerLayer()
        EDR.requestFullRange(on: layer)
        view.hostedLayer = layer
        view.setFraming(Framing(aspect: .r4x3), naturalSize: hd)
        view.layout()
        XCTAssertEqual(layer.videoGravity, .resize)
        XCTAssertEqual(layer.frame.width / layer.frame.height, 4.0 / 3, accuracy: 0.001)
        XCTAssertTrue(EDR.requestsFullRange(layer))
        view.setFraming(Framing(), naturalSize: hd)
        view.layout()
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
    }

    // MARK: Subtitles

    func testSubtitlesAreLaidOutAgainstTheVisiblePicture() {
        // 2.39:1 filled into 960×568: the picture is 1357 wide, the visible part is the window.
        let framing = Framing(mode: .fill)
        let visible = framing.visiblePictureRect(natural: scope, in: container)
        let picture = framing.pictureRect(natural: scope, in: container)!
        let overlay = SubtitleOverlay(cues: [], videoRect: visible, pictureRect: picture, scale: 1)
        XCTAssertEqual(overlay.viewHeight, 568, accuracy: 0.001)
        XCTAssertLessThan(overlay.bottomPadding + overlay.fontSize, 568, "the text fits inside the window")
        XCTAssertGreaterThanOrEqual(overlay.bottomPadding, 0)
        // Laid out against the whole (cropped) picture it would be wider than the window: the visible part is what counts.
        XCTAssertLessThanOrEqual(visible.width, container.width + 0.001)
        // Zoomed far in: still inside.
        let zoomed = Framing(zoomSteps: 30)
        let visibleZoom = zoomed.visiblePictureRect(natural: hd, in: container)
        let o2 = SubtitleOverlay(cues: [], videoRect: visibleZoom, pictureRect: zoomed.pictureRect(natural: hd, in: container), scale: 1)
        XCTAssertEqual(o2.viewHeight, 568, accuracy: 0.001)
        XCTAssertLessThan(o2.bottomPadding + o2.fontSize, 568)
    }

    // MARK: The model: Fit for every new video, remembered per video

    private func makePrefs(remember: Bool = true) -> Preferences {
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: "reel.framing.\(UUID().uuidString)")
        let prefs = Preferences(defaults: defaults)
        prefs.rememberTracks = remember
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        return prefs
    }

    private func video(_ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
    }

    func testEveryNewVideoStartsAtFitAndTheChoiceIsRememberedPerVideo() throws {
        let prefs = makePrefs()
        prefs.carrySeriesChoices = false   // the per-video rule; carrying to the next episode of a folder is tested in SeriesMemoryTests
        let a = try video("framing-a.mkv"), b = try video("framing-b.mkv")
        let model = PlayerModel(preferences: prefs)
        XCTAssertEqual(model.framing, Framing())
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertTrue(model.canChangeFraming)
        XCTAssertEqual(model.framing, Framing(), "a video nobody framed is Fit")

        model.setFramingMode(.fill)
        model.zoomFramingIn(); model.zoomFramingIn()
        model.setAspectOverride(.r185)
        XCTAssertEqual(model.framing, Framing(mode: .fill, zoomSteps: 2, aspect: .r185))
        XCTAssertEqual(model.hud?.text, "Aspect ratio 1.85:1")
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.framing, model.framing)

        // Another video starts at Fit and has nothing stored.
        model.open(b, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.framing, Framing())
        XCTAssertNil(prefs.rememberedTracks(for: b))
        // Back to the first: its own choice returns.
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.framing, Framing(mode: .fill, zoomSteps: 2, aspect: .r185))
        // A different window (a new model) with the same preferences sees it too.
        let other = PlayerModel(preferences: prefs)
        other.open(a, autoplay: false)
        spin(10) { other.status == .ready }
        XCTAssertEqual(other.framing.mode, .fill)

        // Reset: Fit, and the stored entry no longer carries framing.
        model.resetFraming()
        XCTAssertEqual(model.framing, Framing())
        XCTAssertNil(prefs.rememberedTracks(for: a)?.framing)
        model.shutdown(); other.shutdown()
    }

    func testStepsAreLimitedMenuStatesFollowAndNothingIsRememberedWhenMemoryIsOff() throws {
        let prefs = makePrefs(remember: false)
        let a = try video("framing-c.mkv")
        let model = PlayerModel(preferences: prefs)
        // No video: everything is off and does nothing.
        model.setFramingMode(.fill); model.zoomFramingIn()
        XCTAssertEqual(model.framing, Framing())
        XCTAssertFalse(model.canChangeFraming)
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        for _ in 0..<100 { model.zoomFramingIn() }
        XCTAssertEqual(model.framing.zoomSteps, Framing.zoomRange.upperBound)
        for _ in 0..<100 { model.zoomFramingOut() }
        XCTAssertEqual(model.framing.zoomSteps, Framing.zoomRange.lowerBound)
        model.resetZoom()
        XCTAssertEqual(model.framing.zoomSteps, 0)
        // Fit ↔ Fill starts from the mode's own size.
        model.zoomFramingIn()
        model.setFramingMode(.fill)
        XCTAssertEqual(model.framing, Framing(mode: .fill))
        XCTAssertNil(prefs.rememberedTracks(for: a), "memory is off")
        XCTAssertEqual(model.framingStatisticsText.hasPrefix("Fill"), true)
        // The aspect override reshapes what the window follows.
        model.setAspectOverride(.r4x3)
        XCTAssertEqual(model.displayNaturalSize.width / model.displayNaturalSize.height, 4.0 / 3, accuracy: 0.01)
        model.setAspectOverride(.original)
        XCTAssertEqual(model.displayNaturalSize, model.naturalSize)
        model.shutdown()
    }

    func testAudioOnlyFilesHaveNoFraming() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("framing-audio.mp3", ["-vn", "-c:a", "libmp3lame"], seconds: 1)
        let model = PlayerModel(preferences: makePrefs())
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertFalse(model.canChangeFraming)
        model.setFramingMode(.fill)
        XCTAssertEqual(model.framing, Framing())
        model.shutdown()
    }

    // MARK: Menu

    func testMenuHasTheFramingItemsWithoutShortcutCollisions() throws {
        let products = Bundle(for: FramingTests.self).bundleURL.deletingLastPathComponent()
        let binary = products.appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--menus"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
        func line(_ path: String) -> [String]? { lines.first { $0[0] == path } }
        for title in ["Fit to Window", "Fill Window", "Zoom In", "Zoom Out", "Reset Zoom", "Reset Framing"] {
            XCTAssertNotNil(line("View ▸ \(title)"), title)
        }
        for aspect in Framing.Aspect.allCases { XCTAssertNotNil(line("View ▸ Aspect Ratio ▸ \(aspect.title)"), aspect.title) }
        XCTAssertEqual(line("View ▸ Zoom In")?[1], "⌘+")
        XCTAssertEqual(line("View ▸ Zoom Out")?[1], "⌘-")
        XCTAssertEqual(line("View ▸ Fit to Window")?[1], "⌥⌘1")
        XCTAssertEqual(line("View ▸ Fill Window")?[1], "⌥⌘2")
        XCTAssertEqual(line("View ▸ Reset Framing")?[1], "⌥⌘0")
        // With no window open they are all off.
        for l in lines where l[0].hasPrefix("View ▸ ") && (l[0].contains("Zoom") || l[0].contains("Aspect") || l[0].contains("Fill Window") || l[0].contains("Framing")) {
            XCTAssertEqual(l.count > 2 ? l[2] : "no", "no", l[0])
        }
        var seen: [String: String] = [:]
        for l in lines where l.count > 1 && l[1] != "-" {
            if let other = seen[l[1]] { XCTFail("\(l[1]) is on both \(other) and \(l[0])") }
            seen[l[1]] = l[0]
        }
    }
}
