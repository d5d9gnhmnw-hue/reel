import AVFoundation
import CFFmpeg
import CoreVideo
import SwiftUI
import XCTest
@testable import Reel

/// The Video menu on a real window: memory per video, the engine the picture stage needs, bypass, geometry, the statistics row, deinterlacing.
@MainActor
final class VideoLookModelTests: XCTestCase {
    private func makePrefs(remember: Bool = true) -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.rememberTracks = remember
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        prefs.carrySeriesChoices = false
        return prefs
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func video(_ name: String, mp4: Bool = false) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"] + (mp4 ? ["-movflags", "+faststart"] : []), seconds: 3)
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func open(_ model: PlayerModel, _ url: URL) {
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
    }

    // MARK: Memory

    func testTheLookIsRememberedPerVideoAndResetClearsIt() throws {
        let prefs = makePrefs()
        let a = try video("look-a.mkv"), b = try video("look-b.mkv")
        let model = PlayerModel(preferences: prefs)
        open(model, a)
        XCTAssertTrue(model.look.isDefault)
        var picture = PictureAdjustments(); picture.contrast = 1.3; picture.saturation = 0.5
        model.setPicture(picture)
        model.rotate(right: true)
        model.setCrop(.r239)
        model.flip(horizontal: true)
        model.rememberVideo()
        let stored = try XCTUnwrap(prefs.rememberedTracks(for: a)?.video)
        XCTAssertEqual(stored.picture.contrast, 1.3); XCTAssertEqual(stored.geometry.turns, 1); XCTAssertTrue(stored.geometry.flipHorizontal); XCTAssertEqual(stored.geometry.crop.preset, .r239)
        open(model, b)
        XCTAssertTrue(model.look.isDefault, "another video starts neutral")
        XCTAssertNil(prefs.rememberedTracks(for: b))
        open(model, a)
        XCTAssertEqual(model.look, stored, "the first video's own look returns")
        XCTAssertEqual((model.engine as? HybridEngine)?.pictureStage.current?.contrast, 1.3, "and reaches the engine")
        model.resetPicture(); model.resetGeometry()
        model.rememberVideo()
        XCTAssertNil(prefs.rememberedTracks(for: a)?.video, "reset stores nothing")
        XCTAssertTrue(prefs.rememberedTracks(for: a)?.resetFields?.contains("video") == true)
        model.shutdown()
    }

    func testNothingIsStoredWhenMemoryIsOffOrNothingChanged() throws {
        let off = makePrefs(remember: false)
        let a = try video("look-c.mkv")
        let model = PlayerModel(preferences: off)
        open(model, a)
        model.rotate(right: false)
        model.rememberVideo()
        XCTAssertNil(off.rememberedTracks(for: a))
        model.shutdown()
        let on = makePrefs()
        let other = PlayerModel(preferences: on)
        open(other, a)
        other.rememberVideo()
        XCTAssertNil(on.rememberedTracks(for: a), "a video nobody touched stores nothing")
        other.shutdown()
    }

    func testTheSeriesMemoryDoesNotCarryTheLookToTheNextEpisode() throws {
        let prefs = makePrefs()
        prefs.carrySeriesChoices = true
        let a = try video("Show S01E01.mkv"), b = try video("Show S01E02.mkv")
        let model = PlayerModel(preferences: prefs)
        open(model, a)
        model.setCrop(.r239); model.rotate(right: true)
        var picture = PictureAdjustments(); picture.brightness = 0.2
        model.setPicture(picture)
        model.openedAsNext = true
        open(model, b)
        XCTAssertTrue(model.look.isDefault, "a crop or a color correction is right for one file, not for the next episode")
        model.shutdown()
    }

