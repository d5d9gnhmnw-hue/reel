import AVFoundation
import Foundation

/// A selectable audio or subtitle track, whichever engine provides it.
struct TrackOption: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    var isBitmapSubtitle = false
    /// Normalized primary language code ("en", "de") when the engine knows it.
    var language: String? = nil
    /// The track only carries forced subtitles (foreign-language parts), when the engine knows it.
    var isForced = false
    /// Captions the Mac makes itself from the sound ("English Transcribed"): shown when they are chosen, never instead of real subtitles.
    var isMachineMade = false
    /// Why the track is listed but cannot be chosen (Teletext, which this build cannot decode); nil for a track that can be.
    var disabledReason: String? = nil
}

@MainActor
protocol PlaybackEngineDelegate: AnyObject {
    func engineDidBecomeReady(_ engine: PlaybackEngine)
    func engine(_ engine: PlaybackEngine, timeDidChange time: Double)
    func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool)
    func engineDidReachEnd(_ engine: PlaybackEngine)
    func engine(_ engine: PlaybackEngine, didFail error: Error)
    func engineTracksDidChange(_ engine: PlaybackEngine)
    /// Something about the picture the viewer should be told (Dolby Vision that is not being processed, for one).
    func engine(_ engine: PlaybackEngine, hdrNotice text: String)
    /// Night Mode / Dialogue Boost turned out to be impossible for what is playing (or possible again): see `audioEnhancementUnavailableReason`.
    func engineAudioEnhancementAvailabilityDidChange(_ engine: PlaybackEngine)
    /// Whether the window records, streams or casts, so a sleep of the Mac does not end its playing.
    func engineGoesOnAfterSleep(_ engine: PlaybackEngine) -> Bool
}

extension PlaybackEngineDelegate {
    func engine(_ engine: PlaybackEngine, hdrNotice text: String) {}
    func engineAudioEnhancementAvailabilityDidChange(_ engine: PlaybackEngine) {}
}

/// Tests count the engines that are opened and closed (every opened engine must be closed exactly once). Nil in the app.
@MainActor
enum EngineCensus {
    static var watch: ((_ engine: AnyObject, _ closed: Bool) -> Void)?
}

/// What a player window drives. Two implementations: `NativeEngine` (AVPlayer)
/// and `HybridEngine` (FFmpeg + AVSampleBufferDisplayLayer).
@MainActor
protocol PlaybackEngine: AnyObject {
    var delegate: PlaybackEngineDelegate? { get set }
    var kind: EngineKind { get }
    var layer: CALayer { get }
    var info: MediaInfo? { get }
    var duration: Double { get }
    var currentTime: Double { get }
    var naturalSize: CGSize { get }
    var isPlaying: Bool { get }
    var rate: Float { get set }
    var volume: Float { get set }
    var isMuted: Bool { get set }
    var audioTracks: [TrackOption] { get }
    var subtitleTracks: [TrackOption] { get }
    var selectedAudioTrackID: String? { get }
    var selectedSubtitleTrackID: String? { get }
    var chapters: [ChapterInfo] { get }
    /// Cues the window draws itself (the native engine renders its own and returns nil).
    var embeddedSubtitles: SubtitleTrack? { get }
    /// Human-readable decode path for the info sheet.
    var decoderDescription: String { get }
    var usesHardwareDecoding: Bool? { get }
    /// The HDR system the current video is tagged for, and whether the layer has opted into EDR.
    var hdrStatus: HDRStatus { get }
    /// Live pipeline numbers; delivery rates are deltas since the previous call.
    func statistics() -> PlaybackStatistics
    /// Nobody is looking at the statistics any more: stop whatever only `statistics()` set going.
    func releaseStatistics()
    /// Waits for whatever the statistics read asynchronously (the native engine's access log) so the next `statistics()` is current: end-of-run reports use it.
    func settleStatistics() async

