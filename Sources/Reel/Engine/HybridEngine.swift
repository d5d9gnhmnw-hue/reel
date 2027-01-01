import AppKit
import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation
import Synchronization

/// FFmpeg demuxes and decodes; AVFoundation presents. Video goes through
/// AVSampleBufferDisplayLayer (VideoToolbox-decoded frames when the codec
/// allows), audio through AVSampleBufferAudioRenderer (PCM, or compressed Dolby
/// for the system decoder), and an AVSampleBufferRenderSynchronizer keeps them
/// in lockstep and owns the clock. Each renderer is attached with
/// `synchronizer.sampleBufferReceiver(adding:)`; the receivers live in
/// RendererPorts.swift.
///
/// Each run between seeks is a `Session`: one reader thread pulling packets,
/// one decoder thread per stream, and feeders that hand samples to the
/// renderers as they ask. Seeking stops the session and starts a fresh one.
///
/// The main thread never waits for the file: a run is asked to end and what comes next is kept in `nextRun` until its threads are gone, and
/// the jump to the new place is the first thing the new run's reading thread does.
@MainActor
final class HybridEngine: NSObject, PlaybackEngine {
    weak var delegate: PlaybackEngineDelegate?
    let kind = EngineKind.extended
    /// One layer is reused across files (see DisplayLayerPool); it comes back when this engine shuts down.
    let displayLayer: AVSampleBufferDisplayLayer
    /// The layer must not be handed to another file: its renderer failed, or picture-in-picture still holds it.
    private var layerTainted = false
    private var layerReleased = false
    /// The pool's token for this engine's layer while it is being cleared after a close (the window's next file waits for it).
    private(set) var releaseToken: Int?
    /// Tests only: runs before the picture is cleared (a clearing that is slow or never ends).
    static var clearHook: (() async -> Void)?
    private(set) var isShutDown = false
    var layer: CALayer { displayLayer }
    /// What the engine plays: for a transport stream with several programs, the streams of the program in use (HybridEngine+Programs.swift).
    var info: MediaInfo?
    private(set) var embeddedSubtitles: SubtitleTrack? = SubtitleTrack()
    /// What a decoder for each subtitle stream is made of, copied while nothing read the file: the run in use may be reading it when one is chosen.
    private var subtitleStreamFacts: [Int: SubtitleStreamFacts] = [:]
    /// The run in use was told of another subtitle stream, which the file may not have heard of yet: the next run says it again.
    private var subtitlesBesideTheRun = false
    /// Closed captions carried inside the video stream (CC1/CC3): found lazily, parsed only while a channel is selected (see EngineCaptions).
    let captions = EngineCaptions()

    let demuxer: Demuxer
    private let options: EngineOptions
    private let videoRenderer: AVSampleBufferVideoRenderer
    private(set) var audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    /// The newest pictures for the 360 / 3D renderer; empty and idle unless it asks (Engine/Projection).
    let projectionRing = ProjectionFrameRing()
    /// The receivers of the renderers attached to the synchronizer (the audio one exists while audio is attached).
    private var videoPort: VideoPort?
    private var audioPort: AudioPort?
    private var audioAttached: Bool { audioPort != nil }

    var videoStreamIndex: Int?
    var audioStreamIndex: Int?
    var subtitleStreamIndex: Int?
    /// Reads the chosen subtitle list of a buffered live broadcast (ListedSubtitles.swift).
    var listedSubtitles: ListedSubtitleReader?
    private var videoDecoder: VideoDecoder?
    /// Spatial video: the right view is wanted (set by the projection controller), applied to every decoder this engine makes.
    private var wantsStereoViews = false
    private(set) var audioDecoder: (any AudioSampleSource)?
    /// Test hook, like VideoDecoder's `simulateHardwareFailure`: hands the renderer a format it rejects, so the
    /// system-decoder path fails the way a real refusal would. Also switched on by REEL_SIMULATE_DOLBY_FAILURE.
    var simulateSystemAudioFailure = ProcessInfo.processInfo.environment["REEL_SIMULATE_DOLBY_FAILURE"] != nil
    /// Why Dolby audio is being decoded to PCM although the system could have done it; nil while it has not fallen back.
    private(set) var systemAudioFallbackReason: String?
    /// The system renderer failed or kept flushing: every Dolby stream decodes to PCM from now on.
    private var systemAudioBroken = false
    /// The system Dolby Vision decode failed for this file: its video goes through libavcodec from now on (see DolbyVision.swift).
    private(set) var systemVideoFallbackReason: String?
    private var systemVideoBroken = false
    /// A picture adjustment is set on a Dolby Vision stream with an HDR base layer: that layer is decoded here, where the adjustments can reach
    /// it, instead of handing the samples to the system's Dolby Vision decoder (which gives no picture to work on).
    private var baseLayerForAdjustments = false
    /// The whole file's streams while `info` is narrowed to one program (nil for a file without several programs).
    var allProgramsInfo: MediaInfo?
    /// The Dolby Vision notice is sent once the decode path is known (the first frame), and again after a fallback.
    private var hdrNoticeSent = false
    private var systemVideoFailures = 0
    /// Streams the system path cannot describe (their header said so).
    private var pcmOnlyStreams = Set<Int>()
    private var recentAutomaticFlushes: [Date] = []
    private var subtitleDecoder: SubtitleDecoder?

    private var session: Session?
    /// Playing stands at the edge of a download that had stopped (`lacksTheRest`): Play looks there for more. Any jump ends that.
    var readsOnAtPlay = false
    /// While the source has a timeline that moves on its own (Shift/, Growth/) and the clock is stopped, keeps the player's readouts current.
    var followTimer: Timer?
    private var desiredRate: Float = 1
    private let audioDelayBox = AudioDelayBox()
    /// Picture adjustments between the decoder and the display layer (Video/PictureStage.swift); empty means the frames pass untouched.
    let pictureStage = PictureStage()
    /// Night Mode and Dialogue Boost, read by the PCM audio decoder for every buffer (see AudioDynamics).
    let enhancementBox = AudioEnhancementBox()
    private var pausedTime: Double = 0
    private var pendingPlay = false
    private var prebufferGeneration = 0
    private var timeObserver: Any?
    private var reportedFailure = false
    private(set) var loaded = false
    /// Stops the search for a length the file does not state (HybridEngine+Length.swift).
    var lengthSearch: IOInterruptToken?

