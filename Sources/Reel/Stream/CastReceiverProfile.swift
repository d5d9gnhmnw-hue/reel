import Foundation

/// What a Chromecast model is known to play, from Google's published device specifications (not verified against real devices here: none is
/// available to Reel's tests). Only models named below are judged; an unknown model gets no warning and the stream goes out as planned.
struct CastReceiverProfile: Equatable, Sendable {
    var name: String
    var playsHEVC: Bool
    var showsHDR: Bool
    var playsPictures = true
    /// The largest picture and the most pictures a second the model takes, by codec, from Google's "Supported Media for Google Cast"
    /// (developers.google.com/cast/docs/media). A name that stands for several generations ("Chromecast") has the newest one's figures.
    var h264 = Limit.fullHD60
    var hevc = Limit.uhd60

    /// Sides are given for a wide picture; an upright one is judged turned.
    struct Limit: Equatable, Sendable {
        var long: Int
        var short: Int
        var framesPerSecond: Double
        /// The same for a picture of at most 1920 by 1080, where that is more: a receiver that shows 4K at 30 pictures a second (H.264 level 5.1) shows 1080p at 60.
        var fullHDFramesPerSecond = 0.0
        static let hd30 = Limit(long: 1280, short: 720, framesPerSecond: 30), hd60 = Limit(long: 1280, short: 720, framesPerSecond: 60)
        static let fullHD60 = Limit(long: 1920, short: 1080, framesPerSecond: 60)
        static let uhd30 = Limit(long: 4096, short: 2160, framesPerSecond: 30, fullHDFramesPerSecond: 60), uhd60 = Limit(long: 4096, short: 2160, framesPerSecond: 60)

        func takesSize(width: Int, height: Int) -> Bool { max(width, height) <= long && min(width, height) <= short }
        /// The most pictures a second at this size.
        func rate(width: Int, height: Int) -> Double { max(width, height) <= 1920 && min(width, height) <= 1080 ? max(framesPerSecond, fullHDFramesPerSecond) : framesPerSecond }
        /// 59.94 and the like count as the round figure.
        func takes(width: Int, height: Int, framesPerSecond fps: Double) -> Bool { takesSize(width: width, height: height) && fps <= rate(width: width, height: height) + 0.5 }
        func takes(_ v: StreamInfo) -> Bool { takes(width: v.width, height: v.height, framesPerSecond: v.steadyFrameRate) }

        /// The picture brought inside the limit, its shape kept, both sides even.
        func fitted(width: Int, height: Int) -> (width: Int, height: Int) {
            guard !takesSize(width: width, height: height), width > 0, height > 0 else { return (width, height) }
            let scale = min(Double(long) / Double(max(width, height)), Double(short) / Double(min(width, height)))
            return (max(2, Int((Double(width) * scale).rounded()) & ~1), max(2, Int((Double(height) * scale).rounded()) & ~1))
        }

        var text: String {
            let size = short == 2160 ? "4K" : "\(short)p"
            return "\(size) at \(Int(framesPerSecond)) pictures a second"
        }
    }

    /// The profile for the `md` value a Chromecast announces ("Chromecast", "Chromecast Ultra", "Google Nest Hub"...), nil when the model is not known.
    static func profile(model: String) -> CastReceiverProfile? {
        let m = model.lowercased().trimmingCharacters(in: .whitespaces)
        switch m {
        case "chromecast": return CastReceiverProfile(name: model, playsHEVC: false, showsHDR: false)
        case "chromecast ultra": return CastReceiverProfile(name: model, playsHEVC: true, showsHDR: true)
        case "chromecast with google tv": return CastReceiverProfile(name: model, playsHEVC: true, showsHDR: true, h264: .uhd30)
        case "google tv streamer": return CastReceiverProfile(name: model, playsHEVC: true, showsHDR: true, h264: .uhd60)
        case "google nest hub", "google home hub": return CastReceiverProfile(name: model, playsHEVC: false, showsHDR: false, h264: .hd60)
        case "google nest hub max": return CastReceiverProfile(name: model, playsHEVC: false, showsHDR: false, h264: .hd30)
        case "chromecast audio", "google home", "google home mini", "google home max", "nest mini": return CastReceiverProfile(name: model, playsHEVC: false, showsHDR: false, playsPictures: false)
        default: return nil
        }
    }

    /// What the check finds for a file.
    struct Assessment: Equatable {
        /// A plain sentence for the sheet, nil when nothing is wrong.
        var warning: String?
        /// The video must be converted to H.264 for this receiver.
        var convertToH264 = false
        /// Nothing can be done (a speaker was chosen for a video).
        var refuses = false
    }

    func assess(_ info: MediaInfo) -> Assessment {
        guard let v = info.primaryVideo else { return Assessment() }
        if !playsPictures { return Assessment(warning: "\(name) plays sound only, so it cannot show this video.", refuses: true) }
        if !playsHEVC, v.codecName == "hevc" || v.bitDepth > 8 {
            let range = v.isHDR && !showsHDR ? " It does not show HDR, so HDR is converted to standard range." : ""
            return Assessment(warning: "\(name) does not play HEVC or 10-bit video, so Reel converts the video to H.264 for it." + range, convertToH264: true)
        }
        if v.isHDR, !showsHDR {
            return Assessment(warning: "\(name) does not show HDR, so Reel converts the video to standard range for it.", convertToH264: true)
        }
        let own = v.codecName == "hevc" && playsHEVC ? hevc : h264
        if !own.takes(v) {
            // A receiver that plays HEVC is sent HEVC instead, which it takes larger.
            if playsHEVC, hevc.takes(v) {
                return Assessment(warning: "\(name) takes H.264 only up to \(h264.text), so Reel converts the video to HEVC for it.")
            }
            let limit = playsHEVC && v.codecName == "hevc" ? hevc : h264
            return Assessment(warning: "\(name) takes video up to \(limit.text), so Reel converts the video for it.", convertToH264: !playsHEVC)
        }
        return Assessment()
    }
}
