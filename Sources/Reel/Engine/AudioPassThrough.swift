import AudioToolbox
import Foundation

/// Bitstream pass-through: what macOS lets an app do, and the rule for when Reel's switch is on.
///
/// What was found on macOS 27 (see `--audio-passthrough-report`):
///  - AVSampleBufferAudioRenderer takes compressed Dolby Digital and Dolby Digital Plus packets and hands them to the system, which
///    decides per output whether to decode them or send them on untouched (it sends them untouched only to a device that lists the
///    format among its physical stream formats, such as an HDMI receiver). Reel already uses that path for both codecs.
///  - The system has no DTS or MLP/TrueHD decoder, so no format description for those can be rendered by the system at all.
///  - Sending DTS, DTS-HD or TrueHD as they are would mean packing IEC 61937 bursts in the app and writing them to a device that lists
///    an encoded physical format, in exclusive (hog) mode. Reel does not do that: no output device here lists an encoded format, so it
///    could never be heard or checked, and nothing is built that cannot be.
enum AudioPassThrough {
    /// The formats Reel can hand to the system untouched.
    static let sendable: Set<EncodedAudioFormat> = [.ac3, .eac3]

    /// Codec IDs the system can decode (kAudioFormatProperty_DecodeFormatIDs).
    static func systemDecodableFormats() -> [UInt32] {
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    /// The encoded format an audio stream's codec is (FFmpeg's names), nil for PCM and everything else.
    static func format(forCodec name: String?) -> EncodedAudioFormat? {
        switch name?.lowercased() {
        case "ac3": .ac3
        case "eac3": .eac3
        case "dts": .dts
        case "truehd", "mlp": .trueHD
        default: nil
        }
    }

    enum Status: Equatable {
        /// The switch is off.
        case off
        /// The switch is on and the playing track goes out untouched.
        case engaged(EncodedAudioFormat)
        /// The switch is on but this track plays decoded, and why.
        case notThisTrack(String)
        /// The switch cannot do anything now, and why (shown with the disabled item).
        case unavailable(String)

        var isEngaged: Bool { if case .engaged = self { return true }; return false }
    }

    /// Whether any output device could be sent a format Reel can pass on.
    static func offer(devices: [AudioOutputDevice]) -> String? {
        if devices.contains(where: { !$0.encodedFormats.filter(sendable.contains).isEmpty }) { return nil }
        return devices.isEmpty ? "No audio output is connected" : "No output advertises Dolby Digital"
    }

    /// `device` is the one the sound goes to (the chosen device, or the system default's entry). `codec` is the playing track's FFmpeg codec name.
    static func status(switchOn: Bool, device: AudioOutputDevice?, codec: String?, downmixToStereo: Bool) -> Status {
        guard switchOn else { return .off }
        guard let device else { return .unavailable("No audio output is connected") }
        let advertised = Set(device.encodedFormats).intersection(sendable)
        if advertised.isEmpty { return .unavailable("\(device.name) does not advertise Dolby Digital") }
        guard let codec, let format = format(forCodec: codec) else { return .notThisTrack("This track is not Dolby Digital, so it plays decoded") }
        if !sendable.contains(format) { return .notThisTrack("\(format.title) cannot be sent untouched from a Mac, so it plays decoded") }
        if !advertised.contains(format) { return .notThisTrack("\(device.name) does not advertise \(format.title), so it plays decoded") }
        if downmixToStereo { return .notThisTrack("Downmix to stereo is on in Settings, so it plays decoded") }
        return .engaged(format)
    }
}
