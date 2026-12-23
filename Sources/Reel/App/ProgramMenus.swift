import SwiftUI

/// Video ▸ Program (a transport stream with several programs) and Video ▸ Video Track (a file with several pictures). Each appears only
/// when the open file has the choice; the checkmark is the one in use, and where the engine cannot switch the list says why.
struct ProgramMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        if let model, model.hasSeveralPrograms {
            let reason = model.programUnavailableReason
            Divider()
            Menu("Program") {
                ForEach(model.programs) { program in
                    Toggle(program.title, isOn: Binding(get: { model.selectedProgram == program.number }, set: { if $0 { model.selectProgram(program.number) } }))
                        .help(program.provider.map { "\($0) · program \(program.number)" } ?? "Program \(program.number)")
                }
            }
            .disabled(reason != nil)
            .help(reason ?? "Choose which program of this broadcast stream to watch")
        }
    }
}

struct VideoTrackMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        if let model, model.hasSeveralVideoTracks {
            let reason = model.videoTrackUnavailableReason
            Divider()
            Menu("Video Track") {
                ForEach(model.videoTracks) { track in
                    Toggle(track.title, isOn: Binding(get: { model.selectedVideoTrackID == track.id }, set: { if $0 { model.selectVideoTrack(track.id) } }))
                }
            }
            .disabled(reason != nil)
            .help(reason ?? "Choose which picture of this file to watch")
        }
    }
}
