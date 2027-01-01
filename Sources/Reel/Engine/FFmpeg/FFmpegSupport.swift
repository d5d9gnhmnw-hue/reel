import CFFmpeg
import CoreMedia
import Foundation

/// Errors from the FFmpeg-backed engine, with FFmpeg's own message attached.
struct FFmpegError: LocalizedError {
    let code: Int32
    let context: String

    init(_ code: Int32, _ context: String) {
        self.code = code
        self.context = context
    }

    var errorDescription: String? { "\(context): \(FFmpeg.message(for: code))" }
}

/// The shape of a film's pixels. What the container says goes before what the pictures say, as in every player: pictures in VP9, AV1 and ProRes
/// cannot say it, and a wrong one is corrected there. A picture that says something else than the first one did is a change in the film and keeps its own.
struct PixelShape {
    private var stated: AVRational?, first: (Int32, Int32)?

    init() {}
    init(_ stream: UnsafeMutablePointer<AVStream>) { stated = Self.stated(by: stream) }

    /// Nil when the container says nothing, or only "square": that is also what a container says that was never told.
    static func stated(by stream: UnsafeMutablePointer<AVStream>) -> AVRational? {
        let s = stream.pointee.sample_aspect_ratio
        return s.num > 0 && s.den > 0 && s.num != s.den ? s : nil
    }

    mutating func apply(to picture: UnsafeMutablePointer<AVFrame>) {
        guard let stated else { return }
        let own = (picture.pointee.sample_aspect_ratio.num, picture.pointee.sample_aspect_ratio.den)
        if first == nil { first = own }
        if first! == own { picture.pointee.sample_aspect_ratio = stated }
    }
}

enum FFmpeg {
    /// One-time setup: FFmpeg logs warnings and errors only.
    static let configure: Void = {
        useTheSystemsCertificates()
        reel_configure_logging(AV_LOG_WARNING)
        LogStore.installFFmpegCapture()
    }()

    /// The bundled OpenSSL looks for certificates where Homebrew keeps them: a Mac without Homebrew has nothing there, and on others the place is outside the
    /// app, where other programs or accounts may write. It gets the file and the folder of macOS instead, which only the system writes. What the person set
    /// themselves (a company's certificate, a server of their own) is left alone. Its settings file is switched off in CFFmpeg (shim.c).
    static func useTheSystemsCertificates() {
        setenv("SSL_CERT_FILE", "/etc/ssl/cert.pem", 0)
        setenv("SSL_CERT_DIR", "/etc/ssl/certs", 0)
    }

    static func message(for code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        if av_strerror(code, &buffer, buffer.count) == 0 {
            return String(cString: buffer)
        }
        return "error \(code)"
    }

    static func check(_ code: Int32, _ context: String) throws {
        if code < 0 { throw FFmpegError(code, context) }
    }

    static func codecName(_ id: AVCodecID) -> String {
        String(cString: avcodec_get_name(id))
    }

    /// Whether this FFmpeg has a decoder for the codec of that name (it knows some only by name, Apple Positional Audio for one).
    static func canDecode(_ name: String) -> Bool {
        guard let descriptor = avcodec_descriptor_get_by_name(name) else { return false }
        return avcodec_find_decoder(descriptor.pointee.id) != nil
    }

    /// The letters of a format tag; nil for none and for one with characters that cannot be written.
    static func tagText(_ tag: UInt32) -> String? {
        let bytes = (0..<4).map { UInt8(truncatingIfNeeded: tag >> (8 * UInt32($0))) }
        return bytes.allSatisfy { (0x20..<0x7F).contains($0) } ? String(decoding: bytes, as: UTF8.self) : nil
    }

    static func codecLongName(_ id: AVCodecID) -> String? {
        guard let descriptor = avcodec_descriptor_get(id), let long = descriptor.pointee.long_name else { return nil }
        return String(cString: long)
    }

    static func dictionaryValue(_ dict: OpaquePointer?, _ key: String) -> String? {
        guard let entry = av_dict_get(dict, key, nil, 0), let value = entry.pointee.value else { return nil }
        let string = String(cString: value)
        return string.isEmpty ? nil : string
    }

    /// Every entry of a dictionary with lower-case keys, long values cut at 200,000 characters (lyrics are the longest tag).
    static func dictionary(_ dict: OpaquePointer?) -> [String: String] {
        var result: [String: String] = [:]
        var entry: UnsafePointer<AVDictionaryEntry>?
        while let next = av_dict_iterate(dict, entry) {
            entry = next
            guard let k = next.pointee.key, let v = next.pointee.value else { continue }
            let value = String(cString: v)
            if !value.isEmpty { result[String(cString: k).lowercased()] = String(value.prefix(200_000)) }
        }
        return result
    }

    static func seconds(_ ts: Int64, _ tb: AVRational) -> Double? {
        guard ts != REEL_AV_NOPTS_VALUE, tb.den != 0 else { return nil }
        return Double(ts) * Double(tb.num) / Double(tb.den)
    }

