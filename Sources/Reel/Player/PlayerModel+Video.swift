import AppKit
import Foundation

/// What Crop ▸ Remove Black Bars is doing.
enum BarDetectionState: Equatable {
    case idle
    case working
    /// The last answer in words (also shown in the statistics).
    case said(String)
}

/// The Video menu and the Video Adjustments panel: picture adjustments and filters (GPU stage of the extended engine), rotate and flip, crop,
/// deinterlacing. Kept per video (RememberedTracks.video); the series memory does not carry any of it, because a crop or a color correction is
/// right for one file, not for the next episode. Settings ▸ Playback can apply the sliders to every video instead.
extension PlayerModel {
    /// A picture to adjust: a video with a picture, not a sound file.
    var canChangeVideo: Bool { hasMedia && !isFailed && !isAudioOnly }

    // MARK: Availability

    /// Whether the extended engine's GPU stage can take this file (Dolby Vision profile 5 needs the system's own decoder).
    static func pictureStageSupports(_ info: MediaInfo) -> Bool { pictureStageRefusal(info) == nil }

    static func pictureStageRefusal(_ info: MediaInfo) -> String? {
        guard let video = info.primaryVideo else { return nil }
        if video.hdr.needsDolbyVisionProcessing { return "Dolby Vision profile 5 is decoded by the system, so its picture cannot be adjusted" }
        // The system decodes HEVC profile 8, and only an HDR10 or HLG base layer can stand in for it without losing HDR.
        if video.hdr.dolbyVisionProfile == 8, video.codecName.lowercased() == "hevc", video.hdr.dolbyVisionCompatibility == 2 {
            return "This Dolby Vision video has no HDR picture underneath to adjust"
        }
        return nil
    }

    /// Why the sliders and filters cannot work for this video, nil when they can.
    var pictureUnavailableReason: String? {
        guard canChangeVideo else { return hasMedia ? "This video has no picture to adjust" : MenuReasons.noVideo }
        if projection.isActive { return ProjectionReasons.noAdjustments }
        if let reason = engine?.pictureProcessingUnavailableReason { return reason }
        if let info, let refusal = Self.pictureStageRefusal(info) { return refusal }
        if engineKind == .native, preferences.engineMode == .native { return "The engine is set to Always native in Settings, which cannot adjust the picture" }
        return nil
    }

    var geometryUnavailableReason: String? {
        guard canChangeVideo else { return hasMedia ? "This video has no picture to turn or crop" : MenuReasons.noVideo }
        return projection.isActive ? ProjectionReasons.noGeometry : nil
    }

    var deinterlaceUnavailableReason: String? {
        guard canChangeVideo else { return hasMedia ? "This video has no picture to deinterlace" : MenuReasons.noVideo }
        if engineKind == .native { return "Only the extended player deinterlaces; this file plays through the native player" }
        return nil
    }

    var canDetectBars: Bool { canChangeVideo && url?.isFileURL == true }

    // MARK: Picture adjustments

    /// The picture size after crop, turn and flips: what Fit, Fill, zoom, the window's shape and the subtitles work with.
    var framedNaturalSize: CGSize { look.geometry.displaySize(natural: naturalSize) }

    func setPicture(_ new: PictureAdjustments) {
        guard canChangeVideo, new != look.picture else { return }
        look.picture = new
        // Moving a slider while adjustments are bypassed turns them on again: otherwise nothing would seem to happen.
        if !look.pictureOn { look.pictureOn = true }
        lookChanged(pictureChanged: true)
    }

    func setPictureOn(_ on: Bool) {
        guard canChangeVideo, on != look.pictureOn else { return }
        look.pictureOn = on
        lookChanged(pictureChanged: true)
        flash(symbol: on ? "slider.horizontal.3" : "slider.horizontal.below.square.filled.and.square", text: on ? "Adjustments on" : "Adjustments off")
    }

    func togglePictureOn() { setPictureOn(!look.pictureOn) }

    /// Reset stays available whenever something is set, even for a video that cannot be adjusted: a remembered or every-video setting must have
    /// a way out.
    var canResetPicture: Bool { canChangeVideo && (!look.picture.isNeutral || !look.pictureOn) }

    func resetPicture() {
        guard canChangeVideo, !look.picture.isNeutral || !look.pictureOn else { return }
        look.picture = PictureAdjustments()
        look.pictureOn = true
        lookChanged(pictureChanged: true)
        flash(symbol: "arrow.counterclockwise", text: "Adjustments reset")
    }

    func applyPreset(_ preset: PictureAdjustments.Preset) { setPicture(preset.values) }

    // MARK: Geometry

    func rotate(right: Bool) {
        guard canChangeVideo else { return }
        var next = look.geometry
        if right { next.turnRight() } else { next.turnLeft() }
        setGeometry(next, announce: right ? "Rotated right" : "Rotated left", symbol: right ? "rotate.right" : "rotate.left")
    }

