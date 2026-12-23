import SwiftUI

/// Audio ▸ Audio Effects ▸ Compressor, Stereo Widener, Headphone Crossfeed, Karaoke (Center Cut) and Reset. Each is a short list of strengths with the
/// current one checked (state is the checkmark; nothing changes size); like the equalizer they are one setting for every window. Fine control of the
/// compressor is in Settings ▸ Audio.
struct AudioEffectsMenu: View {
    let model: PlayerModel?
    let audio: AudioSettings
    let keysFree: Bool

    var body: some View {
        let passing = model?.passingThrough == true
        let noVideo = model?.hasMedia != true
        let off = !keysFree || noVideo
        let reason = MenuReasons.when(noVideo, MenuReasons.noVideo) + MenuReasons.when(passing, PlayerModel.passThroughReason)
        Menu("Audio Effects") {
            Menu("Compressor") {
                Toggle("Off", isOn: Binding(get: { !audio.effects.compressor.enabled }, set: { if $0 { audio.effects.compressor.enabled = false } }))
                ForEach(CompressorPreset.allCases, id: \.self) { preset in
                    Toggle(preset.title, isOn: Binding(
                        get: { audio.effects.compressor.enabled && CompressorPreset.matching(audio.effects.compressor) == preset },
                        set: { if $0 { audio.effects.compressor = preset.settings } }))
                        .help(preset.explanation)
                }
                if audio.effects.compressor.enabled, CompressorPreset.matching(audio.effects.compressor) == nil {
                    Divider()
                    Toggle("Custom (set in Settings)", isOn: .constant(true)).disabled(true)
                }
            }
            .help("Evens out loud and quiet parts. Separate from Night Mode.")
            Menu("Stereo Widener") {
                ForEach(StereoWidth.allCases, id: \.self) { w in
                    Toggle(w.title, isOn: Binding(get: { audio.effects.widener == w }, set: { if $0 { audio.effects.widener = w } }))
                }
            }
            .help("Makes the sound spread wider between the speakers")
            Menu("Headphone Crossfeed") {
                ForEach(CrossfeedLevel.allCases, id: \.self) { l in
                    Toggle(l.title, isOn: Binding(get: { audio.effects.crossfeed == l }, set: { if $0 { audio.effects.crossfeed = l } }))
                }
            }
            .help("Lets each ear hear a little of the other side, like speakers in a room. For headphones")
            Menu("Karaoke (Center Cut)") {
                ForEach(KaraokeAmount.allCases, id: \.self) { k in
                    Toggle(k.title, isOn: Binding(get: { audio.effects.karaoke == k }, set: { if $0 { audio.effects.karaoke = k } }))
                }
            }
            .help("Takes out what sits in the middle of the stereo picture, usually the singer. Bass stays")
            Divider()
            Button("Reset Audio Effects") { audio.resetEffects() }
                .disabled(!audio.effects.anyOn && audio.effects == AudioEffectsSettings())
        }
        .disabled(off || passing)
        .help(reason)
    }
}
