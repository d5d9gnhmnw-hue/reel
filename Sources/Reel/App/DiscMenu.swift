import SwiftUI

/// Playback ▸ Disc: which title plays, angles, and the DVD's own menus. Off with a short reason when no disc is open. A Blu-ray's menus
/// are not part of Reel: the Titles list is how it is navigated.
struct DiscMenu: View {
    let model: PlayerModel?

    /// Why a disc-menu item is off; with no window at all that is the same as no video.
    private func menuReason(_ item: PlayerModel.DiscMenuItem) -> String? { model.map { $0.discMenuReason(item) } ?? MenuReasons.noVideo }

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.discUnavailableReason
        let titles = model?.discTitles ?? []
        let stepping = model?.canStepDiscTitle ?? (false, false)
        Menu("Disc") {
            Button("Play Main Title") { model?.playMainDiscTitle() }
                .disabled(reason != nil)
                .help(MenuReasons.when(reason != nil, reason ?? ""))
            Menu("Titles") {
                ForEach(titles) { title in
                    Button(action: { model?.playDiscTitle(title.isMain ? nil : title.id) }) {
                        let text = title.detailLine
                        if model?.discTitleNumber == title.id { Label(text, systemImage: "checkmark") } else { Text(text) }
                    }
                }
            }
            .disabled(titles.isEmpty)
            .help(MenuReasons.when(titles.isEmpty, reason ?? "This disc has no other titles"))
            Button("Choose Title…") { if let model { DiscTitlePicker.run(model: model) } }
                .disabled(titles.count < 2)
                .help(MenuReasons.when(titles.count < 2, reason ?? "This disc has one title"))
            Button("Previous Title") { model?.stepDiscTitle(by: -1) }
                .disabled(!stepping.0)
                .help(MenuReasons.when(!stepping.0, reason ?? "This is the first title"))
            Button("Next Title") { model?.stepDiscTitle(by: 1) }
                .disabled(!stepping.1)
                .help(MenuReasons.when(!stepping.1, reason ?? "This is the last title"))
            Divider()
            Menu("Angle") {
                if let angles = model?.discAngles {
                    ForEach(1...angles.total, id: \.self) { angle in
                        Button(action: { model?.setDiscAngle(angle) }) {
                            if angles.current == angle { Label("Angle \(angle)", systemImage: "checkmark") } else { Text("Angle \(angle)") }
                        }
                    }
                }
            }
            .disabled(model?.discAngles == nil)
            .help(MenuReasons.when(model?.discAngles == nil, reason ?? "This title has one angle"))
            Menu("Audio") {
                ForEach(model?.audioTracks ?? []) { track in
                    Button(action: { model?.selectAudioTrack(track.id) }) {
                        if model?.selectedAudioTrackID == track.id { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
                    }
                }
            }
            .disabled(reason != nil || (model?.audioTracks.count ?? 0) < 2)
            .help(MenuReasons.when(reason != nil || (model?.audioTracks.count ?? 0) < 2, reason ?? "This title has one sound track"))
            Menu("Subtitles") {
                Button(action: { model?.selectSubtitleTrack(nil) }) {
                    if model?.selectedSubtitleTrackID == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                ForEach(model?.subtitleTracks ?? []) { track in
                    Button(action: { model?.selectSubtitleTrack(track.id) }) {
                        if model?.selectedSubtitleTrackID == track.id { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
                    }
                }
            }
            .disabled(reason != nil || (model?.subtitleTracks.isEmpty ?? true))
            .help(MenuReasons.when(reason != nil || (model?.subtitleTracks.isEmpty ?? true), reason ?? "This title has no subtitles"))
            Divider()
            Button("Disc Menu") { model?.showDiscMenu(.disc) }
                .disabled(menuReason(.disc) != nil)
                .help(MenuReasons.when(menuReason(.disc) != nil, menuReason(.disc) ?? MenuReasons.noVideo))
            Button("Title Menu") { model?.showDiscMenu(.title) }
                .disabled(menuReason(.title) != nil)
                .help(MenuReasons.when(menuReason(.title) != nil, menuReason(.title) ?? MenuReasons.noVideo))
            Button("Go Up") { model?.showDiscMenu(.goUp) }
                .disabled(menuReason(.goUp) != nil)
                .help(MenuReasons.when(menuReason(.goUp) != nil, menuReason(.goUp) ?? MenuReasons.noVideo))
            // The tracks of an Audio CD or Video CD live here too (one row less in a menu that is already the tallest).
            Divider()
            OpticalTracksMenu(model: model)
        }
    }
}