    private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { delegate?.engine(self, playbackStateDidChange: isPlaying) } }
    }

    convenience init(url: URL, options: EngineOptions, info: MediaInfo? = nil) throws {
        try self.init(demuxer: Demuxer(url: url), options: options, info: info)
    }

    /// Takes over a demuxer the caller already opened (off the main thread, with its interrupt token).
    init(demuxer: Demuxer, options: EngineOptions, info: MediaInfo? = nil) {
        self.demuxer = demuxer
        demuxer.joinTimeline()
        demuxer.dropsLeapingTimes = true
        // The caller's probe already refined color tags from the first frame; otherwise do it here.
        let probed = info ?? MediaProbe.refined(demuxer.info, using: demuxer)
        // A transport stream with several programs starts in the one with the first picture; Video ▸ Program changes it.
        self.allProgramsInfo = probed.startingProgram == nil ? nil : probed
        self.info = probed.startingProgram.map { probed.restricted(toProgram: $0.number) } ?? probed
        self.options = options
        displayLayer = DisplayLayerPool.shared.acquire()
        videoRenderer = displayLayer.sampleBufferRenderer
        super.init()
        let media = self.info ?? demuxer.info
        videoStreamIndex = media.primaryVideo?.index
        audioStreamIndex = (media.audibleStreams.first(where: \.isDefault) ?? media.audibleStreams.first)?.index
        subtitleStreamIndex = media.subtitleStreams.first(where: { ($0.isDefault || $0.isForced) && $0.subtitleUnavailableReason == nil })?.index
        // Gravity, background and the full-range request (HDR files play at the display's full range; SDR is unaffected,
        // see EDR) are set by the pool for every file.
        audioRenderer.audioTimePitchAlgorithm = .timeDomain
        EngineCensus.watch?(self, false)
        configureAudioOutput(audioRenderer)
    }

    // MARK: - PlaybackEngine

    var duration: Double { demuxer.liveTimeline?.end ?? demuxer.joinedDuration ?? info?.duration ?? 0 }
    /// The file's clock jumps, so its length is known only once it has been read through (TimelineMap.swift).
    var hasJoinedTimeline: Bool { demuxer.joinedDuration != nil }
    /// The file may turn out to be longer than it says: it is still being read through.
    var awaitsTimeline: Bool { demuxer.timeline.map { !$0.wasReadThrough } ?? false }
    var naturalSize: CGSize {
        // The probe's size already has the pixel aspect ratio and the display rotation applied. The decoder's own
        // width and height are unturned until its first frame, and the aspect ratio would then be applied to the wrong side.
        if let size = info?.naturalSize { return size }
        if let d = videoDecoder, d.width > 0, d.height > 0, let sar = info?.primaryVideo?.sampleAspectRatio {
            return CGSize(width: Double(d.width) * (sar > 0 ? sar : 1), height: Double(d.height))
        }
        return info?.naturalSize ?? .zero
    }

    var currentTime: Double {
        // A step back is on its way: the time shown is where the presses so far lead, at once.
        if let aim = stepAim { return max(0, aim + Double(stepsOwed) * statedStep) }
        if let pending = pendingSeek { return pending }
        if let next = nextRun { return next.time }
        if let s = session, !(s.audioFeeder?.isPrimed ?? true) { return s.position }
        guard loaded else { return pausedTime }
        let t = synchronizer.currentTime()
        return t.isValid && t.isNumeric ? max(0, t.seconds) : pausedTime
    }

    /// Seconds the sound plays later (positive) or earlier (negative) than the picture. Every audio buffer's timestamp
    /// is moved by this amount before it reaches the renderer, for PCM and for the system-decoded Dolby path alike.
    /// Changing it restarts the run at the current position (like a seek) so buffers already queued do not overlap.
    var audioDelay: Double {
        get { audioDelayBox.seconds }
        set {
            let value = AudioDelayBox.clamped(newValue)
            guard value != audioDelayBox.seconds else { return }
            audioDelayBox.seconds = value
            if loaded, audioDecoder != nil, hasRun { restartWithCurrentSelection() }
        }
    }

    /// Switches Night Mode and Dialogue Boost. Both work on decoded PCM, so Dolby Digital and Digital Plus that would go to the
    /// system decoder as compressed packets are decoded to PCM instead while either is on (and go back when both are off). A
    /// change restarts the audio at the current position, the way an audio delay change does: no lost position, the picture keeps
    /// going, and the sound already queued (which was processed the old way) is replaced.
    func setAudioEnhancement(night: Bool, dialogue: Bool) {
        requestedNight = night
        let effectiveNight = night || downmixMode.turnsNightOn
        guard effectiveNight != enhancementBox.nightMode || dialogue != enhancementBox.dialogueBoost else { return }
        enhancementBox.nightMode = effectiveNight
        enhancementBox.dialogueBoost = dialogue
        if loaded, audioDecoder != nil, hasRun { restartWithCurrentSelection() }
    }

    /// The output device the sound goes to now, for the statistics sentences (nil: not known).
    var chosenDeviceForStatistics: AudioOutputDevice? {
        let devices = AudioOutputDevices.shared.devices
        if let uid = enhancementBox.stage.outputDeviceUID, let match = devices.first(where: { $0.uid == uid }) { return match }
        return devices.first(where: \.isDefault)
    }

    /// What the viewer asked of Night Mode in the menu, apart from the one Night Downmix turns on.
    private var requestedNight = false

    /// How surround sound is folded for this video (Audio ▸ Downmix). A change restarts the audio at the current position, like a delay change.
    var downmixMode: DownmixMode = .automatic {
        didSet {
            guard downmixMode != oldValue else { return }
            enhancementBox.nightMode = requestedNight || downmixMode.turnsNightOn
            if loaded, audioDecoder != nil, hasRun { restartWithCurrentSelection() }
        }
    }

    /// What the viewer hears now: the decoder runs up to a couple of seconds ahead of the clock, so the gain is the one of the buffer playing.
    var audioEnhancementReadout: AudioEnhancementBox.Readout { enhancementBox.readout(at: currentTime - audioDelayBox.seconds) }

    /// Where the first audio buffer of the current run was placed on the clock, delay included (nil before one was queued).
    var firstAudioTimestamp: Double? { session?.audioTimes.first }
    /// Where this session's audio buffers went on the clock (tests: first placement, count, longest hole).
    var audioPlacement: FirstTimestamp? { session?.audioTimes }
    /// How many sessions of this engine started with the second audio-only reader (tests: when it must and must not run).
    private(set) var audioPrimersStarted = 0

    var rate: Float {
        get { desiredRate }
        set {
            desiredRate = max(0.1, min(newValue, 8))
            updatePitchAlgorithm()
            // While a run is on its way to its place the clock stands; it starts at this speed when the pictures are there.
            if isPlaying, nextRun == nil, !isPrebuffering { synchronizer.rate = desiredRate }
        }
    }

    /// 0...2. Up to 1 it is the renderer's own volume, exactly as before; above 1 the renderer stays at full and the extra gain is applied to
    /// the decoded samples with the limiter after it (see AudioDynamics), so Dolby audio is decoded to PCM while the volume is above 100 %.
    var volume: Float {
        get { requestedVolume }
        set {
            let value = newValue.isFinite ? min(max(newValue, 0), Float(AudioDynamicsDefaults.maxVolumeBoost)) : 1
            requestedVolume = value
            audioRenderer.volume = enhancementBox.stage.passThrough ? 1 : min(value, 1)
            let boost = Double(max(value, 1))
            guard boost != enhancementBox.volumeBoost else { return }
            enhancementBox.volumeBoost = boost
            scheduleBoostRestart()
        }
    }
    private var requestedVolume: Float = 1
    private var boostRestart: DispatchWorkItem?

    /// The decoder runs up to a couple of seconds ahead of the clock, so a new boost reaches the speakers only after the sound already queued
    /// (and a Dolby stream has to change decoders when the boost starts or ends). Once the slider stops moving, the audio restarts at the
    /// current position like it does for an audio delay change.
    private func scheduleBoostRestart() {
        boostRestart?.cancel()
        guard loaded, audioDecoder != nil, hasRun else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShutDown, self.loaded, self.audioDecoder != nil, self.hasRun else { return }
                self.restartWithCurrentSelection()
            }
        }
        boostRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    var isMuted: Bool {
        get { audioRenderer.isMuted }
        set { audioRenderer.isMuted = newValue }
    }

    var audioTracks: [TrackOption] {
        info?.audibleStreams.map { TrackOption(id: "s:\($0.index)", title: $0.displayName) } ?? []
    }

    var subtitleTracks: [TrackOption] {
        (info?.subtitleStreams.map {
            let reason = $0.subtitleUnavailableReason
            return TrackOption(id: "s:\($0.index)", title: $0.subtitleMenuTitle, isBitmapSubtitle: $0.isBitmapSubtitle, disabledReason: reason)
        } ?? []) + captions.trackOptions
    }

    var selectedAudioTrackID: String? { audioStreamIndex.map { "s:\($0)" } }
    var selectedSubtitleTrackID: String? { captions.selectedID ?? subtitleStreamIndex.map { "s:\($0)" } }
    var chapters: [ChapterInfo] { info?.chapters ?? [] }

    var usesHardwareDecoding: Bool? { videoDecoder?.usesHardware }

    func setPictureAdjustments(_ adjustments: PictureAdjustments?) {
        pictureStage.set(adjustments)
        dolbyVisionReturn?.cancel()
        dolbyVisionReturn = nil
        let wanted = adjustments != nil && videoHasHDRBaseLayer
        guard wanted != baseLayerForAdjustments else { return }
        guard !wanted, loaded else { return changeBaseLayerUse(to: wanted) }
        // A slider dragged over its neutral place passes through "nothing set" for a moment. Each change-over is a short stop of picture and
        // sound, so Dolby Vision comes back once the sliders have rested there; until then the base layer is shown as it is.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShutDown, self.pictureStage.current == nil, self.baseLayerForAdjustments else { return }
                self.changeBaseLayerUse(to: false)
            }
        }
        dolbyVisionReturn = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
    private var dolbyVisionReturn: DispatchWorkItem?

    private func changeBaseLayerUse(to wanted: Bool) {
        baseLayerForAdjustments = wanted
        // Only a stream the system would decode (or is decoding) has to change over; the rest is decoded here anyway.
        let changesOver = wanted ? videoDecoder?.passesCompressedSamples == true : videoDecoder?.passesCompressedSamples == false && systemDecodeAllowed
        if loaded, changesOver { restartWithCurrentSelection() }
    }

    private var systemDecodeAllowed: Bool { options.hardwareDecoding && options.systemDolbyVision && !systemVideoBroken }

    /// The video stream in use is Dolby Vision whose base layer is HDR10 (compatibility 1) or HLG (4), so showing that layer keeps it HDR.
    /// Profile 5 has no such layer, and an SDR base (8.2) would turn an HDR picture into SDR: those stay with the system.
    private var videoHasHDRBaseLayer: Bool {
        guard let v = videoStreamIndex, let config = DolbyVisionConfig.from(parameters: demuxer.codecParameters(v)) else { return false }
        return config.profile != 5 && config.blPresent && (config.compatibilityID == 1 || config.compatibilityID == 4)
    }

    /// `--no-video`: no video stream is decoded or read while this is set; the sound plays as it would for a sound file.
    private(set) var videoOff = false
    func setVideoOff(_ off: Bool) {
        guard off != videoOff else { return }
        videoOff = off
        videoStreamIndex = off ? nil : (info ?? demuxer.info).primaryVideo?.index
        if loaded { restartWithCurrentSelection() }
    }

    private var deinterlaceChoice = DeinterlaceChoice()
    func setDeinterlace(_ choice: DeinterlaceChoice) {
        guard choice != deinterlaceChoice else { return }
        deinterlaceChoice = choice
        // The decoder builds its filter graph when it opens: a fresh decode from the same place (as after choosing another audio track).
        if loaded { restartWithCurrentSelection() }
    }
    private var deinterlaceSettings: (mode: DeinterlaceMode, method: DeinterlaceMethod) {
        let mode: DeinterlaceMode = deinterlaceChoice.mode == .on ? .forced : (deinterlaceChoice.mode == .off ? .off : DeinterlaceMode.fromEnvironment)
        return (mode, deinterlaceChoice.method == .yadif ? .yadif : .bwdif)
    }
    var pictureProcessingSummary: String? {
        if let reason = pictureProcessingUnavailableReason { return "Not available · \(reason)" }
        // Said only while a Dolby Vision picture really is shown from its base layer because of the sliders.
        if baseLayerForAdjustments, systemDecodeAllowed, videoDecoder?.passesCompressedSamples == false {
            return "Dolby Vision is off while adjusted · \(pictureStage.summary)"
        }
        return pictureStage.summary
    }
    var pictureProcessingUnavailableReason: String? {
        videoDecoder?.passesCompressedSamples == true && !videoHasHDRBaseLayer
            ? "Dolby Vision is decoded by the system, which hands the picture straight to the display" : nil
    }

    /// Spatial video: this stream is HEVC, the only codec with a second view that libavcodec decodes here.
    var canDecodeTwoViews: Bool { info?.primaryVideo?.codecName.lowercased() == "hevc" }

    /// The right view is wanted (or not) from now on. The decoder changes over at its next flush, so the picture restarts at the current moment.
    func setStereoViewsRequested(_ on: Bool) {
        guard wantsStereoViews != on else { return }
        wantsStereoViews = on
        guard let decoder = videoDecoder, canDecodeTwoViews else { return }
        decoder.setStereoViews(on)
        seek(to: currentTime)
    }
    /// Interlace detection and deinterlacing so far (nil without a video decoder).
    var deinterlaceReport: DeinterlaceReport? { videoDecoder?.deinterlaceReport }

    var hdrStatus: HDRStatus {
        let container = info?.primaryVideo?.hdr ?? HDRMetadata()
        let observed = videoDecoder?.observedColor
        let metadata = observed?.merged(container: container) ?? container
        var status = HDRStatus(format: metadata.format, metadata: metadata,
                               source: observed != nil ? "decoded frames" : (videoDecoder?.passesCompressedSamples == true ? "container (the system decodes the stream)" : "container"),
                               requestsFullRange: EDR.requestsFullRange(displayLayer), display: EDR.display(showing: displayLayer))
        if let decoder = videoDecoder {
            status.dynamic = decoder.dynamicHDR
            if let reason = systemVideoFallbackReason { status.dynamic.pathNote = reason; status.dynamic.fellBack = true }
        }
        return status
    }

    var decoderDescription: String {
        var parts: [String] = []
        if let v = videoDecoder {
            let decodePath = switch v.usesHardware {
            case .some(true): "VideoToolbox"
            case .some(false): "software"
            case .none: "starting"
            }
            let path = v.passesCompressedSamples ? "system Dolby Vision decoder" : decodePath
            parts.append("\(v.codecName) → \(path)" + (v.outputPixelFormat.isEmpty ? "" : " · \(v.outputPixelFormat)"))
        }
        if let a = audioDecoder {
            if let dolby = a as? DolbyPassthroughDecoder {
                parts.append("\(dolby.codecName) → " + audioPathSummary())
            } else {
                parts.append("\(a.codecName) → PCM \(Self.channelDescription(a.channels))" + (a.sampleRate > 0 ? " · \(a.sampleRate) Hz" : ""))
            }
        }
        if let s = subtitleDecoder { parts.append("subtitles: \(s.codecName)") }
        return parts.joined(separator: "\n")
    }

    func load() {
        guard !loaded else { return }
        loaded = true
        do {
            try rebuildDecoders()
        } catch {
            fail(error)
            return
        }
        // (The player may have chosen another track while the decoders were made: the sound renderer is attached then, and a second time raises.)
        if videoDecoder != nil { videoPort = makeVideoPort() }
        if audioDecoder != nil, audioPort == nil { audioPort = makeAudioPort() }
        timeObserver = synchronizer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: info?.isAudioOnly == true ? MusicClock.audioOnlyRate : 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        installSystemObservers()
        startSession(at: 0, thenPlay: false)
        // Which caption channels the video carries is found out once, from the first seconds, off the main thread.
        captions.beginDetection(url: demuxer.url) { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.delegate?.engineTracksDidChange(self)
        }
        startFollowTimer()
        // A big recording with a jump in its clock shows its true length once it has been read through.
        demuxer.whenTimelineKnown { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.moveOntoJoinedTimeline() }
            }
        }
        delegate?.engineDidBecomeReady(self)
        findMissingLength()
    }

    func play() {
        cancelSteps()
        guard loaded else { pendingPlay = true; return }
        if readsOnAtPlay {
            startSession(at: currentTime, thenPlay: true)
        } else if nextRun != nil {
            pendingPlay = !reportedFailure
        } else if session == nil {
            startSession(at: pausedTime, thenPlay: true)
        } else if prebufferGeneration != 0 && isPrebuffering {
            pendingPlay = true
        } else {
            if soundIsElsewhere { startSession(at: currentTime, thenPlay: true) } else {
                synchronizer.rate = desiredRate
                isPlaying = true
            }
        }
        // Play pressed while the Mac sleeps: the wake must keep playing, not restore the paused state from before the sleep.
        sleepResume?.wasPlaying = true
    }

    /// After steps the sound renderer still stands where the clock was before them: a clock started then waits for as long as the steps were (measured:
    /// 0.5 s after 12 presses, 2.4 s after 60), or there is no sound at the picture stepped to. A new run at the same place starts at once.
    /// (Not in a broadcast without a rewind buffer: what is queued is all there is of this place, and the short wait is the lesser harm.)
    private var soundIsElsewhere: Bool {
        guard clockLeftSound || soundWasDropped, !demuxer.readsOnlyForward, let feeder = session?.audioFeeder else { return false }
        return soundWasDropped || !feeder.reachedEnd || feeder.lastEnd > synchronizer.currentTime().seconds
    }

    func pause() {
        sleepResume?.wasPlaying = false
        pendingPlay = false
        isPlaying = false
        let ran = synchronizer.rate != 0
        synchronizer.rate = 0
        if ran { settleOnShownPicture() }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        cancelSteps()
        jump(to: seconds)
    }

    private func jump(to seconds: Double) {
        readsOnAtPlay = false
        let wasPlaying = isPlaying || pendingPlay
        let target = max(0, min(seconds, duration > 0 ? max(0, duration - 0.05) : seconds))
        // A seek while the Mac sleeps moves the place the wake returns to.
        sleepResume?.time = target
        seekTimer.request()
        // A seek still waiting for its first frame is not abandoned for every new request: a scrub that
        // outpaces the pipeline would otherwise restart it before anything reached the screen. Requests
        // arriving meanwhile collapse into the latest target, which runs as soon as that frame is out.
        // (Not for a run at the very beginning that has shown nothing, the one `load` began or a chosen track began again: a resumed film would show its
        // own beginning first.)
        if let flight = seekInFlight, session != nil, !flightFinished(flight), !(target > 0 && isUnseenStart(flight.session)) {
            pendingSeek = target
            pendingSeekIsOnFileClock = awaitsTimeline
            scheduleFlightCheck()
            return
        }
        pendingSeek = nil
        startSession(at: target, thenPlay: wasPlaying)
    }

    private func isUnseenStart(_ s: Session) -> Bool {
        s.startTime < 0.001 && s.videoFeeder?.enqueued == 0 && demuxer.disc == nil && !demuxer.readsOnlyForward
    }

    /// How long a seek may hold back newer requests before they run regardless, from the moment its place in the file is reached.
    private static let flightLimit: TimeInterval = 0.6

    private func flightFinished(_ flight: (started: Date, session: Session)) -> Bool {
        if flight.session !== session { return true }
        let s = flight.session
        // Still on its way: breaking it off would gain nothing (see `Session.leave`).
        guard let landed = s.landed else { return Date().timeIntervalSince(flight.started) > Self.jumpLimit }
        if Date().timeIntervalSince(landed) > Self.flightLimit { return true }
        if s.failure != nil || s.reachedEnd { return true }
        if let video = s.videoFeeder { return video.enqueued > 0 }
        return (s.audioFeeder?.enqueued ?? 1) > 0
    }

    private func scheduleFlightCheck() {
        guard !flightCheckScheduled else { return }
        flightCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { MainActor.assumeIsolated { [self] in
            self.flightCheckScheduled = false
            guard let target = self.pendingSeek else { return }
            guard let flight = self.seekInFlight, self.session != nil, !self.flightFinished(flight) else {
                self.pendingSeek = nil
                self.startSession(at: target, thenPlay: self.isPlaying || self.pendingPlay, onFileClock: self.pendingSeekIsOnFileClock)
                return
            }
            self.scheduleFlightCheck()
        } }
    }

    // MARK: - Next Frame and Previous Frame

    // One press, the next picture, whatever the rate: the run keeps the exact time of every picture it decoded (`StepTimes`), and the clock is put
    // on the one wanted. Presses are counted and served as far as the pictures are known, so a held key loses none and none runs on after it.
    // Forward the clock moves over pictures that wait in the queue. Back takes a jump, after which the run knows everything from the key picture on.

    /// The place of the picture a step back is on its way to.
    private var stepAim: Double?
    /// Steps put the clock at a place the sound renderer was not told of (Next Frame), or before the first sound of this run (Previous Frame).
    private var clockLeftSound = false
    /// Sound was taken out of its renderer to let the reading go on under a step (`makeRoomForSound`), and when.
    private var soundWasDropped = false
    private var soundDroppedAt = Date.distantPast
    private var clockMovedAt = Date.distantPast
    /// Presses not yet served: Next Frame counts up, Previous Frame down.
    private var stepsOwed = 0
    /// The jump a step back is waiting for, and the picture it was made for.
    private var stepLanding: (target: CMTime, session: Session?)?
    /// The clock was just stopped: where it stands is put right before a step goes from it.
    private var stepSettling = false
    private var stepCheckScheduled = false
    /// Since when a step has waited for a picture that did not come.
    private var stepStalledSince: Date?
    /// Far enough before a picture's start to mean the one before it: pictures are never this close together.
    private static let stepHair = CMTime(value: 1, timescale: 5_000)
    /// A step back reads from the key picture this far before its place, so that what it knows of the pictures before that place has no holes.
    private static let stepReadBack = 1.0
    /// Set for the run a step back begins.
    private var readBackForStep = 0.0
    /// How long after the clock stopped the layer is asked which picture it shows.
    private static let settleDelay = 0.05

    /// The stated length of one picture as it is shown (deinterlaced video shows one per field), for what cannot wait for the picture itself.
    private var statedStep: Double {
        let fps = (info?.primaryVideo?.frameRate ?? 0) * (videoDecoder?.deinterlaceReport.isDoubleRate == true ? 2 : 1)
        return fps > 0 ? 1 / fps : 1.0 / 30
    }

    func stepFrame(forward: Bool) {
        pause()
        // A jump of the viewer's that has not begun to read knows no pictures yet: the step moves the place it goes to.
        if stepAim == nil, stepsOwed == 0, pendingSeek != nil || nextRun != nil {
            jump(to: max(0, currentTime + (forward ? statedStep : -statedStep)))
            return
        }
        stepsOwed += forward ? 1 : -1
        // (Moving the clock takes the main thread 40 ms in a film with sound: the presses of a held Next Frame that came meanwhile are served together.)
        if stepsOwed > 0, Date().timeIntervalSince(clockMovedAt) < 0.05 { checkStepsLater() } else { runSteps() }
    }

    private func cancelSteps() {
        stepsOwed = 0
        stepLanding = nil
        stepAim = nil
        stepStalledSince = nil
        readBackForStep = 0
    }

    /// Stops the clock at `time`. A layer whose clock stands takes no more pictures than the few it was first given, also after the clock has
    /// passed them: it looks again only when the clock is told to run. So it is told to run half a minute from now, and at once to stand.
    private func moveClock(to time: CMTime) {
        synchronizer.setRate(1, time: time, atHostTime: CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 30, timescale: 1))
        synchronizer.setRate(0, time: time)
        clockMovedAt = Date()
    }

    /// The layer presents a little ahead of the clock: stopped in the middle of playing, it can show a picture the clock has not reached yet. The
    /// clock goes on to that picture, so that Save Frame, the subtitles and the next step mean the one that is seen.
    private func settleOnShownPicture() {
        guard let s = session, s.videoFeeder != nil, pendingSeek == nil, nextRun == nil else { return }
        let stopped = synchronizer.currentTime()
        stepSettling = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stepSettling = false
                if self.session === s, !self.isShutDown, !self.isPlaying, self.pendingSeek == nil, self.nextRun == nil, self.synchronizer.rate == 0,
                   self.synchronizer.currentTime() == stopped, let buffer = self.videoRenderer.displayedPixelBuffer(), let shown = s.pictures.time(shownAs: buffer),
                   shown > stopped, (shown - stopped).seconds <= Self.settleDelay {
                    self.moveClock(to: shown)
                    self.delegate?.engine(self, timeDidChange: self.currentTime)
                }
                if self.stepsOwed != 0 { self.runSteps() }
            }
        }
    }

    private func checkStepsLater() {
        guard !stepCheckScheduled else { return }
        stepCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stepCheckScheduled = false
                self.runSteps()
            }
        }
    }

    private func runSteps() {
        guard !isShutDown, !isPlaying, !pendingPlay, !reportedFailure, loaded else { cancelSteps(); return }
        guard !stepSettling else { return }   // (the settling goes on from here)
        // A run on its way has not said yet where its pictures are.
        guard pendingSeek == nil, nextRun == nil, let s = session, s.audioFeeder?.isPrimed ?? true else { checkStepsLater(); return }
        guard let feeder = s.videoFeeder else { stepWithoutPictures(); return }
        guard feeder.enqueued > 0 || s.reachedEnd else {
            if s.failure != nil { cancelSteps() } else { _ = stalled(); makeRoomForSound(s); checkStepsLater() }
            return
        }
        let pictures = s.pictures
        if let landing = stepLanding {
            stepLanding = nil
            if landing.session !== s { stepAim = nil }
            if landing.session === s {
                // The jump is there when its picture is known; the run reads on towards it until then.
                if !pictures.covers(landing.target), !feeder.reachedEnd, !stalled() { makeRoomForSound(s); stepLanding = landing; checkStepsLater(); return }
                stepAim = nil
                if let there = pictures.atOrBefore(landing.target) ?? pictures.first {
                    moveClock(to: there)
                    clockLeftSound = there.seconds < s.startTime - 0.001
                }
                stepStalledSince = nil
            }
        }
        var clock = synchronizer.currentTime()
        if stepsOwed > 0 {
            // (A film whose pictures begin after its sound shows the first one before its time.)
            let ahead = pictures.after(max(clock, pictures.first ?? clock), upTo: stepsOwed)
            if let there = ahead.last {
                stepsOwed -= ahead.count
                stepStalledSince = nil
                clockLeftSound = true
                moveClock(to: there)
                clock = there
            } else if feeder.reachedEnd || stalled() {
                stepsOwed = 0   // nothing comes after the last picture
            } else {
                makeRoomForSound(s)
            }
        } else if stepsOwed < 0 {
            if let back = pictures.back(-stepsOwed, from: clock) {
                stepsOwed += back.steps
                stepBack(to: back.time, aiming: back.time.seconds)
                return
            }
            // Nothing before the picture shown is known: a jump to a hair before it shows the one before.
            let shown = pictures.atOrBefore(clock) ?? pictures.first ?? clock
            if shown <= Self.stepHair { stepsOwed = 0 } else { stepsOwed += 1; stepBack(to: shown - Self.stepHair, aiming: shown.seconds - statedStep) }
            return
        }
        // Until the pictures up to the clock are in the layer it is asked again.
        if stepsOwed != 0 || (!feeder.reachedEnd && !pictures.isHandedOver(clock) && !stalled()) {
            moveClock(to: clock)
            checkStepsLater()
        } else {
            stepStalledSince = nil
        }
    }

    /// The next picture lies further on in the file than the sound that is read ahead (a slide, a still screen, or steps past all the queued sound): the
    /// reading stops behind the full sound queue and no further picture comes. So the sound is dropped, up to half a minute of it. (Play then begins a new
    /// run, see `soundIsElsewhere`.)
    private func makeRoomForSound(_ s: Session) {
        guard let port = audioPort, !demuxer.readsOnlyForward, s.soundBlocksThePicture, (s.audioFeeder?.lastEnd ?? 0) < synchronizer.currentTime().seconds + 30,
              let since = stepStalledSince, Date().timeIntervalSince(max(since, soundDroppedAt)) > 0.1 else { return }
        soundDroppedAt = Date()
        soundWasDropped = true
        stepStalledSince = soundDroppedAt   // (it goes on)
        Task.detached { port.flush() }   // (a sleeping speaker answers a flush after seconds)
    }

    /// Two seconds without the picture waited for: the source has no more for now.
    private func stalled() -> Bool {
        if stepStalledSince == nil { stepStalledSince = Date() }
        guard Date().timeIntervalSince(stepStalledSince!) > 2 else { return false }
        stepStalledSince = nil
        return true
    }

    private func stepBack(to target: CMTime, aiming: Double) {
        stepAim = aiming
        readBackForStep = Self.stepReadBack
        jump(to: max(0, target.seconds))
        stepLanding = (target, session)
        // (A run that could not begin at once: its session is not this one, and what is landed on is found when it is there.)
        if nextRun != nil || pendingSeek != nil { stepLanding = nil; afterNextRun(landOn: target) }
        stepStalledSince = nil
        checkStepsLater()
    }

    private func afterNextRun(landOn target: CMTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShutDown, !self.isPlaying, !self.pendingPlay else { return }
                if self.nextRun != nil || self.pendingSeek != nil { self.afterNextRun(landOn: target); return }
                self.stepLanding = (target, self.session)
                self.runSteps()
            }
        }
    }

    /// Video off, or no pictures at all: a step is a stated picture's length.
    private func stepWithoutPictures() {
        let fps = info?.primaryVideo?.frameRate ?? 0
        let to = max(0, currentTime + Double(stepsOwed) / (fps > 0 ? fps : 30))
        stepsOwed = 0
        jump(to: to)
    }

    func selectAudioTrack(_ id: String?) {
        let index = Self.streamIndex(id)
        if index != audioStreamIndex { enhancementBox.stage.forgetReachedNormalization() }
        audioStreamIndex = index
        // The renderer that failed stays failed: choosing a track after that tries a fresh one.
        let retry = lostAudioStream != nil && index != nil
        if retry { lostAudioStream = nil; recentAudioFailures = [] }
        restartWithCurrentSelection(freshRenderer: retry)
    }

    /// The picture variant of an HLS master playlist to play (a stream index), or nil for Automatic: the best one the playlist offers. The
    /// picture restarts at the current position, the way a track change does.
    func selectVideoVariant(_ index: Int?) {
        let wanted = index ?? info?.primaryVideo?.index
        guard wanted != videoStreamIndex else { return }
        videoStreamIndex = wanted
        if loaded { restartWithCurrentSelection() }   // (before the first load there is no run to restart)
    }

    /// The streams playing now (tests and statistics).
    var currentVideoStreamIndex: Int? { videoStreamIndex }
    var currentAudioStreamIndex: Int? { audioStreamIndex }
    /// The clock's rate (tests).
    var clockRate: Float { synchronizer.rate }

    func selectSubtitleTrack(_ id: String?) {
        // A stream this build cannot decode (Teletext) is listed but cannot be chosen.
        if let index = Self.streamIndex(id), info?.subtitleStreams.first(where: { $0.index == index })?.subtitleUnavailableReason != nil { return }
        let hadCaptions = captions.isSelected, previous = subtitleStreamIndex
        captions.select(id)
        subtitleStreamIndex = Self.streamIndex(id)
        stopListedSubtitles()   // (before the track is emptied: nothing of the old choice may come after)
        if !hadCaptions, !captions.isSelected {
            // None before and none now (an .srt file chosen or turned off): the engine has nothing to change.
            if previous == nil, subtitleStreamIndex == nil { delegate?.engineTracksDidChange(self); return }
            if changeSubtitlesBesideTheRun(from: previous) { return }
        }
        restartWithCurrentSelection(removingCues: true)
    }

    /// The most a subtitle packet is taken to lie ahead of its pictures in the file.
    private static let subtitlesAheadInFile = 3.0

    /// Other subtitles (or none) need no new run while a file plays. The reader of the run in use takes the new stream over from where it reads now,
    /// and a second reader brings what lies between the clock and that place, as after a jump, and then ends. False: a new run is needed, which is so for a
    /// paused film, a stream, a file still being written, a disc, and a run that is only about to begin.
    private func changeSubtitlesBesideTheRun(from previous: Int?) -> Bool {
        guard let session, nextRun == nil, isPlaying, synchronizer.rate != 0, session.failure == nil,
              demuxer.url.isFileURL, demuxer.disc == nil, demuxer.shift == nil, demuxer.growth == nil else { return false }
        // The same one again: it is there already.
        if subtitleStreamIndex == previous { delegate?.engineTracksDidChange(self); return true }
        var decoder: SubtitleDecoder?
        if let index = subtitleStreamIndex {
            guard let facts = subtitleStreamFacts[index],
                  let made = try? SubtitleDecoder(parameters: facts.parameters, timeBase: facts.timeBase, startOffsetSeconds: demuxer.startOffsetSeconds) else { return false }
            decoder = made
        }
        subtitlePreread?.cancel()
        subtitlePreread = nil
        // A new, empty list: what the old choice's readers still bring goes to the old one, which nobody looks at any more.
        let track = SubtitleTrack()
        embeddedSubtitles = track
        subtitleDecoder = decoder
        subtitlesBesideTheRun = true
        let now = currentTime
        let from = max(now, session.progress.furthest) + Self.subtitlesAheadInFile
        startSubtitleCatchUp(at: now, upTo: from)
        session.changeSubtitles(to: decoder.map { ($0, subtitleStreamIndex!, track) }, from: from, streams: activeStreamIndices)
        startSubtitleLookahead(from: now)
        delegate?.engineTracksDidChange(self)
        return true
    }

    private var activeStreamIndices: Set<Int> { Set([videoStreamIndex, audioStreamIndex, subtitleStreamIndex].compactMap { $0 }) }

    private func activateStreams() {
        subtitlesBesideTheRun = false
        demuxer.setActiveStreams(activeStreamIndices)
    }

    func shutdown() {
        EngineCensus.watch?(self, true)
        isShutDown = true
        defer { demuxer.shift?.stop() }
        followTimer?.invalidate(); followTimer = nil
        lengthSearch?.cancel()
        removeSystemObservers()
        sleepResume = nil
        // A closed engine reports nothing more and is not "playing" (the prebuffer poll may have started the clock
        // in the same turn as the close).
        delegate = nil
        pendingPlay = false
        isPlaying = false
        captions.stopAll()
        stopListedSubtitles()
        // A thread that a drive or a share keeps in a read holds everything it reads with; nothing here needs it back.
        nextRun = nil
        leaveRun(force: true)
        _ = ending?.isOver(within: 0.5)
        ending = nil
        if let timeObserver { synchronizer.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let port = audioPort {
            audioPort = nil
            // Detached: a plain task would run on the main actor, and the flush would hold it one turn later.
            Task.detached { [synchronizer = UncheckedSendable(synchronizer)] in await port.close(from: synchronizer.value) }
        }
        releaseDisplayLayer()
    }

    /// Keeps this engine's layer out of the pool (a renderer failure, or picture-in-picture holding it).
    /// Also works after the layer was already handed back (the pool then drops it).
    func markDisplayLayerTainted() {
        layerTainted = true
        if layerReleased { DisplayLayerPool.shared.discard(displayLayer) }
    }

    /// Clears the picture, takes the renderer off the clock, and hands the layer back for the next file.
    private func releaseDisplayLayer() {
        guard !layerReleased else { return }
        layerReleased = true
        let layer = displayLayer
        guard let port = videoPort else {
            // No video was ever attached: the layer is untouched.
            if !layerTainted { DisplayLayerPool.shared.recycle(layer) }
            return
        }
        videoPort = nil
        let reusable = !layerTainted
        // Counted at once, so an engine made before the clearing ends can wait for the layer instead of making a second one.
        let token = DisplayLayerPool.shared.beginRelease()
        releaseToken = token
        Task { @MainActor [synchronizer] in
            if let hook = Self.clearHook { await hook() }
            await port.flush(removingDisplayedImage: true)
            await port.detach(from: synchronizer)
            // Picture-in-picture or a failing renderer may have claimed the layer while it was being cleared.
            DisplayLayerPool.shared.endRelease(token, layer: layer, reusable: reusable && !self.layerTainted)
        }
    }

    /// Takes a renderer off the synchronizer. Removal is asynchronous; nothing waits for it.
    private func detach(_ port: VideoPort?) {
        guard let port else { return }
        Task { [synchronizer] in await port.detach(from: synchronizer) }
    }

    private func detach(_ port: AudioPort?) {
        guard let port else { return }
        Task { [synchronizer] in await port.detach(from: synchronizer) }
    }

    /// Diagnostics for `--decode-test` and the info sheet.
    var diagnostics: (videoFrames: Int, audioBuffers: Int, subtitleCues: Int, videoStatus: String, audioStatus: String) {
        refreshRendererMetrics()
        return (session?.videoFeeder?.enqueued ?? 0, session?.audioFeeder?.enqueued ?? 0, embeddedSubtitles?.count ?? 0,
         videoPort?.health.description ?? "idle", audioPort?.health.description ?? "idle")
    }

    /// Pictures decoded by VideoToolbox, by software, and how many of them were copied into a new pixel buffer on the way (nil before a decoder exists).
    var decodePathCounts: (hardware: Int, software: Int, copied: Int, decoder: String)? {
        videoDecoder.map { ($0.hardwareFrames, $0.softwareFrames, $0.copiedFrames, $0.decoderName) }
    }

    /// How often the stall monitors asked for a look at a renderer whose enqueue waited too long; a healthy renderer should need none (tests).
    var stallProbes: (video: Int, audio: Int) { (videoPort?.stallProbes ?? 0, audioPort?.stallProbes ?? 0) }

    var traceLine: String { session?.trace ?? "no session" }

    /// Clock and renderer state for the stress tool's failure reports.
    var clockStateLine: String {
        "sync rate=\(synchronizer.rate) time=\(String(format: "%.2f", synchronizer.currentTime().seconds)) playing=\(isPlaying) pendingPlay=\(pendingPlay) prebuffering=\(isPrebuffering) pendingSeek=\(pendingSeek.map { String(format: "%.2f", $0) } ?? "-") desired=\(desiredRate) delaysRate=\(synchronizer.delaysRateChangeUntilHasSufficientMediaData) video stalls probed=\(videoPort?.stallProbes ?? 0) renderer \(videoPort?.health.description ?? "no port")"
    }

    private var lastStatsSample: (time: Date, frames: Int)?
    /// Late frames for the current file; survives seeks.
    private let lateFrames = LateFrameCounter()
    /// Tests only: the sound decoder stops for `seconds` when it reaches `at`, a real shortage.
    nonisolated(unsafe) static var audioDecodeStall: (at: Double, seconds: Double)?
    /// Times the sound ran dry while playing (see AudioUnderrunCounter); survives seeks like the late-frame count.
    let audioUnderruns = AudioUnderrunCounter()
    private let rendererMetrics = RendererMetricsCache()
    /// Seek request → first video frame of the new position handed to the renderer.
    private let seekTimer = SeekTimer()
    /// Milliseconds the most recent seek took to show its first frame; nil until one has.
    var lastSeekFirstFrameMs: Double? { seekTimer.lastMilliseconds }
    /// Presentation span of the first video frame the newest session delivered (for tests and diagnostics).
    var firstFrameSpan: (start: Double, end: Double)? { seekTimer.firstFrame }

    /// Asks the system renderer for its dropped-frame count; the answer lands in the cache.
    private func refreshRendererMetrics() {
        let cache = rendererMetrics
        videoRenderer.loadVideoPerformanceMetrics { metrics in
            if let metrics { cache.store(dropped: metrics.numberOfDroppedFrames, corrupted: metrics.numberOfCorruptedFrames) }
        }
    }

    func statistics() -> PlaybackStatistics {
        var stats = PlaybackStatistics(engine: .extended)
        stats.hdr = hdrStatus
        if let v = videoDecoder, let stream = info?.streams.first(where: { $0.index == videoStreamIndex }) ?? info?.primaryVideo {
            var codec = [stream.codecDisplayName, stream.profile].compactMap { $0 }.joined(separator: " ")
            // While the run with another stream has not begun, the decoder is still the last one's.
            codec += nextRun == nil ? " · \(v.width)×\(v.height)" : " · \(stream.width)×\(stream.height)"
            if stream.frameRate > 0 { codec += String(format: " · %.2f fps", stream.frameRate) }
            stats.videoCodec = codec
            switch v.usesHardware {
            case .some(true): stats.decoder = v.passesCompressedSamples ? "System Dolby Vision decoder (hardware)" : "VideoToolbox (hardware)"
            case .some(false):
                // A count of 0 means the decoder sizes its own thread pool (libdav1d).
                let threads = v.threadCount > 0 ? " · \(v.threadCount) thread\(v.threadCount == 1 ? "" : "s")" : ""
                stats.decoder = "Software · \(v.decoderName)\(threads)"
            case .none: stats.decoder = "Starting…"
            }
            stats.hardwareDecoding = v.usesHardware
            stats.pixelFormat = v.outputPixelFormat.isEmpty ? nil : v.outputPixelFormat
            stats.deinterlacing = v.deinterlaceReport.summary
            stats.softwareConversion = v.softwareConversion?.line
            stats.softwareConversionWhy = v.softwareConversion?.why
        }
        if audioDecoder != nil, let stream = info?.audioStreams.first(where: { $0.index == audioStreamIndex }) {
            stats.audioCodec = [stream.codecDisplayName, stream.channelLayout].compactMap { $0 }.joined(separator: " · ")
            stats.audioPath = audioPathSummary()
            let facts = AudioInfo.Facts(codec: stream.codecName, displayName: stream.codecDisplayName, profile: stream.profile,
                                        channels: stream.channels, layout: stream.channelLayout, sampleRate: stream.sampleRate, bitDepth: stream.audioBitDepth,
                                        decodedBySystem: audioDecoder is DolbyPassthroughDecoder, device: chosenDeviceForStatistics)
            stats.audioInfo = AudioInfo.info(facts)
            stats.audioHandling = AudioInfo.handling(facts)
            stats.audioDownmix = downmixMode == .automatic ? nil : downmixMode.title
            stats.audioOutput = audioOutputSummary
            stats.audioDevice = audioDeviceSummary
            stats.airPlay = AirPlayActions.statisticsLine(engine: .extended, hasPicture: info?.primaryVideo != nil, externalPlaybackActive: false)
            stats.audioSpatial = audioSpatialSummary
            stats.audioNightMode = AudioEnhancementText.night(on: enhancementBox.nightMode, readout: audioEnhancementReadout, paused: !isPlaying)
            stats.audioDialogueBoost = AudioEnhancementText.dialogue(on: enhancementBox.dialogueBoost, readout: audioEnhancementReadout, paused: !isPlaying)
            stats.audioVolumeBoost = AudioEnhancementText.volumeBoost(requested: enhancementBox.volumeBoost, readout: audioEnhancementReadout, paused: !isPlaying)
        }
        if let s = session {
            let frames = s.videoFeeder?.enqueued ?? 0
            stats.framesDelivered = frames
            refreshRendererMetrics()
            stats.droppedFrames = rendererMetrics.dropped
            stats.lateFrames = lateFrames.late
            let dry = audioUnderruns.readout
            if dry.watched { stats.audioUnderruns = dry.underruns; stats.audioUnderrunSeconds = dry.seconds }
            let now = Date()
            if let last = lastStatsSample, now > last.time, frames >= last.frames {
                stats.deliveryRate = Double(frames - last.frames) / now.timeIntervalSince(last.time)
            }
            lastStatsSample = (now, frames)
            stats.buffers = s.bufferSummary
            stats.sourceWaits = sourceWaits.count
            stats.sourceWaitSeconds = sourceWaits.seconds + (standsSince.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
        }
        if let rate = info?.bitRate, rate > 0 { stats.bitRate = TimeFormatting.bitRate(rate) }
        stats.damageSkipped = demuxer.damage.summary
        stats.captions = captions.statisticsLine
        return stats
    }

    // MARK: - Decoders

    private static func streamIndex(_ id: String?) -> Int? {
        guard let id, id.hasPrefix("s:") else { return nil }
        return Int(id.dropFirst(2))
    }

    /// The decoders are being made. The player hears of the tracks before that is over and may choose another one there: what it asks for is added to
    /// `nextRun` and made in the same go (`beginNextRun`).
    private var isBuilding = false

    private func rebuildDecoders() throws {
        isBuilding = true
        defer { isBuilding = false }
        enhancementBox.resetReadout()
        videoDecoder = nil
        audioDecoder = nil
        subtitleDecoder = nil
        audioStreamFacts = nil
        let offset = demuxer.startOffsetSeconds
        baseLayerForAdjustments = pictureStage.current != nil && videoHasHDRBaseLayer
        if let v = videoStreamIndex {
            videoDecoder = try VideoDecoder(parameters: demuxer.codecParameters(v), timeBase: demuxer.timeBase(v),
                                            frameRate: demuxer.averageFrameRate(v), startOffsetSeconds: offset,
                                            hardware: options.hardwareDecoding,
                                            containerColor: info?.streams.first(where: { $0.index == v })?.hdr,
                                            deinterlace: deinterlaceSettings.mode, deinterlaceMethod: deinterlaceSettings.method,
                                            systemDolbyVision: systemDecodeAllowed && !baseLayerForAdjustments, pixelShape: PixelShape(demuxer.stream(v)))
        }
        videoDecoder?.setStereoViews(wantsStereoViews)
        if let a = audioStreamIndex {
            do {
                audioDecoder = try makeAudioDecoder(for: a, offset: offset)
                let parameters = demuxer.codecParameters(a).pointee
                audioStreamFacts = (parameters.codec_id, Int(parameters.ch_layout.nb_channels), parameters.profile)
            } catch {
                // Video without sound beats no playback at all.
                if videoDecoder == nil { throw error }
                audioStreamIndex = nil
            }
        }
        if let s = subtitleStreamIndex {
            subtitleDecoder = try? SubtitleDecoder(parameters: demuxer.codecParameters(s), timeBase: demuxer.timeBase(s), startOffsetSeconds: offset)
            if subtitleDecoder == nil { subtitleStreamIndex = nil }
        }
        captions.configure(demuxer: demuxer)
        subtitleStreamFacts = Dictionary((info?.subtitleStreams ?? []).compactMap { stream in
            SubtitleStreamFacts(demuxer: demuxer, index: stream.index).map { (stream.index, $0) }
        }, uniquingKeysWith: { first, _ in first })
        activateStreams()
        delegate?.engineTracksDidChange(self)
        // In the next turn: the player may first turn the automatic choice off, and then nothing is asked of the server.
        if demuxer.shift != nil { DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.followListedSubtitles() } } }
    }

    /// Dolby Digital / Digital Plus go to the system as compressed packets (so Apple's decoder, Atmos rendering and
    /// bitstream output can apply); everything else, and Dolby when downmixing or after a failure, is decoded to PCM.
    private func makeAudioDecoder(for index: Int, offset: Double) throws -> any AudioSampleSource {
        let parameters = demuxer.codecParameters(index)
        if DolbyPassthroughDecoder.supports(parameters.pointee.codec_id), !options.downmixToStereo, !downmixMode.forcesStereo, !enhancementBox.isActive,
           !systemAudioBroken, !pcmOnlyStreams.contains(index) {
            let dolby = DolbyPassthroughDecoder(parameters: parameters, timeBase: demuxer.timeBase(index), startOffsetSeconds: offset)
            dolby.simulateRejection = simulateSystemAudioFailure
            return dolby
        }
        return try AudioDecoder(parameters: parameters, timeBase: demuxer.timeBase(index), startOffsetSeconds: offset,
                                preferStereo: options.downmixToStereo || downmixMode.forcesStereo, matrixEncoding: downmixMode.matrixEncoding, enhancement: enhancementBox)
    }

    /// The sound stream in use, noted while nothing reads the file: a chained Ogg file is opened again at every jump, and the window asks at any time.
    private var audioStreamFacts: (codec: AVCodecID, channels: Int, profile: Int32)?

    /// "Dolby Digital Plus 5.1 · system decoder" / "… · decoded to PCM (reason)" for Dolby streams; the libavcodec
    /// description for everything else.
    private func audioPathSummary() -> String {
        guard let a = audioDecoder else { return "none" }
        if let dolby = a as? DolbyPassthroughDecoder {
            guard let format = dolby.detectedFormat else { return "Dolby audio · system decoder (waiting for the first packet)" }
            return "\(format.displayName) · system decoder"
        }
        if let facts = audioStreamFacts, DolbyPassthroughDecoder.supports(facts.codec), a.channels > 0 {
            let name = DolbyAudioFormat.displayName(codec: facts.codec == AV_CODEC_ID_AC3 ? .ac3 : .eac3, channels: facts.channels,
                                                    atmos: facts.codec == AV_CODEC_ID_EAC3 && facts.profile == 30)
            var why = ""
            if options.downmixToStereo { why = " (downmix to stereo is on)" }
            else if downmixMode.forcesStereo { why = " (\(downmixMode.title) is on)" }
            else if enhancementBox.enhancementsOn { why = " (Night Mode or Dialogue Boost is on)" }
            else if enhancementBox.isActive { why = enhancementBox.stage.isActive ? " (the equalizer, stereo mode, an audio effect or Normalize Volume is on)" : " (the volume is above 100%)" }
            else if let reason = systemAudioFallbackReason { why = " (\(reason))" }
            return "\(name) · decoded to PCM\(why)"
        }
        return "libavcodec → PCM float \(a.channels) ch · \(a.sampleRate) Hz"
    }

    private static func channelDescription(_ channels: Int32) -> String {
        channels <= 2 ? (channels == 1 ? "mono" : "stereo") : "\(channels) channels"
    }

    /// One line for `--decode-test`: which audio path is live, and whether a fallback happened.
    var audioPathReport: String {
        audioPathSummary() + " · fallback: " + (systemAudioFallbackReason ?? "none")
    }

    /// Switches Dolby audio from the system decoder to libavcodec PCM at the current position, without a visible
    /// interruption beyond the restart a seek would cause. `permanently` is for renderer failures (every Dolby
    /// stream from now on); otherwise only the current stream is moved.
    private func fallBackToPCM(reason: String, permanently: Bool, detail: String? = nil) {
        guard audioDecoder is DolbyPassthroughDecoder, permanently || audioStreamIndex.map({ !pcmOnlyStreams.contains($0) }) ?? (systemAudioFallbackReason == nil) else { return }
        NSLog("%@", "Reel: Dolby audio falls back to PCM: \(reason)" + (detail.map { " (\($0))" } ?? ""))
        systemAudioFallbackReason = reason
        if permanently { systemAudioBroken = true } else if let a = audioStreamIndex { pcmOnlyStreams.insert(a) }
        // A renderer that failed stays failed; give the PCM path a fresh one.
        restartWithCurrentSelection(freshRenderer: true)
    }

    func replaceAudioRenderer() {
        let old = audioRenderer
        let fresh = AVSampleBufferAudioRenderer()
        fresh.audioTimePitchAlgorithm = old.audioTimePitchAlgorithm
        configureAudioOutput(fresh)
        fresh.volume = old.volume
        fresh.isMuted = old.isMuted
        let wasAttached = audioAttached
        detach(audioPort)
        audioPort = nil
        audioRenderer = fresh
        if wasAttached { audioPort = makeAudioPort() }
    }

    /// Whether the audio can be restarted at the current position now (the audio stage's changes use it; AudioStageEngines.swift).
    var canRestartAudio: Bool { loaded && audioDecoder != nil && hasRun && !isShutDown }

    /// `freshRenderer`: AVSampleBufferAudioRenderer raises on a nil output device, so going back to the System Default needs a new renderer.
    /// `removingCues`: the subtitle choice changed. The store is emptied only after the old run stopped: its reader thread could otherwise
    /// put one more cue of the old choice into the emptied store (an open caption there is never ended by the new choice).
    /// `afterwards`: runs once the new decoders are there and the run has begun.
    func restartWithCurrentSelection(freshRenderer: Bool = false, removingCues: Bool = false, caller: String = #function, afterwards: (() -> Void)? = nil) {
        let time = currentTime, onFileClock = currentTimeIsOnFileClock
        // The renderer needs no waiting: the run that ends keeps its own port. What the old one still reports is no longer listened to.
        if freshRenderer, !isShutDown {
            leaveRun()
            replaceAudioRenderer()
        }
        startSession(at: time, thenPlay: isPlaying || pendingPlay, onFileClock: onFileClock,
                     changes: RunChanges(rebuildsDecoders: true, removesCues: removingCues, afterwards: afterwards.map { [$0] } ?? []), caller: caller)
    }

    // MARK: - Sessions

    private var isPrebuffering = false
    /// The newest seek that has not shown a frame yet, and the target of the latest request held back behind it.
    private var seekInFlight: (started: Date, session: Session)?
    private var pendingSeek: Double?
    /// The held-back request was made while the file still showed its own clock (see `moveOntoJoinedTimeline`).
    private var pendingSeekIsOnFileClock = false
    private var flightCheckScheduled = false

    // Between two runs. A run that is left is asked to end; its threads may need a moment for that (a server that is slow to answer, a drive that
    // does not answer at all). Nobody else may touch the file or the decoders until they are gone, so what was asked for waits in `nextRun`, and
    // later requests are added to it: one new run is started, for the last place, with every change. Meanwhile the clock stands, the time shown
    // is the new place, and Play and Pause are kept in `isPlaying` / `pendingPlay` as they are while a run fills its renderers.

    /// What else the next run needs before it can begin.
    private struct RunChanges {
        var rebuildsDecoders = false
        var removesCues = false
        var afterwards: [() -> Void] = []
    }
    private struct NextRun {
        var time: Double
        var onFileClock: Bool
        var changes: RunChanges
    }
    private var nextRun: NextRun?
    private var ending: RunEnding?
    /// The threads of a run never came back: the file is theirs for good.
    private var threadsAreStuck = false
    private let endings = DispatchQueue(label: "reel.run-ending", qos: .userInteractive)
    /// There is a run, or one is about to begin.
    private var hasRun: Bool { session != nil || nextRun != nil }

    /// How long the main thread itself waits for a run to end before it goes on and is told later. A run that stands (paused, or filling its
    /// renderers) nearly always ends within it, and the new one then begins in the same turn. One that plays with sound does not: the
    /// system takes tens of milliseconds to stop the sound, so nobody waits for that.
    nonisolated(unsafe) static var mainPatience: TimeInterval = 0.025
    /// How long the threads of a run may take to end after the read they are in was broken off; then the file is given up.
    nonisolated(unsafe) static var endingLimit: TimeInterval = 10
    /// How long a jump may take before it is broken off for a newer request.
    nonisolated(unsafe) static var jumpLimit: TimeInterval = 10
    /// Runs begun so far (tests).
    private(set) var runsStarted = 0

    /// A seek is waiting to start, or has started and not yet shown a picture (the projection view keeps its display link awake for it).
    var isSeekWaitingForItsPicture: Bool {
        if pendingSeek != nil || nextRun != nil { return true }
        guard let flight = seekInFlight, flight.session === session, flight.session.failure == nil, !flight.session.reachedEnd,
              let video = flight.session.videoFeeder else { return false }
        return video.enqueued == 0
    }

    static let audioLookBack = 1.0
    /// Sound-only files start decoding this much before a seek target: lossy codecs (MP3's bit reservoir, AAC and Vorbis overlap,
    /// Opus pre-roll) play the first frames after a cold start wrongly, and the head up to the target is trimmed anyway.
    nonisolated static let audioPreroll = 0.25

    /// Requests to start a run that arrived after `shutdown()` (a queued callback, a late play press) and were refused.
    /// The last one's origin is kept so a failure in the field names the handler.
    private(set) var lateStartAttempts = 0
    private(set) var lastLateStart: String?
    /// The same counts for every engine of the process, so a soak that opens thousands of files can report them in its end summary.
    private(set) static var lateStartTotal = 0
    private(set) static var lastLateStartEver: String?

    /// Ends the run in use and starts one at `time`, now or as soon as the old one's threads are gone. `onFileClock`: `time` was read off the file's own
    /// clock (nil: it was if the true length is not known yet).
    private func startSession(at time: Double, thenPlay: Bool, onFileClock: Bool? = nil, changes: RunChanges = RunChanges(), caller: String = #function) {
        guard !isShutDown else {
            lateStartAttempts += 1
            lastLateStart = caller
            Self.lateStartTotal += 1
            Self.lastLateStartEver = caller
            return
        }
        if thenPlay { readsOnAtPlay = false }   // a restart where it stands (a wake, another output, another track) keeps it
        leaveRun()
        guard !threadsAreStuck else { return }
        var next = nextRun ?? NextRun(time: time, onFileClock: false, changes: RunChanges())
        next.time = time
        // (The two clocks are one in a file without a jump.)
        next.onFileClock = (onFileClock ?? awaitsTimeline) && (awaitsTimeline || hasJoinedTimeline)
        next.changes.rebuildsDecoders = next.changes.rebuildsDecoders || changes.rebuildsDecoders
        next.changes.removesCues = next.changes.removesCues || changes.removesCues
        next.changes.afterwards += changes.afterwards
        nextRun = next
        watchForSlowDrive()
        pendingPlay = !reportedFailure && (thenPlay || pendingPlay)
        beginNextRun()
        // The choice is made, whenever its run begins: the menus and the window follow at once, as they do when nothing has to be waited for.
        if nextRun != nil, changes.rebuildsDecoders { delegate?.engineTracksDidChange(self) }
    }

    /// Since when the file has not answered a jump (nil: it has).
    private var waitsSince: Date?
    /// How long a jump has been waiting for its first answer (0: none is).
    var secondsWaitingForPlace: Double { waitsSince.map { Date().timeIntervalSince($0) } ?? 0 }
    /// After how long a drive that does not answer is named.
    nonisolated(unsafe) static var slowDriveNotice: TimeInterval = 3

    /// A drive that has to wake up, or does not answer: the window says what it waits for. (A network stream does so itself, PlayerModel+Network.swift.)
    private func watchForSlowDrive() {
        guard waitsSince == nil else { return }
        let since = Date()
        waitsSince = since
        // (At the end of a file that is still being written it is the writer that is waited for.)
        guard demuxer.url.isFileURL, demuxer.growth == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.slowDriveNotice) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.waitsSince == since, !self.isShutDown, !self.reportedFailure else { return }
                self.delegate?.engine(self, hdrNotice: ResilienceWording.waitingForDrive)
            }
        }
    }

    /// Begins the run that waits, unless the threads of the last one are still at work: then this is called again when they are gone.
    private func beginNextRun() {
        guard !isBuilding else { return }
        if let last = ending {
            guard last.isOver(within: last.isWatched || last.takesTime ? 0 : Self.mainPatience) else {
                last.whenOver { [weak self] in
                    guard let self, self.ending === last else { return }
                    self.beginNextRun()
                    // The place may have come later than the request for it, with no clock running to tell.
                    if !self.isShutDown, !self.reportedFailure { self.delegate?.engine(self, timeDidChange: self.currentTime) }
                }
                return
            }
            ending = nil
            if !last.endedInTime {
                // Threads are still inside a blocking read (dead network). Starting another session
                // over the same demuxer would race it; keep the interrupt raised and give up instead.
                threadsAreStuck = true
                nextRun = nil
                fail(FFmpegError(-1, "The stream stopped responding"))
                return
            }
        }
        var afterwards: [() -> Void] = []
        while let changes = nextRun?.changes, changes.rebuildsDecoders || changes.removesCues {
            nextRun?.changes = RunChanges()
            afterwards += changes.afterwards
            if changes.removesCues { embeddedSubtitles?.removeAll() }
            guard changes.rebuildsDecoders else { continue }
            do {
                try rebuildDecoders()
            } catch {
                nextRun = nil
                fail(error)
                return
            }
            if audioDecoder != nil, !audioAttached { audioPort = makeAudioPort() }
        }
        guard let next = nextRun else { return }
        nextRun = nil
        systemVideoFailures = 0
        guard !reportedFailure, !isShutDown else { return }
        beginSession(at: next.time, onFileClock: next.onFileClock)
        afterwards.forEach { $0() }
    }

    /// The threads of the last run are gone, and the file and the decoders are free.
    private func beginSession(at time: Double, onFileClock: Bool) {
        // Two runs over one demuxer would destroy each other's memory: the other one is ended first (it never comes to this: `isBuilding`).
        guard session == nil, ending == nil else {
            assertionFailure("a run began before the last one had ended")
            startSession(at: time, thenPlay: isPlaying || pendingPlay, onFileClock: onFileClock)
            return
        }
        if subtitlesBesideTheRun { activateStreams() }
        // A rewind buffer only reaches back to its start, and the live edge is its end.
        let time = demuxer.liveTimeline.map { min(max(time, $0.start), max($0.start, $0.end)) } ?? time
        pausedTime = time
        placeIsOnFileClock = onFileClock
        // Sound that plays later than the picture (a positive audio delay) belongs to source times before the target: land
        // that far earlier so those packets exist (the feeders drop what ends before the target). Capped: every second of look-back
        // is a second of pictures to decode and drop first, and the +5 s the menu offers must still resume within a second; what lies
        // further back is read by the session's audio primer on a second demuxer (no pictures to decode).
        let lookBack = max(0, time - max(readBackForStep, min(Self.audioLookBack, max(0, audioDelayBox.seconds))))
        readBackForStep = 0
        // Sound only: start a little early (before the first packet too, so a codec's priming frames decode), see `audioPreroll`.
        let preroll = videoDecoder == nil && audioDecoder != nil ? Self.audioPreroll : 0
        // On the reading thread, before its first read. Unseekable input: keep going from where the demuxer is.
        let jump: @Sendable (Demuxer) -> Void = { try? $0.seek(to: lookBack, preroll: preroll, onFileClock: onFileClock) }
        videoDecoder?.flush()
        audioDecoder?.flush()
        subtitleDecoder?.flush()
        captions.flush()
        videoPort?.flush()
        audioPort?.expectCompressedAudio(audioDecoder is DolbyPassthroughDecoder)
        // The audio renderer's flush blocks for tens of milliseconds, so the session's audio feeder does
        // it on its own task before it starts feeding. Without a feeder there is nothing to wait for.
        if audioDecoder == nil { audioPort?.flush() }
        lateFrames.reset()
        audioUnderruns.interrupt()
        // Text cues stay: playback resumes at a keyframe, and a long cue that began before it would
        // otherwise disappear (the store ignores cues it already has). Bitmap cues stay open until a
        // clear event arrives, which a seek can skip, so those start over.
        let keepsCues = info?.subtitleStreams.first(where: { $0.index == subtitleStreamIndex }).map { !$0.isBitmapSubtitle } ?? false
        // Cues still open (Teletext pages, captions in a caption track) are dropped even then: the decoder was just flushed and no longer knows
        // they are showing, so it would never end them. The pre-read and the new run bring back what is on screen at the target.
        var openSince: Double?
        if !keepsCues { embeddedSubtitles?.removeAll() } else { openSince = embeddedSubtitles?.removeOpenCues() }
        // A bitmap cue that began before the seek's keyframe is not in the packets the session reads; a second,
        // subtitle-only pass over the stretch before the target brings it back (the session skips those packets).
        // Text cues need the same pass: a long cue whose packet lies before the key picture the session lands on is in no packet the session reads
        // (the store ignores cues it already has, so the pass is harmless where the cue is there).
        let prereadBefore: Double? = time > 0 ? startSubtitlePreread(before: time, openSince: openSince) : nil
        startSubtitleLookahead(from: time)
        // With audio, repositioning the clock waits for the audio renderer to settle, which takes tens of
        // milliseconds; the audio feeder does it right after its flush (see `Session`). Stop the clock now.
        let clockTime = Session.place(time)
        if audioDecoder != nil { synchronizer.rate = 0 } else { synchronizer.setRate(0, time: clockTime) }

        // A delay above the look-back: the part of the sound the look-back cannot reach is read on a second demuxer (see `AudioPrime`).
        let delay = audioDelayBox.seconds
        let prime: Session.AudioPrime? = audioDecoder != nil && audioStreamIndex != nil && demuxer.url.isFileURL && demuxer.disc == nil && delay > Self.audioLookBack + 0.05
            && time - Self.audioLookBack > max(0, time - delay) + 0.001
            ? Session.AudioPrime(url: demuxer.url, from: max(0, time - delay), before: time - Self.audioLookBack) : nil

        if prime != nil { audioPrimersStarted += 1 }
        let s = Session(demuxer: demuxer, startTime: time, jump: jump,
                        video: videoDecoder.map { ($0, videoStreamIndex!) },
                        audio: audioDecoder.map { ($0, audioStreamIndex!) },
                        subtitle: subtitleDecoder.map { ($0, subtitleStreamIndex!, embeddedSubtitles!) },
                        captions: captions.makeFeed(track: embeddedSubtitles!, url: demuxer.url, startTime: time, videoStream: videoStreamIndex, onCues: { [weak self] in self?.captionsArrived() }),
                        subtitleArrived: { [weak self] in self?.captionsArrived() },
                        videoSink: videoPort, audioSink: audioPort,
                        clock: synchronizer, lateFrames: lateFrames, seekTimer: seekTimer, clockTime: clockTime,
                        audioDelay: audioDelayBox, subtitlesPrereadBefore: prereadBefore, audioPrime: prime, picture: pictureStage, projectionRing: projectionRing)
        session = s
        clockLeftSound = false
        soundWasDropped = false
        runsStarted += 1
        s.onFirstRead = { [weak self, weak s] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let s, self.session === s else { return }
                    self.waitsSince = nil
                    if self.info?.isRawPictures == true { self.sayWhenThePlaceIsFar(generation: self.prebufferGeneration) }
                    if self.joinsTimelineLater { self.moveOntoJoinedTimeline() }
                }
            }
        }
        // An output that takes longer to flush than the prebuffer waits stops the clock after it was started: start it again.
        s.afterLateFlush = { [weak self, weak s] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let s, self.session === s, self.isPlaying, !self.isPrebuffering, self.pendingSeek == nil, self.synchronizer.rate == 0 else { return }
                    self.synchronizer.rate = self.desiredRate
                }
            }
        }
        seekInFlight = (Date(), s)
        seekTimer.sessionStarted()
        s.start()
        prebuffer()
    }

    /// The times shown and the run in use are on the file's own clock, from before its true length was known.
    private var placeIsOnFileClock = false
    private var currentTimeIsOnFileClock: Bool { pendingSeek != nil ? pendingSeekIsOnFileClock : nextRun?.onFileClock ?? placeIsOnFileClock }
    /// The true length became known while no run had come to its place yet.
    private var joinsTimelineLater = false

    /// The file's clock jumps, and it has been read through now: the place being played moves to where it lies on the joined timeline. Where that is can only be
    /// told from a run that has read something, so a run that is still on its way is waited for.
    private func moveOntoJoinedTimeline() {
        guard !isShutDown, hasJoinedTimeline else { return }
        joinsTimelineLater = nextRun != nil || session?.hasRead == false
        // (A jump that waits behind this run may have been asked for on the joined timeline already.)
        guard !joinsTimelineLater, pendingSeek == nil || pendingSeekIsOnFileClock else { return }
        if let here = demuxer.joinedTime(of: currentTime) { startSession(at: here, thenPlay: isPlaying || pendingPlay, onFileClock: false) }
        delegate?.engine(self, timeDidChange: currentTime)
    }

    /// The bitmap subtitle pre-read of the current session; cancelled whenever the session ends.
    private var subtitlePreread: Task<Void, Never>?

    /// How many seconds ahead of the clock the viewer needs cues (text and bitmap alike): a negative subtitle delay shows a cue that long
    /// before its time, which is before the session's own reader gets to it (it reads a second or two ahead of the
    /// clock). The player sets this from the delay; zero means nothing extra is read.
    var subtitleLookahead = 0.0 {
        didSet {
            guard abs(subtitleLookahead - oldValue) > 0.001, loaded, session != nil, !isShutDown else { return }
            startSubtitleLookahead(from: currentTime)
        }
    }
    private var subtitleLookaheadTask: Task<Void, Never>?
    private let playhead = PlayheadBox()

    /// The address a second demuxer reads subtitles from: the file, or the playing disc title by its number (the address alone
    /// may stand for the menu). nil for what gets no second reader: a stream, a menu, a disc in a drive.
    var secondSubtitleReaderURL: URL? {
        guard demuxer.url.isFileURL else { return nil }
        guard let disc = demuxer.disc else { return demuxer.url }
        if disc.source.isInDrive { return nil }
        if let dvd = disc as? DVDStream, dvd.titleNumber == 0 { return nil }
        return DiscSelection.url(demuxer.url, choosing: disc.layout.title.id)
    }

    /// Reads the selected text subtitle track on a second demuxer from `time` on, staying `subtitleLookahead` seconds
    /// (plus a margin) ahead of the clock, so cues a negative delay pulls forward are in the store when their moment comes.
    /// Local files only, like the pre-read; the store ignores cues it already has, so the session's own reader overlapping it is harmless.
    private func startSubtitleLookahead(from time: Double) {
        subtitleLookaheadTask?.cancel()
        subtitleLookaheadTask = nil
        self.playhead.set(time)
        if let track = embeddedSubtitles, captions.updateLookahead(url: demuxer.url, from: time, lead: subtitleLookahead, playhead: self.playhead, track: track) { return }
        guard subtitleLookahead > 0.05, let index = subtitleStreamIndex, let track = embeddedSubtitles, let url = secondSubtitleReaderURL,
              info?.subtitleStreams.contains(where: { $0.index == index }) == true else { return }
        let lead = min(subtitleLookahead, 60), playhead = playhead
        playhead.set(time)
        subtitleLookaheadTask = Task.detached(priority: .utility) { [track] in
            await SubtitleLookahead.run(url: url, stream: index, from: time, lead: lead, playhead: playhead, into: track)
        }
    }
    /// How far before the target the pre-read looks for cues that are still showing there.
    nonisolated private static let subtitlePrereadSpan = 30.0

    /// Starts the pre-read when the file is local and a subtitle stream is selected; returns the time the session may
    /// skip subtitle packets before (nil when there is no pre-read, so the session reads everything itself).
    /// `openSince`: when a page nothing had ended yet started. The pre-read goes back to it, so one older than the usual span is found again.
    private func startSubtitlePreread(before time: Double, openSince: Double? = nil) -> Double? {
        guard let index = subtitleStreamIndex, let track = embeddedSubtitles, let url = secondSubtitleReaderURL else { return nil }
        let notify: @Sendable () -> Void = { [weak self] in self?.captionsArrived() }
        let since = openSince.map { $0 - 10 } ?? time
        let from = max(0, since < time - SubtitlePreread.openPageSeconds ? time - Self.subtitlePrereadSpan : min(since, time - Self.subtitlePrereadSpan))
        subtitlePreread = Task.detached(priority: .utility) { [track] in
            // A read that goes on for long (to the next line of the track) is broken off with the task.
            let interrupt = IOInterruptToken()
            let cues = await withTaskCancellationHandler {
                SubtitlePreread.cues(url: url, stream: index, from: from, to: time, interrupt: interrupt)
            } onCancel: { interrupt.cancel() }
            guard !cues.isEmpty, !Task.isCancelled else { return }
            // Added on the main actor, which also cancels the task and clears the track, so a stale pass cannot land late.
            await MainActor.run { if !Task.isCancelled { track.add(cues); notify() } }
        }
        return time
    }

    /// How far before the clock the first reading of `startSubtitleCatchUp` begins.
    nonisolated private static let subtitlesJustBegun = 2.0

    /// The second reader of a choice made while playing: what lies between the clock and `end`, where the run's own reader takes over. The lines of this
    /// moment and those to come are handed on as each is read (a slow share gives the rest of the stretch later); then what began longer ago.
    private func startSubtitleCatchUp(at now: Double, upTo end: Double) {
        guard let index = subtitleStreamIndex, let track = embeddedSubtitles, let url = secondSubtitleReaderURL else { return }
        let notify: @Sendable () -> Void = { [weak self] in self?.captionsArrived() }
        let near = max(0, now - Self.subtitlesJustBegun), far = max(0, now - Self.subtitlePrereadSpan)
        // What ends the last picture of a stretch comes with the next one, which the list takes in any order: nothing is read for it here.
        let settle: Double? = info?.subtitleStreams.first(where: { $0.index == index })?.isBitmapSubtitle == true ? 0 : nil
        let playhead = playhead, lead = subtitleLookahead
        subtitlePreread = Task.detached(priority: .utility) { [track] in
            let interrupt = IOInterruptToken()
            await withTaskCancellationHandler {
                // (The token is marked at once when the task is cancelled, on the main thread too: nothing of an old choice or place lands late.)
                let first = SubtitlePreread.cues(url: url, stream: index, from: near, to: end, settle: settle, interrupt: interrupt, shownAt: { playhead.value + lead }) { cues in
                    DispatchQueue.main.async { if !interrupt.isCancelled { track.add(cues); notify() } }
                }
                guard near > far, !Task.isCancelled else { return }
                var earlier = SubtitlePreread.cues(url: url, stream: index, from: far, to: near, settle: settle, interrupt: interrupt)
                // A picture still open here was ended by whatever came next, which the first reading has.
                if let next = first.first, !earlier.isEmpty { earlier.append(.clear(at: next.start)) }
                let found = earlier
                await MainActor.run { if !Task.isCancelled, !found.isEmpty { track.add(found); notify() } }
            } onCancel: { interrupt.cancel() }
        }
    }

    /// Asks the run in use to end; does not wait for it. `force`: also breaks off a jump under way (the file is being closed).
    private func leaveRun(force: Bool = false) {
        captions.stopLookahead()
        subtitlePreread?.cancel()
        subtitlePreread = nil
        subtitleLookaheadTask?.cancel()
        subtitleLookaheadTask = nil
        if let session {
            pausedTime = currentTime
            session.leave(force: force)
            seekTimer.sessionLeft()
            ending = RunEnding(session, takesTime: audioDecoder != nil && synchronizer.rate != 0, limit: Self.endingLimit, jumpLimit: Self.jumpLimit, on: endings)
        } else if force {
            ending?.session.leave(force: true)
        }
        session = nil
        seekInFlight = nil
        pendingSeek = nil
        prebufferGeneration += 1
        isPrebuffering = false
        emptyTicks = 0
        standIsOver()
    }

    /// The decoder of a bare picture stream is on its way to the place of a jump (HybridEngine+Length.swift).
    var isFindingPlace: Bool { isPrebuffering && standsSince == nil && info?.isRawPictures == true }

    private func sayWhenThePlaceIsFar(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.slowDriveNotice) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.prebufferGeneration == generation, self.isFindingPlace, !self.isShutDown, !self.reportedFailure else { return }
                self.delegate?.engine(self, hdrNotice: Self.findingPlace)
            }
        }
    }

    // MARK: - Waiting for the drive or the server in the middle of a film

    /// The clock stands because what was read ahead is used up and the file has not answered (nil: it does not stand for that).
    private var standsSince: TimeInterval?
    var isWaitingForSource: Bool { standsSince != nil }
    /// How often that happened with this file, and for how long in all (statistics).
    private(set) var sourceWaits = (count: 0, seconds: 0.0)
    private var lastStandEnded = -TimeInterval.infinity
    /// Seconds that only go forward: the Mac's clock can be set back, and then a film stood.
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Clock ticks in a row that found nothing left.
    private var emptyTicks = 0
    /// How much of the film has to be read before it goes on (or as much as is read ahead at all, about two seconds). When it stands again soon, the server is slower
    /// than the film: then it takes all there is room for and stands for half a second at least, for a few stops of seconds and not many short ones.
    private var secondsToGoOn: Double { standsAgain ? 3 : 1 }
    private static let leastStand = 0.5
    private var standsAgain: Bool { standsSince.map { $0 - lastStandEnded < 10 } ?? false }

    /// A live stream that is kept for rewinding is waited for like a film on a slow drive: a clock that ran on while the server stood would pass everything that
    /// comes after, and sound and picture would stay away for good. (Only where the stream says when its pictures belong: see `TimeShiftBuffer.hasTimes`.) The viewer is then as far behind as the server stood, and Go to Live brings them back (a camera
    /// is brought back at once, `catchesUpAfterWaits`). Without the buffer there is no way back, so there the clock keeps up with what is made (a camera, a
    /// channel); only a station, which is just sound, is waited for. A disc's menu waits for the viewer. A download or a recording is waited for as long as its
    /// writer goes on, and everything else is the same film a moment later.
    private var canWaitForSource: Bool {
        if let shift = demuxer.shift { return shift.hasTimes }
        if let growth = demuxer.growth { return !growth.source.isFinished }
        if let dvd = demuxer.disc as? DVDStream { return dvd.titleNumber != 0 && !dvd.menuState.still }
        if demuxer.url.isFileURL { return demuxer.url.pathExtension.lowercased() != "sdp" }
        // (A station: sound alone, where being a few seconds behind harms nobody and silence does.)
        if videoDecoder == nil, demuxer.network?.isStation == true { return true }
        return demuxer.network?.isLive != true && duration > 0
    }

    /// A camera, a multicast, and everything opened for low latency is watched for what happens now: better a hole than being behind. After a wait, what came
    /// all at once meanwhile is skipped.
    private var catchesUpAfterWaits: Bool {
        guard demuxer.shift != nil, let network = demuxer.network else { return false }
        return network.cacheMode == .lowLatency || network.isCamera
    }

    /// Looks a moment after a wait (a burst takes that long to be read) whether much more is there than the wait was for.
    private func catchUpAfterWait() {
        let generation = prebufferGeneration, cushion = secondsToGoOn
        // It stood again right after it had skipped: this source sends a lot at once and then nothing for a while (a list of long pieces, or a server that makes
        // one stream of such a list). Skipped to the very end each time, it would play half a second of every piece and stand for the rest. So that much is left.
        if let since = standsSince, since - lastCatchUp < keptAtCatchUp + 2 {
            keptAtCatchUp = min(10, keptAtCatchUp + Self.uptime - since)
            return
        }
        if Self.uptime - lastCatchUp > 60 { keptAtCatchUp = 0.5 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.prebufferGeneration == generation, self.isPlaying, !self.isShutDown, let shift = self.demuxer.shift, let end = self.demuxer.liveTimeline?.end else { return }
                // (A list whose rhythm is not known yet is not skipped in.)
                guard !shift.comesInPieces || shift.usualWait > 0 else { return }
                let left = max(self.keptAtCatchUp, shift.usualWait > 0 ? shift.usualWait + 0.5 : 0)
                guard end - self.currentTime > max(cushion, left) + Self.backlogSkipped else { return }
                self.lastCatchUp = Self.uptime
                self.seek(to: end - left)
            }
        }
    }
    /// When it last skipped, and how much it leaves before the end.
    private var lastCatchUp = -TimeInterval.infinity, keptAtCatchUp = 0.5
    /// How much more than the wait was for counts as a backlog worth skipping.
    static let backlogSkipped = 1.5

    /// How long before the end of what is queued the clock stops: the two ticks it takes to be sure, and a little, so that nothing is cut.
    private var standMargin: Double { (0.08 + 2 / (info?.isAudioOnly == true ? Double(MusicClock.audioOnlyRate) : 30)) * max(1, Double(desiredRate)) }

    /// The reader waits, and what it had read ahead is used up. Everything has been handed over already at the known end of the file (which a growing one does not have).
    private func hasRunDry(_ s: Session, at time: Double) -> Bool {
        s.progress.isWaiting && s.isEmpty(before: time + standMargin) && canWaitForSource
            && (demuxer.growth != nil || demuxer.shift != nil || !(duration > 0 && s.lastSampleEnd >= duration - 0.1))
    }

    /// Stops the clock until enough is there again. It is the state a run is in while it fills its renderers for the first time, so Pause, Play, a jump, another
    /// speed and the Mac's sleep do here what they do there.
    private func waitForSource() {
        emptyTicks = 0
        standsSince = Self.uptime
        sourceWaits.count += 1
        synchronizer.rate = 0
        pendingPlay = true
        audioUnderruns.interrupt()
        watchForSlowDrive()
        prebuffer(again: true)
    }

    private func standIsOver() {
        guard let since = standsSince else { return }
        sourceWaits.seconds += Self.uptime - since
        standsSince = nil
        lastStandEnded = Self.uptime
    }

    /// Enough was read, and has reached the renderers. `settled`: since when only the decoders are waited for.
    private func canGoOn(_ s: Session, settled: inout TimeInterval?) -> Bool {
        let clock = synchronizer.currentTime().seconds, rate = Double(desiredRate)
        guard s.hasReadOn(to: clock + secondsToGoOn * rate), !(s.progress.isWaiting && s.isEmpty(before: clock + standMargin)) else { settled = nil; return false }
        if standsAgain, let since = standsSince, Self.uptime - since < Self.leastStand { return false }
        let from = settled ?? Self.uptime
        settled = from
        return s.isFilled(to: clock + standMargin + 0.1 * rate) || Self.uptime - from > 1.5
    }

    /// Lets the renderers fill before the clock starts, so the first frames are not late. `again`: in the middle of a run, where the clock stopped.
    private func prebuffer(again: Bool = false) {
        prebufferGeneration += 1
        let generation = prebufferGeneration
        isPrebuffering = true
        var settled: TimeInterval?, told = -TimeInterval.infinity

        func poll() {
            guard generation == prebufferGeneration, let s = session else { return }
            if let reason = s.audioFallbackReason {
                fallBackToPCM(reason: reason, permanently: false)
                return
            }
            let videoReady = videoDecoder == nil || s.hasEnoughQueued(s.videoFeeder)
            // The audio renderer still holds the old position's buffers until its feeder has flushed it.
            // Where a film's file has no sound (the sound has ended, or has not begun), none is waited for: the reader is past that stretch.
            let at = s.startTime - audioDelayBox.seconds
            let silent = videoDecoder != nil && s.audioCoverage.isSilent(from: at, to: at + 0.5)
            let audioReady = audioDecoder == nil || (s.audioFeeder?.isPrimed ?? true) && (silent || s.hasEnoughQueued(s.audioFeeder))
            // The wait has a limit, counted from the first answer: the jump, and the read after it (in a file with an index only that one asks the drive),
            // take as long as the drive or the server needs. A clock that ran meanwhile would leave out what the viewer jumped to.
            // (A bare picture stream has no index: the decoder works its way there from the top, and that is no slow drive.)
            let overdue = info?.isRawPictures != true && s.firstRead.map { Date().timeIntervalSince($0) > 1.5 } ?? false
            // (A disc that comes to a picture it holds has nothing more to give until the viewer, or its time, goes on.)
            if again ? canGoOn(s, settled: &settled) || !canWaitForSource || s.failure != nil : (videoReady && audioReady) || overdue || s.failure != nil {
                isPrebuffering = false
                if again {
                    if catchesUpAfterWaits, pendingPlay { catchUpAfterWait() }
                    waitsSince = nil; standIsOver()
                }
                if let failure = s.failure { fail(failure) }
                else if let nothing = noPlayableMedia(in: s) { fail(nothing) }
                if pendingPlay {
                    pendingPlay = false
                    synchronizer.rate = desiredRate
                    isPlaying = true
                }
                return
            }
            // No clock runs to tell the player: what follows this song waits too, and the Now Playing card stands.
            if again, Self.uptime - told > 0.25 { told = Self.uptime; delegate?.engine(self, timeDidChange: currentTime) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { MainActor.assumeIsolated { poll() } }
        }
        poll()
    }

    /// Captions reached the track while no clock runs (a pause, or a run that still fills its renderers): look again at the cues for this moment, as a clock tick would.
    nonisolated func captionsArrived() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                // (A film that is to play but waits, as right after a jump, has no tick either: a pause in that moment would leave the line out for good.)
                guard let self, !self.isPlaying || self.synchronizer.rate == 0, self.session != nil else { return }
                self.delegate?.engine(self, timeDidChange: self.pendingSeek ?? self.playhead.value)
            }
        }
    }

    private func tick(_ time: CMTime) {
        // While a held-back seek waits its turn, the clock still shows the previous one.
        let seconds = pendingSeek ?? nextRun?.time ?? (session.flatMap { $0.audioFeeder?.isPrimed ?? true ? nil : $0.position } ?? max(0, time.seconds))
        playhead.set(seconds)
        // The rewind buffer dropped the place being read while the player was paused: start again at its oldest picture.
        // (A run on its way to another place has not begun to read there: the old place may be gone, the new one is not.)
        if pendingSeek == nil, let s = session, s.landed != nil, demuxer.shift?.takeCursorLost() == true, let start = demuxer.liveTimeline?.start { seek(to: start) }
        delegate?.engine(self, timeDidChange: seconds)
        if !hdrNoticeSent, diagnostics.videoFrames > 0 {
            hdrNoticeSent = true
            if let text = DolbyVisionNotice.text(for: hdrStatus.dynamic) { delegate?.engine(self, hdrNotice: text) }
        }
        guard pendingSeek == nil, let s = session, isPlaying else { audioUnderruns.interrupt(); return }
        // Sound that ran dry while the clock runs: the clock is past the end of everything handed to the audio renderer, and the sound is not over.
        if audioDecoder != nil, let feeder = s.audioFeeder {
            // The coverage is in file times; the clock and the queued end have the audio delay in them.
            let delay = audioDelayBox.seconds
            audioUnderruns.look(clock: time.seconds, queuedEnd: feeder.lastEnd,
                                eligible: !isPrebuffering && synchronizer.rate > 0 && feeder.isPrimed && feeder.enqueued > 0 && !feeder.reachedEnd,
                                dry: { s.audioCoverage.missing(from: $0 - delay, to: $1 - delay) })
        }
        if let reason = s.audioFallbackReason {
            fallBackToPCM(reason: reason, permanently: false)
            return
        }
        if let failure = s.failure, !reportedFailure { fail(failure) }
        // Twice in a row: a reader that is only just in time is not waiting.
        emptyTicks = synchronizer.rate > 0 && !isPrebuffering && !reportedFailure && s.audioFeeder?.isPrimed ?? true && hasRunDry(s, at: time.seconds) ? emptyTicks + 1 : 0
        if emptyTicks > 1 { waitForSource(); return }
        // Sound only: the last buffer plays out in full (picture needs the margin; a cut at the end of a track is a click).
        if !reportedFailure, s.reachedEnd, seconds >= s.lastSampleEnd - (videoDecoder == nil ? 0.001 : 0.03) {
            isPlaying = false
            synchronizer.rate = 0
            pausedTime = duration > 0 ? duration : seconds
            delegate?.engineDidReachEnd(self)
        }
    }

    /// Set once any picture or sound has reached a renderer; a file that never delivers one is reported, a seek past the end of a
    /// cut-short file is not.
    private var deliveredMediaOnce = false

    /// A file whose first run ended without a single picture or sound packet (headers and no media: a download cut off early).
    private func noPlayableMedia(in s: Session) -> Error? {
        if (s.videoFeeder?.enqueued ?? 0) + (s.audioFeeder?.enqueued ?? 0) > 0 { deliveredMediaOnce = true }
        // Only a run from the very start counts: a run begun part way (a seek, a hand-over from the system player) may just be past the end.
        guard !deliveredMediaOnce, s.videoFeeder != nil || s.audioFeeder != nil, s.startTime < 0.5, s.reachedEnd, s.failure == nil else { return nil }
        return PlainFailure(ResilienceWording.nothingToPlay)
    }

    // MARK: - Gapless hand-over (Music/PlayerModel+MusicQueue.swift)

    /// The first run is buffered and the engine can start at an exact moment (a prepared next track).
    var canStartAtHostTime: Bool {
        guard loaded, !isShutDown, !reportedFailure, !isPrebuffering, let s = session else { return false }
        return (s.audioFeeder?.isPrimed ?? false) && s.hasEnoughQueued(s.audioFeeder)
    }

    /// When the last queued sample of the sound ends, on the host clock; nil until the whole file is queued.
    func audioEndHostTime() -> CMTime? {
        guard let s = session, s.reachedEnd, s.lastSampleEnd > 0 else { return nil }
        let end = CMTime(seconds: s.lastSampleEnd, preferredTimescale: 90_000)
        let host = CMSyncConvertTime(end, from: synchronizer.timebase, to: CMClockGetHostTimeClock())
        return host.isNumeric ? host : nil
    }

    /// Starts the buffered run at `host` on the host clock (its first sample plays exactly then).
    func startPlaying(atHostTime host: CMTime) {
        guard loaded, !isShutDown else { return }
        pendingPlay = false
        synchronizer.setRate(desiredRate, time: synchronizer.currentTime(), atHostTime: host)
        isPlaying = true
    }

    private func fail(_ error: Error) {
        guard !reportedFailure else { return }
        reportedFailure = true
        pause()
        delegate?.engine(self, didFail: error)
    }

    private func makeVideoPort() -> VideoPort {
        let port = VideoPort(synchronizer: synchronizer, renderer: videoRenderer) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.markDisplayLayerTainted()   // a failed renderer is not reused for another file
                // The system Dolby Vision decoder refusing the stream is not the file failing: decode it ourselves.
                if self.videoDecoder?.passesCompressedSamples == true {
                    self.fallBackToDecodedVideo(reason: "the system decoder stopped: \(error.localizedDescription)")
                } else {
                    self.fail(error)
                }
            }
        }
        port.onDecodeFailure = { [weak self] errors in
            Task { @MainActor in self?.systemVideoDecodeFailed(errors) }
        }
        let identity = ObjectIdentifier(port)
        port.onRequiresFlush = { [weak self] in
            Task { @MainActor in
                guard let self, let current = self.videoPort, identity == ObjectIdentifier(current) else { return }
                self.handleVideoRendererRequiresFlush()
            }
        }
        return port
    }

    /// Decode failures the system reported. On the system Dolby Vision path a few of them mean it cannot take this stream
    /// (the usual cause is a Dolby Vision configuration with no RPU in the bitstream): hand the video to libavcodec instead.
    private func systemVideoDecodeFailed(_ errors: [Error]) {
        guard let decoder = videoDecoder, decoder.passesCompressedSamples else { return }
        decoder.noteSystemDecodeFailures(errors.count)
        systemVideoFailures += errors.count
        if systemVideoFailures >= 3 {
            fallBackToDecodedVideo(reason: "the system Dolby Vision decoder rejected the stream (\(errors.first.map { ($0 as NSError).localizedFailureReason ?? $0.localizedDescription } ?? "decode failure"))")
        }
    }

    /// Moves a Dolby Vision stream from the system decoder to libavcodec at the current position, like `fallBackToPCM` does for audio.
    private func fallBackToDecodedVideo(reason: String) {
        guard videoDecoder?.passesCompressedSamples == true, !systemVideoBroken else { return }
        NSLog("%@", "Reel: Dolby Vision video falls back to libavcodec: \(reason)")
        systemVideoBroken = true
        systemVideoFallbackReason = "fell back to libavcodec: \(reason)"
        restartWithCurrentSelection { [weak self] in
            guard let self, let text = DolbyVisionNotice.text(for: self.hdrStatus.dynamic) else { return }
            self.delegate?.engine(self, hdrNotice: text)
        }
    }

    /// Attaches the audio renderer. A failure, or automatic flushes that keep repeating, moves Dolby audio to PCM.
    /// Reports from a renderer that has since been replaced are ignored.
    private func makeAudioPort() -> AudioPort {
        let renderer = audioRenderer
        let identity = ObjectIdentifier(renderer)
        let port = AudioPort(synchronizer: synchronizer, renderer: renderer, onFailure: { [weak self] error in
            Task { @MainActor in
                guard let self, identity == ObjectIdentifier(self.audioRenderer) else { return }
                self.audioRendererFailed(error)
            }
        }, onAutomaticFlush: { [weak self] in
            Task { @MainActor in
                guard let self, identity == ObjectIdentifier(self.audioRenderer) else { return }
                self.handleAudioRendererFlushed(at: nil)
            }
        })
        port.onOutputConfigurationChange = { [weak self] in
            Task { @MainActor in
                guard let self, identity == ObjectIdentifier(self.audioRenderer) else { return }
                self.handleAudioOutputConfigurationChanged()
            }
        }
        return port
    }

    /// Test hook: what a route change does to the renderer. The system drops what was queued and posts the event.
    func simulateAutomaticAudioFlush() {
        audioPort?.flush()
        handleAudioRendererFlushed(at: nil)
    }

    /// The system threw away what the audio renderer had queued (a route change, a rate change): `time` is the first
    /// timestamp it dropped, when it said. Public to tests, like the other `handle…` entry points below.
    func handleAudioRendererFlushed(at time: Double?) {
        let now = Date()
        recentAutomaticFlushes = recentAutomaticFlushes.filter { now.timeIntervalSince($0) < 10 } + [now]
        if audioDecoder is DolbyPassthroughDecoder {
            if recentAutomaticFlushes.count >= 3 {
                recentAutomaticFlushes.removeAll()
                fallBackToPCM(reason: "system renderer kept restarting", permanently: true)
                return
            }
        } else if recentAutomaticFlushes.count > 5 {
            // A renderer that flushes again and again (a flapping route) is left alone rather than restarted in a loop.
            return
        }
        // The renderer threw away what it had queued, which reaches seconds ahead of the clock; the sound would resume
        // only after that stretch. Starting the run again at the clock puts the sound back where the picture is.
        guard loaded, session != nil, audioDecoder != nil, !reportedFailure else { return }
        restartWithCurrentSelection()
    }

    // MARK: - Sleep, wake, display and route changes
    //
    // The renderers lose their place when the Mac sleeps, the output device changes or the system resets a decoder, and
    // the clock keeps no promise across any of those. Every response is the same move: stop the run, flush the
    // renderers, and start again at the position the viewer was at, so picture and sound begin together. Each one is a
    // plain method (the observers below only call them) so tests can drive them without a real sleep.

    /// What to do when the Mac wakes: whether it was playing, and where. Nil while awake.
    private var sleepResume: (wasPlaying: Bool, time: Double)?
    private var screenObserver: NSObjectProtocol?
    private var workspaceListener: UUID?
    private var lastResync = Date.distantPast
    private var recentVideoFlushRequests: [Date] = []

    private func installSystemObservers() {
        guard workspaceListener == nil else { return }
        // Sleep and wake come through the shared hub (see WorkspaceEventHub: a per-engine NSWorkspace observer leaks an
        // IOKit registration for every file opened).
        workspaceListener = WorkspaceEventHub.shared.add(
            willSleep: { [weak self] in self?.handleSystemWillSleep() },
            didWake: { [weak self] in self?.handleSystemDidWake() })
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenParametersChanged() }
        }
    }

    private func removeSystemObservers() {
        if let workspaceListener { WorkspaceEventHub.shared.remove(workspaceListener) }
        workspaceListener = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
    }

    /// Whether this engine is currently listening for sleep and wake (tests).
    var listensForSystemEvents: Bool { workspaceListener != nil }
    /// The Mac went to sleep with this engine loaded, and the wake has not come yet (tests).
    var isAwaitingWake: Bool { sleepResume != nil }
    var willPlayAfterWake: Bool { sleepResume?.wasPlaying ?? false }
    var isAboutToPlay: Bool { pendingPlay }

    /// The Mac is going to sleep: stop the clock where it is. The renderers cannot be trusted afterwards.
    /// A film then stands until Play is pressed; music, a recording, a stream and a cast go on after the wake.
    func handleSystemWillSleep() {
        guard loaded, !isShutDown, sleepResume == nil, !reportedFailure else { return }
        let goesOn = info?.isAudioOnly == true || delegate?.engineGoesOnAfterSleep(self) == true
        let resume = (wasPlaying: goesOn && (isPlaying || pendingPlay), time: currentTime)
        pause()
        sleepResume = resume   // after pause(), which would record "paused" in it
    }

    /// The Mac woke up: flush both renderers and start again at the position it went to sleep at. Playing resumes
    /// only for what goes on (see above) or when Play was pressed meanwhile, and the first frames are on time because the run starts from a cold queue.
    func handleSystemDidWake() {
        guard let resume = sleepResume else { return }
        sleepResume = nil
        guard loaded, !isShutDown, !reportedFailure else { return }
        demuxer.growth?.source.wake()
        resync(at: resume.time, thenPlay: resume.wasPlaying)
    }

    /// The video renderer wants a flush before it decodes again. Restarts the run at the clock; repeated requests in a
    /// short time mean the renderer is unusable, so the layer is not reused and the file fails visibly instead of looping.
    func handleVideoRendererRequiresFlush() {
        guard loaded, session != nil, !reportedFailure, sleepResume == nil else { return }
        let now = Date()
        recentVideoFlushRequests = recentVideoFlushRequests.filter { now.timeIntervalSince($0) < 10 } + [now]
        if recentVideoFlushRequests.count > 3 { markDisplayLayerTainted() }
        guard recentVideoFlushRequests.count <= 6 else { return }
        guard now.timeIntervalSince(lastResync) > 0.25 else { return }
        resync(at: currentTime, thenPlay: isPlaying || pendingPlay, onFileClock: currentTimeIsOnFileClock)
    }

    /// The output hardware changed format or route; samples already queued were made for the old one. Start them again
    /// from the clock, which also configures the new hardware from the format of the first new buffer.
    func handleAudioOutputConfigurationChanged() {
        guard loaded, session != nil, audioDecoder != nil, !reportedFailure, sleepResume == nil else { return }
        guard Date().timeIntervalSince(lastResync) > 0.25 else { return }
        resync(at: currentTime, thenPlay: isPlaying || pendingPlay, onFileClock: currentTimeIsOnFileClock)
    }

    /// When the audio renderer failed lately, and the track that was given up after that (nil while there is sound).
    private var recentAudioFailures: [Date] = []
    private var lostAudioStream: Int?

    /// The Mac's list of outputs changed: sound that was given up is tried again.
    func handleAudioDevicesChanged() {
        guard loaded, !isShutDown, !reportedFailure, let index = lostAudioStream, audioStreamIndex == nil else { return }
        lostAudioStream = nil
        recentAudioFailures = []
        audioStreamIndex = index
        restartWithCurrentSelection(freshRenderer: true)
    }

    /// The window moved to another screen, or a display was added, removed or changed mode. Nothing is restarted: the
    /// layer keeps asking for the display's full range (never lowered; an SDR screen simply shows SDR) and the
    /// system re-evaluates the headroom on its own.
    func handleScreenParametersChanged() {
        EDR.requestFullRange(on: displayLayer)
    }

    private func resync(at time: Double, thenPlay: Bool, onFileClock: Bool? = nil) {
        lastResync = Date()
        startSession(at: time, thenPlay: thenPlay, onFileClock: onFileClock)
    }

    /// Internal for tests: what the port calls when the audio renderer fails.
    func audioRendererFailed(_ error: Error) {
        if audioDecoder is DolbyPassthroughDecoder {
            fallBackToPCM(reason: "system renderer rejected it", permanently: true, detail: error.localizedDescription)
            return
        }
        guard loaded, !isShutDown, !reportedFailure, audioStreamIndex != nil else { return }
        let now = Date()
        recentAudioFailures = recentAudioFailures.filter { now.timeIntervalSince($0) < 30 } + [now]
        if recentAudioFailures.count == 1 {
            NSLog("%@", "Reel: audio renderer failed: \(error.localizedDescription); trying a new one")
            restartWithCurrentSelection(freshRenderer: true)
            return
        }
        NSLog("%@", "Reel: audio renderer failed again: \(error.localizedDescription); continuing without audio")
        // A file of sound only has nothing to go on with: it must not count as finished.
        if videoStreamIndex == nil {
            fail(PlainFailure(ResilienceWording.soundOutputFailed))
            return
        }
        // Keep the picture going without sound (no output device, unsupported layout…).
        lostAudioStream = audioStreamIndex
        audioStreamIndex = nil
        detach(audioPort)
        audioPort = nil
        restartWithCurrentSelection()
        delegate?.engine(self, hdrNotice: ResilienceWording.soundStopped)
    }
}