    /// Exact conversion when the product fits, seconds otherwise.
    static func cmTime(_ ts: Int64, _ tb: AVRational) -> CMTime {
        let (value, overflow) = ts.multipliedReportingOverflow(by: Int64(tb.num))
        if !overflow, tb.den > 0 {
            return CMTime(value: value, timescale: tb.den)
        }
        return CMTime(seconds: seconds(ts, tb) ?? 0, preferredTimescale: 90_000)
    }

    static func rationalDouble(_ r: AVRational) -> Double {
        r.den == 0 ? 0 : Double(r.num) / Double(r.den)
    }

    /// Pictures a second as far as a file says, 0 when it does not. A recording a browser made names neither a rate nor a picture
    /// length, and FFmpeg then gives that of its clock, 1000 a second. More than 240 counts only when the file's own average
    /// says the same, as it does for a real slow-motion film of 480 or 960; otherwise the average is the rate, where the file has one.
    static func pictureRate(_ context: UnsafeMutablePointer<AVFormatContext>?, _ stream: UnsafeMutablePointer<AVStream>) -> Double {
        let stated = rationalDouble(av_guess_frame_rate(context, stream, nil))
        guard stated > 240 else { return stated }
        let average = rationalDouble(stream.pointee.avg_frame_rate)
        return abs(average - stated) <= stated / 10 ? stated : average
    }

    /// The same as a fraction, for an encoder; nil when the file does not say.
    static func pictureRateFraction(_ context: UnsafeMutablePointer<AVFormatContext>?, _ stream: UnsafeMutablePointer<AVStream>) -> AVRational? {
        let guessed = av_guess_frame_rate(context, stream, nil)
        let told = pictureRate(context, stream)
        guard told > 0, guessed.num > 0, guessed.den > 0 else { return nil }
        return told == rationalDouble(guessed) ? guessed : av_d2q(told, 100_000)
    }

    static func pixelFormatName(_ fmt: AVPixelFormat) -> String? {
        guard let name = av_get_pix_fmt_name(fmt) else { return nil }
        return String(cString: name)
    }

    static func channelLayoutDescription(_ layout: UnsafePointer<AVChannelLayout>) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        if av_channel_layout_describe(layout, &buffer, buffer.count) >= 0 {
            return String(cString: buffer)
        }
        return "\(layout.pointee.nb_channels) ch"
    }

    static func colorName(_ raw: String?) -> String? {
        guard let raw, raw != "unknown", raw != "reserved" else { return nil }
        return raw
    }
}

/// An `AVPacket` with Swift ownership.
final class Packet {
    let pointer: UnsafeMutablePointer<AVPacket>

    init?() {
        guard let p = av_packet_alloc() else { return nil }
        pointer = p
    }

    deinit {
        var p: UnsafeMutablePointer<AVPacket>? = pointer
        av_packet_free(&p)
    }

    var streamIndex: Int { Int(pointer.pointee.stream_index) }
    var pts: Int64 { pointer.pointee.pts }
    var dts: Int64 { pointer.pointee.dts }
    var duration: Int64 { pointer.pointee.duration }
    var isKeyframe: Bool { pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 }
}

/// An `AVFrame` with Swift ownership, reused across receive calls.
final class Frame {
    let pointer: UnsafeMutablePointer<AVFrame>

    init?() {
        guard let f = av_frame_alloc() else { return nil }
        pointer = f
    }

    deinit {
        var f: UnsafeMutablePointer<AVFrame>? = pointer
        av_frame_free(&f)
    }

    func unref() { av_frame_unref(pointer) }
}

/// Lets a blocking FFmpeg read or connect be abandoned from another thread: the
/// demuxer's interrupt callback reads this flag between I/O operations.
final class IOInterruptToken: @unchecked Sendable {
    let flag: UnsafeMutablePointer<Int32>

    init() {
        flag = .allocate(capacity: 1)
        flag.initialize(to: 0)
    }

    deinit { flag.deallocate() }

    func cancel() { reel_interrupt_mark(flag, 1) }
    func reset() { reel_interrupt_unmark(flag, 1) }
    var isCancelled: Bool { reel_interrupt_load(flag) & 1 != 0 }

    /// Ends only the read that is running, which had to connect again too often (see `ReconnectLog`): nobody stopped the player.
    func breakOff() { reel_interrupt_mark(flag, 2) }
    /// Whether the read was broken off; the next one runs again.
    func takeBreak() -> Bool {
        guard reel_interrupt_load(flag) & 2 != 0 else { return false }
        reel_interrupt_unmark(flag, 2)
        return true
    }
}

extension FFmpeg {
    /// Double → Int64 without the trap on out-of-range or NaN values that corrupt timestamps produce.
    static func clampedInt64(_ value: Double) -> Int64 {
        if value.isNaN { return 0 }
        if value >= 9.2e18 { return Int64.max }
        if value <= -9.2e18 { return Int64.min }
        return Int64(value)
    }

    static func clampedInt(_ value: Double) -> Int {
        Int(clampedInt64(value))
    }
}