    func load()
    func play()
    func pause()
    func seek(to seconds: Double)
    func stepFrame(forward: Bool)
    /// Night Mode and Dialogue Boost (see AudioDynamics); a change takes effect at once without losing the position.
    func setAudioEnhancement(night: Bool, dialogue: Bool)
    var audioEnhancementReadout: AudioEnhancementBox.Readout { get }
    /// Why a switch that is on cannot change the sound of what is playing (a stream the system will not tap), nil when it can.
    var audioEnhancementUnavailableReason: String? { get }
    /// The Mac went to sleep while this was playing and it will start again when the Mac wakes (only Reel's own player stops for sleep).
    var willPlayAfterWake: Bool { get }
    /// Told to play and not playing yet (still filling its queues).
    var isAboutToPlay: Bool { get }
    func selectAudioTrack(_ id: String?)
    func selectSubtitleTrack(_ id: String?)
    /// Picture adjustments and filters (Video Adjustments panel): nil shows the picture exactly as decoded. Only the extended engine has the GPU stage.
    func setPictureAdjustments(_ adjustments: PictureAdjustments?)
    /// Video ▸ Deinterlace (extended engine only; takes effect from the playhead).
    func setDeinterlace(_ choice: DeinterlaceChoice)
    /// Command line `--no-video`: play the sound only (no picture is decoded or shown); false brings the picture back. Both engines.
    func setVideoOff(_ off: Bool)
    /// One line for the statistics row; nil on an engine without the stage.
    var pictureProcessingSummary: String? { get }
    /// Why the stage cannot work on what is playing (a stream the system decodes itself), nil when it can.
    var pictureProcessingUnavailableReason: String? { get }
    /// The decoded pictures for the 360 / 3D renderer (Engine/Projection); nil when the engine has none to give.
    var projectionSource: (any ProjectionFrameSource)? { get }
    func shutdown()
    /// Music hand-over (Music/PlayerModel+MusicQueue.swift): a loaded, paused engine whose first run is buffered can be started at an exact host-clock time.
    var canStartAtHostTime: Bool { get }
    func startPlaying(atHostTime host: CMTime)
    /// A live stream with a rewind buffer, or a file still being written: where its timeline starts and ends right now (nil for everything else).
    var liveTimeline: LiveTimeline? { get }
    /// Playback ▸ Go to Live / Go to End: the newest picture.
    func goToLiveEdge()
    /// What the source layer reports (rewind buffer, growing file) for the statistics panel.
    var sourceStatisticsRows: [PlaybackStatistics.Row] { get }
}

extension PlaybackEngine {
    func releaseStatistics() {}
    var liveTimeline: LiveTimeline? { nil }
    func goToLiveEdge() {}
    var sourceStatisticsRows: [PlaybackStatistics.Row] { [] }
    func setPictureAdjustments(_ adjustments: PictureAdjustments?) {}
    func setDeinterlace(_ choice: DeinterlaceChoice) {}
    func setVideoOff(_ off: Bool) {}
    var pictureProcessingSummary: String? { nil }
    var pictureProcessingUnavailableReason: String? { nil }
    var canStartAtHostTime: Bool { false }
    func startPlaying(atHostTime host: CMTime) {}
    var audioEnhancementUnavailableReason: String? { nil }
    var willPlayAfterWake: Bool { false }
    var isAboutToPlay: Bool { false }
    var projectionSource: (any ProjectionFrameSource)? { nil }
}

/// What the engine is doing about HDR right now.
struct HDRStatus: Equatable {
    var format: HDRFormat = .sdr
    /// Color tags and static metadata in play (mastering display, light levels, Dolby Vision).
    var metadata = HDRMetadata()
    /// Where the tags came from: "decoded frames" (bitstream) or "container".
    var source = ""
    /// The video layer asks the display for its full range (always true; reported so it can be checked).
    var requestsFullRange = true
    /// The screen the video is on.
    var display = DisplayHDR()
    /// Dolby Vision and HDR10+: which decode path the picture takes and what was passed on (extended engine).
    var dynamic = DynamicHDRReport()

    /// HDR video is on screen above SDR white right now.
    var isDeliveringHDR: Bool { format.isHDR && requestsFullRange && display.isShowingHDR }

    var summary: String {
        guard format.isHDR else { return "SDR" }
        let label = metadata.formatLabel
        if !requestsFullRange { return "\(label) · tone-mapped to SDR (the video layer is not asking for HDR)" }
        if !display.isHDRCapable {
            return "\(label) · tone-mapped: this display is SDR, or its HDR is off in System Settings ▸ Displays"
        }
        if !display.isShowingHDR { return "\(label) · HDR requested, the display has not raised its range" }
        return "\(label) · full HDR · highlights up to \(Self.times(display.currentHeadroom)) SDR white"
    }

    /// "Studio Display XDR · HDR up to 16× · now 4.0×" / "… · SDR only".
    var displaySummary: String {
        let name = display.name.isEmpty ? "Display" : display.name
        guard display.isHDRCapable else { return "\(name) · SDR only (or HDR turned off for it)" }
        return "\(name) · HDR up to \(Self.times(display.potentialHeadroom)) · now \(Self.times(display.currentHeadroom))"
    }

    static func times(_ value: Double) -> String {
        String(format: value >= 10 ? "%.0f×" : "%.1f×", value)
    }

    /// Mastering/light-level line, with the one warning that matters.
    var details: String {
        var text = metadata.details
        // Profile 5 is only right when the system's Dolby Vision decoder shows it; anywhere else the colors are wrong.
        if metadata.needsDolbyVisionProcessing, dynamic.path != .systemDolbyVision {
            text += (text.isEmpty ? "" : " · ") + "profile 5 needs Dolby Vision processing; colors will be wrong (green and purple) without it"
        }
        return text
    }
}

struct EngineOptions {
    var hardwareDecoding = true
    var downmixToStereo = false
    /// Dolby Vision HEVC in MKV goes to the system's own Dolby Vision decoder; off keeps Reel's decode path (base layer).
    var systemDolbyVision = true
}

extension PlaybackEngine {
    func settleStatistics() async {}
}

extension PlaybackEngineDelegate {
    func engineGoesOnAfterSleep(_ engine: PlaybackEngine) -> Bool { false }
}