/// A run that was asked to end, until its threads are gone. They are waited for on a queue of their own, so the main thread only waits as long as it wants to.
private final class RunEnding: @unchecked Sendable {
    let session: Session
    private let over = DispatchGroup()
    private let lock = NSLock()
    private var _endedInTime = false
    /// Someone is told when it is over (main thread only).
    private(set) var isWatched = false
    /// Its sound was playing.
    let takesTime: Bool

    init(_ session: Session, takesTime: Bool, limit: TimeInterval, jumpLimit: TimeInterval, on queue: DispatchQueue) {
        self.session = session
        self.takesTime = takesTime
        over.enter()
        queue.async { [self] in
            let ended = session.waitForEnd(limit: limit, jumpLimit: jumpLimit)
            lock.withLock { _endedInTime = ended }
            over.leave()
        }
    }

    func isOver(within seconds: TimeInterval) -> Bool { over.wait(timeout: .now() + seconds) == .success }
    /// False: the threads are still in the file (known once it is over).
    var endedInTime: Bool { lock.withLock { _endedInTime } }

    func whenOver(_ body: @escaping @MainActor () -> Void) {
        guard !isWatched else { return }
        isWatched = true
        over.notify(queue: .main) { MainActor.assumeIsolated { body() } }
    }
}

/// A copy of what a subtitle stream is, so that its decoder can be made at any time.
private final class SubtitleStreamFacts {
    let parameters: UnsafeMutablePointer<AVCodecParameters>
    let timeBase: AVRational

