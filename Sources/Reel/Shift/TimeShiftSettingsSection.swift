import SwiftUI

/// Settings ▸ Files and Network: how far back a live stream can be rewound. Hosted by the Network pane with one line.
struct TimeShiftSettingsSection: View {
    @State private var choice = TimeShiftSettings.shared.choice

    var body: some View {
        Section {
            Picker("Pause and rewind live streams", selection: $choice) {
                ForEach(TimeShiftChoice.allCases) { Text($0.label).tag($0) }
            }
            .hdrControl(words: true)
            .accessibilityLabel("Pause and rewind live streams")
            Text(choice == .off
                 ? "Live streams can only be watched as they arrive."
                 : "Reel keeps the last \(choice.label) of a live stream so you can pause, go back and return to live. It is kept in a private temporary folder, up to a quarter of the free disk space (at most 2 GB), and deleted when the stream closes or Reel quits. A paused stream keeps loading until you close it.")
                .font(.footnote)
                .foregroundStyle(.hdrSecondary)
        } header: {
            Text("Live Streams").hdrControl(words: true)
        } footer: {
            Text("Applies to streams opened from now on. Files, discs and streams with a known length are not buffered.")
                .foregroundStyle(.hdrSecondary)
        }
        .onChange(of: choice) { _, new in TimeShiftSettings.shared.choice = new }
    }
}
