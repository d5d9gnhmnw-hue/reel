import AudioToolbox
import CoreAudio
import Foundation
import Observation

/// One CoreAudio output device as the picker and the pass-through probe see it.
struct AudioOutputDevice: Equatable, Identifiable, Sendable {
    /// CoreAudio's kAudioDevicePropertyDeviceUID: what AVPlayer and AVSampleBufferAudioRenderer take, and what Settings remembers.
    var uid: String
    var name: String
    var transport: String = ""
    var channels = 0
    var sampleRate = 0.0
    /// Encoded (non-PCM) stream formats the device says it can be sent as they are (Dolby Digital over HDMI, for one).
    var encodedFormats: [EncodedAudioFormat] = []
    /// The system's current default output device.
    var isDefault = false
    /// Which part of a built-in device plays ('ispk' the speakers, 'hdpn' the headphone jack), 0 where the device does not say.
    var dataSource: UInt32 = 0

    var id: String { uid }

    /// Something a person wears or plugs in: a Bluetooth device, or the headphone jack.
    var isHeadphones: Bool {
        if transport == "Bluetooth" { return true }
        return transport == "built-in" && (dataSource == EncodedAudioFormat.fourCC("hdpn") || uid == "BuiltInHeadphoneOutputDevice")
    }
    var isBuiltInSpeaker: Bool { transport == "built-in" && !isHeadphones }

    /// "MacBook Pro Speakers · built-in · 2 ch · 48 kHz"
    var summary: String {
        var parts = [name]
        if !transport.isEmpty { parts.append(transport) }
        if channels > 0 { parts.append("\(channels) ch") }
        if sampleRate > 0 { parts.append(String(format: "%g kHz", sampleRate / 1000)) }
        return parts.joined(separator: " · ")
    }
}

/// An encoded audio format a device advertises as a physical stream format (kAudioStreamPropertyAvailablePhysicalFormats).
enum EncodedAudioFormat: String, Equatable, Hashable, CaseIterable, Sendable {
    case ac3, eac3, dts, dtsHD, trueHD

    /// Only formats that Reel's own codecs have an IEC 60958 / 61937 meaning for are listed; the rest stay in the raw dump.
    var title: String {
        switch self {
        case .ac3: "Dolby Digital"
        case .eac3: "Dolby Digital Plus"
        case .dts: "DTS"
        case .dtsHD: "DTS-HD"
        case .trueHD: "Dolby TrueHD"
        }
    }

    /// The format a device lists for it: CoreAudio's own four-character codes.
    static func from(formatID: UInt32) -> EncodedAudioFormat? {
        switch formatID {
        case kAudioFormat60958AC3, kAudioFormatAC3: .ac3
        case kAudioFormatEnhancedAC3: .eac3
        case Self.fourCC("dtsc"), Self.fourCC("DTS "), Self.fourCC("dts "): .dts
        case Self.fourCC("dtsh"), Self.fourCC("dtsl"): .dtsHD
        case Self.fourCC("mlpa"): .trueHD
        default: nil
        }
    }

    static func fourCC(_ text: String) -> UInt32 {
        text.utf8.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static func name(of formatID: UInt32) -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { bytes[3 - i] = UInt8((formatID >> (8 * UInt32(i))) & 0xFF) }
        let printable = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        return printable ? "'\(String(decoding: bytes, as: UTF8.self))'" : String(format: "0x%08X", formatID)
    }
}