    init?(demuxer: Demuxer, index: Int) {
        guard index < demuxer.streamCount, let copy = avcodec_parameters_alloc() else { return nil }
        parameters = copy
        timeBase = demuxer.timeBase(index)
        guard avcodec_parameters_copy(copy, demuxer.codecParameters(index)) >= 0 else { return nil }
    }

    deinit {
        var copy: UnsafeMutablePointer<AVCodecParameters>? = parameters
        avcodec_parameters_free(&copy)
    }
}

// MARK: - Session (threads for one run between seeks)

private final class Session: @unchecked Sendable {
    private let demuxer: Demuxer
    let startTime: Double
    private let video: (decoder: VideoDecoder, index: Int)?
    private let audio: (decoder: any AudioSampleSource, index: Int)?
    /// The reading thread's own once it runs; another choice reaches it through `changeSubtitles`.
    private var subtitle: (decoder: SubtitleDecoder, index: Int, track: SubtitleTrack)?
    private var subtitleChange: (subtitle: (decoder: SubtitleDecoder, index: Int, track: SubtitleTrack)?, from: Double, streams: Set<Int>)?
    /// Closed captions in the video packets, parsed on the reader thread (nil unless a caption channel is selected).
    private let captions: CaptionFeed?
    private let videoPackets: BoundedQueue<PacketItem>?
    private let audioPackets: BoundedQueue<PacketItem>?
    private let videoSamples: BoundedQueue<SampleItem<VideoDecoder.Output>>?
    private let audioSamples: BoundedQueue<SampleItem<AudioDecoder.Output>>?
    let videoFeeder: Feeder<VideoDecoder.Output>?
    let audioFeeder: Feeder<AudioDecoder.Output>?
    /// The times of the pictures this run has decoded, for Next and Previous Frame.
    let pictures: StepTimes
    /// Where the file has sound, for the underrun count.
    let audioCoverage = AudioCoverage()
    /// How far the reading thread has come, and whether it waits.
    let progress = ReadProgress()
    private let group = DispatchGroup()
    private let clock: AVSampleBufferRenderSynchronizer
    private let clockTime: CMTime
    private let audioDelay: AudioDelayBox
    /// Subtitle packets earlier than this are left to the pre-read (nil: read them all).
    private var subtitlesPrereadBefore: Double?
    /// Called (from the reader's thread) after a subtitle stream's cues reached the track: a paused picture has no clock tick to notice them.
    private let subtitleArrived: (@Sendable () -> Void)?
    /// Sound that plays later than the picture by more than the look-back: the primer reads audio from `from` up to `before` on its
    /// own demuxer (no pictures to decode, so resuming stays as fast), the main reader drops audio before `before`.
    struct AudioPrime { let url: URL; let from: Double; let before: Double }
    private let audioPrime: AudioPrime?
    private let primePackets: BoundedQueue<PacketItem>?
    private let primeInterrupt = IOInterruptToken()
    /// Where the first audio buffer of this run was placed on the clock (after the delay); for `--decode-test` and tests.
    let audioTimes: FirstTimestamp
    private let state = NSLock()
    private var cancelled = false
    /// The jump to the place this run begins at: the first thing the reading thread does.
    private let jump: (@Sendable (Demuxer) -> Void)?
    private var _landed: Date?
    private var _firstRead: Date?
    private let jumpBegan = Date()
    private var _failure: Error?
    private var _audioFallback: String?

