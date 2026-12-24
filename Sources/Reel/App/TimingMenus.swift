import SwiftUI

/// Subtitle-delay and audio-delay items for the Subtitles and Audio menus. Shortcuts: Z / X move the subtitles
/// earlier / later, ⇧Z resets; ⌥[ / ⌥] move the audio earlier / later, ⌥\ resets.
struct SubtitleTimingMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.subtitleDelayUnavailableReason
        let enabled = reason == nil && keysFree
        Divider()
        Text(model?.subtitleDelayMenuText ?? PlayerModel.subtitleDelayText(0))
        Button("Subtitles Earlier") { model?.nudgeSubtitleDelay(by: -1) }
            .keyboardShortcut("z", modifiers: [])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Subtitles Later") { model?.nudgeSubtitleDelay(by: 1) }
            .keyboardShortcut("x", modifiers: [])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Reset Subtitle Delay") { model?.resetSubtitleDelay() }
            .keyboardShortcut("z", modifiers: [.shift])
            .disabled(!enabled || model?.subtitleDelay == 0)
            .help(reason ?? "")
        if let reason, model?.hasMedia == true { Text(reason) }
    }
}

/// Subtitles ▸ Larger, Smaller, Default Size. Shortcuts: ⌥= / ⌥- / ⌥0.
struct SubtitleSizeMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.subtitleSizeUnavailableReason
        let enabled = reason == nil && keysFree
        Divider()
        Button("Larger") { model?.stepSubtitleSize(by: 1) }
            .keyboardShortcut("=", modifiers: [.option])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Smaller") { model?.stepSubtitleSize(by: -1) }
            .keyboardShortcut("-", modifiers: [.option])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Default Size") { model?.resetSubtitleSize() }
            .keyboardShortcut("0", modifiers: [.option])
            .disabled(!enabled || model?.preferences.subtitleScale == 1)
            .help(reason ?? "")
        // The reason is a line of its own, as for the delay items; with nothing open the items' tooltips are enough.
        if let reason, model?.hasMedia == true { Text(reason) }
    }
}

struct AudioTimingMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.audioDelayUnavailableReason
        let enabled = reason == nil && keysFree
        Divider()
        Text(model?.audioDelayMenuText ?? PlayerModel.audioDelayText(0))
        Button("Audio Earlier") { model?.nudgeAudioDelay(by: -1) }
            .keyboardShortcut("[", modifiers: [.option])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Audio Later") { model?.nudgeAudioDelay(by: 1) }
            .keyboardShortcut("]", modifiers: [.option])
            .disabled(!enabled)
            .help(reason ?? "")
        Button("Reset Audio Delay") { model?.resetAudioDelay() }
            .keyboardShortcut("\\", modifiers: [.option])
            .disabled(!enabled || model?.audioDelay == 0)
            .help(reason ?? "")
        if let reason, model?.hasMedia == true { Text(reason) }
    }
}

/// Audio ▸ Delay for This Output: the delay of the output device itself (a Bluetooth speaker against the built-in ones), kept for every video
/// played on it.
struct DeviceDelayMenu: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let deviceReason = model == nil ? "Open a video first" : model?.deviceDelayUnavailableReason
        let deviceEnabled = deviceReason == nil && keysFree
        Menu(model?.deviceDelayMenuText ?? PlayerModel.deviceDelayText(0, device: nil)) {
            Button("Output Earlier") { model?.nudgeDeviceDelay(by: -1) }.disabled(!deviceEnabled)
            Button("Output Later") { model?.nudgeDeviceDelay(by: 1) }.disabled(!deviceEnabled)
            Button("Reset Output Delay") { model?.resetDeviceDelay() }.disabled(!deviceEnabled || model?.deviceAudioDelay == 0)
        }
        .disabled(!deviceEnabled)
        .help(deviceReason ?? "On top of this video's delay: kept for this output device, whatever is playing")
    }
}