/// Reads CoreAudio. Everything here is read only: the system default device is never changed.
enum AudioDeviceReader {
    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func ids(of object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    private static func string(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    private static func uint32(of object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var a = address(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func defaultOutputID() -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// Every device with at least one output stream, hidden devices and the system's own aggregate helpers left out.
    static func outputDevices() -> [AudioOutputDevice] {
        let defaultID = defaultOutputID()
        var result: [AudioOutputDevice] = []
        for id in ids(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            let streams = ids(of: id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            guard !streams.isEmpty, let uid = string(of: id, kAudioDevicePropertyDeviceUID) else { continue }
            if uint32(of: id, kAudioDevicePropertyIsHidden) == 1 { continue }
            let name = string(of: id, kAudioObjectPropertyName) ?? "Output device"
            var device = AudioOutputDevice(uid: uid, name: name)
            device.transport = uint32(of: id, kAudioDevicePropertyTransportType).map(transportName) ?? ""
            device.isDefault = id == defaultID
            device.dataSource = uint32(of: id, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput) ?? 0
            var rate: Float64 = 0
            var rateSize = UInt32(MemoryLayout<Float64>.size)
            var rateAddress = address(kAudioDevicePropertyNominalSampleRate)
            if AudioObjectGetPropertyData(id, &rateAddress, 0, nil, &rateSize, &rate) == noErr { device.sampleRate = rate }
            device.channels = channelCount(of: id)
            device.encodedFormats = encodedFormats(of: streams).formats
            result.append(device)
        }
        return result
    }

    static func channelCount(of id: AudioObjectID) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// The physical formats of the streams: the recognized encoded ones, and every format code seen (for the raw report).
    static func encodedFormats(of streams: [AudioObjectID]) -> (formats: [EncodedAudioFormat], raw: [String]) {
        var found: [EncodedAudioFormat] = []
        var raw: [String] = []
        for stream in streams {
            var a = address(kAudioStreamPropertyAvailablePhysicalFormats)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(stream, &a, 0, nil, &size) == noErr, size > 0 else { continue }
            var list = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: Int(size) / MemoryLayout<AudioStreamRangedDescription>.size)
            guard AudioObjectGetPropertyData(stream, &a, 0, nil, &size, &list) == noErr else { continue }
            for entry in list {
                let d = entry.mFormat
                let line = "\(EncodedAudioFormat.name(of: d.mFormatID)) \(Int(d.mSampleRate)) Hz \(d.mChannelsPerFrame) ch" + (d.mBitsPerChannel > 0 ? " \(d.mBitsPerChannel) bit" : "")
                if !raw.contains(line) { raw.append(line) }
                if let format = EncodedAudioFormat.from(formatID: d.mFormatID), !found.contains(format) { found.append(format) }
            }
        }
        return (found, raw)
    }

    /// The same listing with the raw physical-format lines of each device, for `--audio-passthrough-report`.
    static func outputDevicesWithRawFormats() -> [(device: AudioOutputDevice, raw: [String])] {
        var result: [(AudioOutputDevice, [String])] = []
        let devices = outputDevices()
        for id in ids(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            guard let uid = string(of: id, kAudioDevicePropertyDeviceUID), let device = devices.first(where: { $0.uid == uid }) else { continue }
            let streams = ids(of: id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            result.append((device, encodedFormats(of: streams).raw))
        }
        return result
    }

    static func transportName(_ value: UInt32) -> String {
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

/// The rules that turn the remembered choice and the devices that exist right now into what the players are told.
enum AudioOutputChoice {
    struct Resolution: Equatable {
        /// What `audioOutputDeviceUniqueID` is set to: nil = the system default.
        var effectiveUID: String?
        /// The remembered device is not there right now (the playing audio is on the system default, and moves back when it returns).
        var missing: Bool
    }

    /// `remembered` nil is System Default.
    static func resolve(remembered: String?, available: [AudioOutputDevice]) -> Resolution {
        guard let remembered, !remembered.isEmpty else { return Resolution(effectiveUID: nil, missing: false) }
        if available.contains(where: { $0.uid == remembered }) { return Resolution(effectiveUID: remembered, missing: false) }
        return Resolution(effectiveUID: nil, missing: true)
    }

    /// The center message for a change of what is actually playing, nil when there is nothing to say.
    static func message(from old: Resolution, to new: Resolution, remembered: String?, available: [AudioOutputDevice]) -> String? {
        if new.missing, !old.missing { return "Output device gone: playing on the System Default" }
        if old.missing, !new.missing, let uid = new.effectiveUID, let device = available.first(where: { $0.uid == uid }) { return "Output: \(device.name)" }
        return nil
    }

    /// The name shown for the remembered choice.
    static func title(remembered: String?, available: [AudioOutputDevice]) -> String {
        guard let remembered, !remembered.isEmpty else { return "System Default" }
        return available.first(where: { $0.uid == remembered })?.name ?? "Unavailable device"
    }
}

/// Notices that the headphones which were playing are gone and the sound has moved to the Mac's own speakers. Choosing another output leaves the
/// headphones connected, so that never counts. macOS reports the new default output and the device that left in no fixed order: the device the sound
/// was on is remembered for a moment after it moved.
struct HeadphoneWatch {
    static let window: TimeInterval = 2
    private var last: AudioOutputDevice?
    private var left: (uid: String, at: Date)?

    /// `current` is where the sound goes now, `chosen` true when it goes there because it was picked in Reel.
    /// True once, when the headphones have been lost.
    mutating func heard(_ current: AudioOutputDevice?, devices: [AudioOutputDevice], chosen: Bool, now: Date) -> Bool {
        if let last, last.isHeadphones, current?.uid != last.uid { left = (last.uid, now) }
        last = current
        guard let gone = left else { return false }
        if chosen || now.timeIntervalSince(gone.at) > Self.window || current?.uid == gone.uid { left = nil; return false }
        guard current?.isBuiltInSpeaker == true, !devices.contains(where: { $0.uid == gone.uid }) else { return false }
        left = nil
        return true
    }
}

/// Where the device list comes from: CoreAudio for the app, a fixed list in tests.
@MainActor
protocol AudioDeviceSource: AnyObject {
    func devices() -> [AudioOutputDevice]
    /// Called (on the main thread) when the set of devices or the default one changed.
    var onChange: (@MainActor () -> Void)? { get set }
}

/// The live list: listens to CoreAudio for devices coming and going and for a new default output.
@MainActor
final class CoreAudioDeviceSource: AudioDeviceSource {
    var onChange: (@MainActor () -> Void)?
    private var listener: AudioObjectPropertyListenerBlock?
    private let addresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
    ]

    init() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.onChange?() }
        }
        listener = block
        for var a in addresses {
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main, block)
        }
    }

    isolated deinit {
        guard let listener else { return }
        for var a in addresses { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main, listener) }
    }

    func devices() -> [AudioOutputDevice] { AudioDeviceReader.outputDevices() }
}

/// The output devices that exist now, shared by every window. The choice itself lives in `AudioSettings`.
@MainActor
@Observable
final class AudioOutputDevices {
    static let shared = AudioOutputDevices(source: CoreAudioDeviceSource())

    private(set) var devices: [AudioOutputDevice] = []
    /// Incremented whenever the list changed, so a window can notice without comparing lists.
    private(set) var revision = 0
    @ObservationIgnored private let source: any AudioDeviceSource
    @ObservationIgnored private var observers: [UUID: @MainActor () -> Void] = [:]

    init(source: any AudioDeviceSource) {
        self.source = source
        devices = source.devices()
        source.onChange = { [weak self] in self?.refresh() }
    }

    func refresh() {
        let fresh = source.devices()
        guard fresh != devices else { return }
        devices = fresh
        revision += 1
        for callback in observers.values { callback() }
    }

    /// Calls `callback` after every change of the list until the returned token is passed to `remove`.
    func observe(_ callback: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        observers[token] = callback
        return token
    }

    func remove(_ token: UUID) { observers[token] = nil }
}


extension AudioOutputDevices {
    /// "Receiver · HDMI · 8 ch · 48 kHz · chosen in Reel", or nil for System Default (or a device that is gone).
    nonisolated static func chosenSummary(uid: String?) -> String? {
        guard let uid, let device = AudioDeviceReader.outputDevices().first(where: { $0.uid == uid }) else { return nil }
        return device.summary + " · chosen in Reel"
    }
}
