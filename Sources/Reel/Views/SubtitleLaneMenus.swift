import SwiftUI

/// Subtitles ▸ Second Subtitle Track ▸ Off / each text track. A track that cannot be the second one is listed but off, with its reason as the tooltip.
struct SecondSubtitleMenu: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.secondSubtitleMenuDisabledReason
        Menu("Second Subtitle Track") {
            Button(action: { model?.selectSecondSubtitleTrack(nil) }) {
                if model?.second.menuID == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
            }
            if let model {
                ForEach(model.subtitleTracks) { track in
                    let why = model.secondSubtitleUnavailableReason(for: track.id)
                    Button(action: { model.selectSecondSubtitleTrack(track.id) }) {
                        if model.second.menuID == track.id { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
                    }
                    .disabled(why != nil && model.second.menuID != track.id)
                    .help(why ?? "")
                }
            }
        }
        .disabled(model == nil || reason != nil)
        .help(reason ?? "")
    }
}

/// Subtitles ▸ Text Encoding ▸ Automatic / the list: how the subtitle file in use is read. The choice applies at once and is remembered for that file.
struct TextEncodingMenu: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.textEncodingUnavailableReason
        let chosen = model?.chosenTextEncoding
        Menu("Text Encoding") {
            Button(action: { model?.setTextEncoding(nil) }) {
                let detected = model?.activeTextEncoding.map { " (\($0.title))" } ?? ""
                if chosen == nil { Label("Automatic" + detected, systemImage: "checkmark") } else { Text("Automatic" + detected) }
            }
            Divider()
            ForEach(SubtitleTextEncoding.all) { encoding in
                Button(action: { model?.setTextEncoding(encoding) }) {
                    if chosen == encoding { Label(encoding.title, systemImage: "checkmark") } else { Text(encoding.title) }
                }
            }
        }
        .disabled(model == nil || reason != nil)
        .help(reason ?? "")
    }
}