/// Audio ▸ Downmix ▸ Automatic, Stereo, Dolby Surround-Compatible Stereo, Night Downmix: how a video with surround sound is folded for stereo
/// speakers or headphones. The choice is remembered with the video; an item that cannot apply says why.
struct DownmixMenu: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.downmixUnavailableReason
        Menu("Downmix") {
            ForEach(DownmixMode.allCases, id: \.self) { mode in
                Toggle(mode.title, isOn: Binding(get: { (model?.downmixMode ?? .automatic) == mode }, set: { if $0 { model?.setDownmixMode(mode) } }))
                    .help(mode.explanation)
                    .disabled(reason != nil)
            }
        }
        .disabled(!keysFree || reason != nil)
        .help(reason ?? "How surround sound is folded for stereo")
    }
}

/// Subtitles ▸ Generate Subtitles… and its companions. The progress is its own disabled line ("Generating… 42%"), so no item changes width as
/// the number moves; Cancel is an item of its own that exists only while a run is going.
struct GeneratedSubtitlesMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.generateSubtitlesUnavailableReason
        Divider()
        Button("Generate Subtitles…") { model?.showsGenerateSheet = true }
            .disabled(model == nil || reason != nil)
            .help(reason ?? "")
        if let line = model?.generated.menuLine {
            Text(line)
            Button("Cancel Generating Subtitles") { model?.cancelGeneratingSubtitles() }
        } else if let reason, model?.hasMedia == true, model?.generated.isRunning != true { Text(reason) }
        Button("Save Generated Subtitles As…") { model?.saveGeneratedSubtitlesAs() }
            .disabled(!(model?.canSaveGeneratedSubtitles ?? false))
            .help(MenuReasons.when(!(model?.canSaveGeneratedSubtitles ?? false), model?.hasMedia == true ? "Generate subtitles first" : MenuReasons.noVideo))
        Button("Remove Generated Subtitles") { model?.removeGeneratedSubtitles() }
            .disabled(!(model?.canRemoveGeneratedSubtitles ?? false))
            .help(MenuReasons.when(!(model?.canRemoveGeneratedSubtitles ?? false), model?.hasMedia == true ? "This video has no generated subtitles" : MenuReasons.noVideo))
    }
}

/// Subtitles ▸ Translate Subtitles… and its companions, built like the generating items: the progress is its own disabled line, Cancel exists
/// only while a run is going, and the reason an item is off is a line of text under it.
struct TranslatedSubtitlesMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.translateSubtitlesUnavailableReason
        Divider()
        Button("Translate Subtitles…") { model?.showsTranslateSheet = true }
            .disabled(model == nil || reason != nil)
            .help(reason ?? "")
        if let line = model?.translated.menuLine {
            Text(line)
            Button("Cancel Translating Subtitles") { model?.cancelTranslatingSubtitles() }
        } else if let reason, model?.hasMedia == true { Text(reason) }
        Button("Save Translated Subtitles As…") { model?.saveTranslatedSubtitlesAs() }
            .disabled(!(model?.canSaveTranslatedSubtitles ?? false))
            .help(MenuReasons.when(!(model?.canSaveTranslatedSubtitles ?? false), model?.hasMedia == true ? "Translate subtitles first" : MenuReasons.noVideo))
        Button("Remove Translated Subtitles") { model?.removeTranslatedSubtitles() }
            .disabled(!(model?.canRemoveTranslatedSubtitles ?? false))
            .help(MenuReasons.when(!(model?.canRemoveTranslatedSubtitles ?? false), model?.hasMedia == true ? "This video has no translated subtitles" : MenuReasons.noVideo))
    }
}

