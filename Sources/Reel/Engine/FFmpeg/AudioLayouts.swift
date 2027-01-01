import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// How decoded surround audio is described to the system audio renderer.
///
/// FFmpeg orders channels by the bits of its channel mask. CoreAudio's named layouts (the "tags" the system knows how
/// to place, spatialize and fold down) order them differently for some layouts, so a few are permuted into the tag's
/// order here; anything without a matching tag is described by its channel bitmap, which also keeps FFmpeg's order.
struct SurroundLayout: Equatable {
    /// A CoreAudio layout tag, or `kAudioChannelLayoutTag_UseChannelBitmap`.
    var tag: AudioChannelLayoutTag
    var bitmap: UInt32
    /// `out[i] = in[permutation[i]]` for each frame; empty when FFmpeg's order already is the tag's order.
    var permutation: [Int]
    var channels: Int

    var usesBitmap: Bool { tag == kAudioChannelLayoutTag_UseChannelBitmap }

    /// "MPEG 5.1 A", "bitmap 0x…": the layout as the renderer was told.
    var tagName: String { Self.tagName(tag, bitmap: bitmap) }

    // FFmpeg mask bits.
    private static let FL: UInt64 = 1 << 0, FR: UInt64 = 1 << 1, FC: UInt64 = 1 << 2, LFE: UInt64 = 1 << 3
    private static let BL: UInt64 = 1 << 4, BR: UInt64 = 1 << 5, FLC: UInt64 = 1 << 6, FRC: UInt64 = 1 << 7
    private static let BC: UInt64 = 1 << 8, SL: UInt64 = 1 << 9, SR: UInt64 = 1 << 10

    private static let table: [(mask: UInt64, tag: AudioChannelLayoutTag, permutation: [Int])] = [
        (FC, kAudioChannelLayoutTag_Mono, []),
        (FL | FR, kAudioChannelLayoutTag_Stereo, []),
        (FL | FR | FC, kAudioChannelLayoutTag_MPEG_3_0_A, []),
        (FL | FR | BL | BR, kAudioChannelLayoutTag_Quadraphonic, []),
        (FL | FR | FC | BC, kAudioChannelLayoutTag_MPEG_4_0_A, []),
        // Back and side surrounds are both "Ls Rs" in the five-channel layouts.
        (FL | FR | FC | BL | BR, kAudioChannelLayoutTag_MPEG_5_0_A, []),
        (FL | FR | FC | SL | SR, kAudioChannelLayoutTag_MPEG_5_0_A, []),
        (FL | FR | FC | LFE | BL | BR, kAudioChannelLayoutTag_MPEG_5_1_A, []),
        (FL | FR | FC | LFE | SL | SR, kAudioChannelLayoutTag_MPEG_5_1_A, []),
        // FFmpeg 6.1 is L R C LFE Cs Ls Rs (Cs before the sides); the tag wants L R C LFE Ls Rs Cs.
        (FL | FR | FC | LFE | BC | SL | SR, kAudioChannelLayoutTag_MPEG_6_1_A, [0, 1, 2, 3, 5, 6, 4]),
        (FL | FR | FC | LFE | BL | BR | BC, kAudioChannelLayoutTag_MPEG_6_1_A, []),
        // FFmpeg 7.1 is L R C LFE Bl Br Sl Sr; the tag is L R C LFE Ls Rs Rls Rrs with Ls Rs the sides.
        (FL | FR | FC | LFE | BL | BR | SL | SR, kAudioChannelLayoutTag_MPEG_7_1_C, [0, 1, 2, 3, 6, 7, 4, 5]),
        (FL | FR | FC | LFE | BL | BR | FLC | FRC, kAudioChannelLayoutTag_MPEG_7_1_A, []),
    ]

    /// The tag (and order) for a channel mask of `channels` channels; the bitmap description when none matches.
    static func resolve(mask: UInt64, channels: Int) -> SurroundLayout {
        if channels == 1 { return SurroundLayout(tag: kAudioChannelLayoutTag_Mono, bitmap: 0, permutation: [], channels: 1) }
        if let row = table.first(where: { $0.mask == mask }) {
            return SurroundLayout(tag: row.tag, bitmap: 0, permutation: row.permutation, channels: channels)
        }
        return SurroundLayout(tag: kAudioChannelLayoutTag_UseChannelBitmap, bitmap: UInt32(truncatingIfNeeded: mask), permutation: [], channels: channels)
    }

    /// Reorders interleaved float frames in place into the tag's channel order.
    func apply(to samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard !permutation.isEmpty, permutation.count == channels else { return }
        var scratch = [Float](repeating: 0, count: channels)
        for f in 0..<frames {
            let base = samples + f * channels
            for i in 0..<channels { scratch[i] = base[permutation[i]] }
            for i in 0..<channels { base[i] = scratch[i] }
        }
    }

    func channelLayout() -> AudioChannelLayout {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        if usesBitmap { layout.mChannelBitmap = AudioChannelBitmap(rawValue: bitmap) }
        return layout
    }

    // MARK: Names

    static func tagName(_ tag: AudioChannelLayoutTag, bitmap: UInt32 = 0) -> String {
        switch tag {
        case kAudioChannelLayoutTag_Mono: "mono"
        case kAudioChannelLayoutTag_Stereo: "stereo"
        case kAudioChannelLayoutTag_MPEG_3_0_A: "MPEG 3.0 A"
        case kAudioChannelLayoutTag_Quadraphonic: "quadraphonic"
        case kAudioChannelLayoutTag_MPEG_4_0_A: "MPEG 4.0 A"
        case kAudioChannelLayoutTag_MPEG_5_0_A: "MPEG 5.0 A"
        case kAudioChannelLayoutTag_MPEG_5_1_A: "MPEG 5.1 A"
        case kAudioChannelLayoutTag_ITU_2_2: "ITU 2/2"
        case kAudioChannelLayoutTag_MPEG_6_1_A: "MPEG 6.1 A"
        case kAudioChannelLayoutTag_MPEG_7_1_A: "MPEG 7.1 A"
        case kAudioChannelLayoutTag_MPEG_7_1_C: "MPEG 7.1 C"
        case kAudioChannelLayoutTag_UseChannelBitmap: String(format: "bitmap 0x%X", bitmap)
        default: "tag 0x\(String(tag, radix: 16))"
        }
    }

