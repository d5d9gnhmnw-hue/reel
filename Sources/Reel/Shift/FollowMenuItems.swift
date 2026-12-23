import SwiftUI

/// Playback ▸ Go to Live (a live stream that is being buffered) or Go to End (a file that is still being written). Off, with the reason as help text,
/// for everything else.
struct FollowMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.goToLiveReason
        Button(model?.goToLiveTitle ?? "Go to Live") { model?.goToLive() }
            .keyboardShortcut("g", modifiers: [.command, .control])
            .disabled(reason != nil || !keysFree)
            .help(reason ?? "")
    }
}