/// Subtitles ▸ Sync Subtitles to Sound…, built like the generating and translating items: the progress is its own disabled line, Cancel exists
/// only while a run is going, and the reason it is off is a line of text under it.
struct SyncSubtitlesMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? "Open a video first" : model?.syncSubtitlesUnavailableReason
        Divider()
        Button("Sync Subtitles to Sound…") { model?.showsSyncSheet = true }
            .disabled(model == nil || reason != nil)
            .help(reason ?? "")
        if let line = model?.subtitleSync.menuLine {
            Text(line)
            Button("Cancel Syncing Subtitles") { model?.cancelSubtitleSync() }
        } else if let reason, model?.hasMedia == true { Text(reason) }
        Button("Save Synced Subtitles As…") { model?.saveSyncedSubtitlesAs() }
            .disabled(!(model?.canSaveSyncedSubtitles ?? false))
            .help(MenuReasons.when(!(model?.canSaveSyncedSubtitles ?? false), model?.hasMedia == true ? "Sync subtitles first" : MenuReasons.noVideo))
        Button("Remove Subtitle Sync") { model?.removeSubtitleSync() }
            .disabled(!(model?.canRemoveSubtitleSync ?? false))
            .help(MenuReasons.when(!(model?.canRemoveSubtitleSync ?? false), model?.hasMedia == true ? "This subtitle has not been synced" : MenuReasons.noVideo))
    }
}

/// Night Mode and Dialogue Boost in the Audio menu. Both are global switches (remembered for every video); state is shown by the
/// checkmark. No shortcuts: the free letters are taken by the playback keys. With no center channel the boost says so.
struct AudioEnhancementMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let prefs = model?.preferences ?? Preferences.shared
        Divider()
        Toggle("Night Mode", isOn: Binding(get: { prefs.nightMode }, set: { on in
            if let model { model.setNightMode(on) } else { prefs.nightMode = on }
        }))
        .disabled(!keysFree || model?.hasMedia != true || model?.passingThrough == true)
        .help(MenuReasons.when(model?.hasMedia != true, MenuReasons.noVideo) + MenuReasons.when(model?.passingThrough == true, PlayerModel.passThroughReason))
        .accessibilityLabel("Night Mode: compress loud and quiet passages toward each other")
        Toggle("Dialogue Boost", isOn: Binding(get: { prefs.dialogueBoost }, set: { on in
            if let model { model.setDialogueBoost(on) } else { prefs.dialogueBoost = on }
        }))
        .disabled(!keysFree || model?.hasMedia != true || model?.passingThrough == true)
        .help(MenuReasons.when(model?.hasMedia != true, MenuReasons.noVideo) + MenuReasons.when(model?.passingThrough == true, PlayerModel.passThroughReason))
        .accessibilityLabel("Dialogue Boost: raise the center channel")
        if let note = model?.dialogueBoostNote { Text(note) }
        // A video these switches cannot reach (no sound, a stream the system will not tap) says so instead of ignoring them.
        if let model, model.hasMedia, (prefs.nightMode || prefs.dialogueBoost), let reason = model.audioEnhancementUnavailableReason { Text(reason) }
    }
}


/// Playback ▸ Sleep Timer. The active choice has the checkmark; the time left is its own line below, so no title ever changes width. The timer
/// is for the whole app and is not saved: a relaunch starts with it off.
struct SleepTimerMenu: View {
    let model: PlayerModel?

    var body: some View {
        let timer = SleepTimer.shared
        let window: (any SleepTimerTarget)? = model
        Menu("Sleep Timer") {
            Toggle("Off", isOn: Binding(get: { !timer.isRunning }, set: { _ in timer.start(nil) }))
                .disabled(model?.hasMedia != true && !timer.isRunning)
            Divider()
            ForEach(SleepTimer.minuteChoices, id: \.self) { minutes in
                Toggle("\(minutes) Minutes", isOn: Binding(get: { timer.minutes == minutes }, set: { on in timer.start(on ? .minutes(minutes) : nil, in: window) }))
                    .disabled(model?.hasMedia != true)
            }
            Toggle("End of Current Video", isOn: Binding(get: { timer.isEndOfVideo }, set: { on in timer.start(on ? .endOfVideo : nil, in: window) }))
                .disabled(model?.hasMedia != true)
            // What happens after the last video of the playlist (lane V) sits here: both end by themselves, and the Playback menu has no row to spare.
            Divider()
            EndOfPlaylistMenu(model: model)
            if let left = SleepTimer.clockText(timer.secondsLeft) {
                Divider()
                Text("Time left: \(left)")
            }
        }
    }
}
