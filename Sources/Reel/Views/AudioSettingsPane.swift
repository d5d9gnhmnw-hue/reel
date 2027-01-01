import SwiftUI

/// Settings ▸ Audio. The same choices as the Audio menu (they are one setting each), with room to say what they do.
struct AudioSettingsPane<Sound: View, Language: View>: View {
    @Bindable var audio: AudioSettings
    private let devices = AudioOutputDevices.shared
    /// The player's own sound switches (downmix, Night Mode, Dialogue Boost), which `SettingsView` binds.
    private let soundSwitches: Sound
    private let language: Language

    init(audio: AudioSettings, @ViewBuilder soundSwitches: () -> Sound, @ViewBuilder language: () -> Language) {
        _audio = Bindable(audio)
        self.soundSwitches = soundSwitches()
        self.language = language()
    }

    var body: some View {
        let offer = AudioPassThrough.offer(devices: devices.devices)
        Form {
            Section {
                Picker("Stereo mode", selection: $audio.stereoMode) {
                    ForEach(StereoMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .hdrControl(words: true)
                .accessibilityLabel("Stereo mode")
                LabeledContent("Equalizer") {
                    HStack(spacing: 10) {
                        Toggle("Use equalizer", isOn: Binding(get: { audio.equalizer.enabled }, set: { audio.equalizer = audio.equalizer.switched($0) }))
                            .hdrControl(words: true)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .accessibilityLabel("Use equalizer")
                        Button("Open Equalizer…") { EqualizerWindow.show(settings: audio) }
                    }
                }
                AudioEffectsSettingsSection(audio: audio)
                soundSwitches
                language
            } header: {
                Text("Sound").hdrControl(words: true)
            } footer: {
                Text("Night Mode and Dialogue Boost are also in the Audio menu. Downmix applies to files you open from now on. In the native engine, which plays most MP4 and MOV files, macOS decides by itself.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                Toggle("Normalize volume", isOn: $audio.normalizeVolume)
                    .accessibilityLabel("Normalize volume")
                Picker("Target loudness", selection: $audio.normalizeTarget) {
                    ForEach(AudioSettings.targetChoices, id: \.self) { Text(AudioSettings.targetTitle($0)).tag($0) }
                }
                .hdrControl(words: true)
                .disabled(!audio.normalizeVolume)
                .accessibilityLabel("Target loudness")
                ReplayGainModeRow(music: MusicPreferences.shared)
                    .disabled(!audio.normalizeVolume)
            } header: {
                Text("Volume").hdrControl(words: true)
            } footer: {
                Text("Uses the file's loudness tags (ReplayGain or R128) or measures it.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                Picker("Output device", selection: Binding(get: { audio.outputDeviceUID ?? "" }, set: { audio.outputDeviceUID = $0.isEmpty ? nil : $0 })) {
                    Text("System Default").tag("")
                    ForEach(devices.devices) { Text($0.name).tag($0.uid) }
                    if let uid = audio.outputDeviceUID, !devices.devices.contains(where: { $0.uid == uid }) { Text("Unavailable device").tag(uid) }
                }
                .hdrControl(words: true)
                .accessibilityLabel("Output device")
                Toggle("Pass through Dolby Digital to a receiver", isOn: $audio.passThrough)
                    .disabled(offer != nil && !audio.passThrough)
                    .accessibilityLabel("Pass through Dolby Digital to a receiver")
                    .help("Dolby Digital goes to the receiver untouched; volume, equalizer and Night Mode stand aside. DTS and TrueHD play decoded.")
                if let offer { Text(offer).font(.footnote).foregroundStyle(.hdrSecondary) }
            } header: {
                Text("Output").hdrControl(words: true)
            }
        }
        .formStyle(.grouped)
    }
}