    func flip(horizontal: Bool) {
        guard canChangeVideo else { return }
        var next = look.geometry
        if horizontal { next.flipHorizontal.toggle() } else { next.flipVertical.toggle() }
        let on = horizontal ? next.flipHorizontal : next.flipVertical
        setGeometry(next, announce: "\(horizontal ? "Flip horizontal" : "Flip vertical") \(on ? "on" : "off")", symbol: horizontal ? "arrow.left.and.right.righttriangle.left.righttriangle.right" : "arrow.up.and.down.righttriangle.up.righttriangle.down")
    }

    func setCrop(_ preset: CropChoice.Preset) {
        guard canChangeVideo else { return }
        if preset == .blackBars { detectBlackBars(); return }
        cancelBarDetection()
        var next = look.geometry
        next.crop = CropChoice(preset: preset)
        setGeometry(next, announce: preset == .none ? "Crop: none" : "Crop \(preset.title)", symbol: "crop")
    }

    func resetGeometry() {
        guard canChangeVideo, !look.geometry.isDefault else { return }
        cancelBarDetection()
        setGeometry(VideoGeometry(), announce: "Rotation, flips and crop reset", symbol: "arrow.counterclockwise")
    }

    /// `remember: false` is for the command line: a crop or turn asked for at launch is for this window, not for every later open of the file.
    func setGeometry(_ next: VideoGeometry, announce: String, symbol: String, remember: Bool = true) {
        guard next != look.geometry else { return }
        let shapeChanged = next.displaySize(natural: naturalSize) != look.geometry.displaySize(natural: naturalSize)
        look.geometry = next
        // The window keeps the picture's shape: a turn or a crop reshapes it (width kept, like an aspect-ratio change).
        if shapeChanged, displayNaturalSize.width > 0 { windowController?.fit(to: displayNaturalSize, allowGrow: false) }
        flash(symbol: symbol, text: announce)
        if remember { rememberVideo() }
    }

    // MARK: Deinterlacing

    func setDeinterlace(_ choice: DeinterlaceChoice, remember: Bool = true) {
        guard canChangeVideo, choice != look.deinterlace else { return }
        look.deinterlace = choice
        if remember { rememberVideo() }
        // The decoder builds its filter when it opens; the extended engine starts a fresh decode from the same place.
        engine?.setDeinterlace(choice)
        flash(symbol: "line.3.horizontal.decrease", text: "Deinterlace \(choice.mode.title)\(choice.mode == .off ? "" : " · \(choice.method == .bwdif ? "bwdif" : "yadif")")")
    }

    /// A 360° or 3D picture is drawn by the projection view, which has its own turn and crop (looking around): the color stage steps aside while
    /// it is on (zero cost) and comes back with the flat picture. Called when the projection setup changes.
    func projectionChangedPictureStage() {
        engine?.setPictureAdjustments(pictureUnavailableReason == nil ? look.activePicture : nil)
    }

    // MARK: Applying

    /// Pushes the look to the engine, re-renders a paused frame, switches engine when the stage is needed, and remembers.
    private func lookChanged(pictureChanged: Bool) {
        if pictureChanged {
            let active = look.activePicture
            if preferences.pictureForEveryVideo { preferences.everyVideoPicture = look.picture }
            if active != nil, engineKind == .native, pictureUnavailableReason == nil, preferences.engineMode == .automatic {
                switchToExtendedEngineForPicture()
            }
            engine?.setPictureAdjustments(pictureUnavailableReason == nil ? active : nil)
            pictureChangedWhilePlaying = isPlaying ? ProcessInfo.processInfo.systemUptime : nil
            refreshPausedFrame()
        }
        rememberVideoSoon()
    }

    /// Paused right after a slider moved: the standing picture is one from before the change.
    func refreshPausedFrameIfChangedJustNow() {
        guard let at = pictureChangedWhilePlaying else { return }
        pictureChangedWhilePlaying = nil
        if ProcessInfo.processInfo.systemUptime - at < 1 { refreshPausedFrame() }
    }