    init(demuxer: Demuxer, startTime: Double, jump: (@Sendable (Demuxer) -> Void)? = nil,
         video: (VideoDecoder, Int)?, audio: ((any AudioSampleSource), Int)?, subtitle: (SubtitleDecoder, Int, SubtitleTrack)?,
         captions: CaptionFeed? = nil, subtitleArrived: (@Sendable () -> Void)? = nil,
         videoSink: (any SampleSink)?, audioSink: (any SampleSink)?,
         clock: AVSampleBufferRenderSynchronizer, lateFrames: LateFrameCounter, seekTimer: SeekTimer, clockTime: CMTime,
         audioDelay: AudioDelayBox = AudioDelayBox(), subtitlesPrereadBefore: Double? = nil, audioPrime: AudioPrime? = nil, picture: PictureStage? = nil,
         projectionRing: ProjectionFrameRing? = nil) {
        projectionRing?.reset()
        let stepTimes = StepTimes()
        pictures = stepTimes
        self.jump = jump
        self.audioDelay = audioDelay
        self.audioPrime = audio != nil ? audioPrime : nil
        primePackets = audio != nil && audioPrime != nil ? BoundedQueue(capacity: 96) : nil
        self.subtitlesPrereadBefore = subtitlesPrereadBefore
        self.subtitleArrived = subtitleArrived
        let times = FirstTimestamp()
        audioTimes = times
        self.demuxer = demuxer
        self.startTime = startTime
        self.video = video.map { (decoder: $0.0, index: $0.1) }
        self.audio = audio.map { (decoder: $0.0, index: $0.1) }
        self.subtitle = subtitle.map { (decoder: $0.0, index: $0.1, track: $0.2) }
        self.captions = captions
        // Audio shifted earlier than the picture can only be queued once the demuxer has read that far ahead, so the video
        // packet queue must hold that many seconds too; otherwise it fills first, the audio never arrives, and the start
        // waits out the preroll deadline with the clock standing still (before every seek as well).
        let aheadSeconds = max(0, -audioDelay.seconds)
        let framesPerSecond = video.map { max(24, demuxer.averageFrameRate($0.1)) } ?? 24
        // Network cache ▸ Long: a network source may be read further ahead (0 for files and for the other settings).
        // (Normal reads ahead in a film only: a broadcast has nothing ahead.)
        let networkAhead = demuxer.network.map { $0.cacheMode == .long || demuxer.info.duration > 0 ? $0.cacheMode.extraReadAheadSeconds : 0 } ?? 0
        // (Ten seconds of a very fat film are too much to keep waiting: at 160 MB of pictures Normal has enough.)
        let pictureBytes = demuxer.network?.cacheMode == .normal ? Self.bytesAhead : Int.max
        // Sound can lie seconds behind its picture in the file (broadcast recordings): while it has run dry, the queue takes up to four seconds more (`needsSound`).
        let usual = 48 + Int(min(600, (aheadSeconds * framesPerSecond).rounded(.up))) + Int((networkAhead * framesPerSecond).rounded(.up))
        videoPackets = video != nil ? BoundedQueue(capacity: usual + (audio != nil ? Int(min(960, (4 * framesPerSecond).rounded(.up))) : 0), usual: usual, byteLimit: pictureBytes, fewest: 48, weight: \.bytes) : nil
        // And the sound queue while the picture for the place is still to come (`needsPicture`).
        // (As many as the sound has in that time: 50 a second is usual, DTS has 94, TrueHD 1,200. A full sound queue holds up the picture too.)
        let usualSound = 96 + Int((networkAhead * (audio.map { max(50, demuxer.packetsPerSecond($0.1)) } ?? 50)).rounded(.up))
        audioPackets = audio != nil ? BoundedQueue(capacity: usualSound + (video != nil ? Self.packetsForPicture : 0), usual: usualSound) : nil
        videoSamples = video != nil ? BoundedQueue(capacity: 5) : nil
        audioSamples = audio != nil ? BoundedQueue(capacity: 12) : nil
        videoFeeder = videoSamples.flatMap { samples in videoSink.map { sink in Feeder<VideoDecoder.Output>(sink: sink, samples: samples, label: "video", sampleBuffer: { stepTimes.stamped(picture?.apply($0.sampleBuffer) ?? $0.sampleBuffer) }, end: { $0.endTime },
                                           held: audio != nil,
                                           onEnqueue: { [unowned clock, stepTimes] frame in
                stepTimes.handedOver(frame.presentationTime)
                seekTimer.noteEnqueued(start: frame.presentationTime.seconds, end: frame.endTime.seconds)
                projectionRing?.note(frame.sampleBuffer)
                lateFrames.note(presentation: frame.presentationTime.seconds, duration: frame.duration.seconds,
                                clock: clock.currentTime().seconds, rate: clock.rate)
            }) } }
        audioFeeder = audioSamples.flatMap { samples in audioSink.map { sink in Feeder<AudioDecoder.Output>(sink: sink, samples: samples, label: "audio", sampleBuffer: { $0.sampleBuffer }, end: { $0.end },
                                              flushesFirst: true, onEnqueue: { [times] output in times.note(output.start.seconds, end: output.end.seconds) }) } }
        self.clock = clock
        self.clockTime = clockTime
    }

