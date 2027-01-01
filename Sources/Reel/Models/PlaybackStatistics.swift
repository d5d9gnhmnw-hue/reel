import Foundation

/// A moment of the playback pipeline, for the statistics overlay and `--decode-test`.
struct PlaybackStatistics: Equatable {
    var engine: EngineKind
    var hdr: HDRStatus = HDRStatus()
    var videoCodec: String?          // "H.264 (High) · 1920×1080 · 23.98 fps"
    var videoVariant: String?        // HLS master playlist: "640×360 · 0.6 Mb/s · Automatic (best of 2)"
    var decoder: String?             // "VideoToolbox (hardware)" / "Software · libavcodec · 10 threads" / "AVFoundation"
    var hardwareDecoding: Bool?      // nil = not knowable
    var pixelFormat: String?         // "420v"
    var framesDelivered: Int?        // frames handed to the renderer so far
    var deliveryRate: Double?        // frames/s over the last sampling interval
    var droppedFrames: Int?          // native: the frame meter's count against the file's picture times, else a stream's access log; nil when not known; extended: the system renderer's count
    var uncheckedFrames: Int?        // native: pictures the frame meter could not tell about; nil when there are none
    var lateFrames: Int?             // native: not known while the layer is what is counted (see NativeFrameMeter); extended: frames enqueued after their presentation time
    /// The native engine's pictures were counted from the layer, which has no figure for late ones.
    var countsFromLayer = false
    var audioUnderruns: Int?         // extended engine only: times the sound ran dry while playing (clock past the end of the sound handed to the renderer)
    var audioUnderrunSeconds: Double?  // extended engine only: total seconds of that silence
    var sourceWaits = 0              // extended engine only: times the film stood because its drive or server did not answer
    var sourceWaitSeconds = 0.0      // extended engine only: how long in all
    var audioCodec: String?          // "AC-3 · 5.1"
    var audioPath: String?           // "libavcodec → PCM float 6 ch · 48 kHz" / "AVFoundation"
    var audioOutput: String?         // "5.1 → PCM float 6 ch · MPEG 5.1 A": source layout → what the renderer is handed
    var audioDevice: String?         // "MacBook Pro Speakers · built-in · 2 ch · 48 kHz"
    var airPlay: String?             // "Sound on Kitchen · picture on this Mac": where AirPlay sends the picture and sound
    var audioInfo: String?           // "48 kHz · 24-bit · 5.1(side) · decoded to PCM"
    var audioHandling: String?       // "DTS decoded here; this output does not accept DTS pass-through"
    var audioDelayLine: String?      // "video +0.20 s · Bluetooth Speaker +0.15 s = +0.35 s"
    var audioDownmix: String?        // "Dolby Surround-Compatible Stereo"
    var audioSpatial: String?        // "multichannel allowed · system decides per output"
    var audioVolumeBoost: String?    // "+6.0 dB (volume 200%)" (only while the volume is above 100%)
    /// Equalizer, stereo mode, Normalize Volume, pass-through, speed and chosen device (filled by the window, see PlayerModel+AudioStage.swift).
    var audioStageRows: [Row] = []
    /// The rewind buffer of a live stream and the growing-file follower (Shift/, Growth/): shown whenever they exist.
    var sourceRows: [Row] = []
    var audioNightMode: String?      // "On · gain −7.2 dB now" (only while the switch is on)
    var audioDialogueBoost: String?  // "On · center +5 dB" / "On · no center channel …"
    var buffers: String?             // "video 48 pkts · 5 frames / audio 96 · 12"
    var bitRate: String?
    /// A live source (camera, capture card, microphone, screen): the Device, Format and Dropped rows.
    var live: LiveStatistics?
    var damageSkipped: String?       // extended engine, only when a damaged file made it drop something: "2 damaged pictures skipped"
    var captions: String?            // extended engine, while a closed-caption channel is chosen: "CC1 · read from the stream, not decoded · 614 of 614 pictures · 4.7 µs each"
    /// Extended engine: the picture was rearranged on the CPU ("yuv444p10le → P410 (4:4:4, 10-bit) on the CPU · 3.1 ms a picture · why, range, matrix").
    var softwareConversion: String?
    var softwareConversionWhy: String?
    var deinterlacing: String?       // extended engine: "Off (progressive)" / "On · bwdif · 59.94 fields/s · top field first"

    /// "none" / "2 · 0.31 s of silence"; nil when no sound has been watched (no sound, or not started).
    var audioUnderrunText: String? {
        guard let count = audioUnderruns else { return nil }
        return count == 0 ? "none" : "\(count) · \(String(format: "%.2f", audioUnderrunSeconds ?? 0)) s of silence"
    }

    /// "2 · 9.1 s"; nil while the drive or the server kept up.
    var sourceWaitText: String? { sourceWaits == 0 ? nil : "\(sourceWaits) · \(String(format: "%.1f", sourceWaitSeconds)) s" }

    static func fps(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f fps", value)
    }
}
