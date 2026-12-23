import Foundation

/// Playing a disc: the Playback ▸ Disc menu's actions. A title is chosen by the fragment of the window's URL ("…/VIDEO_TS#title=2"), so
/// every title keeps its own resume position, bookmarks and remembered tracks, and a title change is an ordinary open.
extension PlayerModel {
    /// The disc this window plays, nil for an ordinary file.
    var discSource: DiscSource? {
        guard let url, url.isFileURL else { return nil }
        if let discLookup, discLookup.url == url { return discLookup.source }
        let source = DiscDetector.detect(url)
        discLookup = (url, source)
        return source
    }

    /// The disc stream this window plays (nil while loading or for an ordinary file). Not the newest one of the disc: timeline previews,
    /// conversions and other windows open their own.
    var discStream: DiscStream? {
        guard let source = discSource, let playingDiscStream, playingDiscStream.source.identity == source.identity else { return nil }
        return playingDiscStream
    }

    /// Titles worth offering, the main one first marked. Empty for an ordinary file.
    var discTitles: [DiscTitle] { discStream?.titles ?? [] }

    /// The title playing now (its number in `discTitles`).
    var discTitleNumber: Int? {
        guard let stream = discStream else { return nil }
        return stream.layout.title.id
    }

    /// Why the Disc menu's playback items are off, nil when they work.
    var discUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if discStream == nil { return "This is not a disc" }
        return nil
    }

    /// The statistics panel's "Disc" row: the library that reads it, the title, and which decoder gets the picture.
    var discStatisticsText: String? {
        guard let stream = discStream else { return nil }
        var parts = [stream.kind.libraryLabel, stream.layout.title.label]
        if discMenu.inMenu { parts.append(discMenu.buttons.isEmpty ? "menu" : "menu, \(discMenu.buttons.count) buttons") }
        if let hardware = usesHardwareDecoding { parts.append(hardware ? "hardware decode" : "software decode") }
        return parts.joined(separator: " · ")
    }

    /// Where the chapter the address names ("#title=1&part=5") begins, nil for the first one or one the title does not have.
    var discPartStart: Double? {
        guard let url, url.isFileURL, let part = DiscSelection.choice(from: url)?.part, part > 1, let marks = info?.chapters,
              marks.indices.contains(part - 1) else { return nil }
        return marks[part - 1].start
    }

    /// "Play Main Title" is explicit ("#title=main"), so it never resumes a different title.
    func playDiscTitle(_ number: Int?) {
        guard let url, discSource != nil else { return }
        let place = DiscSelection.url(url, choosing: number, explicitMain: number == nil)
        open(place, playlist: playlistForDiscMove(to: place), autoplay: true)
    }

    /// Opening a whole disc (no #title) goes back to the title and place it was left at; nil when there is nothing to resume.
    /// `look`: what the drive has said about the disc already (without it the drive is asked, which only tests do).
    func discResumeTarget(for url: URL, look: FileLook? = nil) -> URL? {
        guard url.isFileURL, url.fragment == nil, !DiscSelection.startsAtMenu, let source = look.map(\.disc) ?? DiscDetector.detect(url) else { return nil }
        guard let last = preferences.lastDiscURL(for: source.identity), last.fragment != nil,
              preferences.savedPosition(for: last) != nil else { return nil }
        // Another disc under the same path (a volume name or image name is reused) starts fresh.
        if DiscFingerprint.isAnother(preferences.discFingerprint(for: source.identity), than: look.map(\.fingerprint) ?? DiscFingerprint.of(source.root)) { return nil }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = last.fragment
        return parts?.url
    }

    /// Remembers which title of a disc is playing (called by `open`).
    func noteDiscOpened(_ url: URL, look: FileLook? = nil) {
        guard url.isFileURL else { return }
        var detected = look.map(\.disc) ?? DiscDetector.detect(url)
        detected?.opened = url   // with the title it goes on at
        discLookup = (url, detected)
        guard let source = detected else { return }
        let fingerprint = look.map(\.fingerprint) ?? DiscFingerprint.of(source.root)
        // Another disc under the same path: nothing remembered by address is about this one (read before its place and tracks are).
        if DiscFingerprint.isAnother(preferences.discFingerprint(for: source.identity), than: fingerprint) {
            preferences.setLastDiscURL(nil, for: source.identity)
            preferences.forgetDiscPlaces(at: source.identity)
            preferences.setDiscFingerprint(fingerprint, for: source.identity)
        }
        guard url.fragment?.hasPrefix("menu=") != true else { return }
        preferences.setLastDiscURL(url, for: source.identity)
        preferences.setDiscFingerprint(fingerprint, for: source.identity)
        RecentDiscs.shared.note(source, titleURL: url.fragment == nil ? nil : url, fingerprint: .some(fingerprint))
    }

    /// The list to open another place of the same disc with: the entry is exchanged and the rest of the queue stays. nil when there is
    /// no queue to keep.
    func playlistForDiscMove(to place: URL) -> Playlist? {
        // A disc that went on at the title it was left at stands in the list as the whole disc.
        guard let url, url.path == place.path, let entry = playlist.items.contains(url) ? url : playlist.current, entry.path == url.path else { return nil }
        if listPanel.stopAfter == url { listPanel.stopAfter = place }   // the mark belongs to the disc, whichever part of it shows
        guard playlist.count > 1 || playlist.isExplicit else { return nil }
        var next = playlist
        next.replace(entry, with: place)
        return next
    }

    func playMainDiscTitle() { playDiscTitle(nil) }

    var canStepDiscTitle: (previous: Bool, next: Bool) {
        let titles = discTitles
        guard titles.count > 1, let current = discTitleNumber, let at = titles.firstIndex(where: { $0.id == current }) else { return (false, false) }
        return (at > 0, at < titles.count - 1)
    }

    func stepDiscTitle(by delta: Int) {
        let titles = discTitles
        guard let current = discTitleNumber, let at = titles.firstIndex(where: { $0.id == current }), titles.indices.contains(at + delta) else { return }
        playDiscTitle(titles[at + delta].id)
    }

    /// Angles of the playing title: (current, total), nil when the title has one.
    var discAngles: (current: Int, total: Int)? {
        guard let angles = discStream?.angles(), angles.total > 1 else { return nil }
        return angles
    }

    func setDiscAngle(_ angle: Int) { _ = discStream?.setAngle(angle) }

    /// "12:34" or "1:02:03" for the Titles menu.
    nonisolated static func discDurationLabel(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
