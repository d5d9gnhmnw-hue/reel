import SwiftUI

/// Settings ▸ Audio ▸ Effects: the same four effects as Audio ▸ Audio Effects, with the compressor's five values. Every row is always there
/// (a switched-off compressor only dims its sliders), so nothing moves or changes size when a switch is clicked.
struct AudioEffectsSettingsSection: View {
    @Bindable var audio: AudioSettings

    private var compressor: Binding<CompressorSettings> { $audio.effects.compressor }

    @State private var editing = false

    /// The compact row in the Audio pane: what is on, and a button for the full controls (a popover, so the pane keeps its size).
    var body: some View {
        LabeledContent("Audio effects") {
            HStack(spacing: 10) {
                Text(AudioEffectsStatistics.summary(audio.effects)).foregroundStyle(.hdrSecondary).lineLimit(1)
                Button("Edit Effects…") { editing = true }
                    .accessibilityLabel("Edit audio effects")
                    .hdrPopover(isPresented: $editing, arrowEdge: .bottom) { editor.frame(width: 460).padding(.vertical, 6) }
            }
        }
    }

    /// The popover's full controls (also hosted on their own by the accessibility dump).
    var editor: some View {
        Form {
            Picker("Stereo widener", selection: $audio.effects.widener) {
                ForEach(StereoWidth.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .hdrControl(words: true)
            .accessibilityLabel("Stereo widener")
            Picker("Headphone crossfeed", selection: $audio.effects.crossfeed) {
                ForEach(CrossfeedLevel.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .hdrControl(words: true)
            .accessibilityLabel("Headphone crossfeed")
            Picker("Karaoke (center cut)", selection: $audio.effects.karaoke) {
                ForEach(KaraokeAmount.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .hdrControl(words: true)
            .accessibilityLabel("Karaoke, center cut")
            Toggle("Compressor", isOn: Binding(get: { audio.effects.compressor.enabled }, set: { audio.effects.compressor.enabled = $0 }))
                .accessibilityLabel("Compressor")
            Picker("Compressor preset", selection: Binding(
                get: { CompressorPreset.matching(audio.effects.compressor)?.rawValue ?? "custom" },
                set: { if let p = CompressorPreset(rawValue: $0) { audio.effects.compressor = p.settings.switched(audio.effects.compressor.enabled) } })) {
                    ForEach(CompressorPreset.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                    Text("Custom").tag("custom")
                }
                .hdrControl(words: true)
                .accessibilityLabel("Compressor preset")
            slider("Threshold", compressor.thresholdDB, CompressorSettings.thresholdRange, unit: "dB", digits: 0)
            slider("Ratio", compressor.ratio, CompressorSettings.ratioRange, unit: ": 1", digits: 1)
            slider("Attack", compressor.attackMS, CompressorSettings.attackRange, unit: "ms", digits: 1)
            slider("Release", compressor.releaseMS, CompressorSettings.releaseRange, unit: "ms", digits: 0)
            slider("Make-up gain", compressor.makeupDB, CompressorSettings.makeupRange, unit: "dB", digits: 0)
            LabeledContent("All effects") {
                Button("Reset") { audio.resetEffects() }
                    .accessibilityLabel("Reset audio effects")
            }
            Text("The compressor evens out loud and quiet parts and is separate from Night Mode. The widener, crossfeed and karaoke work on left and right pairs; mono sound passes through unchanged. Remembered for every video.")
                .font(.footnote).foregroundStyle(.hdrSecondary)
        }
        .formStyle(.grouped)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, unit: String, digits: Int) -> some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                Slider(value: value, in: range)
                    .hdrControl(words: true)
                    .frame(width: 180)
                    .disabled(!audio.effects.compressor.enabled)
                    .accessibilityLabel("Compressor \(title)")
                Text(String(format: "%.\(digits)f", value.wrappedValue).replacingOccurrences(of: "-", with: "−") + " " + unit)
                    .monospacedDigit()
                    .frame(width: 78, alignment: .trailing)
            }
        }
    }
}
