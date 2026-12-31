import AppKit
import Foundation
import Observation

/// User settings, persisted in UserDefaults and observable by the UI.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences(defaults: StateIsolation.defaults)

    /// Internal (not private) so the subtitle and playlist stores in their own files can keep their entries beside the rest.
    let defaults: UserDefaults
    /// Equalizer, stereo mode, volume normalization, output device and pass-through (AudioSettings.swift).
    let audio: AudioSettings

    init(defaults: UserDefaults = StateIsolation.defaults) {
        self.defaults = defaults
        audio = AudioSettings(defaults: defaults)
        engineMode = EngineSelector.Mode(rawValue: defaults.string(forKey: "engineMode") ?? "") ?? .automatic
        hardwareDecoding = defaults.object(forKey: "hardwareDecoding") as? Bool ?? true
        downmixToStereo = defaults.bool(forKey: "downmixToStereo")
        systemDolbyVision = defaults.object(forKey: "systemDolbyVision") as? Bool ?? true
        nightMode = defaults.bool(forKey: "nightMode")
        dialogueBoost = defaults.bool(forKey: "dialogueBoost")
        volume = Self.number(defaults.object(forKey: "volume"), default: 1, in: 0...AudioDynamicsDefaults.maxVolumeBoost)
        skipInterval = Self.number(defaults.object(forKey: "skipInterval"), default: 10, in: 1...600)
        controlsHideDelay = Self.number(defaults.object(forKey: "controlsHideDelay"), default: 2.5, in: 1...6)
        subtitleScale = Self.number(defaults.object(forKey: "subtitleScale"), default: 1, in: 0.6...1.8)
        subtitleTextColor = SubtitleStyle.TextColor(rawValue: defaults.string(forKey: "subtitleTextColor") ?? "") ?? .white
        subtitleBackground = SubtitleStyle.Background(rawValue: defaults.string(forKey: "subtitleBackground") ?? "") ?? .box
        subtitleBottomMargin = Self.number(defaults.object(forKey: "subtitleBottomMargin"), default: SubtitleStyle.defaultMargin, in: SubtitleStyle.marginRange)
        captionOwnStyle = defaults.bool(forKey: "captionOwnStyle")
        captionsInStreams = defaults.bool(forKey: "captionsInStreams")
        autoLoadSubtitles = defaults.object(forKey: "autoLoadSubtitles") as? Bool ?? true
        openMultipleAsPlaylist = defaults.object(forKey: "openMultipleAsPlaylist") as? Bool ?? true
        autoAdvance = defaults.object(forKey: "autoAdvance") as? Bool ?? true
        queueNextEpisodes = defaults.object(forKey: "queueNextEpisodes") as? Bool ?? true
        resumePlayback = defaults.object(forKey: "resumePlayback") as? Bool ?? true
        discStartsAtMenu = defaults.bool(forKey: "discStartsAtMenu")
        skipIntrosAutomatically = defaults.bool(forKey: "skipIntrosAutomatically")
        skipCreditsAutomatically = defaults.bool(forKey: "skipCreditsAutomatically")
        showContinueWatching = defaults.object(forKey: "showContinueWatching") as? Bool ?? true
        rememberTracks = defaults.object(forKey: "rememberTracks") as? Bool ?? true
        rememberWindow = defaults.object(forKey: "rememberWindow") as? Bool ?? true
        carrySeriesChoices = defaults.object(forKey: "carrySeriesChoices") as? Bool ?? true
        carrySeriesSpeed = defaults.bool(forKey: "carrySeriesSpeed")
        carrySeriesTranslation = defaults.bool(forKey: "carrySeriesTranslation")
        pictureForEveryVideo = defaults.bool(forKey: "pictureForEveryVideo")
        everyVideoPicture = (defaults.data(forKey: "everyVideoPicture").flatMap { try? JSONDecoder().decode(PictureAdjustments.self, from: $0) }) ?? PictureAdjustments()
        gestureSeek = defaults.object(forKey: "gestureSeek") as? Bool ?? true
        gestureVolume = defaults.object(forKey: "gestureVolume") as? Bool ?? true
        gesturePinchZoom = defaults.object(forKey: "gesturePinchZoom") as? Bool ?? true
        gestureSmartMagnify = defaults.object(forKey: "gestureSmartMagnify") as? Bool ?? true
        gestureSwipePlaylist = defaults.bool(forKey: "gestureSwipePlaylist")
        preferredAudioLanguage = defaults.string(forKey: "preferredAudioLanguage") ?? ""
        preferredSubtitleLanguage = defaults.string(forKey: "preferredSubtitleLanguage") ?? ""
        forcedSubtitleRule = defaults.object(forKey: "forcedSubtitleRule") as? Bool ?? true
        pauseWhenMinimized = defaults.object(forKey: "pauseWhenMinimized") as? Bool ?? false
        pauseWhenScreenLocks = defaults.object(forKey: "pauseWhenScreenLocks") as? Bool ?? false
        floatOnTop = defaults.bool(forKey: "floatOnTop")
        showStatistics = defaults.bool(forKey: "showStatistics")
        // 0.1.20: the highlights run at the display's full brightness. A choice saved by an earlier version is moved to
        // Maximum once; anything picked in Settings after that is kept.
        if defaults.object(forKey: "interfaceHDR") != nil, !defaults.bool(forKey: "interfaceHDRMaximumAdopted") {
            defaults.set(InterfaceHDRStrength.maximum.rawValue, forKey: "interfaceHDR")
            defaults.set(true, forKey: "interfaceHDRMaximumAdopted")
        }
        interfaceHDR = InterfaceHDRStrength(rawValue: defaults.string(forKey: "interfaceHDR") ?? "") ?? .maximum
    }

    /// A number from the defaults, kept inside `range`. A hand-edited file can hold NaN, infinity, text or a value far out of
    /// range; none of those may reach a slider, a timer or a layout, so anything that is not a finite number becomes the default.
    static func number(_ raw: Any?, default fallback: Double, in range: ClosedRange<Double>) -> Double {
        guard let value = raw as? Double, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    var engineMode: EngineSelector.Mode { didSet { defaults.set(engineMode.rawValue, forKey: "engineMode") } }
    var hardwareDecoding: Bool { didSet { defaults.set(hardwareDecoding, forKey: "hardwareDecoding") } }
    var downmixToStereo: Bool { didSet { defaults.set(downmixToStereo, forKey: "downmixToStereo") } }
    /// Night Mode (compress loud and quiet passages toward each other) and Dialogue Boost (raise the center channel): audio menu
    /// switches, remembered for every video.
    var nightMode: Bool { didSet { defaults.set(nightMode, forKey: "nightMode") } }
    var dialogueBoost: Bool { didSet { defaults.set(dialogueBoost, forKey: "dialogueBoost") } }
    var systemDolbyVision: Bool { didSet { defaults.set(systemDolbyVision, forKey: "systemDolbyVision") } }
    var volume: Double { didSet { defaults.set(volume, forKey: "volume") } }
    var skipInterval: Double { didSet { defaults.set(skipInterval, forKey: "skipInterval") } }
    var controlsHideDelay: Double { didSet { defaults.set(controlsHideDelay, forKey: "controlsHideDelay") } }
    var subtitleScale: Double { didSet { defaults.set(subtitleScale, forKey: "subtitleScale") } }
    var subtitleTextColor: SubtitleStyle.TextColor { didSet { defaults.set(subtitleTextColor.rawValue, forKey: "subtitleTextColor") } }
    var subtitleBackground: SubtitleStyle.Background { didSet { defaults.set(subtitleBackground.rawValue, forKey: "subtitleBackground") } }
    /// Distance of the text from the bottom of the picture, as a share of the picture's height.
    var subtitleBottomMargin: Double { didSet { defaults.set(subtitleBottomMargin, forKey: "subtitleBottomMargin") } }
    /// Closed captions draw the colors, italics and underline the broadcaster asked for (708 pens, 608 mid-row codes) instead of the viewer's text color.
    var captionOwnStyle: Bool { didSet { defaults.set(captionOwnStyle, forKey: "captionOwnStyle") } }
    /// Looking for closed captions in a stream opens a second connection to the stream's address (the first seconds only). Off by default: a stream is
    /// otherwise opened once.
    var captionsInStreams: Bool { didSet { defaults.set(captionsInStreams, forKey: "captionsInStreams") } }
    var subtitleStyle: SubtitleStyle { SubtitleStyle(textColor: subtitleTextColor, background: subtitleBackground, bottomMargin: subtitleBottomMargin, useCaptionStyle: captionOwnStyle) }
    var autoLoadSubtitles: Bool { didSet { defaults.set(autoLoadSubtitles, forKey: "autoLoadSubtitles") } }
    var openMultipleAsPlaylist: Bool { didSet { defaults.set(openMultipleAsPlaylist, forKey: "openMultipleAsPlaylist") } }
    var autoAdvance: Bool { didSet { defaults.set(autoAdvance, forKey: "autoAdvance") } }
    /// Opening one local file queues the files after it in the same folder (Episode 2, 3 …).
    var queueNextEpisodes: Bool { didSet { defaults.set(queueNextEpisodes, forKey: "queueNextEpisodes") } }
    /// The last several-file playlist as plain paths (see PlaylistStore); not observed by views.
    var savedPlaylistData: Data? {
        get { defaults.data(forKey: "savedPlaylist") }
        set {
            if let newValue { defaults.set(newValue, forKey: "savedPlaylist") } else { defaults.removeObject(forKey: "savedPlaylist"); savedPlaylistLongData = nil }
        }
    }
    /// A list of more than 500 entries, compressed (see PlaylistStore).
    var savedPlaylistLongData: Data? {
        get { defaults.data(forKey: "savedPlaylistLong") }
        set { if let newValue { defaults.set(newValue, forKey: "savedPlaylistLong") } else { defaults.removeObject(forKey: "savedPlaylistLong") } }
    }
    /// Both, to be put back as they were.
    var savedPlaylist: (short: Data?, long: Data?) {
        get { (savedPlaylistData, savedPlaylistLongData) }
        set { savedPlaylistData = newValue.short; savedPlaylistLongData = newValue.long }
    }
    var resumePlayback: Bool { didSet { defaults.set(resumePlayback, forKey: "resumePlayback") } }
    /// Opening a whole DVD shows its menu (when it has one) instead of playing the main title.
    var discStartsAtMenu: Bool { didSet { defaults.set(discStartsAtMenu, forKey: "discStartsAtMenu") } }
    /// Chapters named like an intro or recap are skipped when playback reaches them (with a "Watch Intro" pill to go back), and the same for credits.
    var skipIntrosAutomatically: Bool { didSet { defaults.set(skipIntrosAutomatically, forKey: "skipIntrosAutomatically") } }
    var skipCreditsAutomatically: Bool { didSet { defaults.set(skipCreditsAutomatically, forKey: "skipCreditsAutomatically") } }
    /// The welcome screen lists unfinished videos to continue (only while "Resume where playback stopped" is on).
    var showContinueWatching: Bool { didSet { defaults.set(showContinueWatching, forKey: "showContinueWatching") } }
    /// Remember the audio and subtitle picks per video.
    var rememberTracks: Bool { didSet { defaults.set(rememberTracks, forKey: "rememberTracks") } }
    /// Video Adjustments apply to every video that has no picture settings of its own, and a change in the panel becomes the new setting for all.
    var pictureForEveryVideo: Bool { didSet { defaults.set(pictureForEveryVideo, forKey: "pictureForEveryVideo") } }
    /// The sliders and filters (never rotation, flips or crop) used for every video while `pictureForEveryVideo` is on.
    var everyVideoPicture: PictureAdjustments {
        didSet { defaults.set(try? JSONEncoder().encode(everyVideoPicture), forKey: "everyVideoPicture") }
    }
    /// A file with no choices of its own starts with the ones made on the previous episode from the same folder (SeriesMemory.swift).
    var carrySeriesChoices: Bool { didSet { defaults.set(carrySeriesChoices, forKey: "carrySeriesChoices") } }
    /// The playback speed is carried too (off by default: a speed chosen for one scene is not a wish for the next episode).
    var carrySeriesSpeed: Bool { didSet { defaults.set(carrySeriesSpeed, forKey: "carrySeriesSpeed") } }
    /// A translation to a language is repeated on the next episode's equivalent track (off: the original track is chosen and nothing is translated).
    var carrySeriesTranslation: Bool { didSet { defaults.set(carrySeriesTranslation, forKey: "carrySeriesTranslation") } }
    /// Trackpad and wheel gestures over the video (GestureMath.swift). Each has its own switch; the swipe is off until asked for.
    /// Two-finger horizontal scroll seeks, vertical scroll changes the volume, pinch zooms the picture, a two-finger double tap toggles
    /// Fit and Fill, and a three-finger or page swipe moves through the playlist.
    var gestureSeek: Bool { didSet { defaults.set(gestureSeek, forKey: "gestureSeek") } }
    var gestureVolume: Bool { didSet { defaults.set(gestureVolume, forKey: "gestureVolume") } }
    var gesturePinchZoom: Bool { didSet { defaults.set(gesturePinchZoom, forKey: "gesturePinchZoom") } }
    var gestureSmartMagnify: Bool { didSet { defaults.set(gestureSmartMagnify, forKey: "gestureSmartMagnify") } }
    var gestureSwipePlaylist: Bool { didSet { defaults.set(gestureSwipePlaylist, forKey: "gestureSwipePlaylist") } }
    /// Remember the player window's size and position.
    var rememberWindow: Bool { didSet { defaults.set(rememberWindow, forKey: "rememberWindow") } }
    /// Primary language code, "" for System default.
    var preferredAudioLanguage: String { didSet { defaults.set(preferredAudioLanguage, forKey: "preferredAudioLanguage") } }
    /// Primary language code, "" for System default, "off" for no automatic subtitles.
    var preferredSubtitleLanguage: String { didSet { defaults.set(preferredSubtitleLanguage, forKey: "preferredSubtitleLanguage") } }
    /// Show the forced subtitle track automatically when the sound is in the preferred language (ForcedSubtitleRule.swift).
    var forcedSubtitleRule: Bool { didSet { defaults.set(forcedSubtitleRule, forKey: "forcedSubtitleRule") } }
    var pauseWhenMinimized: Bool { didSet { defaults.set(pauseWhenMinimized, forKey: "pauseWhenMinimized") } }
    /// A film pauses when the screen is locked or put to sleep, or another user takes over the Mac.
    var pauseWhenScreenLocks: Bool { didSet { defaults.set(pauseWhenScreenLocks, forKey: "pauseWhenScreenLocks") } }
    var floatOnTop: Bool { didSet { defaults.set(floatOnTop, forKey: "floatOnTop") } }
    /// Statistics overlay (decoder path, hardware use, CPU/GPU) on by default for new windows.
    var showStatistics: Bool { didSet { defaults.set(showStatistics, forKey: "showStatistics") } }
    /// The transcript panel's open state and width, remembered with the window (View ▸ Show Transcript).
    var transcriptShown: Bool {
        get { rememberWindow && (defaults.object(forKey: "transcriptShown") as? Bool ?? false) }
        set { defaults.set(newValue, forKey: "transcriptShown") }
    }
    var transcriptWidth: Double {
        get {
            let value = defaults.object(forKey: "transcriptWidth") as? Double ?? Double(PlaylistPanel.width)
            return min(max(value.isFinite ? value : Double(PlaylistPanel.width), Double(PlayerLayout.panelWidthRange.lowerBound)), Double(PlayerLayout.panelWidthRange.upperBound))
        }
        set { defaults.set(newValue, forKey: "transcriptWidth") }
    }

    /// How far accents in Reel's own interface may rise above SDR white on a display with headroom (see HDRAccent.swift).
    var interfaceHDR: InterfaceHDRStrength {
        didSet {
            defaults.set(interfaceHDR.rawValue, forKey: "interfaceHDR")
            defaults.set(true, forKey: "interfaceHDRMaximumAdopted")
        }
    }

    var engineOptions: EngineOptions { EngineOptions(hardwareDecoding: hardwareDecoding, downmixToStereo: downmixToStereo, systemDolbyVision: systemDolbyVision) }

    // MARK: Resume positions (last 200 files)

    func savedPosition(for url: URL) -> Double? {
        // (Only for lists that show a place. Where a film starts comes from the source once it is prepared, see `readFile`.)
        if let source = SourceItems.provider(for: url) { return source.resumePlace(url) }
        // One entry looked up in place: converting the whole table of 200 positions for each ask made a long playlist's rows slow to draw.
        guard let table = defaults.object(forKey: "positions") as? NSDictionary,
              let seconds = table[NetworkSource.storageKey(url)] as? Double, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// The title (as the URL with its #title fragment) a disc was last played at, so opening the whole disc again resumes there.
    func lastDiscURL(for identity: String) -> URL? {
        guard let text = (defaults.table("discLastTitle") as [String: String])[identity] else { return nil }
        return URL(string: text)
    }

    /// What the disc at `identity` looked like when `setLastDiscURL` was last called (`DiscFingerprint`); nil for a disc noted before this existed.
    func discFingerprint(for identity: String) -> String? { (defaults.table("discFingerprint") as [String: String])[identity] }

    func setDiscFingerprint(_ value: String?, for identity: String) {
        var all = defaults.table("discFingerprint") as [String: String]
        if let value { all[identity] = value } else { all.removeValue(forKey: identity) }
        while all.count > 100, let drop = all.keys.sorted().first { all.removeValue(forKey: drop) }
        defaults.set(all, forKey: "discFingerprint")
    }

    func setLastDiscURL(_ url: URL?, for identity: String) {
        var all = defaults.table("discLastTitle") as [String: String]
        if let url { all[identity] = url.absoluteString } else { all.removeValue(forKey: identity) }
        while all.count > 100, let drop = all.keys.sorted().first { all.removeValue(forKey: drop) }
        defaults.set(all, forKey: "discLastTitle")
    }

    /// Forgets the saved places and track choices of every address of the disc at `root` (its titles and menus, opened as the
    /// disc's folder or as VIDEO_TS or BDMV in it).
    func forgetDiscPlaces(at root: String) {
        func belongs(_ key: String) -> Bool {
            guard let url = URL(string: key), url.isFileURL else { return false }
            let file = url.standardizedFileURL
            return file.path == root || (["video_ts", "bdmv"].contains(file.lastPathComponent.lowercased()) && file.deletingLastPathComponent().path == root)
        }
        for key in positions.keys.filter(belongs) { if let url = URL(string: key) { savePosition(nil, for: url) } }
        let tracks = trackData
        if tracks.keys.contains(where: belongs) { defaults.set(tracks.filter { !belongs($0.key) }, forKey: "trackChoices") }
    }

    /// `duration` (when the caller knows it) is kept beside the position so the welcome screen can say how much is left without opening the file.
    func savePosition(_ seconds: Double?, for url: URL, duration: Double? = nil) {
        guard !url.isSourceItem else { return }   // the source keeps its places; there are no two truths
        let key = NetworkSource.storageKey(url)
        var all = positions
        let had = all[key] != nil
        var lengths = positionDurations
        var order = (defaults.strings("positionsOrder")).filter { all[$0] != nil && $0 != key }
        // Entries saved before the order list existed have no age; they go first (oldest) in key order.
        let unordered = all.keys.filter { !order.contains($0) && $0 != key }.sorted()
        order = unordered + order
        if let seconds, seconds.isFinite, seconds > 5 {
            all[key] = seconds
            order.append(key)
            if let duration, duration.isFinite, duration > 0 { lengths[key] = duration }
        } else {
            all.removeValue(forKey: key)
            lengths.removeValue(forKey: key)
        }
        while all.count > 200, let oldest = order.first {
            order.removeFirst()
            all.removeValue(forKey: oldest)
            lengths.removeValue(forKey: oldest)
        }
        lengths = lengths.filter { all[$0.key] != nil }
        defaults.set(all, forKey: "positions")
        defaults.set(order, forKey: "positionsOrder")
        defaults.set(lengths, forKey: "positionDurations")
        keepFileFacts(for: key)
        if url.isFileURL, had, all[key] == nil { settle(key) }   // (a song has none: 500 of them would push the films out of the list)
    }

    /// Forgets everything kept under the addresses that begin with `prefix` (places, track choices, series): when someone signs out of a source.
    func forgetEntries(prefix: String) {
        guard !prefix.isEmpty else { return }
        for table in ["positions", "positionDurations", "continueWatchingHidden", "trackChoices", "seriesChoices"] {
            guard let all = defaults.dictionary(forKey: table), all.keys.contains(where: { $0.hasPrefix(prefix) }) else { continue }
            defaults.set(all.filter { !$0.key.hasPrefix(prefix) }, forKey: table)
        }
        for list in ["positionsOrder", "trackChoicesOrder", "seriesChoicesOrder", "settledPlaces"] {
            let all = defaults.strings(list)
            guard all.contains(where: { $0.hasPrefix(prefix) }) else { continue }
            defaults.set(all.filter { !$0.hasPrefix(prefix) }, forKey: list)
        }
        ProjectionMemory.forgetEntries(prefix: prefix)
        openedFiles = openedFiles.filter { !$0.key.hasPrefix(prefix) }
        let facts = fileFacts
        if facts.keys.contains(where: { $0.hasPrefix(prefix) }) { setFileFacts(facts.filter { !$0.key.hasPrefix(prefix) }) }
    }

    /// Marked by hand: a place that these files (by path) would take over from another entry goes too, and none comes back when they are opened.
    func dropPlacesTakenOver(by files: [String: FileIdentity]) {
        let places = positions
        let index = FileIdentity.Index(fileFacts.filter { places[$0.key] != nil })
        for (path, file) in files {
            let key = NetworkSource.storageKey(URL(fileURLWithPath: path, isDirectory: false))   // (left open, the drive would be asked, on the main thread)
            guard places[key] == nil, let found = index.match(file, excluding: key) else { continue }
            if found.sameFile, let old = URL(string: found.key) { savePosition(nil, for: old) }
            settle(key)
        }
    }

    // MARK: Which file a saved place belongs to

    /// The files opened since launch, so that what is saved for them later can say which file it was (the drive is not asked again).
    @ObservationIgnored private var openedFiles: [String: FileIdentity] = [:]

    /// Name, size and volume number of the files that have a saved place or track choices, by the same key.
    var fileFacts: [String: FileIdentity] {
        defaults.data(forKey: "fileFacts").flatMap { try? JSONDecoder().decode([String: FileIdentity].self, from: $0) } ?? [:]
    }

    /// The addresses that have had a place of their own (cleared since) or have taken over a copy's: they take no other file's again.
    private var settledPlaces: [String] { defaults.strings("settledPlaces") }

    private func settle(_ key: String) {
        defaults.set(Array((settledPlaces.filter { $0 != key } + [key]).suffix(500)), forKey: "settledPlaces")
    }

    private func setFileFacts(_ facts: [String: FileIdentity]) {
        let places = positions, tracks = trackData
        let kept = facts.filter { places[$0.key] != nil || tracks[$0.key] != nil }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: "fileFacts") }
    }

    private func keepFileFacts(for key: String) {
        var facts = fileFacts
        if let file = openedFiles[key] { facts[key] = file }
        setFileFacts(facts)
    }

    /// Edit Details put a new file in the place of the one at `url`: what is kept for it stays, and says which file it is now.
    func fileWasRewritten(_ file: FileIdentity, at url: URL) {
        let key = NetworkSource.storageKey(url)
        if openedFiles[key] != nil { openedFiles[key] = file }
        var facts = fileFacts
        guard facts[key] != nil else { return }
        facts[key] = file
        setFileFacts(facts)
    }

    /// The file at `url` is being opened. When nothing is kept under this address and exactly one other entry is this file (renamed, moved, copied,
    /// or its drive mounted under another name), its place and track choices are taken over, before they are read. A copy takes them once.
    func noteFile(_ file: FileIdentity, for url: URL) {
        let key = NetworkSource.storageKey(url)
        openedFiles[key] = file
        var places = positions, tracks = trackData, facts = fileFacts
        if places[key] == nil, tracks[key] == nil,
           let found = FileIdentity.Index(facts.filter { places[$0.key] != nil || tracks[$0.key] != nil }).match(file, excluding: key),
           found.sameFile || !settledPlaces.contains(key) {
            let old = found.key
            if !found.sameFile { settle(key) }
            var order = defaults.strings("positionsOrder")
            var lengths = positionDurations, hidden = continueWatchingHidden
            var trackOrder = defaults.strings("trackChoicesOrder")
            if let place = places[old] { Self.insertCapped(key: key, value: place, into: &places, order: &order, cap: 200) }
            if let length = lengths[old] { lengths[key] = length }
            if let at = hidden[old] { hidden[key] = at }
            if let choice = tracks[old] { Self.insertCapped(key: key, value: choice, into: &tracks, order: &trackOrder, cap: Self.entryCap) }
            // The same file under a new name: nothing is at the old address any more. A file that is only alike may be a copy, so the other keeps its own.
            if found.sameFile {
                places[old] = nil; lengths[old] = nil; hidden[old] = nil; tracks[old] = nil; facts[old] = nil
                order.removeAll { $0 == old }; trackOrder.removeAll { $0 == old }
            }
            defaults.set(places, forKey: "positions")
            defaults.set(order, forKey: "positionsOrder")
            defaults.set(lengths.filter { places[$0.key] != nil }, forKey: "positionDurations")
            defaults.set(hidden, forKey: "continueWatchingHidden")
            defaults.set(tracks, forKey: "trackChoices")
            defaults.set(trackOrder, forKey: "trackChoicesOrder")
        }
        facts[key] = file
        setFileFacts(facts)
    }

    /// The length of the video a resume point belongs to (saved with it since 0.1.26; older points get theirs from `noteDuration`).
    func savedDuration(for url: URL) -> Double? {
        guard let seconds = positionDurations[NetworkSource.storageKey(url)], seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// Records the length of a file that has a resume point (found by opening it, for points saved before lengths were kept).
    func noteDuration(_ seconds: Double, for url: URL) {
        let key = NetworkSource.storageKey(url)
        guard seconds.isFinite, seconds > 0, positions[key] != nil else { return }
        var lengths = positionDurations
        lengths[key] = seconds
        defaults.set(lengths, forKey: "positionDurations")
    }

    private var positionDurations: [String: Double] {
        defaults.table("positionDurations")
    }

    /// Every resume point, newest first (the order they were saved in).
    func resumePoints() -> [(url: URL, position: Double)] {
        let all = positions
        let order = defaults.strings("positionsOrder")
        let unordered = all.keys.filter { !order.contains($0) }.sorted()
        return (unordered + order).reversed().compactMap { key in
            guard let seconds = all[key], seconds.isFinite, seconds > 0, let url = URL(string: key) else { return nil }
            return (url, seconds)
        }
    }

    // MARK: Continue Watching: cards the viewer removed (the resume point itself stays)

    /// Hides the card for `url` until its resume point moves (watching more brings it back).
    func dismissFromContinueWatching(_ url: URL) {
        guard let position = savedPosition(for: url) else { return }
        var hidden = continueWatchingHidden
        hidden[NetworkSource.storageKey(url)] = position
        while hidden.count > 200, let key = hidden.keys.sorted().first { hidden.removeValue(forKey: key) }
        defaults.set(hidden, forKey: "continueWatchingHidden")
    }

    func isHiddenFromContinueWatching(_ url: URL, position: Double) -> Bool {
        guard let at = continueWatchingHidden[NetworkSource.storageKey(url)] else { return false }
        return abs(at - position) < 1
    }

    private var continueWatchingHidden: [String: Double] {
        defaults.table("continueWatchingHidden")
    }

    private var positions: [String: Double] {
        defaults.table("positions")
    }

    // MARK: Track choices (last 200 files)

    static let entryCap = 200

    func rememberedTracks(for url: URL) -> RememberedTracks? {
        guard let data = trackData[NetworkSource.storageKey(url)] else { return nil }
        return try? JSONDecoder().decode(RememberedTracks.self, from: data)
    }

    /// The bookmarks of every video (kept in these defaults, so tests and debug runs keep them in memory).
    var bookmarkStore: BookmarkStore { BookmarkStore(defaults: defaults) }

    func updateRememberedTracks(for url: URL, _ change: (inout RememberedTracks) -> Void) {
        var entry = rememberedTracks(for: url) ?? RememberedTracks()
        change(&entry)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        var all = trackData
        var order = defaults.strings("trackChoicesOrder")
        Self.insertCapped(key: NetworkSource.storageKey(url), value: data, into: &all, order: &order, cap: Self.entryCap)
        defaults.set(all, forKey: "trackChoices")
        defaults.set(order, forKey: "trackChoicesOrder")
        keepFileFacts(for: NetworkSource.storageKey(url))
    }

    /// Adds or refreshes `key` as the newest entry and drops the oldest ones beyond `cap`.
    static func insertCapped<V>(key: String, value: V, into all: inout [String: V], order: inout [String], cap: Int) {
        order = order.filter { all[$0] != nil && $0 != key }
        let unordered = all.keys.filter { !order.contains($0) && $0 != key }.sorted()
        order = unordered + order
        all[key] = value
        order.append(key)
        while all.count > cap, let oldest = order.first {
            order.removeFirst()
            all.removeValue(forKey: oldest)
        }
    }

    /// Removes the remembered Video menu settings (adjustments, rotation, flips, crop, deinterlacing) from every video, and the "every video" sliders.
    /// Returns how many videos had some.
    @discardableResult
    func forgetAllVideoLooks() -> Int {
        var all = trackData
        var cleared = 0
        for (key, data) in all {
            guard var entry = try? JSONDecoder().decode(RememberedTracks.self, from: data), entry.video != nil else { continue }
            entry.video = nil
            entry.setReset("video", false)
            if let encoded = try? JSONEncoder().encode(entry) { all[key] = encoded; cleared += 1 }
        }
        defaults.set(all, forKey: "trackChoices")
        everyVideoPicture = PictureAdjustments()
        pictureForEveryVideo = false
        return cleared
    }

    private var trackData: [String: Data] {
        defaults.table("trackChoices")
    }

    // MARK: Series memory (last 200 folders, keyed by a hash of the folder path)

    /// The clock the series memory ages its entries by (tests set their own).
    @ObservationIgnored var seriesClock: () -> Date = { Date() }

    /// The folder's choices, unless they are older than 30 days or carry no date (SeriesChoices.isFresh).
    func seriesChoices(for url: URL) -> SeriesChoices? {
        guard let key = SeriesFolderKey.key(for: url), let data = seriesData[key],
              let entry = try? JSONDecoder().decode(SeriesChoices.self, from: data), entry.isFresh(at: seriesClock()) else { return nil }
        return entry
    }

    func updateSeriesChoices(for url: URL, _ change: (inout SeriesChoices) -> Void) {
        guard let key = SeriesFolderKey.key(for: url) else { return }
        var entry = seriesChoices(for: url) ?? SeriesChoices()
        let series = SeriesFolderKey.seriesCode(for: url)
        // A folder can hold several series: what was set on one is not stamped with another's name (the languages stay).
        if entry.series != series { entry = entry.languageLevelOnly }
        change(&entry)
        entry.updated = seriesClock().timeIntervalSince1970
        entry.series = series
        guard let data = try? JSONEncoder().encode(entry) else { return }
        var all = seriesData
        var order = defaults.strings("seriesChoicesOrder")
        Self.insertCapped(key: key, value: data, into: &all, order: &order, cap: Self.entryCap)
        defaults.set(all, forKey: "seriesChoices")
        defaults.set(order, forKey: "seriesChoicesOrder")
    }

    /// Number of folders held (tests).
    var seriesFolderCount: Int { seriesData.count }

    private var seriesData: [String: Data] {
        defaults.table("seriesChoices")
    }

    // MARK: Window frame

    var savedWindowFrame: CGRect? {
        get {
            guard let text = defaults.string(forKey: "windowFrame") else { return nil }
            let rect = NSRectFromString(text)
            return rect.width >= 100 && rect.height >= 100 ? rect : nil
        }
        set {
            if let newValue { defaults.set(NSStringFromRect(newValue), forKey: "windowFrame") } else { defaults.removeObject(forKey: "windowFrame") }
        }
    }
}

/// The tables and lists of the settings. An entry of another kind (set by hand or by another program) is left out, not all the others with it.
extension UserDefaults {
    func table<Value>(_ key: String) -> [String: Value] {
        guard let all = dictionary(forKey: key) else { return [:] }
        return all as? [String: Value] ?? all.compactMapValues { $0 as? Value }
    }

    func strings(_ key: String) -> [String] { array(forKey: key)?.compactMap { $0 as? String } ?? [] }
}
