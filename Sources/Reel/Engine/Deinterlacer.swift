import CFFmpeg
import Foundation

/// How a decoder treats frames the codec flags as interlaced.
enum DeinterlaceMode: Equatable {
    /// Deinterlace exactly the frames flagged interlaced, one output per field.
    case automatic
    /// Leave every frame as decoded (tests, A/B comparison). `REEL_DEINTERLACE=off` selects this from the environment.
    case off
    /// Deinterlace every frame, flagged or not (Video ▸ Deinterlace ▸ On, for files whose flags are wrong).
    case forced

    static var fromEnvironment: DeinterlaceMode {
        let value = ProcessInfo.processInfo.environment["REEL_DEINTERLACE"]?.lowercased()
        return value == "off" || value == "0" ? .off : .automatic
    }
}

/// The filter that does the work. Both are software filters (see the notes below); bwdif is the better picture, yadif the cheaper one.
enum DeinterlaceMethod: Equatable {
    case bwdif, yadif
}

/// Deinterlacing stage of the extended engine's video path.
///
/// WHY libavfilter bwdif and not a system API. Measured on macOS 27, Apple M5 Max:
///  - VideoToolbox's own deinterlacer (kVTDecompressionPropertyKey_FieldMode / DeinterlaceMode) belongs to a
///    VTDecompressionSession that VideoToolbox itself decodes into. Reel decodes through libavcodec's
///    hwaccel, which owns the session and exposes no such property, so the setting is unreachable; and its
///    modes are a 0.25-0.5-0.25 vertical filter (blur, half the vertical resolution) or a temporal mode that
///    needs frame-by-frame session control. It is also single-rate.
///  - Core Image has no deinterlace filter, and VTFrameProcessor (the new Video Toolbox processors) offers frame
///    rate conversion, super resolution, noise reduction and motion blur but no deinterlacing.
///  - A hand-written Metal kernel would work on the pixel buffers, but would be a second implementation of
///    something libavfilter ships and tunes; not worth the risk given the measured cost below.
///  - `yadif_videotoolbox` (libavfilter's Metal compute filter, no CPU round trip) was tried for hardware frames and
///    rejected: on macOS 27 with FFmpeg 9.0.1 it over-releases a pixel buffer and the process crashes a moment later
///    (objc_release in the main run loop's autorelease pool; reproduced with field-coded HEVC through `--save-frame`).
///    Hardware frames are therefore copied out (hwdownload; unified memory on Apple silicon) and go through bwdif too.
///  - Interlaced H.264 does not even reach VideoToolbox here: libavcodec's VideoToolbox hwaccel refuses interlaced
///    H.264 ("Failed setup for format videotoolbox_vld"), and this Mac has no VideoToolbox MPEG-2 decoder. Both
///    decode in software, so those frames are already in memory. Field-coded HEVC does decode in hardware.
///  - bwdif (Bob Weaver Deinterlacing Filter) is yadif's successor: the same temporal/spatial check with a better
///    interpolator (fewer jaggies on edges and text) and slice threading.
///
/// Measured (Apple M5 Max, release build, 1080i29.97 H.264 8 Mbps, software decode, 11 s of playback):
///    CPU time 2.3 s without the stage, 4.0 s with it: the stage costs about 15% of one core at 59.94 fields/s
///    (the decode itself about 21%), 0 dropped and 0 late frames either way, resident memory +10 MB.
///    Combing (share of pixels forming comb teeth, testsrc2): 3.5x to 6x the progressive level as decoded,
///    0.3x to 0.8x after the stage (DeinterlaceTests prints the numbers).
///
/// One filter graph per stream shape. It is created lazily on the first frame flagged interlaced, so a
/// progressive file never builds one, and is rebuilt after a seek or when the frame size or format changes.
/// `deint=interlaced` makes the filter pass frames flagged progressive through untouched (soft-telecined film,
/// progressive frames inside an interlaced stream, progressive stretches in broadcast), so decoder flags alone
/// decide, never the stream's field_order (which many files get wrong). Double rate (`mode=send_field`)
/// gives one output per field: 25 fps interlaced becomes 50 fps, 29.97 becomes 59.94, with output timestamps at
/// the middle of each source frame's interval.
final class Deinterlacer {
    private var handle: OpaquePointer?
    let filterName: String
    /// Time base of the frames that come out; half the input's, because every field is its own frame.
    let outputTimeBase: AVRational
    let isHardware: Bool
    private let width: Int32
    private let height: Int32
    private let format: Int32