    /// A paused picture is shown again through the stage: the engine decodes the frame at the playhead once more.
    private func refreshPausedFrame() {
        guard !isPlaying, status == .ready, engineKind == .extended else { return }
        pausedRefreshTask?.cancel()
        pausedRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self, !self.isPlaying, let engine = self.engine else { return }
            engine.seek(to: engine.currentTime)
        }
    }

    // MARK: Memory

    func loadRememberedVideo(_ remembered: RememberedTracks?) {
        var loaded = remembered?.video ?? VideoLook()
        // While one set of sliders is used for every video, it stands in for the file's own, which are kept.
        if preferences.pictureForEveryVideo { loaded.picture = preferences.everyVideoPicture }
        if let override = Self.debugLookOverride { loaded = override }
        look = loaded
        barDetection = .idle
    }

    /// The switch for every video went off: a film that has sliders of its own shows them again. (One that has none keeps what is seen.)
    func takeOwnPictureBack() {
        guard canChangeVideo, preferences.rememberTracks, let url, let own = preferences.rememberedTracks(for: url)?.video?.picture, !own.isNeutral else { return }
        setPicture(own)
    }

    func rememberVideoSoon() {
        rememberVideoTask?.cancel()
        rememberVideoTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.rememberVideo()
        }
    }

    func rememberVideo() {
        rememberVideoTask?.cancel()
        guard preferences.rememberTracks, let url else { return }
        // With the sliders set for every video, the file keeps only what is its own: rotation, flips, crop, deinterlacing, and the sliders it had before.
        var stored = look
        if preferences.pictureForEveryVideo { stored.picture = preferences.rememberedTracks(for: url)?.video?.picture ?? PictureAdjustments() }
        // A video left at neutral and never changed has nothing to store.
        if stored.isDefault, preferences.rememberedTracks(for: url) == nil { return }
        preferences.updateRememberedTracks(for: url) { entry in
            entry.video = stored.isDefault ? nil : stored
            entry.setReset("video", stored.isDefault)
        }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }

    /// Debug flags (`--decode-test` with REEL_VIDEO_ADJUST and REEL_VIDEO_GEOMETRY) play with a look set from the start.
    nonisolated(unsafe) static var debugLookOverride: VideoLook?

    func cancelVideoWork() {
        cancelBarDetection()
        pausedRefreshTask?.cancel()
        rememberVideoTask?.cancel()
    }

    // MARK: Black bars

    func cancelBarDetection() {
        barDetectionTask?.cancel()
        barDetectionTask = nil
        if barDetection == .working { barDetection = .idle }
    }

    /// Looks at a few frames spread over the video (decoded off the main thread, each with a time limit) and crops to the picture without
    /// bars when the frames agree. A dark scene never decides: frames with too little picture do not vote.
    func detectBlackBars() {
        guard canDetectBars, let url, barDetectionTask == nil else { return }
        let info = info, kind = engineKind, duration = duration
        barDetection = .working
        flash(symbol: "crop", text: "Looking for black bars…", duration: 1.5)
        let generation = loadGeneration
        barDetectionTask = Task { @MainActor [weak self] in
            var frames: [LumaImage] = [], lines: [LumaLines] = []
            let fractions = [0.08, 0.17, 0.26, 0.35, 0.44, 0.53, 0.62, 0.71, 0.80, 0.89]
            for fraction in fractions {
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                let seconds = duration > 0 ? duration * fraction : 0
                if let frame = try? await TimeLimit.run("sampling a frame", seconds: 6, { try await FrameExporter.measuringFrame(url: url, info: info, engine: kind, seconds: seconds, maxDimension: 7680) }),
                   let seen = await Task.detached(priority: .userInitiated, operation: { LumaImage(frame.image, limit: 192).map { ($0, LumaLines(frame.image)) } }).value {
                    frames.append(seen.0)
                    if let whole = seen.1 { lines.append(whole) }
                }
            }
            guard let self, self.loadGeneration == generation, !Task.isCancelled else { return }
            self.barDetectionTask = nil
            var outcome = BarDetector.detect(frames)
            if case .found(let rect) = outcome, let first = frames.first {
                outcome = .found(BarDetector.refined(rect, lines, rowsMeasured: first.height, columnsMeasured: first.width))
            }
            self.finishBarDetection(outcome, sampled: frames.count)
        }
    }

    func finishBarDetection(_ outcome: BarDetector.Outcome, sampled: Int) {
        switch outcome {
        case .found(let rect):
            var next = look.geometry
            next.crop = CropChoice(preset: .blackBars, detected: rect)
            barDetection = .said("Removed black bars (\(sampled) frames checked)")
            setGeometry(next, announce: "Black bars removed", symbol: "crop")
            if next == look.geometry { flash(symbol: "crop", text: "Black bars removed") }
        case .noBars:
            barDetection = .said("No black bars found (\(sampled) frames checked)")
            flash(symbol: "crop", text: "No black bars found")
        case .unsure(let why):
            barDetection = .said(why)
            flash(symbol: "exclamationmark.triangle", text: "Not sure about the bars", spoken: why, duration: 2.5)
        }
    }

    // MARK: Readout

    /// The statistics row: what happens between the decoder and the display, in plain words.
    var videoProcessingStatisticsText: String {
        var parts: [String] = []
        if let summary = engine?.pictureProcessingSummary, look.activePicture != nil || engineKind == .extended { parts.append(look.activePicture == nil ? (look.picture.isNeutral ? summary : "Adjustments off · \(summary)") : summary) }
        else if engineKind == .native { parts.append("Untouched · the native player draws the picture itself") }
        let g = look.geometry
        if !g.isDefault {
            var geo: [String] = []
            if g.turns != 0 { geo.append("rotated \(g.turns * 90)° right") }
            if g.flipHorizontal { geo.append("flipped horizontally") }
            if g.flipVertical { geo.append("flipped vertically") }
            if !g.crop.isNone { geo.append("crop \(g.crop.preset.title)") }
            parts.append(geo.joined(separator: ", ") + " (layer, no pixel copy)")
        }
        return parts.joined(separator: " · ")
    }
}