    func testTheSlidersForEveryVideoApplyToAFileWithoutItsOwn() throws {
        let prefs = makePrefs()
        let a = try video("look-d.mkv"), b = try video("look-e.mkv")
        let model = PlayerModel(preferences: prefs)
        open(model, a)
        prefs.pictureForEveryVideo = true
        var picture = PictureAdjustments(); picture.gamma = 1.4
        model.setPicture(picture)
        XCTAssertEqual(prefs.everyVideoPicture.gamma, 1.4, "a change in the panel becomes the setting for all")
        model.rotate(right: true)
        model.rememberVideo()
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.video?.picture, PictureAdjustments(), "the file keeps only what is its own")
        open(model, b)
        XCTAssertEqual(model.look.picture.gamma, 1.4)
        XCTAssertEqual(model.look.geometry.turns, 0, "rotation is never shared")
        open(model, a)
        XCTAssertEqual(model.look.picture.gamma, 1.4); XCTAssertEqual(model.look.geometry.turns, 1)
        prefs.pictureForEveryVideo = false
        XCTAssertEqual(prefs.forgetAllVideoLooks(), 1)
        XCTAssertNil(prefs.rememberedTracks(for: a)?.video)
        XCTAssertTrue(prefs.everyVideoPicture.isNeutral)
        model.shutdown()
    }

    // MARK: Engines

    func testAdjustingANativeFileMovesItToTheExtendedEngineAndNeutralLeavesTheNativePathAlone() throws {
        let url = try video("look-native.mp4", mp4: true)
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        XCTAssertEqual(model.engineKind, .native, "an MP4 with H.264 and AAC plays through AVFoundation")
        XCTAssertNil(model.pictureUnavailableReason)
        XCTAssertEqual(model.videoProcessingStatisticsText, "Untouched · the native player draws the picture itself")
        // Geometry never changes the engine.
        model.rotate(right: true)
        XCTAssertEqual(model.engineKind, .native)
        var picture = PictureAdjustments(); picture.contrast = 1.2
        model.setPicture(picture)
        spin(15) { model.engineKind == .extended && model.status == .ready }
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertEqual((model.engine as? HybridEngine)?.pictureStage.current?.contrast, 1.2)
        XCTAssertEqual(model.look.geometry.turns, 1, "the look survives the switch")
        model.shutdown()
    }

    func testTheNativeOnlyModeSaysWhyThePictureCannotBeAdjusted() throws {
        let prefs = makePrefs()
        prefs.engineMode = .native
        let url = try video("look-native-only.mp4", mp4: true)
        let model = PlayerModel(preferences: prefs)
        open(model, url)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertEqual(model.pictureUnavailableReason, "The engine is set to Always native in Settings, which cannot adjust the picture")
        var picture = PictureAdjustments(); picture.contrast = 1.2
        model.setPicture(picture)
        XCTAssertEqual(model.engineKind, .native, "the setting is respected")
        XCTAssertNil(model.engine?.pictureProcessingSummary)
        XCTAssertEqual(model.deinterlaceUnavailableReason, "Only the extended player deinterlaces; this file plays through the native player")
        model.shutdown()
    }

    func testNoVideoAndAudioOnlyHaveShortReasons() throws {
        let model = PlayerModel(preferences: makePrefs())
        XCTAssertEqual(model.pictureUnavailableReason, MenuReasons.noVideo)
        XCTAssertEqual(model.geometryUnavailableReason, MenuReasons.noVideo)
        model.rotate(right: true); model.setCrop(.r239)
        XCTAssertTrue(model.look.isDefault, "nothing changes with no video")
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let audio = try Fixtures.make("look-audio.mp3", ["-vn", "-c:a", "libmp3lame"], seconds: 1)
        open(model, audio)
        XCTAssertEqual(model.pictureUnavailableReason, "This video has no picture to adjust")
        model.setPicture(.with { $0.contrast = 1.5 })
        XCTAssertTrue(model.look.isDefault)
        model.shutdown()
    }

    func testDolbyVisionThroughTheSystemDecoderChangesOverToItsBaseLayerForASlider() throws {
        let url = fixture("dv-p81-rpu.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "dv fixture missing")
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        spin(5) { engine.hdrStatus.dynamic.path == .systemDolbyVision }
        XCTAssertEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision, "neutral: the system decodes Dolby Vision")
        XCTAssertNil(model.pictureUnavailableReason)
        XCTAssertTrue(model.videoProcessingStatisticsText.hasPrefix("Untouched"), model.videoProcessingStatisticsText)
        model.setPicture(.with { $0.contrast = 1.2 })
        XCTAssertNil(model.pictureUnavailableReason)
        XCTAssertNotEqual(engine.hdrStatus.dynamic.path, .systemDolbyVision)
        XCTAssertEqual(engine.pictureStage.current?.contrast, 1.2)
        XCTAssertTrue(model.videoProcessingStatisticsText.hasPrefix("Dolby Vision is off while adjusted"), model.videoProcessingStatisticsText)
        model.shutdown()
    }

    // MARK: The stage on a real stream

    func testTheStageProcessesFramesOnlyWhileAdjustedAndABypassKeepsTheValues() throws {
        let url = try video("look-stage.mkv")
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertEqual(engine.pictureStage.report.processedFrames, 0)
        XCTAssertTrue(model.videoProcessingStatisticsText.hasPrefix("Untouched"), model.videoProcessingStatisticsText)
        model.setPicture(.with { $0.contrast = 1.3; $0.sharpen = 0.5 })
        model.play()
        spin(10) { engine.pictureStage.report.processedFrames > 5 }
        XCTAssertGreaterThan(engine.pictureStage.report.processedFrames, 5)
        XCTAssertEqual(engine.pictureStage.report.skippedFrames, 0)
        XCTAssertTrue(model.videoProcessingStatisticsText.hasPrefix("GPU · contrast, sharpen"), model.videoProcessingStatisticsText)
        model.setPictureOn(false)
        XCTAssertNil(engine.pictureStage.current, "the bypass shows the file as it is")
        XCTAssertEqual(model.look.picture.contrast, 1.3, "and keeps the values")
        let before = engine.pictureStage.report.processedFrames
        spin(0.5)
        XCTAssertEqual(engine.pictureStage.report.processedFrames, before, "no frame goes through the stage while it is bypassed")
        XCTAssertTrue(model.videoProcessingStatisticsText.hasPrefix("Adjustments off"), model.videoProcessingStatisticsText)
        model.setPictureOn(true)
        XCTAssertEqual(engine.pictureStage.current?.contrast, 1.3)
        // Moving a slider while bypassed turns the adjustments on again.
        model.setPictureOn(false)
        model.setPicture(.with { $0.contrast = 1.4 })
        XCTAssertTrue(model.look.pictureOn)
        model.shutdown()
    }

    func testAPausedPictureIsDrawnAgainWhenASliderMoves() throws {
        let url = try video("look-paused.mkv")
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        model.setPicture(.with { $0.brightness = 0.2 })
        spin(10) { engine.pictureStage.report.processedFrames > 0 }
        let first = engine.pictureStage.report.processedFrames
        XCTAssertGreaterThan(first, 0, "even a paused first frame goes through the stage")
        spin(0.4)
        let settled = engine.pictureStage.report.processedFrames
        model.setPicture(.with { $0.brightness = 0.4 })
        spin(10) { engine.pictureStage.report.processedFrames > settled }
        XCTAssertGreaterThan(engine.pictureStage.report.processedFrames, settled, "the playhead's frame was decoded and processed again")
        XCTAssertFalse(model.isPlaying)
        model.shutdown()
    }

    // MARK: Geometry on the window

    func testRotationReshapesTheWindowAndFlipsDoNot() throws {
        let url = try video("look-geometry.mkv")
        let model = PlayerModel(preferences: makePrefs())
        open(model, url)
        let natural = model.naturalSize
        XCTAssertEqual(model.framedNaturalSize, natural)
        model.rotate(right: true)
        XCTAssertEqual(model.framedNaturalSize, CGSize(width: natural.height, height: natural.width))
        XCTAssertEqual(model.displayNaturalSize, model.framedNaturalSize)
        XCTAssertEqual(model.hud?.text, "Rotated right")
        model.rotate(right: false); model.rotate(right: false)
        XCTAssertEqual(model.look.geometry.turns, 3)
        model.flip(horizontal: false)
        XCTAssertEqual(model.hud?.text, "Flip vertical on")
        XCTAssertEqual(model.framedNaturalSize, CGSize(width: natural.height, height: natural.width))
        model.setCrop(.square)
        XCTAssertEqual(model.framedNaturalSize.width, model.framedNaturalSize.height, accuracy: 1)
        // The crop and Aspect Ratio are separate things: an aspect override applies to the cropped picture.
        model.setAspectOverride(.r16x9)
        XCTAssertEqual(model.displayNaturalSize.width / model.displayNaturalSize.height, 16.0 / 9, accuracy: 0.02)
        model.resetGeometry()
        XCTAssertTrue(model.look.geometry.isDefault)
        XCTAssertEqual(model.hud?.text, "Rotation, flips and crop reset")
        model.shutdown()
    }

    /// The real view: the video layer is a direct sublayer exactly as before while nothing is turned, and sits in a clip with a turn once something is.
    func testTheLayerHostKeepsTheDefaultArrangementAndTurnsAndClipsOtherwise() throws {
        let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        let video = CALayer()
        host.hostedLayer = video
        host.setGeometry(VideoGeometry(), sourceSize: CGSize(width: 1920, height: 1080))
        host.setFraming(Framing(), naturalSize: CGSize(width: 1920, height: 1080))
        host.layoutSubtreeIfNeeded(); host.layout()
        XCTAssertTrue(video.superlayer === host.layer, "default: a direct sublayer")
        XCTAssertEqual(video.frame, host.bounds)
        XCTAssertTrue(video.affineTransform().isIdentity)

        var g = VideoGeometry(); g.turns = 1
        host.setGeometry(g, sourceSize: CGSize(width: 1920, height: 1080))
        host.setFraming(Framing(), naturalSize: g.displaySize(natural: CGSize(width: 1920, height: 1080)))
        host.layout()
        let clip = try XCTUnwrap(video.superlayer)
        XCTAssertFalse(clip === host.layer)
        XCTAssertTrue(clip.masksToBounds)
        // The turned picture is 9:16 inside an 800x450 window: fitted, centered.
        XCTAssertEqual(clip.frame.height, 450, accuracy: 0.5)
        XCTAssertEqual(clip.frame.width, 450 * 9 / 16, accuracy: 0.5)
        XCTAssertEqual(clip.frame.midX, 400, accuracy: 0.5)
        // Turn right: the layer's own transform is a quarter turn clockwise (negative angle in the layer's y-up plane).
        let t = video.affineTransform()
        XCTAssertEqual(atan2(t.b, t.a), -.pi / 2, accuracy: 1e-6)
        XCTAssertEqual(video.bounds.width, clip.frame.height, accuracy: 0.5, "before the turn the layer is as wide as the clip is tall")

        // Back to default: the layer returns to being a direct sublayer with no transform.
        host.setGeometry(VideoGeometry(), sourceSize: CGSize(width: 1920, height: 1080))
        host.setFraming(Framing(), naturalSize: CGSize(width: 1920, height: 1080))
        host.layout()
        XCTAssertTrue(video.superlayer === host.layer)
        XCTAssertTrue(video.affineTransform().isIdentity)
        XCTAssertEqual(video.frame, host.bounds)
        XCTAssertNil(clip.superlayer)
    }

    /// A rotated and cropped picture is a real image: corner colors land where the matrix says.
    func testAStillPictureIsTurnedFlippedAndCroppedLikeTheWindow() throws {
        let w = 40, h = 20
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        func paint(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) { let i = (y * w + x) * 4; bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = 255 }
        for y in 0..<h { for x in 0..<w { paint(x, y, 0, 0, 0) } }
        for y in 0..<4 { for x in 0..<4 { paint(x, y, 255, 0, 0) } }            // red top-left
        for y in 0..<4 { for x in (w - 4)..<w { paint(x, y, 0, 255, 0) } }      // green top-right
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        func pixel(_ i: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
            let ctx = CGContext(data: nil, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
            let d = ctx.data!.assumingMemoryBound(to: UInt8.self)
            let row = i.height - 1 - y    // the context's memory is bottom row first
            _ = row
            let o = (y * i.width + x) * 4
            return (Int(d[o]), Int(d[o + 1]), Int(d[o + 2]))
        }
        // The context's backing store is top row first for a bitmap context, so (x, y) here is image coordinates.
        var right = VideoGeometry(); right.turns = 1
        let turned = right.applied(to: image)
        XCTAssertEqual(turned.width, h); XCTAssertEqual(turned.height, w)
        XCTAssertEqual(pixel(turned, h - 2, 1).0, 255, "red from the top-left lands at the top-right")
        XCTAssertEqual(pixel(turned, h - 2, w - 2).1, 255, "green from the top-right lands at the bottom-right")
        var flip = VideoGeometry(); flip.flipHorizontal = true
        let flipped = flip.applied(to: image)
        XCTAssertEqual(pixel(flipped, w - 2, 1).0, 255); XCTAssertEqual(pixel(flipped, 1, 1).1, 255)
        var crop = VideoGeometry(); crop.crop = CropChoice(preset: .square)
        let cropped = crop.applied(to: image)
        XCTAssertEqual(cropped.width, 20); XCTAssertEqual(cropped.height, 20)
        XCTAssertEqual(VideoGeometry().applied(to: image).width, w, "the default hands the same picture back")
    }

    // MARK: Menus

    func testTheVideoMenuAndPanelRenderWithoutAVideoAndLabelsAreStable() throws {
        let model = PlayerModel(preferences: makePrefs())
        _ = NSHostingView(rootView: VideoAdjustmentsView(model: model))
        XCTAssertEqual(VideoAdjustmentsView.size, CGSize(width: 340, height: 548))
        XCTAssertEqual(model.deinterlaceUnavailableReason, MenuReasons.noVideo)
        XCTAssertFalse(model.canDetectBars)
        // Every preset is a small honest correction and "None" is neutral.
        XCTAssertTrue(PictureAdjustments.Preset.none.values.isNeutral)
        for preset in PictureAdjustments.Preset.allCases where preset != .none { XCTAssertFalse(preset.values.isNeutral, preset.title); XCTAssertLessThanOrEqual(PictureAdjustments.Preset.allCases.count, 6) }
    }

    func testBlackBarDetectionOnAVideoWithBarsCropsAndAVideoWithoutSaysSo() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let boxed = try Fixtures.make("look-boxed.mkv", ["-vf", "drawbox=x=0:y=0:w=iw:h=ih*0.125:color=black:t=fill,drawbox=x=0:y=ih*0.875:w=iw:h=ih*0.125:color=black:t=fill", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let model = PlayerModel(preferences: makePrefs())
        open(model, boxed)
        model.setCrop(.blackBars)
        XCTAssertEqual(model.barDetection, .working)
        spin(60) { model.barDetection != .working }
        guard case .said(let said) = model.barDetection else { return XCTFail("\(model.barDetection)") }
        XCTAssertTrue(said.hasPrefix("Removed black bars"), said)
        let rect = try XCTUnwrap(model.look.geometry.crop.detected)
        XCTAssertEqual(rect.y, 0.125, accuracy: 0.03); XCTAssertEqual(rect.height, 0.75, accuracy: 0.05); XCTAssertEqual(rect.width, 1, accuracy: 0.02)
        XCTAssertEqual(model.framedNaturalSize.width / model.framedNaturalSize.height, (Double(model.naturalSize.width) / Double(model.naturalSize.height)) / 0.75, accuracy: 0.1)
        XCTAssertEqual(model.look.geometry.crop.preset, .blackBars)
        // None restores.
        model.setCrop(.none)
        XCTAssertEqual(model.framedNaturalSize, model.naturalSize)
        // A picture without bars: nothing is cropped.
        let plain = try video("look-nobars.mkv")
        open(model, plain)
        model.setCrop(.blackBars)
        spin(60) { model.barDetection != .working }
        XCTAssertEqual(model.barDetection, .said("No black bars found (10 frames checked)"))
        XCTAssertTrue(model.look.geometry.crop.isNone)
        model.shutdown()
    }

    // MARK: Deinterlacing

    private func decode(_ url: URL, mode: DeinterlaceMode, method: DeinterlaceMethod = .bwdif, limit: Int = 60) throws -> VideoDecoder {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index), frameRate: demuxer.averageFrameRate(video.index),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, hardware: false, containerColor: video.hdr, deinterlace: mode, deinterlaceMethod: method)
        var out = 0
        loop: while out < limit {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == video.index else { continue }
                _ = decoder.send(packet)
                while case .frame = decoder.receive() { out += 1 }
            case .endOfStream, .failure: break loop
            }
        }
        return decoder
    }

    func testOnDeinterlacesEveryFrameYadifIsTheOtherFilterAndOffLeavesFramesAsDecoded() throws {
        let interlaced = fixture("interlaced-mpeg2-bff.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: interlaced.path), "interlaced fixtures missing (tools/make-interlaced-fixtures.sh)")
        let auto = try decode(interlaced, mode: .automatic).deinterlaceReport
        XCTAssertTrue(auto.isActive); XCTAssertEqual(auto.method, "bwdif")
        let off = try decode(interlaced, mode: .off).deinterlaceReport
        XCTAssertFalse(off.isActive); XCTAssertEqual(off.deinterlacedFrames, 0)
        XCTAssertEqual(off.summary, "Off (disabled)")
        let yadif = try decode(interlaced, mode: .automatic, method: .yadif).deinterlaceReport
        XCTAssertTrue(yadif.isActive); XCTAssertEqual(yadif.method, "yadif")
        XCTAssertGreaterThan(yadif.outputFrames, 0)
        // A progressive file with the flags saying so is left alone by Automatic and deinterlaced by On (at field rate).
        let progressive = fixture("progressive-tagged-interlaced.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: progressive.path), "fixture missing")
        let leftAlone = try decode(progressive, mode: .automatic).deinterlaceReport
        XCTAssertEqual(leftAlone.deinterlacedFrames, 0)
        let forced = try decode(progressive, mode: .forced).deinterlaceReport
        XCTAssertGreaterThan(forced.deinterlacedFrames, 0)
        XCTAssertEqual(forced.mode, .forced)
        XCTAssertGreaterThanOrEqual(forced.outputFrames, forced.decodedFrames, "one picture per field")
    }

    func testTheModelPassesTheChoiceToTheEngineAndRestartsFromTheSamePlace() throws {
        let interlaced = fixture("interlaced-mpeg2-bff.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: interlaced.path), "interlaced fixtures missing")
        let model = PlayerModel(preferences: makePrefs())
        open(model, interlaced)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertNil(model.deinterlaceUnavailableReason)
        model.play()
        spin(10) { engine.deinterlaceReport?.isActive == true }
        XCTAssertEqual(engine.deinterlaceReport?.method, "bwdif")
        var choice = DeinterlaceChoice(); choice.mode = .on; choice.method = .yadif
        model.setDeinterlace(choice)
        XCTAssertEqual(model.hud?.text, "Deinterlace On · yadif")
        spin(15) { engine.deinterlaceReport?.method == "yadif" && engine.deinterlaceReport?.isActive == true }
        XCTAssertEqual(engine.deinterlaceReport?.method, "yadif")
        XCTAssertEqual(engine.deinterlaceReport?.mode, .forced)
        choice.mode = .off
        model.setDeinterlace(choice)
        spin(15) { engine.deinterlaceReport?.mode == .off }
        XCTAssertEqual(engine.deinterlaceReport?.mode, .off)
        XCTAssertEqual(engine.statistics().deinterlacing, "Off (disabled)")
        model.shutdown()
    }

    // MARK: Debug text

    func testTheDebugSpecsParseToTheSameLookThePanelWouldMake() {
        XCTAssertTrue(VideoLook.parse(adjust: nil, geometry: nil).isDefault)
        XCTAssertEqual(VideoLook.parse(adjust: "one", geometry: nil).picture.contrast, 1.15)
        XCTAssertTrue(VideoLook.parse(adjust: "all", geometry: nil).picture.hasFilters)
        let look = VideoLook.parse(adjust: "brightness=0.1,hue=999,bogus=3", geometry: "turn=5,flipH,crop=r239", deinterlace: "on:yadif")
        XCTAssertEqual(look.picture.brightness, 0.1); XCTAssertEqual(look.picture.hue, 180, "out-of-range values are clamped like stored ones")
        XCTAssertEqual(look.geometry.turns, 1); XCTAssertTrue(look.geometry.flipHorizontal); XCTAssertEqual(look.geometry.crop.preset, .r239)
        XCTAssertEqual(look.deinterlace.mode, .on); XCTAssertEqual(look.deinterlace.method, .yadif)
    }

    func testTheEngineSelectorKeepsNativeFilesNativeUntilThePictureStageIsNeeded() throws {
        let info = try MediaProbe.probe(try video("look-selector.mp4", mp4: true))
        XCTAssertEqual(EngineSelector.choose(for: info), .native)
        XCTAssertEqual(EngineSelector.choose(for: info, needsPicturePipeline: true), .extended)
        XCTAssertEqual(EngineSelector.choose(for: info, mode: .native, needsPicturePipeline: true), .native, "the viewer's own engine choice wins")
    }
}
