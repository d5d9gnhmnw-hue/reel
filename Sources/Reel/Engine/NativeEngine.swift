import AppKit
import AVFoundation
import Foundation
import VideoToolbox

/// AVPlayer for everything Apple's media stack handles itself: MP4/MOV with
/// H.264, HEVC, ProRes, AAC, Dolby… Gets AirPlay, HDR/Dolby Vision, hardware
/// decode and the system's subtitle rendering for free.
@MainActor
final class NativeEngine: NSObject, PlaybackEngine {
    weak var delegate: PlaybackEngineDelegate?
    let kind = EngineKind.native
    let player = AVPlayer()
    let playerLayer = AVPlayerLayer()
    var layer: CALayer { playerLayer }
    let info: MediaInfo?
    var embeddedSubtitles: SubtitleTrack? { lines.drawn }
    let lines = NativeLines()

    let url: URL
    let asset: AVURLAsset
    private(set) var item: AVPlayerItem?
    private var timeObserver: Any?
    private var observers: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    /// The positions in it of "Forced" options that are the forced lines of a track that is offered itself too, and those of them that show nothing
    /// (`forcedOptions`): these are never offered and never chosen.
    private var twinOptions = Set<Int>(), emptyOptions = Set<Int>()
    /// Subtitles ▸ Off was asked for: if AVPlayer turns a track on by itself afterwards, it is switched off again.
    private var subtitlesPinnedOff = false, soundPinnedOff = false
    private var desiredRate: Float = 1
    /// Night Mode and Dialogue Boost: a tap on the item's audio tracks while a switch is on (see AudioDynamicsTap).
    let enhancementBox = AudioEnhancementBox()
    var enhancementGeneration = 0
    var enhancementUnavailableReason: String?
    private var loadedDuration: Double = 0
    /// Pictures for the 360 / 3D renderer, attached to the item only while it asks (Engine/Projection).
    lazy var projectionSourceStorage = NativeProjectionSource(engine: self)
    private var presentationSize: CGSize = .zero
    private(set) var chapters: [ChapterInfo] = []
    /// In the error's user info: the viewer had asked to play, so the engine that takes over starts playing.
    nonisolated static let playWantedKey = "ReelPlayWanted"
    private var firstPlayWatched = false
    private var playRequested = false
    private var firstPlayStart = 0.0
    /// The viewer paused and has not played since: an end-of-file announcement that was already on its way must not start playback again.
    private var pausedByViewer = false
    /// A local file: whether its drive is still there (the player does not say so).
    private var driveWatch: NativeDriveWatch?
    private var driveIsGone = false
    private var standstill = Standstill()
    private(set) var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            // Nothing is counted while nothing plays; the next read of the statistics brings the meter back.
            if !isPlaying { frameMeter.detach() }
            if isPlaying { driveWatch?.start() } else { driveWatch?.stop() }
            delegate?.engine(self, playbackStateDidChange: isPlaying)
        }
    }

    /// Settings ▸ Engine is "Always native": a language the system player does not offer is no reason to leave it then.
    private let alwaysNative: Bool

    init(url: URL, info: MediaInfo?, alwaysNative: Bool = false) {
        self.alwaysNative = alwaysNative
        self.url = url
        self.info = info
        asset = AVURLAsset(url: SourceItems.addressForSystem(url), options: NetworkSource.assetOptions(for: url))
        super.init()
        frameMeter.outputChanged = { [weak self] item, place in MainActor.assumeIsolated { self?.holdPlace(of: item, at: place) } }
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        // AVPlayer decodes HDR and Dolby Vision itself. HDR files play at the display's full range;
        // SDR files are unaffected. See EDR.
        EDR.requestFullRange(on: playerLayer)
        player.preventsDisplaySleepDuringVideoPlayback = true
        // An Apple TV would fetch the film by itself, with the address and the access data in it.
        player.allowsExternalPlayback = !url.isSourceItem
        player.appliesMediaSelectionCriteriaAutomatically = true
        chapters = info?.chapters ?? []
        EngineCensus.watch?(self, false)
    }

    /// Gapless hand-over between two native engines: the next track's player starts on the sound output the playing one was sent to
    /// (an AirPlay or other device chosen with the route picker), so the route does not fall back to the Mac's speakers at the join.
    func carryOutputRoute(from other: NativeEngine) {
        if let device = other.player.audioOutputDeviceUniqueID { player.audioOutputDeviceUniqueID = device }
        player.allowsExternalPlayback = other.player.allowsExternalPlayback && !url.isSourceItem
    }

    var duration: Double { loadedDuration > 0 ? loadedDuration : (info?.duration ?? 0) }
    var currentTime: Double { max(0, player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0) }
    var naturalSize: CGSize { presentationSize != .zero ? presentationSize : (info?.naturalSize ?? .zero) }

    var rate: Float {
        get { desiredRate }
        set {
            desiredRate = max(0.1, min(newValue, 8))
            player.defaultRate = desiredRate   // what the Picture in Picture window's own Play uses
            updatePitchAlgorithm()
            if isPlaying { player.rate = desiredRate; frameMeter.setRate(desiredRate) }
        }
    }

    /// 0...2. Up to 1 it is the player's own volume, exactly as before; above 1 the player stays at full and a tap on the audio track adds the
    /// extra gain with the limiter after it (see AudioDynamicsTap), installed only while the volume is above 100 % (or a switch is on).
    var volume: Float {
        get { requestedVolume }
        set {
            let value = newValue.isFinite ? min(max(newValue, 0), Float(AudioDynamicsDefaults.maxVolumeBoost)) : 1
            requestedVolume = value
            player.volume = enhancementBox.stage.passThrough ? 1 : min(value, 1)
            let boost = Double(max(value, 1))
            guard boost != enhancementBox.volumeBoost else { return }
            enhancementBox.volumeBoost = boost
            refreshAudioMix()
        }
    }
    private var requestedVolume: Float = 1

    var isMuted: Bool {
        get { player.isMuted }
        set { player.isMuted = newValue }
    }

    var audioTracks: [TrackOption] { options(in: audibleGroup, prefix: "a") }
    var subtitleTracks: [TrackOption] { options(in: legibleGroup, prefix: "l") }

    var selectedAudioTrackID: String? { selectedID(in: audibleGroup, prefix: "a") }
    var selectedSubtitleTrackID: String? { selectedID(in: legibleGroup, prefix: "l") }

    var usesHardwareDecoding: Bool? { nil }

    private var trackColor: HDRMetadata?

    var hdrStatus: HDRStatus {
        let container = info?.primaryVideo?.hdr ?? HDRMetadata()
        let metadata = trackColor?.merged(container: container) ?? container
        return HDRStatus(format: metadata.format, metadata: metadata,
                         source: trackColor != nil ? "AVFoundation track" : "container",
                         requestsFullRange: EDR.requestsFullRange(playerLayer), display: EDR.display(showing: playerLayer))
    }
    var decoderDescription: String {
        var parts = ["AVFoundation"]
        if let v = info?.primaryVideo { parts.append("\(v.codecName) \(v.width)×\(v.height)") }
        if let a = info?.audioStreams.first { parts.append("\(a.codecName) \(a.channelLayout ?? "")") }
        return parts.joined(separator: " · ")
    }

    /// The newest access-log event of the current item: frames the player dropped and the stream's indicated bit rate.
    private var lastAccessLog: (dropped: Int, bitrate: Double)?
    /// Dropped pictures counted from what the layer shows, looked at only while statistics are being read (see NativeFrameMeter).
    let frameMeter = NativeFrameMeter()
    private var accessLogFetch: Task<Void, Never>?

    private func refreshAccessLog() {
        guard accessLogFetch == nil, let item else { return }
        accessLogFetch = Task { [weak self] in
            let log = await item.accessLog
            guard let self else { return }
            self.accessLogFetch = nil
            guard self.item === item else { return }
            if let event = log?.events.last {
                self.lastAccessLog = (Int(event.numberOfDroppedVideoFrames), event.indicatedBitrate)
            }
        }
    }

    /// Reads the access log now and waits for it (a read already under way is waited for, then repeated, so the answer is not older than the call).
    func settleStatistics() async {
        if let pending = accessLogFetch { await pending.value }
        guard let item else { return }
        let log = await item.accessLog
        guard self.item === item, let event = log?.events.last else { return }
        lastAccessLog = (Int(event.numberOfDroppedVideoFrames), event.indicatedBitrate)
    }

    func statistics() -> PlaybackStatistics {
        var stats = PlaybackStatistics(engine: .native)
        stats.hdr = hdrStatus
        if let v = info?.primaryVideo {
            var codec = [v.codecDisplayName, v.profile].compactMap { $0 }.joined(separator: " ")
            codec += " · \(v.width)×\(v.height)"
            if v.frameRate > 0 { codec += String(format: " · %.2f fps", v.frameRate) }
            stats.videoCodec = codec
            if let type = Self.videoCodecType(v.codecName) {
                let hardware = VTIsHardwareDecodeSupported(type)
                stats.hardwareDecoding = hardware
                stats.decoder = hardware ? "AVFoundation · VideoToolbox (hardware)" : "AVFoundation · system software decoder"
            } else {
                stats.decoder = "AVFoundation"
            }
        }
        if let a = info?.audioStreams.first {
            stats.audioCodec = [a.codecDisplayName, a.channelLayout].compactMap { $0 }.joined(separator: " · ")
            stats.audioPath = "AVFoundation · CoreAudio"
            stats.audioInfo = AudioInfo.info(AudioInfo.Facts(codec: a.codecName, displayName: a.codecDisplayName, profile: a.profile, channels: a.channels, layout: a.channelLayout,
                                                             sampleRate: a.sampleRate, bitDepth: a.audioBitDepth))
            stats.audioHandling = "decoded by AVFoundation; the system decides per output whether to pass it on"
            stats.audioOutput = audioOutputSummary
            stats.audioDevice = audioDeviceSummary
            stats.airPlay = AirPlayActions.statisticsLine(engine: .native, hasPicture: info?.primaryVideo != nil, externalPlaybackActive: player.isExternalPlaybackActive)
            stats.audioSpatial = audioSpatialSummary
            stats.audioNightMode = AudioEnhancementText.night(on: enhancementBox.nightMode, readout: enhancementBox.readout, paused: !isPlaying)
            stats.audioDialogueBoost = AudioEnhancementText.dialogue(on: enhancementBox.dialogueBoost, readout: enhancementBox.readout, paused: !isPlaying)
            stats.audioVolumeBoost = AudioEnhancementText.volumeBoost(requested: enhancementBox.volumeBoost, readout: enhancementBox.readout, paused: !isPlaying)
        }
        // The access log is fetched asynchronously now: this call reads what the previous fetch found and starts the next one,
        // so the numbers trail the player by one statistics refresh (about a second).
        refreshAccessLog()
        if let item, info?.primaryVideo != nil {
            if isPlaying {
                frameMeter.setRate(player.rate)
                frameMeter.attach(to: item, on: playerLayer, frameRate: info?.primaryVideo?.steadyFrameRate ?? 0)
            }
            let seen = frameMeter.counter.readout
            if seen.frames > 0 {
                stats.framesDelivered = seen.frames
                stats.droppedFrames = seen.dropped
                stats.uncheckedFrames = seen.unchecked > 0 ? seen.unchecked : nil
                stats.lateFrames = frameMeter.countsFromLayer ? nil : seen.late
                stats.countsFromLayer = frameMeter.countsFromLayer
            }
        }
        if let log = lastAccessLog {
            // A stream's access log can say how many pictures the player dropped; for a file it has no events, and -1 means "not known".
            if stats.droppedFrames == nil, log.dropped >= 0 { stats.droppedFrames = log.dropped }
            if log.bitrate > 0 { stats.bitRate = TimeFormatting.bitRate(Int64(log.bitrate)) }
        }
        if stats.bitRate == nil, let rate = info?.bitRate, rate > 0 { stats.bitRate = TimeFormatting.bitRate(rate) }
        return stats
    }

    private static func videoCodecType(_ name: String) -> CMVideoCodecType? {
        switch name {
        case "h264": kCMVideoCodecType_H264
        case "hevc": kCMVideoCodecType_HEVC
        case "av1": kCMVideoCodecType_AV1
        case "vp9": kCMVideoCodecType_VP9
        case "mpeg4": kCMVideoCodecType_MPEG4Video
        case "mpeg2video": kCMVideoCodecType_MPEG2Video
        case "mjpeg": kCMVideoCodecType_JPEG
        case "prores": kCMVideoCodecType_AppleProRes422
        default: nil
        }
    }

    /// How long AVFoundation may stay silent (neither ready nor failed) before the file goes to the extended engine. Some
    /// files it opens without a word and never starts (an audio-only MP4 that holds MP3, for one); a local file is ready in
    /// well under a second, so this is generous.
    nonisolated(unsafe) static var silenceLimit: TimeInterval = 6

    func load() {
        let item = AVPlayerItem(asset: asset)
        Self.allowSpatialization(on: item)
        self.item = item
        silenceSystemLines()
        updatePitchAlgorithm()   // by the speed already set: a song opened at 1.25× gets the music algorithm
        refreshAudioMix()
        if url.isFileURL {
            driveWatch = NativeDriveWatch(path: url.path) { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.driveWentAway() } }
            }
        }
        let limit = Self.silenceLimit
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self, weak item] in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item, item.status == .unknown else { return }
                self.delegate?.engine(self, didFail: NSError(domain: "Reel", code: 3, userInfo: [NSLocalizedDescriptionKey: "AVFoundation did not open this file"]))
            }
        }
        observers.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in self?.statusChanged(item) }
        })
        observers.append(item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in self?.presentationSize = item.presentationSize }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The end was announced, then the viewer paused before it was handled: a looping or advancing player would play on over the pause.
                if self.pausedByViewer { return }
                self.isPlaying = false
                self.delegate?.engineDidReachEnd(self)
            }
        })
        // AVPlayer changes the selection itself (automatic selection when the item is ready, a new audio track,
        // forced subtitles): the menu has to show what is really displayed.
        // A jump made past this engine (the Picture in Picture skip buttons drive the player itself).
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: nil) { [frameMeter] _ in
            frameMeter.counter.reset()
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaSelectionDidChange() }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self.delegate?.engine(self, didFail: error ?? NSError(domain: "Reel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playback stopped"]))
            }
        })
        observers.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                // rate == 0 as well: a loop restarts playback at the end of the file before this runs, and the stale
                // "paused" of the moment the file ended must not switch the state back off.
                if player.timeControlStatus == .paused, player.rate == 0, self.isPlaying, self.player.currentItem?.status == .readyToPlay,
                   self.duration > 0, self.currentTime < self.duration - 0.5 {
                    // Paused by the system (route change, etc.).
                    self.isPlaying = false
                } else if player.timeControlStatus != .paused, player.rate != 0, !self.isPlaying, self.item?.status == .readyToPlay {
                    // Started past this engine: the Picture in Picture window drives the player itself. At the end of the file the player would
                    // stop again at once without a word, so that is a Play of ours, which starts over.
                    if Self.playStartsOver(pendingSeek: self.pendingSeekTarget, current: self.currentTime, duration: self.duration) { self.play(); return }
                    self.pausedByViewer = false
                    self.isPlaying = true
                }
                // A timed start (gapless, crossfade) turned waiting off; once it plays, a short stall must not stop it for good.
                if player.timeControlStatus == .playing, !player.automaticallyWaitsToMinimizeStalling { player.automaticallyWaitsToMinimizeStalling = true }
            }
        })
        observers.append(player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.refreshLines() } })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: info?.isAudioOnly == true ? MusicClock.audioOnlyRate : 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                // It moved: a short loop may be back at its start when the first-play check looks.
                if self.playRequested, abs(time.seconds - self.firstPlayStart) > 0.05 { self.playRequested = false }
                self.delegate?.engine(self, timeDidChange: max(0, time.seconds))
            }
        }
        player.replaceCurrentItem(with: item)
        Task { await loadMetadata() }
    }

    private func driveWentAway() {
        guard driveWatch != nil, isPlaying else { return }
        // The clock ran on over a frozen picture: the place to come back to is the one before that.
        let seen = max(0, currentTime - (NativeDriveWatch.interval + NativeDriveWatch.again) * Double(desiredRate))
        delegate?.engine(self, timeDidChange: seen)
        pause()
        guard let delegate else { return }   // a song that is not on screen yet: asked again when it plays there
        driveIsGone = true
        delegate.engine(self, didFail: PlainFailure(ResilienceWording.driveGone))
    }

    /// Asked once a second about a film from a server: how long it has stood although it is meant to play. A player that has given up asking its server
    /// (see Standstill) is woken; it goes on at the same place once the server is back.
    func secondsStanding() -> Double {
        guard let item, item.status == .readyToPlay else { return 0 }
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        let loaded = ranges.reduce(0) { $0 + $1.duration.seconds }
        // How far the film is there from this place on (what lies far ahead from an earlier visit does not count).
        let end = ranges.first { $0.end.seconds >= currentTime - 1 }?.end.seconds ?? 0
        // Only a player that waits for more, and has not all of it yet, waits for its server.
        waitsForServer = !item.isPlaybackLikelyToKeepUp && (loadedDuration <= 0 || end < loadedDuration - 1)
        if standstill.look(place: currentTime, loaded: loaded, end: end, rate: desiredRate, plays: isPlaying, jumps: isSeeking, now: ProcessInfo.processInfo.systemUptime) {
            player.playImmediately(atRate: desiredRate)
        }
        return standstill.seconds
    }

    private var waitsForServer = false
    /// Since when its server has sent nothing for the film that stands (as of the last `secondsStanding`).
    var secondsOfSilence: Double { waitsForServer ? standstill.silence : 0 }

    private func loadMetadata() async {
        defer { heardFromAsset(nil) }
        do {
            try await Self.assetHoldForTests?()
            let (duration, audible, legible) = try await (asset.load(.duration), asset.loadMediaSelectionGroup(for: .audible), asset.loadMediaSelectionGroup(for: .legible))
            loadedDuration = duration.isNumeric ? duration.seconds : 0
            let forced = await Self.forcedOptions(in: legible, of: asset)
            // Before "ready", which is when the tracks are chosen.
            (twinOptions, emptyOptions) = forced
            audibleGroup = audible
            legibleGroup = legible
            tracksAreKnown = true
            // The film can be ready, and its sound switched off, before the lists are here.
            takesBackWhatIsOff()
            await Self.answerHoldForTests?()
            if let info, let missing = try? await SystemPlayerCheck.ask(asset, choices: audible).missing(from: info, everyLanguage: !alwaysNative) {
                heardFromAsset(missing)
                return
            }
            heardFromAsset(nil)
            // AVFoundation's own reading of the track's color tags and HDR metadata (colr, mdcv, clli, dvcC).
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let descriptions = try? await track.load(.formatDescriptions), let description = descriptions.first {
                trackColor = HDRMetadata.from(formatDescription: description)
            }
            if chapters.isEmpty {
                let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)
                var loaded: [ChapterInfo] = []
                for group in groups {
                    let start = group.timeRange.start.seconds
                    let end = group.timeRange.end.seconds
                    var title: String?
                    for metadata in group.items where metadata.commonKey == .commonKeyTitle {
                        title = try? await metadata.load(.stringValue)
                    }
                    loaded.append(ChapterInfo(start: start, end: end.isFinite ? end : start, title: title))
                }
                chapters = ChapterList.normalized(loaded, duration: loadedDuration)
            }
        } catch {
            // Metadata is optional; playback status reports real failures. Nothing more will be known of the tracks.
            tracksAreKnown = true
        }
        // Now the tracks are chosen. Until then the system's own choice stands, and its lines are not read: they would flash up.
        delegate?.engineTracksDidChange(self)
        choiceIsMade = true
        refreshLines()
    }

    private func mediaSelectionDidChange() {
        if takesBackWhatIsOff() { return }   // posts this notification again, with nothing selected
        refreshLines()
        delegate?.engineTracksDidChange(self)
    }

    /// The system player goes on choosing sound and subtitles by itself for a moment; what was switched off stays off.
    @discardableResult private func takesBackWhatIsOff() -> Bool {
        var took = false
        for (off, group) in [(soundPinnedOff, audibleGroup), (subtitlesPinnedOff, legibleGroup)] {
            guard off, let group, group.allowsEmptySelection, let item, item.currentMediaSelection.selectedMediaOption(in: group) != nil else { continue }
            item.select(nil, in: group)
            took = true
        }
        return took
    }

    private func statusChanged(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay:
            guard !isRefused else { return }
            presentationSize = item.presentationSize
            if loadedDuration == 0, item.duration.isNumeric { loadedDuration = item.duration.seconds }
            guard info != nil, !assetHasAnswered else { becomeReady(); return }
            // The answer usually came first. A file that takes its time is not held up for long: the answer then counts when it comes.
            waitsForAsset = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.assetAnswerLimit) { [weak self] in
                MainActor.assumeIsolated { if let self, self.waitsForAsset, !self.isClosed { self.becomeReady() } }
            }
        case .failed:
            delegate?.engine(self, didFail: item.error ?? NSError(domain: "Reel", code: 2, userInfo: [NSLocalizedDescriptionKey: "AVFoundation could not play this file"]))
        default:
            break
        }
    }

    private var pendingPlay = false

    // MARK: - What the system player will really show and play (SystemPlayerCheck.swift)

    /// How long "ready" waits for the asset's answer. The answer takes milliseconds; the tracks are loaded by then.
    nonisolated(unsafe) static var assetAnswerLimit: TimeInterval = 1
    /// Tests: holds the asset's answer back (a slow drive), or lets it fail.
    nonisolated(unsafe) static var assetHoldForTests: (@Sendable () async throws -> Void)?
    /// Tests: holds back what the system says about the tracks once their lists are in.
    nonisolated(unsafe) static var answerHoldForTests: (@Sendable () async -> Void)?
    private var assetHasAnswered = false
    /// The lists of sound and subtitles are in (or will not come). A slow file can be ready before that.
    private(set) var tracksAreKnown = false
    private(set) var choiceIsMade = false
    /// The item is ready and the asset has not answered yet.
    private var waitsForAsset = false
    /// The asset said that something of the file would be missing here; the extended engine takes it.
    private var isRefused = false
    private(set) var isClosed = false

    private func becomeReady() {
        waitsForAsset = false
        delegate?.engineDidBecomeReady(self)
        if pendingPlay { pendingPlay = false; play() }
    }

    private func heardFromAsset(_ missing: String?) {
        guard !assetHasAnswered, !isClosed else { return }
        assetHasAnswered = true
        if let missing {
            waitsForAsset = false
            isRefused = true
            delegate?.engine(self, didFail: NSError(domain: "Reel", code: 4, userInfo: [NSLocalizedDescriptionKey: missing]))
        } else if waitsForAsset {
            becomeReady()
        }
    }

    /// How long a local file may play without a picture before Reel asks where it is.
    nonisolated(unsafe) static var pictureLimit: TimeInterval = 2
    private var pictureIsWatched = false
    private var pictureWasAsked = false

    /// The net under all of it: the asset said it can decode the picture, the clock runs, and none ever came (Motion JPEG with an odd sampling does this). The
    /// layer knows, also without a window or with the screen locked; for a file that is right it says so before the first Play, and nothing is asked at all.
    private func watchFirstPicture() {
        guard !pictureIsWatched, !pictureWasAsked, let item, info?.primaryVideo != nil, url.isFileURL, !playerLayer.isReadyForDisplay else { return }
        pictureIsWatched = true
        let start = currentTime
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pictureLimit) { [weak self, weak item] in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item, !self.isClosed else { return }
                self.pictureIsWatched = false
                // Paused: the next Play watches again. A receiver shows the picture itself.
                guard self.isPlaying, !self.playerLayer.isReadyForDisplay, !self.player.isExternalPlaybackActive else { return }
                guard abs(self.currentTime - start) > 0.3 else { self.watchFirstPicture(); return }   // it has not begun
                self.pictureWasAsked = true
                Task { [weak self, url = self.url, place = self.currentTime] in
                    guard await SystemPlayerCheck.staysBlack(url, at: place), let self, !self.isClosed, !self.playerLayer.isReadyForDisplay, !self.player.isExternalPlaybackActive else { return }
                    self.delegate?.engine(self, didFail: NSError(domain: "Reel", code: 5, userInfo: [NSLocalizedDescriptionKey: "AVFoundation shows no picture of this file"]))
                }
            }
        }
    }

    /// Where the viewer wants to be: a jump on its way counts before the player's clock shows it.
    var wantedTime: Double { pendingSeekTarget ?? currentTime }

    /// Where the newest seek is going until the player confirms it (its clock reads the old position meanwhile).
    private var pendingSeekTarget: Double?
    private var seekGeneration = 0
    /// A seek the player has not finished yet.
    var isSeeking: Bool { pendingSeekTarget != nil }
    /// A frame step was asked for and its picture has not been handed to the projection view yet: the player's clock moves at once, the picture of a
    /// step backward in a long group of pictures only after they were decoded again. There is no completion to wait for.
    private(set) var awaitingSteppedPicture = false
    func steppedPictureArrived() { awaitingSteppedPicture = false }

    /// Play at the end of the file starts over, unless a seek is still on its way: the player's clock reads the old position
    /// (the end) until the seek lands, and starting over then would throw the seek away.
    nonisolated static func playStartsOver(pendingSeek: Double?, current: Double, duration: Double) -> Bool {
        duration > 0 && (pendingSeek ?? current) >= duration - 0.05
    }

    func play() {
        guard !driveIsGone else { return }
        guard item?.status == .readyToPlay, !waitsForAsset, !isRefused else { pendingPlay = true; return }
        // A seek still in flight decides where playback is: the player's own clock may still read the old position (the end).
        if Self.playStartsOver(pendingSeek: pendingSeekTarget, current: currentTime, duration: duration) { seek(to: 0) }
        pausedByViewer = false
        player.rate = desiredRate
        frameMeter.counter.reset()
        frameMeter.setRate(desiredRate)
        isPlaying = true
        watchFirstPlay()
        watchFirstPicture()
    }

    /// A local file AVFoundation calls ready but then never plays (the player pauses itself at once; an MP3 inside an MP4 does this at random) would sit
    /// on a still picture for good. If the first Play moves the clock nowhere within the silence limit, the file goes to the extended engine like one that
    /// never opened. Pause cancels the watch, so a viewer who pauses is never taken for a stall.
    private func watchFirstPlay() {
        guard !firstPlayWatched, let item, url.isFileURL else { return }
        firstPlayWatched = true
        playRequested = true
        let start = player.currentTime().seconds
        firstPlayStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.silenceLimit) { [weak self, weak item] in
            MainActor.assumeIsolated {
                guard let self, let item, self.item === item, self.playRequested, item.status == .readyToPlay else { return }
                let now = self.player.currentTime().seconds
                guard abs(now - start) < 0.05 else { return }
                self.delegate?.engine(self, didFail: NSError(domain: "Reel", code: 3, userInfo: [NSLocalizedDescriptionKey: "AVFoundation did not play this file", NativeEngine.playWantedKey: true]))
            }
        }
    }

    var isAboutToPlay: Bool { pendingPlay }

    var canStartAtHostTime: Bool { item?.status == .readyToPlay && !isRefused && !isPlaying && pendingSeekTarget == nil && loadedDuration > 0 }

    /// Music hand-over: the first sample plays at `host` on the host clock.
    func startPlaying(atHostTime host: CMTime) {
        guard item?.status == .readyToPlay else { return }
        pendingPlay = false
        pausedByViewer = false
        player.automaticallyWaitsToMinimizeStalling = false
        player.setRate(desiredRate, time: .invalid, atHostTime: host)
        isPlaying = true
    }

    func pause() {
        pausedByViewer = true
        playRequested = false
        pendingPlay = false
        player.pause()
        frameMeter.setRate(0)
        isPlaying = false
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        letIdleTapGo()
        seek(exactlyTo: CMTime(seconds: max(0, seconds), preferredTimescale: 90_000))
    }

    private func seek(exactlyTo target: CMTime) {
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeekTarget = target.seconds
        awaitingSteppedPicture = false
        frameMeter.counter.beginSeek()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeekTarget = nil
                self.frameMeter.counter.endSeek()
            } }
        }
    }

    /// The system's player goes to the nearest key picture, seconds away, when a video output or a tap for the sound is added to what it plays or taken off (macOS 27.3): back to
    /// where it was, or on to where the viewer is going. A live stream has no such place.
    func holdPlace(of changed: AVPlayerItem, at place: CMTime) {
        guard !isClosed, changed === item, changed.status == .readyToPlay, place.isNumeric, duration > 0 else { return }
        // (The time itself: in whole ninety-thousandths it would lie before the beginning of the picture that stands, and the one before it would come.)
        seek(exactlyTo: pendingSeekTarget.map { CMTime(seconds: $0, preferredTimescale: 90_000) } ?? max(place, .zero))
    }

    /// The statistics are no longer being looked at (panel closed, window hidden): the frame meter goes now.
    func releaseStatistics() { frameMeter.detach() }

    func stepFrame(forward: Bool) {
        pause()
        // At either end of the file nothing moves and no picture follows.
        awaitingSteppedPicture = forward ? duration <= 0 || currentTime < duration - 0.05 : currentTime > 0.001
        item?.step(byCount: forward ? 1 : -1)
    }

    func selectAudioTrack(_ id: String?) {
        soundPinnedOff = id == nil
        select(id, in: audibleGroup, prefix: "a")
    }
    /// `--no-video`: the picture's track is switched off, the sound plays on.
    func setVideoOff(_ off: Bool) {
        for track in item?.tracks ?? [] where track.assetTrack?.mediaType == .video { track.isEnabled = !off }
    }
    func selectSubtitleTrack(_ id: String?) {
        subtitlesPinnedOff = id == nil
        select(id, in: legibleGroup, prefix: "l")
    }
    /// Nothing is on, and that is to stay so: what the system player still chooses by itself is taken back. Nobody is told, for nothing has changed.
    func keepSubtitlesOff() {
        subtitlesPinnedOff = true
        takesBackWhatIsOff()
    }

    func shutdown() {
        EngineCensus.watch?(self, true)
        isClosed = true
        refreshLines()
        frameMeter.detach()
        driveWatch?.stop()
        driveWatch = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observers.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
        notificationTokens.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Media selection

    private func options(in group: AVMediaSelectionGroup?, prefix: String) -> [TrackOption] {
        guard let group else { return [] }
        let isText = prefix == "l"
        let known = streams(of: group, isText: isText), named = titlesInFile(known)
        // (The file can say it in a way the system player does not read.)
        let forced = isText ? Set(known.filter(\.stream.isForced).map(\.index)) : []
        return group.options.enumerated().filter { !isText || !emptyOptions.contains($0.offset) }.map { index, option in
            var name = option.displayName
            if name.isEmpty || name.localizedCaseInsensitiveContains("unknown language") {
                // A closed-caption track the system lists without a language (a QuickTime caption track) is still named for what it is.
                name = prefix == "a" ? "Audio track \(index + 1)" : (option.mediaType == .closedCaption ? "Closed Captions" : "Subtitle track \(index + 1)")
            }
            var parts: [String] = [name]
            if let title = named[index] {
                // (The name in the file says "Forced" and the system's does too: once is enough.)
                if title.localizedCaseInsensitiveContains("forced") { parts[0] = name.replacingOccurrences(of: " Forced", with: "") }
                parts.insert(title, at: 0)
            }
            if option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) || option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility) { parts.append("SDH") }
            let isForced = isText && (forced.contains(index) || option.hasMediaCharacteristic(.containsOnlyForcedSubtitles))
            if isForced, !parts.contains(where: { $0.localizedCaseInsensitiveContains("forced") }) { parts.append("Forced") }
            return TrackOption(id: "\(prefix):\(index)", title: parts.joined(separator: " · "),
                               language: Self.language(of: option),
                               isForced: isForced,
                               isMachineMade: prefix == "l" && option.hasMediaCharacteristic(.machineGenerated))
        }
    }

    /// The options of a group with the streams of the file they are. Only when the two lists are the same tracks: as many, in the same languages.
    private func streams(of group: AVMediaSelectionGroup, isText: Bool) -> [(index: Int, option: AVMediaSelectionOption, stream: StreamInfo)] {
        let shown = group.options.enumerated().filter { !isText || (!twinOptions.contains($0.offset) && !$0.element.hasMediaCharacteristic(.machineGenerated)) }
        guard let streams = isText ? info?.subtitleStreams : info?.audioStreams, streams.count == shown.count,
              zip(shown, streams).allSatisfy({ Self.language(of: $0.element) == LanguageCodes.normalize($1.language) }) else { return [] }
        return zip(shown, streams).map { ($0.offset, $0.element, $1) }
    }

    /// What the file calls the tracks that the system player gives one and the same name ("English" and "English" for the film's sound and its commentary),
    /// by their positions in the group.
    private func titlesInFile(_ known: [(index: Int, option: AVMediaSelectionOption, stream: StreamInfo)]) -> [Int: String] {
        let names = Dictionary(grouping: known, by: \.option.displayName)
        return Dictionary(uniqueKeysWithValues: known.compactMap { index, option, stream in
            guard names[option.displayName, default: []].count > 1, let title = stream.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  title.caseInsensitiveCompare(option.displayName) != .orderedSame else { return nil }
            return (index, title)
        })
    }

    /// The stream of the file that an audio or text option is; nil where the two lists cannot be told to be the same tracks.
    func stream(of id: String) -> Int? {
        let isText = id.hasPrefix("l:")
        guard let group = isText ? legibleGroup : audibleGroup else { return nil }
        return streams(of: group, isText: isText).first { "\(isText ? "l" : "a"):\($0.index)" == id }?.stream.index
    }

    /// The stream of the file that a text option shows whole; nil for one that Reel cannot read (a picture track, one that is not in the file) or should
    /// not (a film from a server, where the read would compete with the film).
    func textStream(of id: String) -> Int? {
        guard url.isFileURL, let group = legibleGroup, let known = streams(of: group, isText: true).first(where: { "l:\($0.index)" == id }), !known.stream.isBitmapSubtitle,
              known.option.mediaType == .subtitle || known.option.mediaType == .text else { return nil }
        return known.stream.index
    }

    /// AVFoundation offers every text track of an MP4 twice: the track, and a "Forced" one with those of its lines that are marked as forced. Of an ordinary
    /// track no line is, and that one shows nothing; it must not pass for the forced subtitles of the film (ForcedSubtitleRule). The track's own flags say
    /// whether it has such lines. A track of forced lines alone is offered once, as "Forced".
    static func forcedOptions(in group: AVMediaSelectionGroup?, of asset: AVAsset) async -> (twins: Set<Int>, empty: Set<Int>) {
        guard let options = group?.options else { return ([], []) }
        func track(_ option: AVMediaSelectionOption) -> Int? { (option.propertyList() as? [String: Any])?["MediaSelectionOptionsPersistentID"] as? Int }
        var twins = Set<Int>(), empty = Set<Int>()
        for (index, option) in options.enumerated() where option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            guard let id = track(option), options.contains(where: { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) && track($0) == id }) else { continue }
            twins.insert(index)
            guard let own = try? await asset.loadTrack(withTrackID: CMPersistentTrackID(id)), let descriptions = try? await own.load(.formatDescriptions),
                  !descriptions.isEmpty, descriptions.allSatisfy({ description in
                      guard CMFormatDescriptionGetMediaSubType(description) == kCMTextFormatType_3GText else { return false }
                      let flags = CMFormatDescriptionGetExtension(description, extensionKey: kCMTextFormatDescriptionExtension_DisplayFlags) as? NSNumber
                      return UInt32(truncating: flags ?? 0) & UInt32(kCMTextDisplayFlag_forcedSubtitlesPresent) == 0
                  }) else { continue }
            empty.insert(index)
        }
        return (twins, empty)
    }

    /// The real language of an option from its locale tags, not from its display name.
    static func language(of option: AVMediaSelectionOption) -> String? {
        LanguageCodes.normalize(extendedTag: option.extendedLanguageTag, locale: option.locale)
    }

    private func selectedID(in group: AVMediaSelectionGroup?, prefix: String) -> String? {
        guard let group, let item, let selected = item.currentMediaSelection.selectedMediaOption(in: group),
              let index = group.options.firstIndex(of: selected), prefix != "l" || !emptyOptions.contains(index) else { return nil }
        return "\(prefix):\(index)"
    }

    private func select(_ id: String?, in group: AVMediaSelectionGroup?, prefix: String) {
        guard let group, let item else { return }
        guard let id, id.hasPrefix("\(prefix):"), let index = Int(id.dropFirst(2)), group.options.indices.contains(index) else {
            if group.allowsEmptySelection { item.select(nil, in: group) }
            refreshLines()
            delegate?.engineTracksDidChange(self)
            return
        }
        item.select(group.options[index], in: group)
        refreshLines()
        delegate?.engineTracksDidChange(self)
    }
}