    /// Set before `start()`: the clock was put back to this run's start (stopped), on the audio feeder's thread.
    var afterLateFlush: (@Sendable () -> Void)?
    /// Set before `start()`: something was read from the file for the first time (or its end was), on the reading thread.
    var onFirstRead: (@Sendable () -> Void)?

    /// When the reading thread had made its jump; nil while it is on its way.
    var landed: Date? { state.lock(); defer { state.unlock() }; return _landed }
    /// When the file first gave something after the jump (or said that it is at its end).
    var firstRead: Date? { state.lock(); defer { state.unlock() }; return _firstRead }
    var hasRead: Bool { firstRead != nil }

    /// Where this run began; the clock reads there until the audio feeder has repositioned it.
    var position: Double { startTime }

    var failure: Error? {
        state.lock(); defer { state.unlock() }
        return _failure
    }

    /// Set by the audio thread when the system decoder path cannot carry this stream.
    var audioFallbackReason: String? {
        state.lock(); defer { state.unlock() }
        return _audioFallback
    }

    /// Other subtitles from the next packet read on; those before `from` are another reader's.
    func changeSubtitles(to subtitle: (SubtitleDecoder, Int, SubtitleTrack)?, from: Double, streams: Set<Int>) {
        state.lock(); defer { state.unlock() }
        subtitleChange = (subtitle.map { (decoder: $0.0, index: $0.1, track: $0.2) }, from, streams)
    }

    /// (On the reading thread.)
    private func takeSubtitleChange() {
        state.lock()
        let change = subtitleChange
        subtitleChange = nil
        state.unlock()
        guard let change else { return }
        subtitle = change.subtitle
        subtitlesPrereadBefore = change.from
        demuxer.setActiveStreams(change.streams)
    }

    private func requestAudioFallback(_ reason: String) {
        state.lock(); defer { state.unlock() }
        if _audioFallback == nil { _audioFallback = reason }
    }

    var isCancelled: Bool {
        state.lock(); defer { state.unlock() }
        return cancelled
    }

    var reachedEnd: Bool {
        (videoFeeder?.reachedEnd ?? true) && (audioFeeder?.reachedEnd ?? true)
    }

    var lastSampleEnd: Double {
        max(videoFeeder?.lastEnd ?? 0, audioFeeder?.lastEnd ?? 0)
    }

    /// The reading stands behind a full sound queue, and the picture decoder has nothing left to do.
    var soundBlocksThePicture: Bool { audioPackets?.isFull == true && videoPackets?.count == 0 && videoSamples?.count == 0 }

    var bufferSummary: String {
        var parts: [String] = []
        if let v = videoPackets, let f = videoSamples { parts.append("video \(v.count) pkts · \(f.count) frames") }
        if let a = audioPackets, let f = audioSamples { parts.append("audio \(a.count) pkts · \(f.count) buffers") }
        return parts.joined(separator: " / ")
    }

