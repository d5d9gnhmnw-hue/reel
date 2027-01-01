import SwiftUI

extension MenuReasons {
    static let noStreamSource = "Open a video or a live source first"
    static let streamRemote = "Only a file on this Mac or a live source can be streamed"
}

/// Playback ▸ Cast to Chromecast…, Stream to Network… and Stop Streaming.
struct StreamMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    private var reason: String? {
        guard let model, model.hasMedia else { return MenuReasons.noStreamSource }
        if model.isFailed { return MenuReasons.failed }
        if model.live == nil, model.url?.isFileURL != true { return MenuReasons.streamRemote }
        return nil
    }

    var body: some View {
        if model?.streamState.isActive == true {
            Button("Stop Streaming") { model?.stopStreaming() }
        } else {
            Button("Cast to Chromecast…") { model?.streamState.sheetMode = .chromecast; model?.showsStreamSheet = true }
                .disabled(reason != nil || !keysFree)
                .help(reason ?? "")
            Button("Stream to Network…") { model?.streamState.sheetMode = .network; model?.showsStreamSheet = true }
                .disabled(reason != nil || !keysFree)
                .help(reason ?? "")
        }
    }
}