    /// The channel labels CoreAudio assigns to a layout tag, in channel order (for tests and the report).
    static func labels(forTag tag: AudioChannelLayoutTag) -> [Int]? {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &layout.mChannelLayoutTag, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { raw.deallocate() }
        guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &layout.mChannelLayoutTag, &size, raw) == noErr else { return nil }
        let result = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        let count = Int(result.pointee.mNumberChannelDescriptions)
        guard count > 0 else { return nil }
        return withUnsafePointer(to: &result.pointee.mChannelDescriptions) { first in
            UnsafeBufferPointer(start: first, count: count).map { Int($0.mChannelLabel) }
        }
    }
}

/// A peak limiter for downmixed audio. Summing channels with standard ITU coefficients (center and surrounds at -3 dB)
/// can pass full scale when several channels are loud together; a sample past the knee is bent toward 1.0 along a
/// tanh curve that starts with the same slope as the straight line, so everything below the knee passes bit for bit
/// and nothing exceeds full scale. Normal content is exactly as loud as before.
enum SoftLimiter {
    static let knee: Float = 0.89

    static func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        let room = 1 - knee
        for i in 0..<count {
            let x = samples[i]
            let a = abs(x)
            if a <= knee { continue }
            if !a.isFinite { samples[i] = 0; continue }
            let y = knee + room * tanhf((a - knee) / room)
            samples[i] = x < 0 ? -y : y
        }
    }
}

/// Turns every channel down together, at once, for a peak the bend of `SoftLimiter` cannot take without being heard, holds that for 20 ms and comes back within a tenth of a second:
/// a loud scene that was made louder (Normalize Volume, volume above 100 %, a raised equalizer) stays the same sound instead of being flattened. Peaks up to `top` pass as they are.
struct PeakRider {
    static let top: Float = 1.2
    private var peak: Float = 0
    private var hold = 0
    private let held: Int
    private let back: Float

    init(sampleRate: Double) {
        held = Int(0.02 * sampleRate)
        back = Float(exp(-1 / (0.1 * sampleRate)))
    }

    mutating func reset() { peak = 0; hold = 0 }
    /// Something is turned down right now.
    var isWorking: Bool { peak > Self.top }

    /// The gain for a frame whose loudest channel is `loudest` (a number from 0 to 8).
    @inline(__always) mutating func gain(_ loudest: Float) -> Float {
        if loudest >= peak { peak = loudest; hold = held } else if hold > 0 { hold -= 1 } else { peak = max(loudest, peak * back) }
        return peak > Self.top ? Self.top / peak : 1
    }
}

/// The audio output the system is using right now (default output device), read from CoreAudio. Read only.
struct AudioOutputRoute: Equatable {
    var name: String
    var channels: Int
    var transport: String
    var sampleRate: Double

    /// "MacBook Pro Speakers · built-in · 2 ch · 48 kHz"
    var summary: String {
        var parts = [name]
        if !transport.isEmpty { parts.append(transport) }
        parts.append("\(channels) ch")
        if sampleRate > 0 { parts.append(String(format: "%g kHz", sampleRate / 1000)) }
        return parts.joined(separator: " · ")
    }

    static func current() -> AudioOutputRoute? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else { return nil }

        var name = "Output device"
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &nameSize, &nameRef) == noErr, let nameRef { name = nameRef.takeRetainedValue() as String }

        var transportValue: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        let transport: String
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &transportSize, &transportValue) == noErr { transport = Self.transportName(transportValue) } else { transport = "" }

        var rate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        _ = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &rateSize, &rate)

        // Output channels: the sum over the output streams' buffers.
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var listSize: UInt32 = 0
        var channels = 0
        if AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &listSize) == noErr, listSize > 0 {
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(listSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { raw.deallocate() }
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &listSize, raw) == noErr {
                let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
            }
        }
        return AudioOutputRoute(name: name, channels: channels, transport: transport, sampleRate: rate)
    }

    private static func transportName(_ value: UInt32) -> String {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: "built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeHDMI: "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        case kAudioDeviceTransportTypeAggregate: "aggregate"
        default: ""
        }
    }
}

enum SpatializationText {
    static func describe(_ formats: AVAudioSpatializationFormats) -> String {
        switch formats {
        case []: "off"
        case .monoAndStereo: "mono and stereo"
        case .multichannel: "multichannel"
        default: "mono, stereo and multichannel"
        }
    }

    /// "multichannel allowed · system decides per output": what the app permits. Whether the system spatializes right now is
    /// not something an app can read (it depends on the output and the viewer's Spatial Audio setting).
    static func allowedLine(_ formats: AVAudioSpatializationFormats) -> String {
        formats.isEmpty ? "not allowed" : "\(describe(formats)) allowed · system decides per output"
    }

    static func routeLine(_ route: AudioOutputRoute?) -> String { route?.summary ?? "no output device" }

    /// One line for `--decode-test`.
    static func line(allowed formats: AVAudioSpatializationFormats, route: AudioOutputRoute?) -> String {
        "\(routeLine(route)) · spatial audio: \(allowedLine(formats))"
    }
}
