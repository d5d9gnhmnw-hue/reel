import AppKit
import SwiftUI

/// Settings ▸ Convert and Record: where recordings go and how conversions behave.
struct ExportSettingsPane: View {
    @Bindable private var prefs = ExportPreferences.shared

    var body: some View {
        Form {
            Section {
                LabeledContent("Folder") {
                    HStack(spacing: 8) {
                        Text(prefs.shownRecordingFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.hdrSecondary)
                            .frame(width: 190, alignment: .trailing)
                            .accessibilityLabel("Recording folder")
                        Button("Choose…") { choose() }
                            .frame(width: 84)
                        Button("Reset") { prefs.resetRecordingFolder() }
                            .frame(width: 70)
                            .disabled(prefs.isDefaultRecordingFolder)
                    }
                }
                Picker("Live streams are saved as", selection: $prefs.liveContainer) {
                    Text("Automatic").tag("auto")
                    Text("Transport stream (.ts)").tag("ts")
                    Text("Matroska (.mkv)").tag("mkv")
                }
                .hdrControl(words: true)
                .accessibilityLabel("Live streams are saved as")
                Picker("Stop recording after", selection: $prefs.recordStopMinutes) {
                    ForEach(ExportPreferences.stopMinuteChoices, id: \.self) { Text($0 == 0 ? "No time limit" : ($0 >= 60 ? "\($0 / 60) h" : "\($0) min")).tag($0) }
                }
                .hdrControl(words: true)
                .accessibilityLabel("Stop recording after this much time")
                Picker("Or after this much (network streams)", selection: $prefs.recordStopMegabytes) {
                    ForEach(ExportPreferences.stopMegabyteChoices, id: \.self) { Text($0 == 0 ? "No size limit" : ($0 >= 1000 ? "\($0 / 1000) GB" : "\($0) MB")).tag($0) }
                }
                .hdrControl(words: true)
                .accessibilityLabel("Stop recording after this much data")
                Picker("Start a new file every (network streams)", selection: $prefs.recordPartMinutes) {
                    ForEach(ExportPreferences.partMinuteChoices, id: \.self) { Text($0 == 0 ? "Never (one file)" : ($0 >= 60 ? "\($0 / 60) h" : "\($0) min")).tag($0) }
                }
                .hdrControl(words: true)
                .accessibilityLabel("Start a new file every")
            } header: {
                Text("Recording").hdrControl(words: true)
            } footer: {
                Text("Playback ▸ Recording ▸ Start Recording (⇧R) copies what is playing into this folder, named with the date and time. A file or stream is copied untouched. A camera, microphone or screen is encoded (H.264 and AAC), and only the time limit applies to it. A copy-protected stream cannot be recorded. In a copy nothing is re-encoded, so Video Adjustments, rotation and crop are not applied to a recording; use Convert or Export Clip for that.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                labeledToggle("Show a notification when a conversion finishes", $prefs.notifyWhenDone)
                LabeledContent("Starting quality") {
                    HStack(spacing: 6) {
                        Text("Smaller").font(.callout).foregroundStyle(.hdrSecondary)
                        Slider(value: $prefs.defaultQuality, in: 0...1)
                            .hdrControl(words: true)
                            .frame(width: 160)
                            .accessibilityLabel("Starting quality")
                        Text("Better").font(.callout).foregroundStyle(.hdrSecondary)
                    }
                }
            } header: {
                Text("Conversions").hdrControl(words: true)
            } footer: {
                Text("Convert, Export Clip and Extract Audio run one at a time in the background (Window ▸ Conversions). Video is re-encoded with this Mac's hardware encoders.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    private func labeledToggle(_ title: String, _ binding: Binding<Bool>) -> some View {
        Toggle(title, isOn: binding).accessibilityLabel(title)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = prefs.shownRecordingFolder
        panel.prompt = "Choose"
        panel.message = "Choose the folder recordings are saved in"
        if panel.runModal() == .OK, let url = panel.url { prefs.chooseRecordingFolder(url) }
    }
}
