import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Audio CDs and Video CDs that are open, so a window can list the tracks of the disc its file belongs to.
final class OpticalDiscs: @unchecked Sendable {
    static let shared = OpticalDiscs()
    private let lock = NSLock()
    private var byTrack: [String: OpticalDisc] = [:]

    func note(_ disc: OpticalDisc) {
        lock.lock(); defer { lock.unlock() }
        if byTrack.count > 4000 { byTrack.removeAll() }
        for t in disc.tracks { byTrack[t.url.standardizedFileURL.path] = disc }
    }

    func disc(containing url: URL?) -> OpticalDisc? {
        guard let url, url.isFileURL else { return nil }
        lock.lock(); defer { lock.unlock() }
        return byTrack[url.standardizedFileURL.path]
    }
}

extension PlayerModel {
    /// The Audio CD or Video CD whose track this window plays, nil for anything else.
    var opticalDisc: OpticalDisc? { OpticalDiscs.shared.disc(containing: url) }

    var opticalTrackNumber: Int? { opticalDisc?.tracks.first { $0.url.standardizedFileURL == url?.standardizedFileURL }?.number }

    func playOpticalTrack(_ track: OpticalDisc.Track) {
        guard let disc = opticalDisc else { return }
        var list = Playlist.explicit(disc.tracks.map(\.url))
        list.index = disc.tracks.firstIndex(of: track) ?? 0
        open(track.url, playlist: list)
    }

    /// The "Disc" row of the statistics panel: which kind of disc, which track, where the titles came from.
    var opticalStatisticsRows: [PlaybackStatistics.Row] {
        guard let disc = opticalDisc, let number = opticalTrackNumber else { return [] }
        return [.init(label: "Disc", value: "\(disc.kind.label) · track \(number) of \(disc.tracks.count) · titles from \(disc.titleSource)")]
    }

    /// Why the Disc Tracks menu is off.
    var opticalUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        return opticalDisc == nil ? "This is not an Audio CD or a Video CD" : nil
    }
}

/// Playback ▸ Disc ▸ Disc Tracks: the tracks of the Audio CD or Video CD in this window, the playing one checked.
struct OpticalTracksMenu: View {
    let model: PlayerModel?

    var body: some View {
        let disc = model?.opticalDisc
        let reason = model == nil ? MenuReasons.noVideo : model?.opticalUnavailableReason
        Menu(disc.map { "\($0.kind.label) Tracks" } ?? "Disc Tracks") {
            ForEach(disc?.tracks ?? []) { track in
                Button(action: { model?.playOpticalTrack(track) }) {
                    let text = OpticalTracksMenu.line(track)
                    if model?.opticalTrackNumber == track.number { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
        }
        .disabled(disc == nil)
        .help(reason ?? "")
    }

    static func line(_ track: OpticalDisc.Track) -> String {
        var text = "\(track.number). \(track.title)"
        if let s = track.seconds, s > 0 { text += " · " + PlayerModel.discDurationLabel(s) }
        return text
    }
}

@MainActor
extension WindowManager {
    /// An Audio CD or Video CD as an album: one window, the tracks as its playlist, the disc's own titles on them.
    func openOptical(_ disc: OpticalDisc, in window: PlayerModel? = nil) {
        guard let first = disc.tracks.first else { return }
        OpticalTitles.shared.set(disc)
        OpticalDiscs.shared.note(disc)
        let model = window ?? windowForOpening()
        model.open(first.url, playlist: .explicit(disc.tracks.map(\.url)))
    }

    /// File ▸ Open Disc…: choose a disc in /Volumes (or any folder holding a disc: Audio CD, Video CD, DVD, Blu-ray).
    func showOpenDiscPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowedContentTypes = MediaTypes.discImages.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.message = "Choose a disc: an Audio CD, Video CD, DVD or Blu-ray, a disc image, or a folder holding one"
        panel.prompt = "Open Disc"
        panel.begin { [weak self] response in
            let url = panel.url
            MainActor.assumeIsolated {
                guard response == .OK, let url else { return }
                self?.open([url])
            }
        }
    }
}