    /// Nil when libavfilter cannot build a graph for these frames.
    init?(sample: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, threads: Int?, method: DeinterlaceMethod = .bwdif, allFrames: Bool = false) {
        guard let created = reel_deint_create(sample, timeBase, 1, Int32(threads ?? 0), method == .yadif ? 1 : 0, allFrames ? 1 : 0) else { return nil }
        handle = created
        filterName = String(cString: reel_deint_filter_name(created))
        outputTimeBase = reel_deint_time_base(created)
        isHardware = sample.pointee.hw_frames_ctx != nil
        width = sample.pointee.width
        height = sample.pointee.height
        format = sample.pointee.format
    }

    deinit {
        reel_deint_free(&handle)
    }

    /// Whether frames shaped like `frame` still fit this graph.
    func accepts(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        frame.pointee.width == width && frame.pointee.height == height && frame.pointee.format == format
            && (frame.pointee.hw_frames_ctx != nil) == isHardware
    }

    /// Hands the frame's buffers to the graph (the frame is left empty). Nil drains.
    func send(_ frame: UnsafeMutablePointer<AVFrame>?) -> Int32 {
        reel_deint_send(handle, frame)
    }

    func receive(into frame: UnsafeMutablePointer<AVFrame>) -> Int32 {
        reel_deint_receive(handle, frame)
    }
}

/// What the deinterlacer has done so far, for the statistics overlay and `--decode-test`.
struct DeinterlaceReport: Equatable {
    var mode: DeinterlaceMode = .automatic
    /// Filter in use ("bwdif", or "bwdif (copied from VideoToolbox)"); empty until the first interlaced frame.
    var method = ""
    var decodedFrames = 0
    /// Frames the decoder flagged interlaced.
    var interlacedFrames = 0
    /// Interlaced frames the filter actually deinterlaced.
    var deinterlacedFrames = 0
    var topFieldFirstFrames = 0
    /// Frames delivered after the stage (all of them, over the whole session).
    var outputFrames = 0
    /// Frames since the last seek and the time between the first and the last of them (for the output rate).
    var spanFrames = 0
    var spanStart: Double?
    var spanEnd = 0.0
    /// The graph could not be built; interlaced frames pass through as decoded.
    var failed = false
    /// The container's field_order tag says interlaced (a hint; the frames decide).
    var streamTaggedInterlaced = false

    var isActive: Bool { deinterlacedFrames > 0 && !failed }
    /// Output frames per second between the first and last frame since the last seek, from their timestamps; nil until two exist.
    var outputRate: Double? {
        guard let start = spanStart, spanFrames > 1, spanEnd > start else { return nil }
        return Double(spanFrames - 1) / (spanEnd - start)
    }
    /// True once frames come out at field rate (a double-rate graph is running).
    var isDoubleRate: Bool { isActive }

    /// "On · bwdif · 59.94 fields/s · top field first", "Off (progressive)".
    var summary: String {
        if mode == .off { return "Off (disabled)" }
        if decodedFrames == 0 { return "Waiting for the first frame" }
        if failed { return "Unavailable · interlaced frames shown as decoded" }
        guard isActive else {
            return streamTaggedInterlaced ? "Off (progressive frames in a stream tagged interlaced)" : "Off (progressive)"
        }
        var parts = ["On", method]
        if let rate = outputRate { parts.append(String(format: "%.2f fields/s", rate)) }
        let top = topFieldFirstFrames * 2 >= deinterlacedFrames
        parts.append(top ? "top field first" : "bottom field first")
        if interlacedFrames * 20 < decodedFrames * 19 {
            // Mixed content: most frames are progressive, or progressive stretches alternate with interlaced ones.
            parts.append(String(format: "%.0f%% of frames interlaced", 100 * Double(interlacedFrames) / Double(max(1, decodedFrames))))
        }
        return parts.joined(separator: " · ")
    }

    /// One line for `--decode-test`: counts, then the output rate.
    var debugLine: String {
        let rate = outputRate.map { String(format: "%.2f", $0) } ?? "-"
        return "mode=\(mode == .off ? "off" : mode == .forced ? "on" : "auto") method=\(method.isEmpty ? "-" : method) decoded=\(decodedFrames) interlaced=\(interlacedFrames) deinterlaced=\(deinterlacedFrames) output=\(outputFrames) rate=\(rate) fps tff=\(topFieldFirstFrames) failed=\(failed ? "yes" : "no")"
    }
}
