import Foundation

/// Text forms of a look for the debug flags: `--video-adjust-report`, and `--decode-test` with REEL_VIDEO_ADJUST / REEL_VIDEO_GEOMETRY /
/// REEL_DEINTERLACE_CHOICE.
///   adjustments: "none", "one" (contrast 1.15), "all" (every slider and filter on), or "brightness=0.1,contrast=1.2,saturation=1.3,hue=20,gamma=1.1,sharpen=0.4,denoise=0.3,deband=0.3"
///   geometry:    "turn=1,flipH,flipV,crop=r239" (crop: none, r16x9, r4x3, r185, r239, square)
///   deinterlace: "on", "off", "automatic", optionally "on:yadif"
extension VideoLook {
    static func parse(adjust: String?, geometry: String?, deinterlace: String? = nil) -> VideoLook {
        var look = VideoLook()
        switch adjust?.lowercased() {
        case nil, "", "none": break
        case "one": look.picture.contrast = 1.15
        case "all":
            look.picture.brightness = 0.05; look.picture.contrast = 1.1; look.picture.saturation = 1.2; look.picture.hue = 10
            look.picture.gamma = 1.1; look.picture.sharpen = 0.4; look.picture.denoise = 0.3; look.picture.deband = 0.3
        case let text?:
            for pair in text.split(separator: ",") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2, let v = Double(kv[1]) else { continue }
                switch kv[0] {
                case "brightness": look.picture.brightness = v
                case "contrast": look.picture.contrast = v
                case "saturation": look.picture.saturation = v
                case "hue": look.picture.hue = v
                case "gamma": look.picture.gamma = v
                case "sharpen": look.picture.sharpen = v
                case "denoise": look.picture.denoise = v
                case "deband": look.picture.deband = v
                default: break
                }
            }
        }
        // Through the decoder so the same limits apply as for a stored value.
        if let data = try? JSONEncoder().encode(look.picture), let clamped = try? JSONDecoder().decode(PictureAdjustments.self, from: data) { look.picture = clamped }
        for part in (geometry ?? "").split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            switch kv[0] {
            case "turn": look.geometry.turns = (((kv.count > 1 ? Int(kv[1]) : nil) ?? 1) % 4 + 4) % 4
            case "flipH": look.geometry.flipHorizontal = true
            case "flipV": look.geometry.flipVertical = true
            case "crop": if kv.count > 1, let preset = CropChoice.Preset(rawValue: kv[1]), preset != .blackBars { look.geometry.crop = CropChoice(preset: preset) }
            default: break
            }
        }
        if let text = deinterlace?.lowercased(), !text.isEmpty {
            let parts = text.split(separator: ":").map(String.init)
            if let mode = DeinterlaceChoice.Mode(rawValue: parts[0]) { look.deinterlace.mode = mode }
            if parts.count > 1, let method = DeinterlaceChoice.Method(rawValue: parts[1]) { look.deinterlace.method = method }
        }
        return look
    }

    static func fromEnvironment() -> VideoLook? {
        let env = ProcessInfo.processInfo.environment
        guard env["REEL_VIDEO_ADJUST"] != nil || env["REEL_VIDEO_GEOMETRY"] != nil || env["REEL_DEINTERLACE_CHOICE"] != nil else { return nil }
        return parse(adjust: env["REEL_VIDEO_ADJUST"], geometry: env["REEL_VIDEO_GEOMETRY"], deinterlace: env["REEL_DEINTERLACE_CHOICE"])
    }
}