    /// One line of pipeline state for REEL_TRACE diagnostics.
    var trace: String {
        "vpk=\(videoPackets?.count ?? -1) apk=\(audioPackets?.count ?? -1) vsmp=\(videoSamples?.count ?? -1) asmp=\(audioSamples?.count ?? -1) " +
        "vfeed=\(videoFeeder?.enqueued ?? -1)/\(String(format: "%.2f", videoFeeder?.lastEnd ?? 0))/\(videoFeeder?.rendererFull ?? false) " +
        "afeed=\(audioFeeder?.enqueued ?? -1)/\(String(format: "%.2f", audioFeeder?.lastEnd ?? 0))/\(audioFeeder?.rendererFull ?? false)"
    }

    /// Seconds of media that must be queued in a renderer before the clock may start, unless the renderer is already
    /// full or the stream is over. This replaces the old renderers' `hasSufficientMediaDataForReliablePlaybackStart`;
    /// the synchronizer's own `delaysRateChangeUntilHasSufficientMediaData` stays on as the second line of defense.
    static let prerollSeconds = 0.25

    /// The clock's place for `seconds`, never before it: a clock that stands on a picture would show the one before it otherwise.
    static func place(_ seconds: Double) -> CMTime { CMTime(seconds: seconds + 0.99 / 90_000, preferredTimescale: 90_000) }

    func hasEnoughQueued<T>(_ feeder: Feeder<T>?) -> Bool {
        guard let feeder else { return true }
        return feeder.reachedEnd || feeder.rendererFull || feeder.lastEnd - startTime >= Self.prerollSeconds
    }

    private enum Supply { case there, onItsWay, empty }

    /// What there is of a track before `time` on the clock: handed over (or the file has nothing for it), still being decoded, or used up.
    private func supply(_ track: ReadProgress.Track, before time: Double) -> Supply {
        let packets = track == .picture ? videoPackets : audioPackets
        guard let packets else { return .there }
        let (over, end, samples) = track == .picture
            ? (videoFeeder.map { $0.reachedEnd || $0.rendererFull } ?? true, videoFeeder?.lastEnd ?? 0, videoSamples?.count ?? 0)
            : (audioFeeder.map { $0.reachedEnd || $0.rendererFull } ?? true, audioFeeder?.lastEnd ?? 0, audioSamples?.count ?? 0)
        if over || end >= time { return .there }
        if packets.count + samples > 0 { return .onItsWay }
        if track == .picture, progress.decoderHolds(pictureFor: time, after: end) { return .empty }
        return progress.isPast(time - (track == .sound ? audioDelay.seconds : 0), for: track) ? .there : .empty
    }

    /// The sound or the pictures end before `time`, and only the file can bring more.
    func isEmpty(before time: Double) -> Bool { supply(.sound, before: time) == .empty || supply(.picture, before: time) == .empty }
    func isFilled(to time: Double) -> Bool { supply(.sound, before: time) == .there && supply(.picture, before: time) == .there }

    /// (On the main thread only.)
    private var fullQueue = FullQueueWatch()

    /// The file was read up to what plays at `time`, or as far as it is read ahead.
    func hasReadOn(to time: Double) -> Bool {
        // While the sound is still to come the picture queue takes more than usual (`needsSound`): it is full when the reader no longer asks.
        let isFull = audioPackets?.isFull == true && !(needsPicture && progress.isWaiting) || videoPackets?.isFull == true && !(needsSound && progress.isWaiting)
        if fullQueue.look(isFull: isFull, reads: progress.reads) { return true }
        return (video == nil || progress.isPast(time, for: .picture)) && (audio == nil || progress.isPast(time - audioDelay.seconds, for: .sound))
    }

    func start() {
        if let audioFeeder {
            // The audio feeder flushes its renderer and repositions the clock first, then releases the
            // video feeder: a frame enqueued while the clock still shows the old position could be
            // discarded as late before the clock moves back to the target.
            audioFeeder.afterFlush = { [clock, clockTime, videoFeeder, afterLateFlush] in
                clock.setRate(0, time: clockTime)
                videoFeeder?.release()
                afterLateFlush?()
            }
        }
        videoFeeder?.start()
        audioFeeder?.start()
        spawn(name: "reel.reader", qos: .userInteractive) { [self] in readLoop() }
        if video != nil { spawn(name: "reel.video-decode", qos: .userInteractive) { [self] in videoLoop() } }
        if audio != nil { spawn(name: "reel.audio-decode", qos: .userInteractive) { [self] in audioLoop() } }
        if audioPrime != nil { spawn(name: "reel.audio-prime", qos: .userInteractive) { [self] in primeLoop() } }
    }

    /// Asks the threads to end, without waiting. A read is broken off. A jump under way is let finish: it ends by itself, and libavformat reads
    /// a Matroska film's index at its first jump and only then, so breaking that off would make every later jump read through the film.
    /// `force`: the file is being closed, so that is broken off too.
    func leave(force: Bool) {
        state.lock()
        cancelled = true
        if _landed != nil || force { demuxer.interrupt.cancel() }
        state.unlock()
        primeInterrupt.cancel()
        primePackets?.close()
        videoPackets?.close()
        audioPackets?.close()
        videoSamples?.close()
        audioSamples?.close()
        videoFeeder?.cancel()
        audioFeeder?.cancel()
    }

    /// Waits for the threads to end after `leave`, and stops the clock; never on the main thread. False when they are still stuck in I/O `limit` seconds after the read
    /// they were in was broken off, which for a jump is done `jumpLimit` seconds after it began.
    func waitForEnd(limit: TimeInterval, jumpLimit: TimeInterval) -> Bool {
        videoFeeder?.waitUntilStopped()
        audioFeeder?.waitUntilStopped()
        // The old sound stops here, whatever the file does. Nobody else moves the clock before this is over (`HybridEngine.play`, `rate`).
        if clock.rate != 0 { clock.rate = 0 }
        let left = landed == nil ? jumpLimit - Date().timeIntervalSince(jumpBegan) : 0
        if left <= 0 || group.wait(timeout: .now() + left) == .timedOut {
            demuxer.interrupt.cancel()
            if group.wait(timeout: .now() + limit) == .timedOut {
                NSLog("%@", "Reel: session threads did not stop in time")
                return false
            }
        }
        demuxer.interrupt.reset()
        return true
    }

    /// Makes the jump; false when the run was left meanwhile.
    private func land() -> Bool {
        if isCancelled { return false }
        jump?(demuxer)
        state.lock(); defer { state.unlock() }
        _landed = Date()
        return !cancelled
    }

    private func noteFirstRead() {
        state.lock()
        _firstRead = Date()
        state.unlock()
        onFirstRead?()
    }

    private func spawn(name: String, qos: QualityOfService, _ body: @escaping () -> Void) {
        group.enter()
        let thread = Thread { [group] in
            body()
            group.leave()
        }
        thread.name = name
        thread.qualityOfService = qos
        thread.start()
    }

    private func setFailure(_ error: Error) {
        state.lock(); defer { state.unlock() }
        if _failure == nil { _failure = error }
    }

    // MARK: Reader

    private func readLoop() {
        guard land() else { return }
        var consecutiveErrors = 0
        var failingSince = Date(), lostDrive = false
        var isFirst = true
        while !isCancelled {
            takeSubtitleChange()
            progress.asks()
            let result = demuxer.readPacket()
            if isFirst { isFirst = false; noteFirstRead() }
            switch result {
            case .packet(let packet):
                progress.answered()
                consecutiveErrors = 0
                lostDrive = false
                if let v = video, packet.streamIndex == v.index {
                    if let t = sourceSeconds(packet, stream: v.index, demuxer: demuxer) { audioCoverage.noteRead(t); progress.note(.picture, at: t) }
                    captions?.handle(packet, offset: demuxer.startOffsetSeconds, timeBase: demuxer.timeBase(v.index), isCancelled: { isCancelled })
                    if !(videoPackets?.push(.packet(packet), needsMore: { needsSound }) ?? false) { return }
                    videoBytes.wrappingAdd(Int(packet.pointer.pointee.size), ordering: .relaxed)
                } else if let a = audio, packet.streamIndex == a.index {
                    if let t = sourceSeconds(packet, stream: a.index, demuxer: demuxer) {
                        var length = FFmpeg.seconds(packet.duration, demuxer.timeBase(a.index)) ?? 0
                        // A packet holds one frame whatever the file says: MP4 has no way to write a hole but to stretch the packet before it.
                        let codec = demuxer.codecParameters(a.index).pointee
                        let frame = codec.frame_size > 0 && codec.sample_rate > 0 ? Double(codec.frame_size) / Double(codec.sample_rate) : 1
                        length = length > 0 ? min(length, frame) : min(frame, 0.05)
                        audioCoverage.noteSound(start: t, duration: length)
                        progress.note(.sound, at: t)
                    }
                    if let prime = audioPrime, let t = sourceSeconds(packet, stream: a.index, demuxer: demuxer), t < prime.before { continue }
                    let size = Int(packet.pointer.pointee.size)
                    if !(audioPackets?.push(.packet(packet), needsMore: { needsPicture }) ?? false) { return }
                    audioBytes.wrappingAdd(size, ordering: .relaxed)
                } else if let s = subtitle, packet.streamIndex == s.index {
                    if let floor = subtitlesPrereadBefore, let t = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, demuxer.timeBase(s.index)),
                       t - demuxer.startOffsetSeconds < floor { continue }
                    let cues = s.decoder.decode(packet)
                    s.track.add(cues)
                    // A positive subtitle delay can reach ten minutes back.
                    if let newest = cues.last?.start { s.track.dropPictures(endedBefore: newest - 700) }
                    if !cues.isEmpty { subtitleArrived?() }
                }
            case .endOfStream:
                captions?.finish()
                finishReading()
                return
            case .failure(let code):
                if code == REEL_AVERROR_EAGAIN { usleep(5_000); continue }
                if consecutiveErrors == 0 { failingSince = Date() }
                consecutiveErrors += 1
                demuxer.damage.addRead()
                if ResilienceWording.isDriveGone(code: code) { lostDrive = true }   // (what an MP4 answers after that looks like damage)
                if consecutiveErrors > 20 {
                    // Garbage in the middle of a file ends what can be read from it, which is the same as the file ending there:
                    // only a drive or share that went away (an I/O error) is a failure worth a message.
                    if lostDrive { setFailure(PlainFailure(ResilienceWording.driveGone)) }
                    // A server that says no has not ended the stream (Demuxer has judged a "not found" that is an end).
                    else if demuxer.network != nil, NetworkError.isRefusal(code) || code == NetworkError.unauthorized { setFailure(FFmpegError(code, "The server stopped sending")) }
                    finishReading()
                    return
                }
                // One failed read may be a share that stumbled. (A drive that takes long to say no each time is not asked twenty times.)
                if -failingSince.timeIntervalSinceNow < 10 { demuxer.readAgainAfterFailure() }
            }
        }
    }

    /// Where a packet begins on the timeline (offset applied), nil when it carries no timestamp.
    private func sourceSeconds(_ packet: Packet, stream: Int, demuxer: Demuxer) -> Double? {
        FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, demuxer.timeBase(stream)).map { $0 - demuxer.startOffsetSeconds }
    }

    /// Reads the audio from `prime.from` up to `prime.before` on a second demuxer and hands it to the audio decoder ahead of what the
    /// main reader delivers. Any failure only ends the run early (what the look-back alone would have given).
    private func primeLoop() {
        guard let prime = audioPrime, let queue = primePackets, let audio else { return }
        defer { queue.push(.endOfStream) }
        guard let reader = try? Demuxer(url: prime.url, interrupt: primeInterrupt), reader.info.audioStreams.contains(where: { $0.index == audio.index }) else { return }
        reader.joinTimeline()
        reader.setActiveStreams([audio.index])
        do { try reader.seek(to: prime.from) } catch { return }
        while !isCancelled {
            switch reader.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == audio.index else { continue }
                if let t = sourceSeconds(packet, stream: audio.index, demuxer: reader), t >= prime.before { return }
                if !queue.push(.packet(packet)) { return }
            case .endOfStream, .failure:
                return
            }
        }
    }

    static let bytesAhead = 160 << 20
    /// The most that waits in the picture queue beyond its usual length: lossless pictures are megabytes each.
    private static let bytesForSound = 128 << 20
    private let videoBytes = Atomic<Int>(0)
    /// The sound decoder has nothing to do: its next packets lie further on in the file than the picture queue reaches.
    private var needsSound: Bool { audioPackets?.count == 0 && videoBytes.load(ordering: .relaxed) < Self.bytesForSound }

    /// The most that waits in the sound queue beyond its usual length (about eight minutes of AAC), in packets and in bytes.
    private static let packetsForPicture = 24_000
    private static let bytesForPicture = 32 << 20
    /// How far the pictures given out must reach past the clock (half a second at twice the speed) before the reader stops looking for the next one.
    private static let pictureLead = 1.0
    private let audioBytes = Atomic<Int>(0)
    /// A picture goes to the layer only when the next one arrives, and the decoder may hold up to eighteen more. In a still (a screen recording, slides) those
    /// lie far further on in the file than the usual queue of sound reaches: without them the window stays at the old place after a jump, and half a second
    /// before the end of a movement for as long as the still after it lasts. A source that is only slow is not meant: its sound queue is not full.
    /// (Not a disc, whose menus go on for ever, and not a source that cannot go back, where a new run begins where the reading is by now.)
    private var needsPicture: Bool {
        guard videoPackets?.count == 0, demuxer.disc == nil, !demuxer.readsOnlyForward, let feeder = videoFeeder, !feeder.reachedEnd, !feeder.rendererFull,
              audioBytes.load(ordering: .relaxed) < Self.bytesForPicture else { return false }
        return feeder.lastEnd - max(startTime, clock.currentTime().seconds) < Self.pictureLead
    }

    private func finishReading() {
        audioCoverage.finish()
        progress.finished()
        videoPackets?.push(.endOfStream)
        audioPackets?.push(.endOfStream)
    }

    // MARK: Decoders

    private func videoLoop() {
        guard let video, let packets = videoPackets, let samples = videoSamples, let feeder = videoFeeder else { return }
        let decoder = video.decoder
        let start = Self.place(startTime)
        var lastKept: VideoDecoder.Output?
        var damage = DamageTolerance()
        var unseen = UnseenPictures(place: startTime)

        /// The decoder may leave out a picture nobody will see if nothing is made from it. Its time is still known to the steps back, which go to it.
        func leaveOutIfUnseen(_ packet: Packet) {
            let time = decoder.presentationTime(of: packet)
            if decoder.leaveOutNextIfUnused(time.map { unseen.holds($0.seconds) } ?? false), let time { pictures.note(time, decodedAt: nil) }
        }

        func drain() -> Bool {
            while true {
                switch decoder.receive() {
                case .frame(let output):
                    damage.success()
                    // Also those before the place the run begins at: a step back goes to them. (Compressed pictures come in decoding order.)
                    pictures.note(output.presentationTime, decodedAt: decoder.passesCompressedSamples ? CMSampleBufferGetDecodeTimeStamp(output.sampleBuffer) : nil)
                    if decoder.passesCompressedSamples {
                        // The system decodes these samples. Pictures before the seek target are references for later ones:
                        // they go in too, marked so the layer decodes them without showing them.
                        decoder.markPreRoll(output, before: start)
                        if !samples.push(.sample(output)) { return false }
                        feeder.kick()
                        continue
                    }
                    if output.endTime <= start {
                        lastKept = output
                        continue
                    }
                    if let previous = lastKept {
                        // The last frame before the target is the one on screen at the target when
                        // the next frame starts later than it.
                        lastKept = nil
                        if output.presentationTime > start {
                            _ = samples.push(.sample(previous))
                            feeder.kick()
                        }
                    }
                    if !samples.push(.sample(output)) { return false }
                    feeder.kick()
                case .needsInput:
                    return true
                case .endOfStream:
                    return false
                case .failure(let code):
                    // A damaged picture costs that picture, not the file.
                    if damage.failure(code) == .skip { demuxer.damage.addVideo(); return true }
                    setFailure(FFmpegError(code, "Video decoding failed"))
                    return false
                }
            }
        }

        while !isCancelled {
            if packets.count == 0 { audioPackets?.wake() }
            guard let item = packets.pop() else { return }
            switch item {
            case .packet(let packet):
                videoBytes.wrappingSubtract(Int(packet.pointer.pointee.size), ordering: .relaxed)
                leaveOutIfUnseen(packet)
                var sent = decoder.send(packet)
                var attempts = 0
                while sent == REEL_AVERROR_EAGAIN && attempts < 64 {
                    if !drain() { return }
                    sent = decoder.send(packet)
                    attempts += 1
                }
                if sent < 0 && sent != REEL_AVERROR_EAGAIN {
                    // Corrupt packet: skip it.
                    demuxer.damage.addVideo()
                    continue
                }
                if !drain() { return }
                // The disc holds this picture, and nothing comes after it for now: it is the one at the target.
                if let held = lastKept, packets.count == 0, demuxer.disc?.holdsPicture == true {
                    lastKept = nil
                    if !samples.push(.sample(held)) { return }
                    feeder.kick()
                }
            case .endOfStream:
                _ = decoder.send(nil)
                // A damaged picture ends one round, not the good ones behind it: `drain` is false once the decoder is empty.
                var rounds = 0
                while !isCancelled, rounds < 64, drain() { rounds += 1 }
                pictures.noMoreToCome()
                if let previous = lastKept { _ = samples.push(.sample(previous)) }
                samples.push(.endOfStream)
                feeder.kick()
                return
            }
        }
    }

    private func audioLoop() {
        guard let audio, let packets = audioPackets, let samples = audioSamples, let feeder = audioFeeder else { return }
        let decoder = audio.decoder
        let delay = audioDelay
        let start = Self.place(startTime)
        var damage = DamageTolerance()

        func drain() -> Bool {
            while true {
                switch decoder.receive() {
                case .sample(let decoded):
                    damage.success()
                    // The audio delay moves the buffer on the clock before anything compares it with the target.
                    let output = decoded.shifted(by: delay.seconds)
                    if output.end <= start { continue }
                    if output.start < start {
                        // Straddles the target: trim the head so audio starts exactly there.
                        let trim = start - output.start
                        if let dict = CMTimeCopyAsDictionary(trim, allocator: kCFAllocatorDefault) {
                            CMSetAttachment(output.sampleBuffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, value: dict, attachmentMode: kCMAttachmentMode_ShouldPropagate)
                        }
                    }
                    if !samples.push(.sample(output)) { return false }
                    feeder.kick()
                case .needsInput:
                    return true
                case .endOfStream:
                    return false
                case .failure(let code):
                    // A damaged sound packet is a short gap, not the end of the file.
                    if damage.failure(code) == .skip { demuxer.damage.addAudio(); return true }
                    setFailure(FFmpegError(code, "Audio decoding failed"))
                    return false
                }
            }
        }

        /// Sends one packet to the decoder and drains what comes out; false ends the loop.
        func process(_ packet: Packet) -> Bool {
            var sent = decoder.send(packet)
            var attempts = 0
            while sent == REEL_AVERROR_EAGAIN && attempts < 64 {
                if !drain() { return false }
                sent = decoder.send(packet)
                attempts += 1
            }
            if decoder.needsPCMFallback {
                requestAudioFallback("stream not supported by the system decoder")
                return false
            }
            if sent < 0 && sent != REEL_AVERROR_EAGAIN { demuxer.damage.addAudio(); return true }   // corrupt packet: skip it
            return drain()
        }

        // The primer's packets (sound from before the look-back) come first; its end marker hands over to the main reader's.
        if let primer = primePackets {
            primed: while !isCancelled {
                guard let item = primer.pop() else { break primed }
                switch item {
                case .packet(let packet): if !process(packet) { return }
                case .endOfStream: break primed
                }
            }
        }

        var stalled = false
        while !isCancelled {
            if packets.count == 0 { videoPackets?.wake() }
            guard let item = packets.pop() else { return }
            switch item {
            case .packet(let packet):
                audioBytes.wrappingSubtract(Int(packet.pointer.pointee.size), ordering: .relaxed)
                if let hold = HybridEngine.audioDecodeStall, !stalled, sourceSeconds(packet, stream: audio.index, demuxer: demuxer) ?? 0 >= hold.at {
                    stalled = true
                    Thread.sleep(forTimeInterval: hold.seconds)
                }
                if !process(packet) { return }
            case .endOfStream:
                _ = decoder.send(nil)
                _ = drain()
                samples.push(.endOfStream)
                feeder.kick()
                return
            }
        }
    }
}

