import Foundation
import Observation

/// What the viewer chose for the audio stage (Audio menu, Equalizer panel, Settings): kept in the same defaults as the other settings and
/// shared by every window. Changing any of it posts `AudioSettings.didChange` so each open window re-applies it to its engine.
@MainActor
@Observable
final class AudioSettings {
    static let didChange = Notification.Name("ReelAudioSettingsDidChange")
    /// Loudness targets Settings offers (LUFS).
    nonisolated static let targetChoices: [Double] = [-14, -16, -18, -23]
    nonisolated static let defaultTarget = -16.0

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "equalizerCurve"), let curve = try? JSONDecoder().decode(EqualizerCurve.self, from: data) {
            // Decoding goes through the clamping init's rules again: a hand-edited file cannot hold a gain outside the range.
            equalizer = EqualizerCurve(enabled: curve.enabled, preampDB: curve.preampDB, gains: curve.gains)
        } else {
            equalizer = EqualizerCurve()
        }
        if let data = defaults.data(forKey: "equalizerPresets"), let list = try? JSONDecoder().decode([SavedEqualizerPreset].self, from: data) {
            savedPresets = list.map { SavedEqualizerPreset(name: $0.name, curve: EqualizerCurve(enabled: true, preampDB: $0.curve.preampDB, gains: $0.curve.gains)) }
        }
        stereoMode = StereoMode(rawValue: defaults.string(forKey: "stereoMode") ?? "") ?? .stereo
        effects = defaults.data(forKey: "audioEffects").flatMap { try? JSONDecoder().decode(AudioEffectsSettings.self, from: $0) } ?? AudioEffectsSettings()
        normalizeVolume = defaults.bool(forKey: "normalizeVolume")
        let target = defaults.object(forKey: "normalizeTarget") as? Double ?? Self.defaultTarget
        normalizeTarget = Self.targetChoices.contains(target) ? target : Self.defaultTarget
        let uid = defaults.string(forKey: "audioOutputDevice") ?? ""
        outputDeviceUID = uid.isEmpty ? nil : uid
        passThrough = defaults.bool(forKey: "passThroughToReceiver")
        deviceDelays = (defaults.dictionary(forKey: "audioDeviceDelays") as? [String: Double]) ?? [:]
    }

    /// The audio delay kept per output device (CoreAudio's UID), on top of the delay of each video: a Bluetooth speaker and the built-in ones
    /// need different amounts, whatever is playing. Seconds, positive = later; a device with none is not listed.
    private(set) var deviceDelays: [String: Double]

    func deviceDelay(for uid: String?) -> Double {
        guard let uid, let value = deviceDelays[uid], value.isFinite else { return 0 }
        return AudioDelayBox.clamped(value)
    }

    func setDeviceDelay(_ seconds: Double, for uid: String) {
        let value = AudioDelayBox.clamped(seconds.isFinite ? seconds : 0)
        var list = deviceDelays
        if abs(value) < 0.0005 { list[uid] = nil } else { list[uid] = value }
        // The list stays small: the newest 40 devices (a hand-edited file cannot grow it without end).
        if list.count > 40, let drop = list.keys.sorted().first(where: { $0 != uid }) { list[drop] = nil }
        guard list != deviceDelays else { return }
        deviceDelays = list
        defaults.set(list, forKey: "audioDeviceDelays")
        changed()
    }

    var equalizer: EqualizerCurve {
        didSet {
            guard equalizer != oldValue else { return }
            if let data = try? JSONEncoder().encode(equalizer) { defaults.set(data, forKey: "equalizerCurve") }
            changed()
        }
    }

    /// Compressor, Stereo Widener, Headphone Crossfeed and Karaoke (AudioEffects.swift): all off by default.
    var effects: AudioEffectsSettings {
        didSet {
            guard effects != oldValue else { return }
            if let data = try? JSONEncoder().encode(effects) { defaults.set(data, forKey: "audioEffects") }
            changed()
        }
    }

    var savedPresets: [SavedEqualizerPreset] = [] {
        didSet {
            guard savedPresets != oldValue else { return }
            if let data = try? JSONEncoder().encode(savedPresets) { defaults.set(data, forKey: "equalizerPresets") }
        }
    }

    var stereoMode: StereoMode {
        didSet { if stereoMode != oldValue { defaults.set(stereoMode.rawValue, forKey: "stereoMode"); changed() } }
    }

    /// Bring each file toward `normalizeTarget`.
    var normalizeVolume: Bool {
        didSet { if normalizeVolume != oldValue { defaults.set(normalizeVolume, forKey: "normalizeVolume"); changed() } }
    }

    var normalizeTarget: Double {
        didSet { if normalizeTarget != oldValue { defaults.set(normalizeTarget, forKey: "normalizeTarget"); changed() } }
    }

    /// The device the viewer picked (CoreAudio's UID); nil is the system default. Kept even while that device is unplugged.
    var outputDeviceUID: String? {
        didSet { if outputDeviceUID != oldValue { defaults.set(outputDeviceUID ?? "", forKey: "audioOutputDevice"); changed() } }
    }

    var passThrough: Bool {
        didSet { if passThrough != oldValue { defaults.set(passThrough, forKey: "passThroughToReceiver"); changed() } }
    }

    private func changed() { NotificationCenter.default.post(name: Self.didChange, object: self) }

    // MARK: Equalizer presets

    /// Applies a built-in preset (the equalizer turns on, the way choosing a preset in a player does).
    func choose(_ preset: EqualizerPreset) { equalizer = preset.curve }

    func choose(saved: SavedEqualizerPreset) { equalizer = saved.curve }

    /// Saves the current curve under `name` (an existing saved preset of that name is replaced; built-in names are refused).
    @discardableResult
    func saveCurrent(as rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, !EqualizerPreset.allCases.contains(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) else { return false }
        var list = savedPresets.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        list.append(SavedEqualizerPreset(name: name, curve: equalizer.switched(true)))
        savedPresets = list
        return true
    }

    func delete(saved: SavedEqualizerPreset) { savedPresets.removeAll { $0.name == saved.name } }

    /// The name shown for the current curve: a built-in or saved preset it matches, else "Custom".
    var presetTitle: String {
        if let preset = EqualizerPreset.matching(equalizer) { return preset.title }
        if let saved = savedPresets.first(where: { $0.curve.switched(false) == equalizer.switched(false) }) { return saved.name }
        return "Custom"
    }

    func reset() { equalizer = EqualizerCurve(enabled: equalizer.enabled) }

    /// "−16 LUFS"
    nonisolated static func targetTitle(_ target: Double) -> String { "−\(Int(abs(target))) LUFS" }
}
