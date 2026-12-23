import SwiftUI

/// Audio ▸ Normalize Volume, then Equalizer…, Use Equalizer, Audio Effects ▸, Stereo Mode ▸, Downmix ▸, then Output Device ▸, Pass Through to Receiver and its delay. All of them are settings for every
/// window (state is the checkmark); the ones that need a video to mean anything are not offered when there is none, and every one that is off says why.
struct AudioStageMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    private var audio: AudioSettings { (model?.preferences ?? Preferences.shared).audio }

    var body: some View {
        let passing = model?.passingThrough == true
        let noVideo = model?.hasMedia != true
        Toggle("Normalize Volume", isOn: Binding(get: { audio.normalizeVolume }, set: { audio.normalizeVolume = $0 }))
            .disabled(!keysFree || noVideo || passing)
            .help(MenuReasons.when(noVideo, MenuReasons.noVideo) + MenuReasons.when(passing, PlayerModel.passThroughReason))
            .accessibilityLabel("Normalize Volume: bring every video to the same loudness")
        Divider()
        Button("Equalizer…") { EqualizerWindow.show() }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(!keysFree || noVideo)
            .help(MenuReasons.when(noVideo, MenuReasons.noVideo))
        Toggle("Use Equalizer", isOn: Binding(get: { audio.equalizer.enabled }, set: { audio.equalizer = audio.equalizer.switched($0) }))
            .disabled(!keysFree || noVideo || passing)
            .help(MenuReasons.when(noVideo, MenuReasons.noVideo) + MenuReasons.when(passing, PlayerModel.passThroughReason))
            .accessibilityLabel("Use Equalizer: apply the equalizer curve to the sound")
        AudioEffectsMenu(model: model, audio: audio, keysFree: keysFree)
        Menu("Stereo Mode") {
            ForEach(StereoMode.allCases, id: \.self) { mode in
                Toggle(mode.title, isOn: Binding(get: { audio.stereoMode == mode }, set: { if $0 { audio.stereoMode = mode } }))
                    .disabled(noVideo || passing)
                    .help(MenuReasons.when(noVideo, MenuReasons.noVideo) + MenuReasons.when(passing, PlayerModel.passThroughReason))
            }
        }
        .disabled(!keysFree || noVideo)
        .help(MenuReasons.when(noVideo, MenuReasons.noVideo))
        DownmixMenu(model: model, keysFree: keysFree)
        // Sound these switches cannot reach (none in the file, a stream the system will not tap) says so instead of ignoring them. With Night Mode or
        // Dialogue Boost on, the line is under those two already.
        if let model, model.hasMedia, !model.preferences.nightMode, !model.preferences.dialogueBoost, let reason = model.audioEnhancementUnavailableReason { Text(reason) }
        Divider()
        OutputDeviceMenu(audio: audio, keysFree: keysFree, noVideo: noVideo)
        PassThroughMenuItem(model: model, audio: audio, keysFree: keysFree)
        DeviceDelayMenu(model: model, keysFree: keysFree)
    }
}

/// Audio ▸ Output Device ▸ System Default and every CoreAudio output device by name. The chosen device keeps its checkmark while it is
/// unplugged (the sound plays on the system default meanwhile and comes back to it when it returns).
struct OutputDeviceMenu: View {
    let audio: AudioSettings
    let keysFree: Bool
    var noVideo = false

    var body: some View {
        let devices = AudioOutputDevices.shared.devices
        Menu("Output Device") {
            Toggle("System Default", isOn: Binding(get: { audio.outputDeviceUID == nil }, set: { if $0 { audio.outputDeviceUID = nil } }))
                .disabled(noVideo)
            Divider()
            ForEach(devices) { device in
                Toggle(device.name, isOn: Binding(get: { audio.outputDeviceUID == device.uid }, set: { if $0 { audio.outputDeviceUID = device.uid } }))
                    .disabled(noVideo)
            }
            if let uid = audio.outputDeviceUID, !devices.contains(where: { $0.uid == uid }) {
                Divider()
                Toggle("Unavailable device", isOn: .constant(true)).disabled(true)
            }
        }
        .disabled(!keysFree || noVideo)
        .help(MenuReasons.when(noVideo, MenuReasons.noVideo))
    }
}

/// Audio ▸ Pass Through to Receiver: off by default; disabled with the plain reason when no connected output advertises Dolby Digital; and a line
/// under it says what happens to the track that is playing.
struct PassThroughMenuItem: View {
    let model: PlayerModel?
    let audio: AudioSettings
    let keysFree: Bool

    var body: some View {
        let offer = AudioPassThrough.offer(devices: AudioOutputDevices.shared.devices)
        Toggle("Pass Through to Receiver", isOn: Binding(get: { audio.passThrough }, set: { audio.passThrough = $0 }))
            .disabled(!keysFree || model?.hasMedia != true || (offer != nil && !audio.passThrough))
            .help(model?.hasMedia != true ? MenuReasons.noVideo : offer ?? "Send Dolby Digital and Dolby Digital Plus to a receiver untouched")
            .accessibilityLabel("Pass Through to Receiver: send Dolby Digital to a receiver untouched")
        if audio.passThrough, let note = model?.passThroughNote ?? passNote { Text(note) }
    }

    /// The reason the switch is on but nothing is passing (no video open yet).
    private var passNote: String? {
        let devices = AudioOutputDevices.shared.devices
        let resolution = AudioOutputChoice.resolve(remembered: audio.outputDeviceUID, available: devices)
        let device = resolution.effectiveUID.flatMap { uid in devices.first { $0.uid == uid } } ?? devices.first(where: \.isDefault)
        if case .unavailable(let why) = AudioPassThrough.status(switchOn: true, device: device, codec: "ac3", downmixToStereo: false) { return why }
        return nil
    }
}