/// Which pictures of a run that begins at `place` are shown to nobody, asked for packet after packet in the order they are read.
struct UnseenPictures {
    let place: Double
    private var newest = -Double.infinity

    init(place: Double) { self.place = place }

    /// True for a picture more than a second before the place (the steps back keep theirs) with a later one before the place already read:
    /// so it is not the one that stands at the place, also where pictures come at uneven times.
    mutating func holds(_ time: Double) -> Bool {
        let unseen = time < newest && time < place - 1
        if time <= place { newest = max(newest, time) }
        return unseen
    }
}

/// The times of the pictures one run has decoded, in the order they are shown, and how far they are with the layer.
final class StepTimes: @unchecked Sendable {
    /// The most kept: the newest ones, which are more than a key picture's distance in an ordinary film.
    static let capacity = 1024
    private let lock = NSLock()
    private var times: [CMTime] = []
    /// Compressed pictures: nothing that is still to come is shown before the last one's decoding time.
    private var complete = CMTime.positiveInfinity
    private var handed = CMTime.negativeInfinity

    /// How many of the kept times are at or before `time`. The lock is held.
    private func count(through time: CMTime) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func note(_ time: CMTime, decodedAt: CMTime?) {
        guard time.isNumeric else { return }
        lock.lock(); defer { lock.unlock() }
        if let decodedAt { complete = decodedAt.isNumeric ? decodedAt : time }
        let i = count(through: time)
        if i > 0, times[i - 1] == time { return }
        times.insert(time, at: i)
        if times.count > Self.capacity { times.removeFirst() }
    }

    /// The end of the film: the last pictures are certain too.
    func noMoreToCome() { lock.lock(); defer { lock.unlock() }; complete = .positiveInfinity }

    func handedOver(_ time: CMTime) {
        lock.lock(); defer { lock.unlock() }
        if time > handed { handed = time }
    }

    /// The layer has been given the picture at `time`, or a later one.
    func isHandedOver(_ time: CMTime) -> Bool { lock.lock(); defer { lock.unlock() }; return handed >= time }
    /// A picture at or after `time` is known.
    func covers(_ time: CMTime) -> Bool { lock.lock(); defer { lock.unlock() }; return times.last.map { $0 >= time && complete >= time } ?? false }
    var first: CMTime? { lock.lock(); defer { lock.unlock() }; return times.first }

    func atOrBefore(_ time: CMTime) -> CMTime? {
        lock.lock(); defer { lock.unlock() }
        let i = count(through: time)
        return i > 0 ? times[i - 1] : nil
    }

    /// Up to `limit` pictures that follow `time`, those only that are certainly the next ones.
    func after(_ time: CMTime, upTo limit: Int) -> [CMTime] {
        lock.lock(); defer { lock.unlock() }
        let i = count(through: time)
        return times[i..<min(times.count, i + limit)].filter { $0 <= complete }
    }

    /// `steps` pictures before the one shown at `time`, or as many as are known; nil when none is.
    func back(_ steps: Int, from time: CMTime) -> (time: CMTime, steps: Int)? {
        lock.lock(); defer { lock.unlock() }
        let shown = count(through: time) - 1
        guard shown > 0 else { return nil }
        let there = max(0, shown - steps)
        return (times[there], shown - there)
    }

    // The layer says which picture it shows by handing out a buffer of its own around the same surface: the newest surfaces and their times are kept.
    private var surfaces: [IOSurfaceID: CMTime] = [:]

    func stamped(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        if let buffer = CMSampleBufferGetImageBuffer(sample), let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() {
            lock.lock(); defer { lock.unlock() }
            // (A surface is used again for a later picture; a pool has far fewer of them than this.)
            if surfaces.count >= 256 { surfaces.removeAll() }
            surfaces[IOSurfaceGetID(surface)] = CMSampleBufferGetPresentationTimeStamp(sample)
        }
        return sample
    }

    func time(shownAs buffer: CVPixelBuffer) -> CMTime? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        lock.lock(); defer { lock.unlock() }
        return surfaces[IOSurfaceGetID(surface)].flatMap { $0.isNumeric ? $0 : nil }
    }
}

let feederCounter = LiveCounter()

/// Moves samples from a decoder's queue into a renderer. One task per run: it takes a sample, awaits the receiver's
/// `enqueue` (which suspends while the renderer is full, so decoding never runs ahead of what is shown), and goes back
/// for the next. Producers `kick()` it when they push. Flushing, `afterFlush` and the sample loop all run on that task,
/// so they cannot race each other.
final class Feeder<Sample>: @unchecked Sendable {
    /// Feeders alive right now (each owns a task while running); tests check that closing a file ends them all.
    static var live: LiveCounter { feederCounter }
    private let sink: any SampleSink
    private let samples: BoundedQueue<SampleItem<Sample>>
    private let sampleBuffer: (Sample) -> CMSampleBuffer
    private let endTime: (Sample) -> CMTime
    private let onEnqueue: ((Sample) -> Void)?
    private let wakeups: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private let finished = DispatchGroup()
    private let label: String
    /// Guards everything below.
    private let state = NSLock()
    private var task: Task<Void, Never>?
    private var stopped = false
    private var _reachedEnd = false
    private var _lastEnd: Double = 0
    private var _enqueued = 0
    /// When the enqueue now in flight began (nil between samples).
    private var pendingSince: DispatchTime?
    /// A held feeder ignores kicks until `release()`.
    private var held: Bool
    private var _primed = true
    /// The renderer is flushed on the feeder's task before feeding starts, then `afterFlush` runs there.
    private let flushesFirst: Bool
    /// Set before `start()`; runs on the feeder's task.
    var afterFlush: (() -> Void)?

    init(sink: any SampleSink, samples: BoundedQueue<SampleItem<Sample>>, label: String,
         sampleBuffer: @escaping (Sample) -> CMSampleBuffer, end: @escaping (Sample) -> CMTime,
         flushesFirst: Bool = false, held: Bool = false, onEnqueue: ((Sample) -> Void)? = nil) {
        self.onEnqueue = onEnqueue
        self.flushesFirst = flushesFirst
        self.held = held
        _primed = !flushesFirst
        self.sink = sink
        self.samples = samples
        self.sampleBuffer = sampleBuffer
        self.endTime = end
        self.label = label
        (wakeups, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        feederCounter.increment()
    }

    deinit { feederCounter.decrement() }

    var reachedEnd: Bool { state.lock(); defer { state.unlock() }; return _reachedEnd }
    /// An enqueue that stays suspended means the renderer has all it wants. A sample it takes at once does not count.
    var rendererFull: Bool {
        state.lock(); defer { state.unlock() }
        guard let since = pendingSince else { return false }
        return DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds > 15_000_000
    }
    var lastEnd: Double { state.lock(); defer { state.unlock() }; return _lastEnd }
    var enqueued: Int { state.lock(); defer { state.unlock() }; return _enqueued }
    /// False until the renderer has been flushed of the previous position's samples.
    var isPrimed: Bool { state.lock(); defer { state.unlock() }; return _primed }

    func start() {
        state.lock(); defer { state.unlock() }
        guard task == nil, !stopped else { return }
        finished.enter()
        task = Task.detached(priority: .userInitiated) { [self] in
            await run()
            finished.leave()
        }
    }

    /// Lets a held feeder start; callable from any thread.
    func release() {
        state.lock(); held = false; state.unlock()
        wake.yield()
    }

    /// Producers call this after pushing.
    func kick() { wake.yield() }

    /// Cancels the task and waits for it: a suspended enqueue ends as cancelled at once.
    func stop() {
        cancel()
        waitUntilStopped()
    }

    /// Asks the task to end, without waiting.
    func cancel() {
        state.lock()
        stopped = true
        let started = task
        state.unlock()
        wake.finish()
        started?.cancel()
    }

    /// Waits for it (after `cancel`).
    func waitUntilStopped() {
        // An enqueue suspended for room ends when the renderer is flushed (never by canceling its task: see WatchedRenderer).
        // Every stop is followed by a flush or a teardown anyway. Asked again while it waits, in case the enqueue began after the first.
        let deadline = DispatchTime.now() + 5
        while DispatchTime.now() < deadline {
            if rendererPending { sink.flush() }
            if finished.wait(timeout: .now() + .milliseconds(50)) == .success { return }
        }
        NSLog("%@", "Reel: \(label) feeder did not stop in time")
    }

    private var isStopped: Bool { state.lock(); defer { state.unlock() }; return stopped }
    private var rendererPending: Bool { state.lock(); defer { state.unlock() }; return pendingSince != nil }
    private var isHeld: Bool { state.lock(); defer { state.unlock() }; return held }

    private func markPrimed() { state.lock(); _primed = true; state.unlock() }
    private func markPending(_ pending: Bool) { state.lock(); pendingSince = pending ? .now() : nil; state.unlock() }
    private func record(_ sample: Sample) {
        state.lock(); defer { state.unlock() }
        _enqueued += 1
        // An end far before the latest one says that the latest was wrong (one bad time in a damaged file): the film would never reach it.
        let end = endTime(sample).seconds
        _lastEnd = end < _lastEnd - 10 ? end : max(_lastEnd, end)
    }
    private func markReachedEnd() { state.lock(); _reachedEnd = true; state.unlock() }

    private func run() async {
        if flushesFirst, !isStopped {
            sink.flush()
            afterFlush?()
            markPrimed()
        }
        for await _ in wakeups {
            while !isStopped, !isHeld, let item = samples.tryPop() {
                switch item {
                case .sample(let sample):
                    markPending(true)
                    let outcome = await sink.enqueue(sampleBuffer(sample))
                    markPending(false)
                    switch outcome {
                    case .accepted:
                        onEnqueue?(sample)
                        record(sample)
                    case .cancelled:
                        continue
                    case .failed:
                        return
                    }
                case .endOfStream:
                    markReachedEnd()
                    return
                }
            }
            if isStopped { return }
        }
    }
}

/// The first timestamp a feeder handed to its renderer in the current run.
final class FirstTimestamp: @unchecked Sendable {
    private let lock = NSLock()
    private var _first: Double?
    private var _count = 0
    private var _lastEnd: Double?
    private var _largestGap = 0.0
    var first: Double? { lock.lock(); defer { lock.unlock() }; return _first }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    /// The longest stretch between one buffer's end and the next one's start in this run (tests: no silent hole in the middle).
    var largestGap: Double { lock.lock(); defer { lock.unlock() }; return _largestGap }
    func note(_ seconds: Double, end: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        if _first == nil { _first = seconds }
        _count += 1
        if let last = _lastEnd { _largestGap = max(_largestGap, seconds - last) }
        if let end { _lastEnd = end }
    }
}

/// Latest dropped/corrupted counts reported by the system video renderer (loaded asynchronously).
final class RendererMetricsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var _dropped: Int?
    private var _corrupted: Int?
    var dropped: Int? { lock.lock(); defer { lock.unlock() }; return _dropped }
    var corrupted: Int? { lock.lock(); defer { lock.unlock() }; return _corrupted }
    func store(dropped: Int, corrupted: Int) { lock.lock(); _dropped = dropped; _corrupted = corrupted; lock.unlock() }
}

/// Measures how long a seek takes to put its first frame in the renderer, and which frame that was.
final class SeekTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var requested: UInt64?
    private var awaiting = false
    private var _last: Double?
    private var _frame: (start: Double, end: Double)?

    var lastMilliseconds: Double? { lock.lock(); defer { lock.unlock() }; return _last }
    /// Presentation span of the first video frame the newest session handed to the renderer.
    var firstFrame: (start: Double, end: Double)? { lock.lock(); defer { lock.unlock() }; return _frame }

    /// A seek was asked for. The oldest request not yet answered by a frame is the one timed.
    func request() {
        lock.lock(); defer { lock.unlock() }
        if requested == nil { requested = DispatchTime.now().uptimeNanoseconds }
        _last = nil
    }

    /// A session started; its first frame is the one that counts.
    func sessionStarted() {
        lock.lock(); awaiting = true; _frame = nil; lock.unlock()
    }

    /// The run was left: what its feeder still hands over is of the old place.
    func sessionLeft() {
        lock.lock(); awaiting = false; _frame = nil; lock.unlock()
    }

    /// Called for every video frame enqueued; only the first one after `sessionStarted()` counts.
    func noteEnqueued(start: Double, end: Double) {
        lock.lock(); defer { lock.unlock() }
        guard awaiting else { return }
        awaiting = false
        _frame = (start, end)
        if let r = requested {
            _last = Double(DispatchTime.now().uptimeNanoseconds - r) / 1_000_000
            requested = nil
        }
    }
}

/// Reads one subtitle stream alone, from a second demuxer, so cues that began before a seek's keyframe can be shown.
enum SubtitlePreread {
    /// Cues of `stream` carried by packets timed in [from, to). Empty when the file cannot be opened or the stream is not there.
    /// A page-style decoder (teletext) only emits a page when the next one starts, so the read goes on for `settle` seconds past `to`; what starts at or after `to`
    /// is left to the session (only the events that end earlier cues are kept from that stretch).
    static let settleSeconds = 12.0
    /// A text page still open after that (Teletext, caption tracks) is followed this much further for its end: the session's decoder never saw the page
    /// start, so it would not end it.
    static let openPageSeconds = 120.0
    /// Tests: told the time of the last packet a pass read.
    nonisolated(unsafe) static var passEnded: ((Double?) -> Void)?
    /// Bytes of the file the latest pre-read read (tests and measurements).
    nonisolated(unsafe) static var lastBytesRead: Int64 = 0

    /// `found`: also handed each packet's cues as they are read. A picture whose end has not been read yet is held back until the read has come to what is
    /// on screen (`shownAt`): on a slow drive it may be long over.
    static func cues(url: URL, stream: Int, from: Double, to: Double, settle requested: Double? = nil, interrupt: IOInterruptToken = IOInterruptToken(),
                     shownAt: () -> Double = { -.infinity }, found: (([SubtitleCue]) -> Void)? = nil) -> [SubtitleCue] {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt), stream < demuxer.streamCount,
              let decoder = try? SubtitleDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream),
                                                 startOffsetSeconds: demuxer.startOffsetSeconds) else { return [] }
        // A text cue knows when it ends, so the read stops at the target. A bitmap or teletext cue is ended by a later event, which
        // has to come with it (the session may hand it over before this read has finished).
        let settle = requested ?? (decoder.endsAreLaterEvents ? settleSeconds : 0)
        demuxer.joinTimeline()
        // A transport stream sought by its subtitle packets hands out the first one without its time, so that page is lost: the first line of a
        // recording that begins in silence. Sought by the picture it loses none.
        // Any other file is sought by its clock too: by the track alone the jump lands on its line before, which can be an hour back.
        let clock = Self.clock(of: demuxer)
        let picture = demuxer.disc == nil ? clock : nil
        demuxer.dropsLeapingTimes = true
        demuxer.setActiveStreams(picture.map { [stream, $0] } ?? [stream])
        try? demuxer.seek(to: from)
        demuxer.setActiveStreams(clock.map { [stream, $0] } ?? [stream])
        var cues: [SubtitleCue] = []
        var reads = 0
        var pageOpen = false
        var reached: Double?
        var held: SubtitleCue?
        defer { if let held { found?([held]) } }
        defer { passEnded?(reached) }
        defer { lastBytesRead = demuxer.context.pointee.pb?.pointee.bytes_read ?? 0 }
        while !Task.isCancelled, reads < 200_000 {
            reads += 1
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == stream || packet.streamIndex == clock else { continue }
            if let t = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, demuxer.timeBase(packet.streamIndex)) {
                let time = t - demuxer.startOffsetSeconds
                reached = time
                let end = to + settle + (packet.streamIndex == clock && demuxer.disc == nil ? lateLines : 0)
                if time >= end, !pageOpen || time >= end + openPageSeconds { break }
                if let page = held, time >= shownAt() { held = nil; found?([page]) }
                if time < from { continue }
            }
            guard packet.streamIndex == stream else { continue }
            let decoded = decoder.decode(packet)
            for cue in decoded {
                if cue.isClear { pageOpen = false }
                else if cue.end == .infinity, !cue.isBitmap, cue.start < to { pageOpen = true }
            }
            cues += decoded
            guard let found else { continue }
            var ready: [SubtitleCue] = []
            for cue in decoded {
                if let page = held, cue.isClear || cue.isBitmap { held = nil; ready += [page, .clear(at: cue.start)] }
                guard cue.start < to || cue.isClear else { continue }
                if cue.isBitmap, cue.end == .infinity, cue.start < shownAt() { held = cue } else { ready.append(cue) }
            }
            if !ready.isEmpty { found(ready) }
        }
        return cues.filter { $0.start < to || $0.isClear }
    }

    /// The track that tells how far a second reader of a disc has come: its picture. A subtitle track alone says nothing until its next line, and
    /// after a film's last line (or on a track with a few forced ones) the reader would go through the rest of the disc at every jump.
    /// The same for a file: an MKV is read through to the next line of a track with few of them. Not for MP4 and MOV, which have an index of
    /// every track and would only read more with the picture.
    static func clock(of demuxer: Demuxer) -> Int? { demuxer.disc == nil && demuxer.info.container.hasPrefix("mov") ? nil : demuxer.info.primaryVideo?.index }
    /// A file whose lines were written a little behind their pictures is still read in full.
    static let lateLines = 5.0
}

/// The clock as the subtitle look-ahead reads it from its own thread.
final class PlayheadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var time = 0.0
    var value: Double { lock.lock(); defer { lock.unlock() }; return time }
    func set(_ seconds: Double) { lock.lock(); time = seconds; lock.unlock() }
}

enum SubtitleLookahead {
    /// How far past the lead the reader runs before it waits for the clock.
    static let margin = 10.0

    /// Feeds `track` the cues of `stream` from `from` on, never more than `lead + margin` seconds ahead of `playhead`.
    /// Ends when cancelled or at the end of the file.
    static func run(url: URL, stream: Int, from: Double, lead: Double, playhead: PlayheadBox, into track: SubtitleTrack) async {
        let interrupt = IOInterruptToken()
        await withTaskCancellationHandler {
            await read(url: url, stream: stream, from: from, lead: lead, playhead: playhead, into: track, interrupt: interrupt)
        } onCancel: { interrupt.cancel() }
    }

    private static func read(url: URL, stream: Int, from: Double, lead: Double, playhead: PlayheadBox, into track: SubtitleTrack, interrupt: IOInterruptToken) async {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt), stream < demuxer.streamCount,
              let decoder = try? SubtitleDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream),
                                                 startOffsetSeconds: demuxer.startOffsetSeconds) else { return }
        demuxer.joinTimeline()
        demuxer.dropsLeapingTimes = true
        let clock = SubtitlePreread.clock(of: demuxer)
        demuxer.setActiveStreams(clock.map { [stream, $0] } ?? [stream])
        try? demuxer.seek(to: max(0, from))
        while !Task.isCancelled {
            guard case .packet(let packet) = demuxer.readPacket() else { return }
            guard packet.streamIndex == stream || packet.streamIndex == clock else { continue }
            if let t = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, demuxer.timeBase(packet.streamIndex)) {
                let time = t - demuxer.startOffsetSeconds
                while !Task.isCancelled, time - playhead.value > lead + margin { try? await Task.sleep(for: .milliseconds(250)) }
            }
            guard packet.streamIndex == stream else { continue }
            let cues = decoder.decode(packet)
            guard !cues.isEmpty, !Task.isCancelled else { continue }
            // Added on the main actor, which also cancels the task and clears the track, so a stale pass cannot land late.
            await MainActor.run { if !Task.isCancelled { track.add(cues) } }
        }
    }
}
