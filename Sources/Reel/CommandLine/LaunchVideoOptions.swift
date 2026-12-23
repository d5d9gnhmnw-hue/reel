import Foundation

extension PlayerModel {
    /// The launch options that belong to the picture: crop, rotate, deinterlace, and the sound-only and picture-only switches.
    /// They go through the same state as Video ▸ Crop, Rotate and Deinterlace and the track selection; none of them is remembered for the file
    /// (a command-line choice is for this window). What the player cannot do for this file is said in the notes and the log, never skipped silently.
    func applyLaunchVideoOptions(_ options: LaunchOptions, notes: inout [String]) {
        func refuse(_ name: String, _ reason: String) {
            notes.append("\(name) not applied: \(reason)")
            ReelLog.warning("Launch", "--\(name) not applied: \(reason)")
        }

        if let crop = options.crop {
            if let reason = geometryUnavailableReason {
                refuse("crop", reason)
            } else if let preset = Self.cropPreset(for: crop) {
                var next = look.geometry
                next.crop = CropChoice(preset: preset)
                setGeometry(next, announce: preset == .none ? "Crop: none" : "Crop \(preset.title)", symbol: "crop", remember: false)
                notes.append(preset == .none ? "crop off" : "crop \(preset.title)")
            } else {
                refuse("crop", "\(crop) is not one of the shapes in Video ▸ Crop (16:9, 4:3, 1.85:1, 2.39:1, 1:1)")
            }
        }
        if let degrees = options.rotate {
            if let reason = geometryUnavailableReason {
                refuse("rotate", reason)
            } else {
                var next = look.geometry
                next.turns = degrees / 90
                setGeometry(next, announce: degrees == 0 ? "Rotation reset" : "Rotated \(degrees)°", symbol: "rotate.right", remember: false)
                notes.append("rotate \(degrees)")
            }
        }
        if let mode = options.deinterlace {
            if let reason = deinterlaceUnavailableReason {
                refuse("deinterlace", reason)
            } else {
                var choice = look.deinterlace
                choice.mode = mode == "off" ? .off : .automatic
                setDeinterlace(choice, remember: false)
                notes.append("deinterlace \(mode)")
            }
        }
        if options.noVideo {
            if isAudioOnly || !hasMedia { notes.append("no-video (nothing to hide)") } else {
                engine?.setVideoOff(true)
                notes.append("no video")
            }
        }
        if options.noAudio {
            userPickedAudio = true
            setAudioTrack(nil, announce: false)
            notes.append("no audio")
        }
    }

    /// The Crop menu's shape for a command-line `W:H` (or `off`); nil when the menu has no such shape. A shape within half a percent counts.
    static func cropPreset(for text: String) -> CropChoice.Preset? {
        if text == "off" { return CropChoice.Preset.none }
        let parts = text.split(separator: ":")
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0 else { return nil }
        let ratio = w / h
        return CropChoice.Preset.allCases.first { preset in
            guard let target = preset.ratio else { return false }
            return abs(ratio - target) / target < 0.005
        }
    }
}
