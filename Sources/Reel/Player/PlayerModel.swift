import AppKit
import Foundation
import Observation

/// One window's playback state: which file, which engine, where we are, what
/// the controls show. Owns the engine and relays its callbacks to the views.
@MainActor
@Observable
final class PlayerModel: PlaybackEngineDelegate {
    enum Status: Equatable {
        case empty, loading, ready
        case failed(String)
    }

    struct HUDMessage: Equatable {
        var symbol: String
        var text: String?
    }

    struct ExternalSubtitle: Identifiable, Equatable {
        let id: String
        let url: URL
        let track: SubtitleTrack
        /// What the menu shows instead of the file name (generated subtitles have no file beside the video).
        var title: String? = nil
        /// How the file's text was decoded (PlayerModel+SubtitleEncoding.swift); nil for tracks made on this Mac and picture formats.
        var decoded: DecodedText? = nil
        /// A track of a picture format found beside the video that has not been read yet: which track of the file it is.
        var pendingStream: Int? = nil
        /// The file as it was when its lines were read.
        var stamp: SubtitleFileStamp? = nil
        var name: String { title ?? url.lastPathComponent }
        static func == (a: ExternalSubtitle, b: ExternalSubtitle) -> Bool { a.id == b.id }
    }

    let id = UUID()
    private(set) var url: URL?
    private(set) var info: MediaInfo?
    private(set) var engine: (any PlaybackEngine)? {
        didSet {
            // The numbers belong to the engine that made them: another file's panel never shows the last file's, not even until the next refresh.
            if oldValue !== engine, statistics != nil { statistics = nil }
        }
    }
    private(set) var engineKind: EngineKind?
    private(set) var status: Status = .empty
    private(set) var isPlaying = false
    /// The viewer (or the sleep timer) paused: Play/Pause shows Play, and a retry or a login opens the stream paused. Observed on
    /// purpose: the other things `playIsWanted` reads (the engine's queues, the retry) cannot redraw a button.
    var pausedByViewer = false
    private(set) var currentTime: Double = 0 { didSet { refreshPlayheadMarks() } }
    var duration: Double = 0
    /// A live stream with a rewind buffer, or a file still being written (Shift/ and Growth/): what part of the timeline exists right now.
    var liveTimeline: LiveTimeline?
    @ObservationIgnored var lastTimelineRefresh = -Double.infinity
    var naturalSize: CGSize = .zero
    private(set) var audioTracks: [TrackOption] = []
    private(set) var embeddedSubtitleTracks: [TrackOption] = []
    private(set) var selectedAudioTrackID: String?
    private(set) var selectedEmbeddedSubtitleID: String?
    var chapters: [ChapterInfo] = [] { didSet { refreshPlayheadMarks() } }
    var externalSubtitles: [ExternalSubtitle] = []
    private(set) var activeExternalSubtitleID: String?
    private(set) var activeCues: [SubtitleCue] = []
    /// The second subtitle track, drawn at the same time (PlayerModel+SecondSubtitle.swift), and what is on screen of it now.
    var second = SecondSubtitleState()
    var secondCues: [SubtitleCue] = []
    /// Subtitles made on this Mac from the sound (PlayerModel+GeneratedSubtitles.swift).
    var generated = GeneratedSubtitlesState()
    /// Subtitles ▸ Export Captions… (PlayerModel+CaptionExport.swift).
    var captionExportState = CaptionExportState()
    var captionExportCancel: CaptionExportCancel?
    @ObservationIgnored var generationTask: Task<Void, Never>?
    @ObservationIgnored var generationToken = 0
    /// The complete list that was in the window when a new run started, and how many subtitle picks the viewer had made by then.
    @ObservationIgnored var generationPrevious: (cues: [GeneratedCue], language: String?)?
    @ObservationIgnored var generationPicksAtStart = 0
    @ObservationIgnored var subtitlePickCount = 0
    @ObservationIgnored var speechTranscriber: any SpeechTranscribing = GuardedSpeechTranscriber(SystemSpeechTranscriber())
    @ObservationIgnored var generatedStore: GeneratedSubtitleStore = .shared
    /// The language sheet of Subtitles ▸ Generate Subtitles….
    var showsGenerateSheet = false
    /// Subtitles ▸ Find Subtitles Online… (PlayerModel+OnlineSubtitles.swift).
    var showsOnlineSearch = false
    var online = OnlineSubtitleState()
    @ObservationIgnored var onlineEnv = OnlineSubtitleEnvironment()
    /// Subtitles translated on this Mac (PlayerModel+TranslatedSubtitles.swift).
    var translated = TranslatedSubtitlesState()
    @ObservationIgnored var translationTask: Task<Void, Never>?
    @ObservationIgnored var translationToken = 0
    @ObservationIgnored var translationInterrupt: IOInterruptToken?
    @ObservationIgnored var translationPrevious: TranslatedSubtitlesState.Track?
    @ObservationIgnored var translationPicksAtStart = 0
    /// The pick count when a chained translation (generate first, then translate) was asked for; the owner's picks in between stay.
    @ObservationIgnored var translationChainPicks: Int?
    @ObservationIgnored var subtitleTranslator: any SubtitleTranslating = GuardedSubtitleTranslator(SystemSubtitleTranslator())
    /// The sheet of Subtitles ▸ Translate Subtitles….
    var showsTranslateSheet = false
    /// Subtitles lined up with the sound (PlayerModel+SubtitleSync.swift).
    var subtitleSync = SubtitleSyncState()
    /// The correction of the selected subtitle's cue times, found by Sync Subtitles to Sound: a cue stated at c shows at
    /// rate * c + shift + delay on the video's clock, where `delay` is the viewer's own (Subtitles menu, within a minute either way) and the shift
    /// is part of the correction (up to ten minutes). Both are 1 and 0 when nothing is synced.
    var subtitleRate = 1.0
    var subtitleShift = 0.0
    /// This video's bookmarks, in time order (PlayerModel+Bookmarks.swift), the code they are stored under, and whether that code has been worked out.
    var bookmarks: [Bookmark] = [] { didSet { refreshPlayheadMarks() } }
    /// What the clock is at, as the menus show it: stored, and written only when it changes, so the menu bar and the lyrics are not
    /// built again 30 times a second (see `refreshPlayheadMarks`).
    private(set) var currentChapterIndex: Int?
    /// The bookmark Remove Bookmark would take away.
    private(set) var bookmarkAtPlayhead: Bookmark?
    /// The synced lyrics line at the playhead.
    private(set) var lyricLine: Int?
    @ObservationIgnored var bookmarkKey: String?
    var bookmarksReady = false
    /// The small sheets of Playback ▸ Go to Time… and Add Bookmark with Name….
    var showsGoToTime = false
    var showsBookmarkName = false
    /// A translation carried over from the last episode that found a sync running: it starts when the sync's turn ends.
    @ObservationIgnored var carriedTranslationAfterSync: (source: String, target: String, generation: Int)?
    /// Whether the language spoken in this video has a speech model on this Mac (checked when a file opens).
    var syncLanguage = SyncLanguageState.unknown
    /// Seconds between asks while the speech service does not answer (tests shorten it).
    var syncLanguageRetryDelay = 15.0
    /// The ids of the subtitle files found beside this video, in name order, and the one the last episode's choice names (PlayerModel+Sidecars.swift).
    @ObservationIgnored var sidecarOrder: [String] = []
    /// The same files, the one to show first ahead (the preferred language, the last episode's).
    @ObservationIgnored var sidecarsByPreference: [SubtitleSidecars.File] = []
    @ObservationIgnored var carriedSidecarID: String?
    @ObservationIgnored var sidecarLanguages: [String: String] = [:]
    /// The sheet of Subtitles ▸ Sync Subtitles to Sound….
    var showsSyncSheet = false
    @ObservationIgnored var syncTask: Task<Void, Never>?
    @ObservationIgnored var syncToken = 0
    /// Counts model checks; only the newest one may set `syncLanguage` (an older answer about another sound track must not replace it).
    @ObservationIgnored var syncLanguageCheck = 0
    @ObservationIgnored var syncRunningKey: String?
    @ObservationIgnored var syncInterrupt: IOInterruptToken?
    private(set) var hud: HUDMessage?
    /// Retries, stall watcher and title observer of a network source (PlayerModel+Network.swift).
    @ObservationIgnored var networkPlayback = NetworkPlayback()
    /// The sleep timer's fade: the share of the viewer's volume that is audible (1 = all of it). The volume setting itself is never touched.
    var sleepFade = 1.0 { didSet { if sleepFade != oldValue { engine?.volume = handOverVolume; passOnToPreparedSong() } } }
    /// The last minute of a sleep timer, after a key or click: "Keep Watching" is on offer.
    var sleepOfferVisible = false
    /// Skip Intro / Recap / Credits (see PlayerModel+SkipMarkers.swift): what the pill shows now, and the skip the Playback menu can do.
    var skipPill: SkipPillContent?
    var skipOffer: SkipOffer?
    @ObservationIgnored var skipTracker = SkipMarkerTracker()
    @ObservationIgnored var skipMarkerCache: (chapters: [ChapterInfo], duration: Double, markers: [Int: SkipMarker])?
    @ObservationIgnored var skipRefreshTimer: Timer?
    /// The clock the pill's timing reads (tests move it).
    @ObservationIgnored var skipClock: () -> Date = Date.init
    /// The engine's reason Night Mode / Dialogue Boost cannot change this video's sound (nil when they can).
    private(set) var enhancementEngineNote: String?
    /// Counts the films. An open that goes on with the same one (a reconnect) keeps the number, and with it what belongs to the film.
    private(set) var loadGeneration = 0 { didSet { stopSubtitleReads() } }
    /// The reads of a whole subtitle track that are under way, one per use, so that each can be stopped.
    @ObservationIgnored var subtitleReads: [String: IOInterruptToken] = [:]
    var playlist = Playlist() { didSet { playlistDidChange() } }
    /// The rows of the playlist search, kept between the panel's several asks in one drawing.
    @ObservationIgnored let visibleRows = VisiblePlaylistRows()
    /// What the playlist panel lists (all rows, or the search's rows worked out in the background); see PlaylistRows.swift.
    @ObservationIgnored let panelRows = PlaylistPanelRows()
    /// The media files next to the opened one, in Finder order, kept out of the playlist (the setting "queue the following
    /// files" is off) so Previous and Next can still step through the folder. See PlayerModel+FolderWalk.swift.
    var folderWalk: [URL] = [] { didSet { folderWalkPlace = nil } }
    /// Where the opened file stands in `folderWalk`.
    var folderWalkPlace: (url: URL, at: Int?)?
    /// The playlist panel: shown or not, selected rows, keyboard focus (see PlayerModel+Playlist.swift).
    var listPanel = PlaylistPanelState() { didSet { panelRows.update(items: playlist.items, filter: listPanel.filter) } }
    /// The transcript panel (PlayerModel+Transcript.swift); it and the playlist share the trailing slot.
    let transcript = TranscriptPanel()
    /// 360 / 3D: what the file says, what the viewer chose, where they look (Engine/Projection).
    let projection = ProjectionController()
    /// Tags, picture, lyrics and CUE sheet of the music file that is playing (Music/PlayerModel+Music.swift).
    var music = MusicState() { didSet { refreshPlayheadMarks() } }
    var loopEnabled = false
    /// Command-line options this window was opened with (CommandLine/LaunchSession.swift); nil for an ordinary window.
    var launchSession: LaunchSession?
    /// A–B loop markers (see PlayerModel+Loop.swift).
    var abLoop = ABLoop()
    /// Timeline hover preview and its generator (see PlayerModel+Loop.swift).
    var hoverThumbnail: CGImage?
    var thumbnailProvider: ThumbnailProvider?
    /// Snapshot gate only: shows the hover preview at this timeline fraction without a pointer.
    var pinnedHoverFraction: Double?
    var controlsVisible = true { didSet { if controlsVisible != oldValue { refreshSkipMarkers() } } }
    var isHoveringControls = false
    /// The pointer is over the open side panel (set with `panelHoverChanged`).
    @ObservationIgnored var sidePanelHovered = false
    var isScrubbing = false { didSet { refreshPlayheadMarks() } }
    var scrubTime: Double = 0 { didSet { refreshPlayheadMarks() } }
    var isFullScreen = false
    /// The window is the mini player (View ▸ Mini Video Player). Set by PlayerWindowController.
    var isMiniPlayer = false
    /// One of the player window's own sheets is up or coming up.
    var anySheetShown: Bool {
        showsMediaInfo || showsGenerateSheet || showsTranslateSheet || showsSyncSheet || showsOnlineSearch || showsGoToTime || showsCaptureSheet || showsStreamSheet || showsBookmarkName
    }
    /// A sheet that was closed with the keyboard leaves no mouse movement behind: the countdown to hide the controls starts again here.
    var isPresentingSheet = false { didSet { if oldValue, !isPresentingSheet { scheduleHide() } } }
    /// The DVD menu on screen (buttons, selection); empty for everything else. See PlayerModel+DiscMenu.swift.
    var discMenu = DVDMenuState()
    /// The disc stream of the demuxer that plays (not a preview's or a conversion's). See PlayerModel+Disc.swift.
    @ObservationIgnored weak var playingDiscStream: DiscStream?
    /// Whether the open address is a disc, looked up once per open: the Disc menu asks many times each time it is built.
    @ObservationIgnored var discLookup: (url: URL, source: DiscSource?)?
    /// The open under way whose drive has not answered yet. See PlayerModel+DriveWait.swift.
    @ObservationIgnored var driveWait: DriveWait?
    /// See PlayerModel+DriveWait.swift.
    private(set) var failedRequest: FailedRequest?
    /// A live source in this window (camera, capture card, microphone, screen); nil for a file. See PlayerModel+Live.swift.
    var live: LiveSession?
    /// File ▸ Open Other ▸ Capture Device… and Playback ▸ Stream to Network… (the sheets, and the stream this window sends).
    var showsCaptureSheet = false
    var showsStreamSheet = false
    @ObservationIgnored let streamState = StreamWindowState()
    /// Controls in the player window that have keyboard focus right now (see AccessibilitySupport.swift).
    private(set) var focusedControls: [String: ControlFocusKind] = [:]
    var showsMediaInfo = false
    /// File ▸ Edit Details… opens Media Info with the editor already showing (Metadata/MediaInfoExtras.swift).
    var editsDetailsOnOpen = false
    /// The file Edit Details has open for editing right now. While it is set, no hand-over to a next track is prepared, so the track under edit
    /// can neither end into one nor be left behind it.
    var detailsEditingURL: URL?
    /// What the last look at the open file said about editing it, and the look under way (Metadata/DetailsEditRefusals.swift).
    var editFileCheck: EditFileCheck?
    @ObservationIgnored var editFileCheckPending: EditFileCheck.Key?
    var showsStatistics = false { didSet { updateStatisticsTimer() } }
    /// Set by the window that shows this model (tests replace it).
    @ObservationIgnored var windowCanBeSeen: () -> Bool = { true }
    private(set) var statistics: PlaybackStatistics?
    private(set) var system: SystemMonitor.Sample?
    private let monitor = SystemMonitor()
    private var statisticsTimer: Timer?
    /// How many readouts have been taken (tests).
    @ObservationIgnored private(set) var statisticsSampleCount = 0

    /// A seam for `--hdr-ui-report` and the tests: puts readouts and times on screen without an engine.
    func showSampleReadouts(statistics: PlaybackStatistics?, system: SystemMonitor.Sample?, time: Double, duration: Double) {
        self.statistics = statistics
        self.system = system
        currentTime = time
        self.duration = duration
    }
    weak var windowController: PlayerWindowController?
    /// The Edit Details sheet open over this window, so that closing the window ends its work.
    @ObservationIgnored weak var detailsEditor: EditDetailsModel?

    let preferences: Preferences
    var pendingPlay = false
    /// The engine reported the end of the file; Play must start over even if the clock stopped short of `duration`.
    var reachedEnd = false
    /// The file ended while the timeline was being dragged.
    @ObservationIgnored private var endedWhileScrubbing = false
    @ObservationIgnored private var lastPlaceSave = -Double.infinity
    /// The open file was marked in the Library: where it stood then (see `saveResumePoint`).
    @ObservationIgnored private var handMark: (url: URL, at: Double, watched: Bool)?
    /// How often a playing file's place is written. Tests shorten it.
    nonisolated(unsafe) static var placeSaveInterval: TimeInterval = 30
    /// Who answers for a title of a source (`reelplex://`), looked up once at the open; nil for every file and web address.
    @ObservationIgnored private(set) var sourceProvider: (any SourceItemProvider)?
    /// The server of the title that is being opened has answered (the words under the spinner).
    private(set) var sourceAnswered = false
    var pendingSeek: Double?
    /// The list restored at launch and what was saved, which may hold more: entries on a drive that is away (PlayerModel+Playlist.swift).
    @ObservationIgnored var savedBeyondShown: RestoredList?
    /// The long form of the saved list as this window last wrote it: of which entries, which part of them.
    @ObservationIgnored var longListWritten: (items: [URL], range: Range<Int>, data: Data)?
    /// A saved place behind the length a recording gives for itself. It is kept until the recording has been read through and its true length is known
    /// (TimelineMap.swift): then playback goes there, unless the viewer has gone somewhere else meanwhile.
    @ObservationIgnored private var awaitedPlace: Double?
    /// Where the native engine stopped when the extended one takes over. Unlike a resume point it applies at any position:
    /// the 5 s floor and the last-10-seconds rule of resuming are about old sessions, not a file playing right now.
    var fallbackSeek: Double?
    /// The window is gone (nothing may be opened in this player any more).
    @ObservationIgnored private(set) var hasShutDown = false
    private var triedExtendedFallback = false
    private var hideTimer: Timer?
    private var hudTimer: Timer?
    private var lastScrubSeek = -Double.infinity
    // Remembered track choices (see TrackMemory.swift).
    var rememberedForFile: RememberedTracks?
    /// Equalizer, stereo mode, Normalize Volume, output device and pass-through for this window (PlayerModel+AudioStage.swift).
    @ObservationIgnored lazy var audioStage = AudioStageCoordinator(model: self)
    /// Subtitle and audio timing offsets in seconds, positive = later (see PlayerModel+Timing.swift).
    var subtitleDelay = 0.0
    var audioDelay = 0.0
    /// How surround sound is folded for this video, and the extra audio delay of the output device it plays on (PlayerModel+AudioChoices.swift).
    var downmixMode = DownmixMode.automatic
    var deviceAudioDelay = 0.0
    /// The picture variant chosen from an HLS master playlist (a stream index); nil is Automatic, the best one offered.
    var videoVariantChoice: Int?
    @ObservationIgnored var audioDelayTask: Task<Void, Never>?
    /// How the picture sits in the window (see PlayerModel+Framing.swift); Fit for every new video.
    var framing = Framing()
    /// The Video menu: picture adjustments, rotation, flips, crop, deinterlacing (see PlayerModel+Video.swift); neutral for every new video.
    var look = VideoLook()
    /// What Crop ▸ Remove Black Bars is doing or last said.
    var barDetection = BarDetectionState.idle
    @ObservationIgnored var barDetectionTask: Task<Void, Never>?
    /// The film before this one was on a TV over AirPlay, where only the system's player can send the next one.
    @ObservationIgnored var opensOnAirPlay = false
    /// Tests: stands in for the TV (no test has one).
    @ObservationIgnored var externalPlaybackForTests: Bool?
    @ObservationIgnored var pausedRefreshTask: Task<Void, Never>?
    /// When an adjustment last changed while the film played: pictures already on their way to the screen do not have it yet.
    @ObservationIgnored var pictureChangedWhilePlaying: Double?
    @ObservationIgnored var rememberVideoTask: Task<Void, Never>?
    var userPickedAudio = false
    var userPickedSubtitle = false
    private var audioChoicesApplied = false
    private var subtitleChoicesApplied = false
    /// The language preference picked an embedded subtitle; sidecar files must not take over afterwards.
    var subtitleChosenByPreference = false
    /// Why the subtitle track that is showing was chosen without the viewer's pick (the Subtitles menu says it); nil after any pick of their own.
    var subtitleWhy: SubtitleWhy?
    /// The viewer's own audio and subtitle picks, carried to the extended engine when the native one gives up mid-play
    /// (track ids differ between the engines, so they are matched by language and title like a remembered pick).
    private(set) var carriedAudioChoice: TrackChoice?
    private(set) var carriedSubtitleChoice: TrackChoice?
    /// What the previous episode from this folder left behind (SeriesMemory.swift), what of it this file took, and whether that was said.
    var seriesCarry: SeriesChoices?
    var seriesCarried = SeriesMatching.Carried()
    /// Set by Next and Previous (and the automatic move to the next file) for the one open that follows: the file belongs to the same run as the last.
    var openedAsNext = false
    /// +1 / -1 while the open that is under way was reached by Next / Previous (or the automatic move to the next file), 0 when the viewer chose the file.
    /// A file reached that way which cannot be opened is skipped (`failedToOpen`).
    private(set) var openStep = 0
    var pendingStep = 0
    private(set) var skipsInARow = 0
    /// The engine that is fading out under a crossfade: the window's next shutdown leaves it playing (Music/PlayerModel+MusicQueue.swift).
    @ObservationIgnored var crossfadeOut: (any PlaybackEngine)?
    /// Tests: holds an open back before it takes effect (a slow share), and looks at an engine the moment a hand-over adopts it.
    @ObservationIgnored var openHoldForTests: (@Sendable () async -> Void)?
    @ObservationIgnored var adoptionProbeForTests: ((any PlaybackEngine) -> Void)?
    var seriesAnnounced = false
    var applyingSeriesRate = false
    /// Gestures (PlayerModel+Gestures.swift): what a scroll, pinch or swipe in progress started from, and the parts of the window that own their own scrolling.
    var gestureRuntime = GestureRuntime()
    /// Counts opens, so a gesture that began on the previous file can tell.
    var gestureEpoch = 0
    var gestureBlockers = Set<String>()
    /// Seeks sent to the engine while a drag or a gesture scrubs (tests count them; at most one per throttle interval).
    private(set) var liveSeekCount = 0
    private var lastNowPlayingUpdate = -Double.infinity
    /// Aborts a connect or probe still in flight when the user moves on.
    var pendingInterrupt: IOInterruptToken?

    init(preferences: Preferences? = nil) {
        let prefs = preferences ?? Preferences.shared
        self.preferences = prefs
        volume = prefs.volume
        showsStatistics = prefs.showStatistics
        transcript.width = CGFloat(prefs.transcriptWidth)
        transcript.isShown = prefs.transcriptShown
        projection.rememberChoices = { prefs.rememberTracks }
        titlesObserver = NotificationCenter.default.addObserver(forName: PlaylistMetadata.titlesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.panelRows.titlesChanged(items: self.playlist.items, filter: self.listPanel.filter) }
        }
        awayListener = WorkspaceEventHub.shared.addWindow(willSleep: { [weak self] in self?.systemWillSleep() }, didWake: { [weak self] in self?.systemDidWake() }, away: { [weak self] in self?.screenWentAway() })
    }

    @ObservationIgnored private var titlesObserver: NSObjectProtocol?
    @ObservationIgnored private var awayListener: UUID?
    /// When the Mac went to sleep with a film from a server in this window.
    @ObservationIgnored var fellAsleepAt: Date?
    /// The folder of an opened film that may not be listed (PlayerModel+Sidecars.swift).
    var closedFolder: (url: URL, why: SubtitleSidecars.FolderRefusal)?
    /// What the drive said the open file is (FileIdentity).
    @ObservationIgnored var openedFile: FileIdentity?
    /// While the card of a film stands whose drive went away: what brings it back (`PlayerModel+LostDrive.swift`), and when that last happened.
    @ObservationIgnored var lostDrive: LostDrive?
    @ObservationIgnored var returnedAt = Date.distantPast
    /// When playback last stopped without the viewer asking for it.
    @ObservationIgnored var stoppedByItselfAt = Date.distantPast
    isolated deinit {
        if let titlesObserver { NotificationCenter.default.removeObserver(titlesObserver) }
        if let awayListener { WorkspaceEventHub.shared.remove(awayListener) }
    }

    // MARK: - Statistics overlay

    func toggleStatistics() { showsStatistics.toggle() }

    private func updateStatisticsTimer() {
        statisticsTimer?.invalidate()
        statisticsTimer = nil
        guard showsStatistics else { statistics = nil; system = nil; engine?.releaseStatistics(); return }
        _ = monitor.sample()   // primes the delta counters
        sampleStatistics()
        statisticsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Nothing to show in an empty window. A window nobody can see is handled in sampleStatistics, which also lets the counter go.
                guard let self, self.engine != nil else { return }
                self.sampleStatistics()
            }
        }
    }

    private func sampleStatistics() {
        // A minimized or hidden window shows nobody anything: nothing is read, so nothing is counted for it.
        guard windowCanBeSeen() else { engine?.releaseStatistics(); return }
        statisticsSampleCount += 1
        system = monitor.sample()
        statistics = engine?.statistics()
        if let engine, statistics != nil { statistics?.sourceRows = engine.sourceStatisticsRows + opticalStatisticsRows }
        statistics?.audioStageRows = audioStage.statisticsRows() + streamChoiceStatisticsRows
        statistics?.audioDelayLine = audioDelayStatistics
        statistics?.videoVariant = variantStatistics
    }

    // MARK: - Derived state

    var hasMedia: Bool { engine != nil }
    /// The card of a file that could not be opened (or stopped playing for good): the engine may still be there, and nothing on it can be moved or changed.
    var isFailed: Bool { if case .failed = status { true } else { false } }
    /// Play and Pause also work while a file or address is still being opened (the menu, the media keys, scripts).
    var canPlayPause: Bool { hasMedia || status == .loading }
    /// View ▸ Actual Size, Half Size, Double Size and Fit to Screen: they resize the window around the picture.
    var canResizeWindow: Bool { hasMedia && !isFailed && !isAudioOnly && naturalSize.width > 0 && !isFullScreen }
    /// Playback ▸ Previous Frame / Next Frame.
    var canStepFrames: Bool { hasMedia && !isFailed && !isAudioOnly && live == nil }
    /// View ▸ Picture in Picture.
    var canPictureInPicture: Bool { hasMedia && !isFailed && !isAudioOnly && live == nil }
    /// Counts the titles a station has sent: the title is read from the connection, which no view can watch.
    var stationTitles = 0
    var title: String { _ = stationTitles; return live?.title ?? Self.streamTitle(for: url) ?? sourceTitle ?? url.flatMap { OpticalTitles.shared.title(for: $0) } ?? info?.displayTitle ?? url?.shownStem ?? "Reel" }
    var displayTime: Double { isScrubbing ? scrubTime : currentTime }
    var remainingTime: Double { max(0, duration - displayTime) }
    var progress: Double { duration > 0 ? min(1, max(0, displayTime / duration)) : 0 }
    var isAudioOnly: Bool { live?.isAudioOnly ?? info?.isAudioOnly ?? false }
    var usesHardwareDecoding: Bool? { engine?.usesHardwareDecoding }
    var decoderDescription: String { engine?.decoderDescription ?? "" }

    var subtitleTracks: [TrackOption] {
        embeddedSubtitleTracks + externalSubtitles.map { TrackOption(id: "ext:\($0.id)", title: $0.name) }
    }

    var selectedSubtitleTrackID: String? {
        if let activeExternalSubtitleID { return "ext:\(activeExternalSubtitleID)" }
        return selectedEmbeddedSubtitleID
    }

    private func refreshPlayheadMarks() {
        let chapter = ChapterList.index(at: displayTime, in: chapters)
        if chapter != currentChapterIndex { currentChapterIndex = chapter }
        let bookmark = BookmarkList.atOrBefore(displayTime, in: bookmarks)
        if bookmark != bookmarkAtPlayhead { bookmarkAtPlayhead = bookmark }
        let line = music.lyrics?.currentLine(at: displayTime)
        if line != lyricLine { lyricLine = line }
    }

    var rate: Float = 1 {
        didSet {
            engine?.rate = rate
            if rate != oldValue { passOnToPreparedSong() }
            if rate != oldValue { NowPlayingController.shared.update(for: self) }
            if rate != oldValue { flash(symbol: rate > 1 ? "forward" : (rate < 1 ? "backward" : "speedometer"), text: Self.rateLabel(rate)) }
            if rate != oldValue, !applyingSeriesRate { recordSeriesSpeed() }
            if rate != oldValue { rememberBookSpeed() }
        }
    }

    /// The volume goes from 0 to 200 %: up to 100 % it is the system's own volume for the player, above it the boost (see AudioDynamics).
    nonisolated static let maxVolume = AudioDynamicsDefaults.maxVolumeBoost
    /// Within one percent of 100 % counts as 100 %: a mouse cannot drop the slider on the mark, and a hair above it would install the boost
    /// (and restart the sound) while the slider still read "100 percent".
    nonisolated static func clampedVolume(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        let clamped = min(maxVolume, max(0, value))
        return abs(clamped - 1) < 0.01 ? 1 : clamped
    }
    /// The loudest level this window can reach: 100 % where the engine found it cannot add gain (streams the system's player gives no
    /// audio track of); the remembered level above that is kept for the next video.
    var volumeCeiling: Double { enhancementEngineNote == nil ? Self.maxVolume : 1 }
    /// The level the viewer hears and sees: the setting, held to what this window can do.
    var effectiveVolume: Double { min(volume, volumeCeiling) }

    var volume: Double {
        didSet {
            let clamped = Self.clampedVolume(volume)
            if clamped != volume { volume = clamped; return }
            engine?.volume = handOverVolume
            passOnToPreparedSong()
            preferences.volume = volume
            if volume > 0, isMuted { isMuted = false }
        }
    }

    /// The file being opened is only in the cloud; shown under the spinner while it loads.
    private(set) var isDownloadingFromCloud = false

    var isMuted = false {
        didSet {
            engine?.isMuted = isMuted
            handOverEngines.forEach { $0.isMuted = isMuted }
        }
    }

    nonisolated static func rateLabel(_ rate: Float) -> String {
        let text = rate == rate.rounded() ? String(format: "%.0f", rate) : String(format: "%.2f", rate).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return "\(text)×"
    }

    // MARK: - Opening

    /// `word`: what the drive has said about the file already. Without it the drive is asked, in the background: one that is awake answers at once and the open
    /// goes on in this turn; for one that takes its time the window shows its opening state and the open goes on when the answer is there (`driveWait`).
    func open(_ requested: URL, playlist: Playlist? = nil, autoplay: Bool = true, word: DriveWord? = nil) {
        let requested = requested.ownAddress
        let look: FileLook?
        var question: (any DriveQuestion)?, own: DriveAnswer<FileLook>?
        switch word {
        case .known(let known)?: look = known
        case .pending(let asked)?: look = nil; question = asked
        case nil where !requested.isFileURL || isPrepared(requested): look = FileLook(plain: requested)
        case nil:
            let answer = DriveQuestions.ask(about: requested.path) { FileLook.of(requested) }
            look = answer.now()
            if look == nil { own = answer; question = answer }
        }
        if let cue = look?.cue { openCue(cue, autoplay: autoplay); return }
        // A Finder alias is a small file that points at the media; play what it points at.
        // A login typed into a network address moves into the vault; nothing that is kept or shown carries it (Network/).
        var url = NetworkLogin.adopt(look?.url ?? requested)
        let listBefore = self.playlist, asNext = openedAsNext
        let preparedOpen = takePreparedOpen(for: url) ?? networkPlayback.answer
        networkPlayback.answer = nil
        openStep = pendingStep
        pendingStep = 0
        if openStep == 0 { skipsInARow = 0 }
        // Another file under the same name is another film.
        if let openedFile, let now = look?.identity, !now.isSameFile(as: openedFile) { networkPlayback.isRetrying = false }
        // The same film goes on (`goOnWithFilm`): only what the engine had is new.
        let goesOn = networkPlayback.isRetrying
        let keepsLoop = goesOn && networkPlayback.resumeAt != nil && liveTimeline == nil   // (the clock of a live stream starts anew)
        if goesOn { carryTrackPicksToNextEngine() }
        // (A second film asked for while the first is still being read says nothing about the TV.)
        if engine != nil || status != .loading { opensOnAirPlay = externalPlaybackForTests ?? AirPlayActions.externalPlaybackActive(for: self) }
        shutdownEngine(savePosition: true)
        if !goesOn { noteSource(.closed(sourcePlace)) }
        if let question {
            driveWait = DriveWait(question: question, requested: requested, given: playlist != nil, before: listBefore, asNext: asNext)
            discLookup = (url, nil)
        } else {
            // A whole disc resumes at the title it was left at; the title it plays is remembered for next time.
            if let resume = discResumeTarget(for: url, look: look) { url = resume }
            noteDiscOpened(url, look: look)
        }
        discMenu = DVDMenuState()
        playingDiscStream = nil
        if !goesOn { loadGeneration += 1 }
        enhancementEngineNote = nil
        SleepTimer.shared.videoDidLoad(in: self)
        self.url = url
        sourceProvider = SourceItems.provider(for: url)
        let sameFile = goesOn ? openedFile : nil   // (its drive may still be away)
        openedFile = (look?.url == url ? look?.identity : nil) ?? sameFile
        if let openedFile { preferences.noteFile(openedFile, for: url) }   // before anything kept for this address is read
        hasShutDown = false
        RecordingRegistry.shared.playerLeft(self)
        networkWillOpen(url)
        info = nil
        status = .loading
        isDownloadingFromCloud = false
        currentTime = 0
        duration = 0
        naturalSize = .zero
        chapters = []
        audioTracks = []
        embeddedSubtitleTracks = []
        activeCues = []
        EndOfPlaylistAction.shared.windowMovedOn(self)
        resetMusic(for: url)
        if !keepsLoop { abLoop.clear() }
        resetSkipMarkers()
        triedExtendedFallback = false
        cancelVideoWork()
        reachedEnd = false
        audioChoicesApplied = false
        subtitleChoicesApplied = false
        if goesOn {
            if activeExternalSubtitleID != nil { userPickedSubtitle = true }   // what is shown stays, also when nobody picked it
        } else {
            startFilmAnew(url)
        }
        // A scrub still in progress belongs to the previous file; it must not seek this one.
        isScrubbing = false
        endedWhileScrubbing = false
        lastPlaceSave = ProcessInfo.processInfo.systemUptime
        resetGestures()
        pendingPlay = autoplay
        // (A title of a source: `takeSourcePlace` asks once its server has answered, and "Resume" or "From the Beginning" was the person's own choice.)
        pendingSeek = preferences.resumePlayback && !url.isSourceItem ? preferences.savedPosition(for: url) : nil
        if let launchSession { pendingSeek = launchSession.resumePosition(saved: pendingSeek) }
        let opened = url
        onceTheDriveAnswers { [weak self] in LibraryHistory.shared.noteOpened(opened, file: self?.openedFile) }
        fallbackSeek = nil
        controlsVisible = true
        adoptPlaylist(playlist, for: url)
        driveWait?.items = self.playlist.items
        windowController?.updateTitle()
        if sourceProvider != nil { sourceAnswered = false; noteSource(.opening) }
        if question == nil { readFile(url, prepared: preparedOpen) } else if let own { waitForDrive(own) }
    }

    /// Another film: nothing of the last one stays, and what is remembered for this one comes back.
    private func startFilmAnew(_ url: URL) {
        externalSubtitles = []
        sidecarOrder = []
        sidecarsByPreference = []
        carriedSidecarID = nil
        sidecarLanguages = [:]
        activeExternalSubtitleID = nil
        resetSecondSubtitle()
        resetGeneratedSubtitles()
        resetTranslatedSubtitles()
        resetSubtitleSync()
        dropOnlineSearch()
        loadBookmarks()
        userPickedAudio = false
        userPickedSubtitle = false
        subtitleChosenByPreference = false
        subtitleWhy = nil
        carriedAudioChoice = nil
        carriedSubtitleChoice = nil
        rememberedForFile = preferences.rememberTracks ? preferences.rememberedTracks(for: url) : nil
        loadSeriesCarry(for: url)
        loadRememberedTiming(rememberedForFile)
        loadRememberedDownmix(rememberedForFile)
        videoVariantChoice = nil
        loadRememberedFraming(rememberedForFile)
        loadRememberedVideo(rememberedForFile)
        loadSeriesSpeed()
        returnedAt = .distantPast
    }

    /// The drive took its time: what was kept for this film under another name is taken over now, before the engine is made.
    func adoptLateIdentity(_ look: FileLook, fromItsStart: Bool) {
        guard let url, look.url == url, let file = look.identity else { return }
        openedFile = file
        let hadPlace = preferences.savedPosition(for: url) != nil, hadTracks = preferences.rememberedTracks(for: url) != nil
        preferences.noteFile(file, for: url)
        if !hadTracks, preferences.rememberTracks, let remembered = preferences.rememberedTracks(for: url) {
            rememberedForFile = remembered
            loadSeriesCarry(for: url)
            loadRememberedTiming(remembered)
            loadRememberedDownmix(remembered)
            loadRememberedFraming(remembered)
            loadRememberedVideo(remembered)
        }
        if !hadPlace, !fromItsStart, pendingSeek == nil, preferences.resumePlayback {
            pendingSeek = preferences.savedPosition(for: url)
            if let launchSession { pendingSeek = launchSession.resumePosition(saved: pendingSeek) }
        }
    }

    /// The background part of an open: reads the file's head and starts the engine that suits it.
    func readFile(_ url: URL, prepared preparedOpen: (demuxer: Demuxer, info: MediaInfo)? = nil) {
        let generation = loadGeneration
        pendingInterrupt?.cancel()
        let interrupt = IOInterruptToken()
        pendingInterrupt = interrupt
        let shiftPolicy = url.isFileURL ? nil : ShiftPolicy.fromSettings()   // only a live stream has a rewind buffer
        let followPolicy = !url.isFileURL ? false : GrowthFollower.isEnabled
        let openHold = openHoldForTests
        let wantedSidecar = SubtitleSidecars.Wanted(series: seriesCarry?.subtitle, preferred: preferences.preferredSubtitleLanguage)
        let source = sourceProvider, again = source != nil && NetworkRetry.isRetrying(url)
        let looksForTeeth = url.isFileURL && preferences.engineMode == .automatic && !opensOnAirPlay && windowController?.pictureInPicture.isWanted != true
        // Only a single film from a folder: not a server's, a disc's, a song or one of a list the person put together.
        let looksAround = url.isFileURL && discSource == nil && !(playlist.isExplicit && playlist.count > 1) && !MediaTypes.audio.contains(url.pathExtension.lowercased())
            && (preferences.autoLoadSubtitles || preferences.queueNextEpisodes)
        Task.detached(priority: .userInitiated) { [preferences] in
            await openHold?()
            // A file that is only in the cloud keeps the first read waiting while macOS fetches it; the spinner says so.
            if url.isFileURL, CloudFile.isAway(url.path) {
                await MainActor.run { [weak self] in
                    if let self, self.loadGeneration == generation { self.isDownloadingFromCloud = true }
                }
            }
            // Opening can block (network connect, slow disk, probe decode); never on the main thread.
            var refusal: Error?
            if let source {
                do { try await source.prepare(url, again: again, interrupt: interrupt) } catch { refusal = error }
                await MainActor.run { [weak self] in if let self, self.loadGeneration == generation { self.sourceAnswered = true } }
            }
            var probe = refusal.map { Result<(demuxer: Demuxer, info: MediaInfo), Error>.failure($0) } ?? preparedOpen.map { Result<(demuxer: Demuxer, info: MediaInfo), Error>.success($0) } ?? Result { let o = try MediaProbe.open(url, interrupt: interrupt, shift: shiftPolicy, follow: followPolicy, keeps: true); o.demuxer.joinTimeline(); return o }
            if looksForTeeth { probe = probe.map { ($0.demuxer, EngineSelector.lookingForTeeth($0.info, interrupt: interrupt)) } }
            let found = await preferences.autoLoadSubtitles && url.isFileURL ? SubtitleSidecars.discover(for: url).filter { !MediaTypes.audio.contains(url.pathExtension.lowercased()) || $0.url.pathExtension.lowercased() != "lrc" } : []
            let shut = looksAround && found.isEmpty ? SubtitleSidecars.refusal(url.deletingLastPathComponent()) : nil
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, self.pendingInterrupt === interrupt else { return }
                self.pendingInterrupt = nil
                self.closedFolder = shut.map { (url, $0) }
                switch probe {
                case .success(let opened):
                    self.takeSourcePlace(url)
                    self.endsAsOver(opened.info)
                    let sidecars = SubtitleSidecars.ordered(found, wanted: wantedSidecar)
                    self.noteSidecars(found, first: sidecars.first)
                    self.start(with: opened.info, demuxer: opened.demuxer)
                    self.loadSidecars(sidecars)
                    self.loadSavedGeneratedSubtitles()
                    self.loadSavedTranslatedSubtitles()
                    self.refreshSyncLanguage()
                case .failure(let error):
                    if self.networkOpenFailed(error, url: url) { return }
                    // FFmpeg could not read it; AVFoundation gets a chance before giving up.
                    if (url.isFileURL && self.discSource == nil) || url.scheme?.hasPrefix("http") == true || url.isSourceItem && Self.isContentFailure(error) {
                        self.triedExtendedFallback = true
                        self.startEngine(kind: .native, info: nil)
                    } else {
                        self.failedToOpen(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// A live source takes the window (see PlayerModel+Live.swift for the callers): the same resets as opening a file, then the live engine.
    func startLiveSource(_ liveEngine: LiveEngine, session: LiveSession) {
        networkShutdown()   // a stream that was waiting to reconnect is over; its wait must not hold Play back
        dropAdoptedTrack()
        shutdownEngine(savePosition: true)
        noteSource(.closed(sourcePlace))
        sourceProvider = nil
        loadGeneration += 1
        enhancementEngineNote = nil
        SleepTimer.shared.videoDidLoad(in: self)
        url = nil
        RecordingRegistry.shared.playerLeft(self)
        info = nil
        live = session
        pausedByViewer = false
        status = .loading
        currentTime = 0
        duration = 0
        naturalSize = .zero
        chapters = []
        audioTracks = []
        embeddedSubtitleTracks = []
        externalSubtitles = []
        activeExternalSubtitleID = nil
        activeCues = []
        resetForNothingOpen()
        // (Not the sliders for every video: a live picture has no stage for them, and the window would show them as at work.)
        look = VideoLook()
        dropOnlineSearch()
        EndOfPlaylistAction.shared.windowMovedOn(self)
        bookmarks = []
        bookmarkKey = nil
        bookmarksReady = false
        abLoop.clear()
        resetSkipMarkers()
        reachedEnd = false
        rememberedForFile = nil
        seriesCarry = nil
        isScrubbing = false
        resetGestures()
        pendingPlay = true
        pendingSeek = nil
        fallbackSeek = nil
        controlsVisible = true
        music.speedBeforeBook = nil
        rate = 1
        liveEngine.delegate = self
        liveEngine.volume = Float(min(1, volume * sleepFade))
        liveEngine.isMuted = isMuted
        engine = liveEngine
        engineKind = .extended
        liveEngine.load()
        windowController?.updateTitle()
    }

    private func start(with info: MediaInfo, demuxer: Demuxer?) {
        self.info = info
        attachDiscMenu(demuxer?.disc)
        // The disc is open now, so which of its titles is the main one is known.
        if demuxer?.disc != nil { loadBookmarks() }
        // A subtitle file (or any file with neither picture nor sound) opens without an error but has nothing to play.
        if info.primaryVideo == nil, info.audioStreams.isEmpty {
            failedToOpen("No video or audio found in this file")
            return
        }
        var kind = networkEngineKind(EngineSelector.choose(for: info, mode: preferences.engineMode, needsPicturePipeline: look.activePicture != nil && Self.pictureStageSupports(info)), info: info)
        // A disc is a byte stream only the extended engine's demuxer can read (the disc layer feeds it); AVFoundation cannot open a disc folder,
        // whatever Settings ▸ Video says.
        if demuxer?.disc != nil { kind = .extended }
        // A recording that is still being written: AVFoundation would end it at the length it has now.
        if demuxer?.growth != nil { kind = .extended }
        // The system player would refuse this server's certificate.
        if sourceProvider != nil, let url, SourceItems.openable(url)?.needsExtendedEngine == true { kind = .extended }
        startEngine(kind: kind, info: info, demuxer: demuxer)
    }

    /// Clearings of this window's earlier layers that are still going on; the next extended file waits for these, and only these.
    private var closedLayerClearings: Set<Int> = []
    /// Tests: how many clearings this window still remembers.
    var closedClearingCount: Int { closedLayerClearings.count }

    private func startEngine(kind: EngineKind, info: MediaInfo?, demuxer: Demuxer? = nil) {
        guard let url else { return }
        if let prepared = music.gapless.adopted, prepared.url == url {
            // Gapless / crossfade: the next track's engine is already loaded and playing (or about to); take it over without a restart.
            music.gapless.adopted = nil
            let engine = prepared.engine
            engine.delegate = self
            engine.volume = handOverVolume
            engine.isMuted = isMuted
            // After a book: the speed it already runs at (applyBookSpeed makes it the window's), unless its series has one of its own.
            engine.rate = preferences.carrySeriesSpeed && seriesCarry?.rate != nil ? rate : speedForNextSong(url, info: prepared.info)
            engine.setAudioEnhancement(night: preferences.nightMode, dialogue: preferences.dialogueBoost)
            // `open` asked for playback; a pause while the probe task was on its way took that back.
            let held = !pendingPlay
            if held { engine.pause() }
            self.engine = engine
            engineKind = prepared.kind
            adoptChapters(from: engine)
            isPlaying = engine.isPlaying
            pendingPlay = !held && !engine.isPlaying
            // The prepared engine was already moved to the saved resume point; the open must not seek it again.
            let resumedAt = prepared.resumedAt
            pendingSeek = nil
            // A delay carried over from the previous track (not saved for this file) is applied now; a saved one is already in.
            applyTiming(to: engine)
            applyDownmix(to: engine)   // a no-op when the prepared engine already folds the way this song remembers
            windowController?.updateTitle()
            NowPlayingController.shared.attach(self)
            adoptionProbeForTests?(engine)
            engineDidBecomeReady(engine)
            if let resumedAt {
                currentTime = resumedAt
                flash(symbol: "clock.arrow.circlepath", text: "Resumed at \(TimeFormatting.clock(resumedAt))")
            }
            return
        }
        let engine: any PlaybackEngine
        switch kind {
        case .extended:
            guard let demuxer, demuxer.url == url else {
                // Fallback after AVFoundation refused the file: open again, off the main thread.
                openExtendedInBackground(info: info)
                return
            }
            // The previous file's layer may still be clearing (a playlist advance opens the next file right away): wait for it,
            // so the window keeps one layer instead of making a second whenever the open wins the race.
            let waitingFor = DisplayLayerPool.shared.stillPending(closedLayerClearings)
            closedLayerClearings = waitingFor
            if !waitingFor.isEmpty, DisplayLayerPool.waitsForRelease {
                let generation = loadGeneration
                Task { @MainActor [weak self] in
                    await DisplayLayerPool.shared.settled(waitingFor)
                    self?.closedLayerClearings.subtract(waitingFor)
                    guard let self, self.loadGeneration == generation, self.url == url, self.engine == nil else { return }
                    self.startEngine(kind: .extended, info: info, demuxer: demuxer)
                }
                return
            }
            engine = HybridEngine(demuxer: demuxer, options: preferences.engineOptions, info: info)
        case .native:
            engine = NativeEngine(url: url, info: info, alwaysNative: preferences.engineMode == .native)
        }
        engine.delegate = self
        engine.volume = Float(volume * sleepFade)
        engine.isMuted = isMuted
        engine.rate = rate
        applyTiming(to: engine)
        applyDownmix(to: engine)
        engine.setAudioEnhancement(night: preferences.nightMode, dialogue: preferences.dialogueBoost)
        engine.setPictureAdjustments(look.activePicture)
        engine.setDeinterlace(look.deinterlace)
        applyRememberedStreams(to: engine)
        self.engine = engine
        audioStage.engineStarting()
        engineKind = kind
        projection.onSetupChange = { [weak self] in self?.projectionSetupChanged() }
        projection.engineStarted(engine, url: url)
        adoptChapters(from: engine)
        engine.load()
        windowController?.updateTitle()
        NowPlayingController.shared.attach(self)
    }

    private func openExtendedInBackground(info: MediaInfo?) {
        guard let url else { return }
        let generation = loadGeneration
        pendingInterrupt?.cancel()
        let interrupt = IOInterruptToken()
        pendingInterrupt = interrupt
        let source = sourceProvider, again = networkPlayback.hasPlayed
        Task.detached(priority: .userInitiated) {
            var refusal: Error?
            if let source { do { try await source.prepare(url, again: again, interrupt: interrupt) } catch { refusal = error } }
            let result = refusal.map { Result<(demuxer: Demuxer, info: MediaInfo), Error>.failure($0) } ?? Result { let o = try MediaProbe.open(url, interrupt: interrupt, keeps: true); o.demuxer.joinTimeline(); return o }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, self.pendingInterrupt === interrupt else { return }
                self.pendingInterrupt = nil
                switch result {
                case .success(let opened):
                    if self.info == nil { self.info = opened.info }
                    self.startEngine(kind: .extended, info: info ?? opened.info, demuxer: opened.demuxer)
                case .failure(let error):
                    let began = self.status == .ready
                    if began { self.keepLostPlace(self.fallbackSeek ?? self.currentTime); self.noteSource(.failed(self.fallbackSeek ?? self.currentTime)) }
                    // The film played, or this is a try to go on with it: its server is gone, not the film.
                    if began || self.networkPlayback.attempts > 0 || source != nil, self.networkPlaybackFailed(error) {
                        if began, self.networkPlayback.isAwaitingRetry { self.status = .loading }   // no engine: Play and Pause count for the try that comes
                        return
                    }
                    self.failedToOpen(error.localizedDescription)
                    if began, let code = (error as? FFmpegError)?.code, code == -ENOENT || ResilienceWording.isDriveGone(code: code) { self.waitForLostDrive() }
                }
            }
        }
    }

    /// A file could not be opened. One the viewer chose stays on its card. One reached by Next, Previous or the automatic move is skipped
    /// (as VLC does): the list goes on in the same direction and a line says which file was left out. A list with nothing to play ends on the
    /// last card, never in a loop.
    func failedToOpen(_ message: String) {
        status = .failed(message)
        controlsVisible = true
        let step = openStep
        guard step != 0, let name = url?.shownName, skipsInARow < max(1, playlist.count) else { return }
        let canGo = step > 0 ? (playlist.hasNext || folderNeighbor(offset: 1) != nil) : (playlist.hasPrevious || folderNeighbor(offset: -1) != nil)
        guard canGo else { return }
        skipsInARow += 1
        flash(symbol: "exclamationmark.triangle", text: "Skipped \(name), it could not be opened", duration: 3)
        // A pause (or the sleep timer) given while the broken one opened holds for the entry after it.
        let wanted = pendingPlay
        openingByItself { if step > 0 { openNext(autoplay: wanted) } else { openPrevious(autoplay: wanted) } }
        if !wanted { pausedByViewer = true }
    }

    /// Ends the load with a plain message (the network code's way to fail a window).
    func failLoad(_ message: String, asked request: FailedRequest? = nil) {
        failedRequest = request
        lostDrive = nil
        status = .failed(message)
        isPlaying = false
        controlsVisible = true
    }

    /// The source of a title ends it: its server closed the session, or somebody signed out. The engine goes, and nothing more is asked of the server. The card says `text`,
    /// the source is told the place, and Try Again goes on from there. For a title in any state; for everything else nothing happens.
    /// On a turn of its own, never from inside `note` or `answer(to:)`: what called those goes on with the engine it had.
    func endBySource(_ text: String) {
        guard sourceProvider != nil else { return }
        let place = reachedEnd ? nil : sourcePlace   // (seen to its end: there is nothing to go back to)
        if reachedEnd { networkPlayback.resumeAt = nil } else if status == .ready { keepLostPlace(currentTime) }
        loadGeneration += 1
        networkShutdown()
        cancelTranslatingSubtitles(announce: false)   // (reads the whole film for its one track, beside the engine)
        isPlaying = false
        NowPlayingController.shared.update(for: self)   // while there is an engine: its clock would go on running in Control Center
        shutdownEngine(savePosition: true)
        hud = nil   // "Reconnecting…" is not true any more
        if let place { noteSource(.failed(place)) }
        let words = PlexError.plain(text) ?? PlexError.ended(serverSays: nil).sentence
        networkPlayback.sourceWords = words
        failLoad(words)
    }

    /// Opens the next playlist entry that is there (see `PlayerModel+PlaylistSkip.swift`).
    func openNext(autoplay: Bool = true) {
        prepareNextShuffleRound()
        stepInPlaylist(forward: true, autoplay: autoplay)
    }

    func openPrevious(autoplay: Bool = true) { stepInPlaylist(forward: false, autoplay: autoplay) }

    func openInPlaylist(_ url: URL) {
        playlist.jump(to: url)
        open(url, playlist: playlist)
    }

    func close() {
        // A file still being opened in the background must not start in a window that has nothing to play.
        loadGeneration += 1
        networkShutdown()
        dropAdoptedTrack()
        shutdownEngine(savePosition: true)
        noteSource(.closed(sourcePlace))
        abLoop.clear()
        url = nil
        sourceProvider = nil
        RecordingRegistry.shared.playerLeft(self)
        info = nil
        status = .empty
        activeCues = []
        // What the menus list belongs to the file that is gone.
        chapters = []
        audioTracks = []
        embeddedSubtitleTracks = []
        externalSubtitles = []
        activeExternalSubtitleID = nil
        resetForNothingOpen()
        loadRememberedVideo(nil)
        windowController?.updateTitle()
        NowPlayingController.shared.update(for: self)
    }

    /// What belonged to the film that was here and must not reach what comes next: a camera in this window, or nothing.
    private func resetForNothingOpen() {
        launchSession = nil
        resetSecondSubtitle()
        resetGeneratedSubtitles()
        resetTranslatedSubtitles()
        resetSubtitleSync()
        cancelVideoWork()
        framing = Framing()
        discMenu = DVDMenuState()
        playingDiscStream = nil
        sidecarOrder = []
        sidecarsByPreference = []
        openedFile = nil
    }

    func noteMarkedByHand(watched: Bool) {
        if let url { handMark = (url, currentTime, watched) }
    }

    /// Remembers where this video stands so the next open can resume there (nothing within the last 10 seconds).
    func saveResumePoint() {
        guard engine != nil, status == .ready, let url, !placeIsStillAhead else { return }
        // (A place an older version kept for a song stays where it is; it is not applied either.)
        if let info, (engine as? HybridEngine)?.isStillGrowing != true, (engine as? HybridEngine)?.awaitsTimeline != true, BookSpeed.isSong(url: url, info: info, length: duration) { return }
        // A file cut short ends well before its stated length: its end is not a place to come back to. The end of what a recording or a download has so far is.
        let finished = reachedEnd || (duration > 0 && currentTime > duration - 10 && (engine as? HybridEngine)?.isStillGrowing != true)
        // Marked by hand while open: the place is not written back until the viewer has gone 30 seconds back or on. Marked as watched in the last
        // quarter (the credits), playing on does not count: only going back does.
        if let mark = handMark {
            let creditsRoll = mark.watched && mark.at >= duration * 0.75
            if mark.url == url, !finished, currentTime > mark.at - 30, creditsRoll || currentTime < mark.at + 30 { return }
            handMark = nil
        }
        preferences.savePosition(finished ? nil : currentTime, for: url, duration: duration)
        if !reachedEnd { noteSource(.place(currentTime)) }
    }

    /// The place is otherwise written only when a file is closed or Reel quits, so a crash or a power cut would lose all of it.
    private func keepPlaceWhilePlaying() {
        guard isPlaying, !isScrubbing, !reachedEnd, ProcessInfo.processInfo.systemUptime - lastPlaceSave >= Self.placeSaveInterval else { return }
        lastPlaceSave = ProcessInfo.processInfo.systemUptime
        saveResumePoint()
    }

    /// The saved place is still to be reached, so it is the one to remember.
    private var placeIsStillAhead: Bool {
        guard let place = awaitedPlace, currentTime < place, let engine = engine as? HybridEngine else { return false }
        return engine.awaitsTimeline || place < engine.duration - 10
    }

    /// Goes to the saved place once the true length is known (true when it did). A recording that is really shorter, or has been played past the place,
    /// goes on where it is.
    private func reachAwaitedPlace() -> Bool {
        guard let place = awaitedPlace, let engine = engine as? HybridEngine, !engine.awaitsTimeline else { return false }
        let goes = placeIsStillAhead
        awaitedPlace = nil
        guard goes else { return false }
        seek(to: place)
        flash(symbol: "clock.arrow.circlepath", text: "Resumed at \(TimeFormatting.clock(place))")
        return true
    }

    private func shutdownEngine(savePosition: Bool) {
        // Before the clock is reset: a recording of this file needs to know where it stood.
        RecordingRegistry.shared.notePosition(self)
        live = nil
        stopStreamForEngineChange()
        cancelPreparedTrack()
        if crossfadeOut == nil { finishFade() }
        releaseThumbnails()
        pendingInterrupt?.cancel()
        pendingInterrupt = nil
        takeDriveWait()?.question.callOff()
        failedRequest = nil
        lostDrive = nil
        if let engine {
            windowController?.pictureInPicture.engineWillClose()
            projection.engineClosing()
            // A 360 view turned dragging by the picture off; whatever comes next is dragged as usual.
            windowController?.window?.isMovableByWindowBackground = true
            // Before the engine is ready the clock still reads 0; that would erase the saved resume point.
            if savePosition { saveResumePoint() }
            // The HDR report (Help ▸ HDR Test Pattern) keeps the last video's facts after its window is gone.
            if status == .ready { LastPlayedVideo.record(fileName: url?.shownName ?? "unknown", engine: engine.kind, hdr: engine.hdrStatus) }
            if crossfadeOut === engine { engine.delegate = nil } else { engine.shutdown() }
            if let token = (engine as? HybridEngine)?.releaseToken { closedLayerClearings.insert(token) }
        }
        audioStage.engineStopped()
        // The control bar goes with the engine, and a drag whose bar is gone never ends.
        isScrubbing = false
        endedWhileScrubbing = false
        awaitedPlace = nil
        engine = nil
        engineKind = nil
        isPlaying = false
        hideTimer?.invalidate()
    }

    func shutdown() {
        detailsEditor?.cancel()
        carriedTranslationAfterSync = nil
        cancelGeneratingSubtitles(announce: false)
        cancelTranslatingSubtitles(announce: false)
        cancelSubtitleSync(announce: false)
        // The window is closing: a file whose probe is still running must not start an engine in it afterwards.
        loadGeneration += 1
        networkShutdown()
        dropAdoptedTrack()
        shutdownEngine(savePosition: true)
        noteSource(.closed(sourcePlace))
        sourceProvider = nil
        hasShutDown = true
        RecordingRegistry.shared.playerLeft(self, closing: true)
        statisticsTimer?.invalidate()
        statisticsTimer = nil
        NowPlayingController.shared.detach(self)
    }

    // MARK: - Transport

    /// Not playing yet, but about to by itself: the file is still opening or filling its queues, or a stream is waiting to reconnect.
    var isWaitingToPlay: Bool {
        // Read before anything that cannot be observed, so a pause draws the button again.
        guard !isPlaying, !pausedByViewer, !reachedEnd else { return false }
        if status == .loading, pendingPlay { return true }
        if networkPlayback.isAwaitingRetry { return true }
        return engine?.isAboutToPlay == true
    }
    /// What the Play/Pause button stands for.
    var playIsWanted: Bool { isPlaying || isWaitingToPlay }

    func togglePlayPause() {
        if retryFailedOpen() { return }
        if playIsWanted {
            guard engine != nil || status == .loading else { return }
            pause()
            flash(symbol: "pause.fill")
        } else {
            pausedByViewer = false
            if status == .loading { pendingPlay = true; flash(symbol: "play.fill"); return }
            if networkPlayback.isAwaitingRetry { flash(symbol: "play.fill"); return }
            guard let engine else { return }
            goOnIfTheFileGrew(engine)
            let isAtEnd = reachedEnd || (duration > 0 && currentTime >= duration - 0.05 && liveTimeline?.isFinished != false && (engine as? HybridEngine)?.readsOnAtPlay != true)
            if renewsDoubtfulLine(at: isAtEnd ? 0 : currentTime, autoplay: true) { flash(symbol: "play.fill"); return }
            if isAtEnd { seek(to: 0) }
            engine.play()
            flash(symbol: "play.fill")
        }
    }

    func play() {
        if retryFailedOpen() { return }
        pausedByViewer = false
        if status == .loading { pendingPlay = true; return }
        if networkPlayback.isAwaitingRetry { return }
        guard let engine else { return }
        guard status == .ready else { pendingPlay = true; return }
        goOnIfTheFileGrew(engine)
        if !isPlaying, renewsDoubtfulLine(at: reachedEnd ? 0 : currentTime, autoplay: true) { return }
        if reachedEnd { seek(to: 0) }
        engine.play()
    }

    /// Play at the end of a file whose writer had only rested: from there on, not from the beginning. A file that has not grown stays at its end.
    private func goOnIfTheFileGrew(_ engine: PlaybackEngine) {
        guard reachedEnd, let hybrid = engine as? HybridEngine, hybrid.hasGrownSinceItsEnd else { return }
        reachedEnd = false
        hybrid.readsOnAtPlay = true
    }

    /// What the "Can't Play" card is about.
    var failedAddress: URL? { failedRequest?.address ?? url }

    /// A file or address that failed is opened again (its drive may be back): an engine that gave up must not be told to play.
    @discardableResult
    func retryFailedOpen() -> Bool {
        guard case .failed = status, live == nil, let address = failedAddress else { return false }
        pausedByViewer = false
        if let failedRequest { failedRequest.again(self) } else if !goOnAgain(with: address) { open(address, playlist: playlist) }
        return true
    }

    /// Pause, in any state: it is kept while a file is opening or filling its queues, and while a stream reconnects.
    func pause() {
        pendingPlay = false
        pausedByViewer = true
        pauseHandOver()
        cancelPreparedSchedule()   // also in the last moment of a song, where the engine's own stop could be its end
        engine?.pause()
        refreshPausedFrameIfChangedJustNow()
    }

    /// The sleep timer's pause.
    func pauseForSleep() { pause() }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        // While a try is waiting: it goes to where the viewer went.
        if networkPlayback.isAwaitingRetry, networkPlayback.resumeAt != nil, duration > 0 { networkPlayback.resumeAt = min(max(0, seconds), duration) }
        // The arrow key pressed three times after a sleep: the first one opens the film again, and the others count too.
        if placeOfReopening != nil { startsReopening(at: max(0, seconds)); return }
        guard let engine else { return }
        let playsOn = callOffTheQuestion()
        awaitedPlace = nil
        let target = min(max(liveTimeline?.start ?? 0, seconds), duration > 0 ? duration : seconds)
        if renewsDoubtfulLine(at: target, autoplay: playIsWanted) { return }
        currentTime = target
        reachedEnd = false
        projection.wake()
        engine.seek(to: target)
        noteSource(.moved(target))
        if playsOn { engine.play() }
        windowController?.pictureInPicture.playbackJumped()
        refreshCues(at: target)
        refreshSkipMarkers()
        NowPlayingController.shared.update(for: self)
    }

    func seek(by delta: Double) {
        guard !isFailed else { return }
        seek(to: (placeOfReopening ?? displayTime) + delta)
        flash(symbol: delta < 0 ? "gobackward" : "goforward", text: "\(delta < 0 ? "−" : "+")\(Int(abs(delta))) s")
    }

    func skipForward() { seek(by: preferences.skipInterval) }
    func skipBackward() { seek(by: -preferences.skipInterval) }

    /// A step stops the film: the viewer's own pause, so that nothing plays on by itself afterward (a reconnect, a drive that comes back). A step back
    /// also leaves the end: Play goes on from the picture that is seen.
    func stepFrame(forward: Bool) {
        projection.wake()
        pendingPlay = false
        pausedByViewer = true
        pauseHandOver()
        if !forward { reachedEnd = false }
        engine?.stepFrame(forward: forward)
        flash(symbol: forward ? "forward.frame" : "backward.frame")
    }

    func increaseRate() { rate = Self.nextRate(from: rate, up: true) }
    func decreaseRate() { rate = Self.nextRate(from: rate, up: false) }
    func resetRate() { rate = 1 }

    nonisolated static let rateSteps: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4]

    nonisolated static func nextRate(from rate: Float, up: Bool) -> Float {
        if up { return rateSteps.first { $0 > rate + 0.001 } ?? rate }
        return rateSteps.last { $0 < rate - 0.001 } ?? rate
    }

    func toggleMute() {
        // Unmuting at volume 0 would stay silent; give it an audible level (setting it also unmutes).
        if isMuted, volume == 0 { volume = 0.5 } else { isMuted.toggle() }
        flash(symbol: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", text: isMuted ? "Muted" : Self.volumeText(effectiveVolume))
    }

    /// "75%", "150%": the number the center message and the accessibility value show.
    nonisolated static func volumeText(_ volume: Double) -> String { "\(Int((clampedVolume(volume) * 100).rounded()))%" }

    func adjustVolume(by delta: Double, announce: Bool = true) {
        // The receiver owns the volume while a track passes through untouched (PlayerModel+AudioStage.swift).
        if passingThrough { if announce { flash(symbol: "hifispeaker", text: "The receiver sets the volume") }; return }
        // Rounded to a thousandth: sums of 0.05 drift (0.3 minus six steps is 5e-17, twenty steps up from zero is 1.0000000000000002).
        let stepped = ((effectiveVolume + delta) * 1000).rounded() / 1000
        volume = min(Self.clampedVolume(stepped), volumeCeiling)
        guard announce else { return }
        flash(symbol: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", text: Self.volumeText(volume), repeating: true)
    }

    func toggleLoop() {
        loopEnabled.toggle()
        flash(symbol: loopEnabled ? "repeat" : "repeat", text: loopEnabled ? "Loop on" : "Loop off")
    }

    // MARK: - Scrubbing

    func beginScrub() {
        endedWhileScrubbing = callOffTheQuestion()   // (asked again when the knob is let go at the end)
        awaitedPlace = nil
        isScrubbing = true
        scrubTime = currentTime
    }

    func scrub(to seconds: Double) {
        guard isScrubbing else { return }
        scrubTime = min(max(0, seconds), duration)
        // Live preview while dragging; the extended engine restarts its pipeline per seek but holds newer requests until the previous one shows a frame.
        let interval: TimeInterval = engineKind == .native ? 0.05 : 0.08
        if renewsLineNext { return }   // no preview over a line that may be dead; letting go opens the film at the place
        if ProcessInfo.processInfo.systemUptime - lastScrubSeek > interval {
            lastScrubSeek = ProcessInfo.processInfo.systemUptime
            liveSeekCount += 1
            projection.wake()
            engine?.seek(to: scrubTime)
        }
    }

    func endScrub() {
        guard isScrubbing else { return }
        isScrubbing = false
        let ended = endedWhileScrubbing
        endedWhileScrubbing = false
        // Let go at the end: the file ends now. Dragged back: it plays on from there.
        if ended, let engine, scrubTime >= duration - 0.1 {
            currentTime = scrubTime   // the engine stands at the end and reports no more times: the knob stays where it was let go
            engineDidReachEnd(engine)
            return
        }
        seek(to: scrubTime)
        if ended { engine?.play() }
    }

    /// The drag is called off (a swipe the system took back): back to the place from before it, and a file that reached its end under the drag plays on.
    func cancelScrub(to seconds: Double) {
        guard isScrubbing else { return }
        isScrubbing = false
        let ended = endedWhileScrubbing
        endedWhileScrubbing = false
        seek(to: seconds)
        if ended { engine?.play() }
    }

    // MARK: - Tracks

    /// A pick from the menus or keys: applied and remembered with the file.
    func selectAudioTrack(_ id: String?) {
        userPickedAudio = true
        launchSession?.soundWanted = id != nil
        // Picked between two engines: the next one is told.
        if !audioChoicesApplied, id != nil { carriedAudioChoice = TrackMatching.choice(for: id, in: candidates(audio: true)) }
        setAudioTrack(id, announce: true)
        rememberPick(audio: true, id: id)
    }

    func selectSubtitleTrack(_ id: String?) {
        userPickedSubtitle = true
        subtitleWhy = nil
        subtitlePickCount += 1
        // A pick takes the place of what is carried; between two engines the next one is told. Before the engine hears of it: it lists its tracks
        // from inside that call, and captions that were carried would come back on (`applyLateCaptionChoice`).
        carriedSubtitleChoice = subtitleChoicesApplied || id?.hasPrefix("ext:") == true ? nil : TrackMatching.choice(for: id, in: candidates(audio: false))
        setSubtitleTrack(id, announce: true)
        rememberPick(audio: false, id: id)
    }

    func setAudioTrack(_ id: String?, announce: Bool) {
        engine?.selectAudioTrack(id)
        // Which language the sound is in decides whether Sync Subtitles to Sound has a speech model to use.
        if hasMedia, !subtitleSync.isRunning { refreshSyncLanguage() }
        if announce, let id, let track = audioTracks.first(where: { $0.id == id }) { flash(symbol: "waveform", text: track.title) }
    }

    func setSubtitleTrack(_ id: String?, announce: Bool) {
        if let id, id.hasPrefix("ext:") {
            activeExternalSubtitleID = String(id.dropFirst(4))
            readPendingSubtitle(String(id.dropFirst(4)))
            engine?.selectSubtitleTrack(nil)
            if announce, let track = subtitleTracks.first(where: { $0.id == id }) { flash(symbol: "captions.bubble", text: track.title) }
        } else {
            activeExternalSubtitleID = nil
            engine?.selectSubtitleTrack(id)
            if announce {
                if let id, let track = subtitleTracks.first(where: { $0.id == id }) { flash(symbol: "captions.bubble", text: track.title) }
                else { flash(symbol: "captions.bubble", text: "Subtitles off") }
            }
        }
        subtitleSelectionDidChange()
        refreshCues(at: displayTime)
    }

    // MARK: Remembered choices and language preferences

    func seriesCandidates(audio: Bool) -> [TrackCandidate] { candidates(audio: audio) }

    private func candidates(audio: Bool) -> [TrackCandidate] {
        let tracks = audio ? audioTracks : embeddedSubtitleTracks.filter { $0.disabledReason == nil }
        let streams = audio ? info?.audioStreams : info?.subtitleStreams
        return tracks.map { track in
            var language: String? = track.language
            var forced = track.isForced
            var channels = 0
            var hearingImpaired = track.title.contains("SDH")
            if engineKind == .extended, track.id.hasPrefix("s:"), let index = Int(track.id.dropFirst(2)), let stream = streams?.first(where: { $0.index == index }) {
                language = language ?? stream.language
                forced = stream.isForced
                channels = stream.channels
                hearingImpaired = stream.isHearingImpaired
            } else if engineKind == .native, audio, let probed = streams, probed.count == tracks.count, let position = tracks.firstIndex(of: track) {
                // The system player lists its audio options in the file's own order; only trusted when the two lists have the same length.
                channels = probed[position].channels
            }
            return TrackCandidate(id: track.id, title: track.title, language: TrackMatching.normalizeLanguage(language) ?? TrackMatching.languageFromTitle(track.title), isForced: forced,
                                  channels: channels, isHearingImpaired: hearingImpaired, isMachineMade: track.isMachineMade,
                                  place: engineKind == .extended ? (track.id.hasPrefix("s:") ? Int(track.id.dropFirst(2)) : nil) : (engine as? NativeEngine)?.stream(of: track.id))
        }
    }

    private func rememberPick(audio: Bool, id picked: String?) {
        guard preferences.rememberTracks, let url else { return }
        // A "(synced)" copy exists only in this window: what is remembered is the track it was made from (the correction is kept by itself).
        let id = audio ? picked : Self.sourceOfSyncedCopy(picked)
        var choice: TrackChoice
        if !audio, id == GeneratedSubtitlesState.trackMenuID {
            choice = TrackChoice(kind: .external, id: GeneratedSubtitlesState.trackID, title: generated.trackTitle)
        } else if !audio, let id, id.hasPrefix("ext:") {
            let fileURL = String(id.dropFirst(4))
            choice = TrackChoice(kind: .external, id: fileURL, title: externalSubtitles.first { $0.id == fileURL }?.name)
        } else {
            choice = TrackMatching.choice(for: id, in: candidates(audio: audio))
        }
        if audio && choice.kind == .off { return }
        recordSeriesPick(audio: audio, id: id)
        preferences.updateRememberedTracks(for: url) { entry in
            if audio { entry.audio = choice } else { entry.subtitle = choice }
        }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }

    /// Reapplies remembered picks, or the language preferences when nothing is remembered, once tracks are known.
    /// Explicit picks made in the meantime win. Called when the engine is ready and again when its tracks change.
    private func applyTrackChoices(final: Bool) {
        guard status == .ready, engine != nil else { return }
        if !audioChoicesApplied, !audioTracks.isEmpty {
            audioChoicesApplied = true
            if !userPickedAudio || carriedAudioChoice != nil {
                let cands = candidates(audio: true)
                if carriedAudioChoice == nil, rememberedForFile?.audio == nil, let previous = seriesCarry?.audio, let match = SeriesMatching.audio(previous, in: cands) {
                    // Nothing of this file's own: the best equivalent of what the viewer chose on the last episode.
                    if match.id != selectedAudioTrackID { setAudioTrack(match.id, announce: false); refreshTracks() } else { pinShownTrack(audio: true) }
                    seriesCarried.audio = SeriesMatching.audioText(match)
                } else {
                    let decide = { [self] (current: String?) in
                        TrackMatching.decideAudio(remembered: carriedAudioChoice ?? rememberedForFile?.audio, preferred: sourceAudioLanguage ?? preferences.preferredAudioLanguage, candidates: cands, currentID: current)
                    }
                    if case .select(let id) = decide(selectedAudioTrackID) { setAudioTrack(id, announce: false); refreshTracks() }
                    else if TrackMatching.isPick(selectedAudioTrackID, by: decide) { pinShownTrack(audio: true) }
                }
            }
        }
        if !subtitleChoicesApplied, !embeddedSubtitleTracks.isEmpty || final {
            subtitleChoicesApplied = true
            if userPickedSubtitle, activeExternalSubtitleID != nil {
                // A file or a translation is on screen: the engine shows nothing beside it.
                if engineKind == .native || selectedEmbeddedSubtitleID != nil { engine?.selectSubtitleTrack(nil); refreshTracks() }
            } else if !userPickedSubtitle || carriedSubtitleChoice != nil, applySeriesSubtitle() {
                // taken from the last episode
            } else if !userPickedSubtitle || carriedSubtitleChoice != nil {
                let source = sourceSubtitles
                let forcedPick = source?.forced ?? (source?.overridesForced == true ? nil : forcedSubtitlePick()), preferredSubtitle = source?.preferred ?? preferences.preferredSubtitleLanguage
                let remembered = resolvingSyncedCopy(carriedSubtitleChoice ?? rememberedForFile?.subtitle), cands = candidates(audio: false)
                // A remembered file is asked about once, before the rule, which may run twice.
                var fileLook: DriveAnswer<Bool>?
                if remembered?.kind == .external, let id = remembered?.id, let file = URL(string: id), file.isFileURL { fileLook = subtitleFileAnswer(file) }
                let fileThere = fileLook?.now()
                let decide = { [self] (current: String?) in
                    TrackMatching.decideSubtitle(
                        remembered: remembered, preferred: preferredSubtitle, candidates: cands, currentID: current, forced: forcedPick,
                        externalAvailable: { [generated, translated] wanted in
                            if wanted == GeneratedSubtitlesState.trackID { return generated.hasTrack }
                            if wanted.hasPrefix(TranslatedSubtitlesState.idPrefix) { return translated.tracks.contains { $0.id == wanted } }
                            // (A drive that owes its answer: taken as there, and waited for below.)
                            return fileLook != nil && (fileThere ?? true)
                        })
                }
                switch decide(selectedEmbeddedSubtitleID) {
                case .keep:
                    // The engine already showed the forced track the rule would pick: say why it is there.
                    if let forcedPick, forcedPick.trackID == selectedEmbeddedSubtitleID, carriedSubtitleChoice == nil, rememberedForFile?.subtitle == nil { noteSubtitleWhy(forcedPick.trackID, forced: forcedPick) }
                    // Nothing is showing and the choice is Off: pin it so a late automatic selection by the engine cannot turn one on.
                    if TrackMatching.isPick(selectedEmbeddedSubtitleID, by: decide) { pinShownTrack(audio: false) }
                    let wantsOff = (carriedSubtitleChoice ?? rememberedForFile?.subtitle).map { $0.kind == .off } ?? (preferredSubtitle == "off")
                    if wantsOff, selectedEmbeddedSubtitleID == nil { engine?.selectSubtitleTrack(nil) }
                    // (A remembered choice that is not to be had here any more has chosen nothing. With nothing on yet, the system player could still put one on.)
                    if source == nil, forcedPick == nil, !TrackMatching.isPick(selectedEmbeddedSubtitleID, by: decide), needsNoTrack {
                        if selectedEmbeddedSubtitleID == nil { (engine as? NativeEngine)?.keepSubtitlesOff() } else if showsNeedlessTrack { setSubtitleTrack(nil, announce: false); refreshTracks() }
                    }
                case .select(let id):
                    subtitleChosenByPreference = carriedSubtitleChoice == nil && rememberedForFile?.subtitle == nil
                    if source == nil || forcedPick != nil { noteSubtitleWhy(id, forced: forcedPick) } else { subtitleWhy = SubtitleWhy(trackID: id, text: Self.sourceSubtitleWhy) }
                    setSubtitleTrack(id, announce: false)
                    refreshTracks()
                case .off:
                    subtitleChosenByPreference = true
                    setSubtitleTrack(nil, announce: false)
                    refreshTracks()
                case .external(let fileURL):
                    if fileURL == GeneratedSubtitlesState.trackID {
                        if generated.hasTrack { setSubtitleTrack(GeneratedSubtitlesState.trackMenuID, announce: false) }
                    } else if fileURL.hasPrefix(TranslatedSubtitlesState.idPrefix) {
                        if translated.tracks.contains(where: { $0.id == fileURL }) { setSubtitleTrack("ext:" + fileURL, announce: false) }
                    } else if let url = URL(string: fileURL) {
                        if fileThere == nil, let fileLook { restoreSubtitle(url, when: fileLook) }
                        else { loadSubtitleFile(url, activate: true, source: .restored) }
                    }
                }
            }
        }
        secondSubtitleSourcesChanged()
    }

    /// The track that shows is the one Reel would choose. The system player may only have come by it on the way: until somebody chooses, it goes on choosing by itself
    /// for a moment after the file is ready, and the forced subtitles became the full ones.
    private func pinShownTrack(audio: Bool) {
        guard engineKind == .native, let engine, let id = audio ? engine.selectedAudioTrackID : engine.selectedSubtitleTrackID else { return }
        if audio { engine.selectAudioTrack(id) } else { engine.selectSubtitleTrack(id) }
    }

    /// The subtitle choice of the last episode, when this file has none of its own and has an equivalent. False means nothing was carried
    /// (the remembered picks and language preferences decide, silently).
    private func applySeriesSubtitle() -> Bool {
        guard carriedSubtitleChoice == nil, rememberedForFile?.subtitle == nil, let previous = seriesCarry?.subtitle else { return false }
        if previous.kind == .translated {
            // "Translated to X" is a language-level choice: the original track comes first (silently when that is all there is); with the
            // switch in Settings on, this episode's track is translated the same way too.
            let original = SeriesSubtitleChoice(kind: SeriesSubtitleChoice.Kind(rawValue: previous.sourceKind ?? "track") ?? .track, language: previous.language,
                                                isForced: previous.isForced, isHearingImpaired: previous.isHearingImpaired)
            guard applySeriesSubtitleChoice(original) else { return false }
            if preferences.carrySeriesTranslation, let target = previous.target { startCarriedTranslation(source: previous.language, target: target) }
            return true
        }
        if previous.kind == .external, carriedSidecarID != nil {
            // The last episode showed a file beside it, and this one has a file in the same language: that one is shown (loadSidecars).
            subtitleChosenByPreference = true
            if activeExternalSubtitleID == nil { setSubtitleTrack(nil, announce: false); refreshTracks() }
            seriesCarried.subtitle = "\(SeriesMatching.languageName(previous.language) ?? "the same") subtitles"
            return true
        }
        return applySeriesSubtitleChoice(previous)
    }

    func applySeriesSubtitleChoice(_ previous: SeriesSubtitleChoice) -> Bool {
        if previous.kind == .generated {
            // "Generated subtitles" is a language-level choice: this file's own saved generated track, when it has one (it may arrive a moment later).
            guard generated.hasTrack else { return false }
            subtitleChosenByPreference = true
            setSubtitleTrack(GeneratedSubtitlesState.trackMenuID, announce: false)
            seriesCarried.subtitle = "generated subtitles"
            return true
        }
        switch SeriesMatching.subtitle(previous, in: candidates(audio: false)) {
        case .none:
            return false
        case .off:
            subtitleChosenByPreference = true
            if selectedEmbeddedSubtitleID != nil || activeExternalSubtitleID != nil {
                setSubtitleTrack(nil, announce: false)
                refreshTracks()
                seriesCarried.subtitle = "no subtitles"
            } else {
                // Already nothing: pin it, so a late automatic selection by the engine cannot turn one on.
                engine?.selectSubtitleTrack(nil)
            }
        case .select(let track):
            subtitleChosenByPreference = true
            if track.id != selectedEmbeddedSubtitleID || activeExternalSubtitleID != nil { setSubtitleTrack(track.id, announce: false); refreshTracks() } else { pinShownTrack(audio: false) }
            seriesCarried.subtitle = SeriesMatching.subtitleText(track)
        }
        return true
    }

    func cycleSubtitles() {
        let ids = subtitleTracks.filter { $0.disabledReason == nil }.map(\.id)
        guard !ids.isEmpty else { return }
        if let current = selectedSubtitleTrackID, let i = ids.firstIndex(of: current) {
            selectSubtitleTrack(i + 1 < ids.count ? ids[i + 1] : nil)
        } else {
            selectSubtitleTrack(ids[0])
        }
    }

    func cycleAudio() {
        let ids = audioTracks.map(\.id)
        guard ids.count > 1, let current = selectedAudioTrackID, let i = ids.firstIndex(of: current) else { return }
        selectAudioTrack(ids[(i + 1) % ids.count])
    }

    enum SubtitleSource { case user, sidecar, restored }

    /// The video's frame rate, after the open that is still going on has ended.
    private func frameRateOnceKnown(_ generation: Int) async -> Double? {
        while loadGeneration == generation, info == nil, status == .loading { try? await Task.sleep(for: .milliseconds(50)) }
        return info?.primaryVideo?.frameRate
    }

    /// `.sidecar` is the automatic load of files named like the video: it never counts as a pick, and it yields to
    /// remembered choices and to the subtitle language preference. `.restored` brings back a remembered file.
    /// `reference` is the file, with "#stream=N" for another track of a VobSub index than its first. `otherwise` is what is tried in its place
    /// when a file found beside the video cannot be read.
    func loadSubtitleFile(_ reference: URL, activate: Bool = true, source: SubtitleSource = .user, title: String? = nil, otherwise: [SubtitleSidecars.File] = []) {
        let reference = reference.ownAddress
        let id = reference.absoluteString
        let (fileURL, stream) = SubtitleSidecars.split(reference)
        func activateNow() {
            guard activate else { return }
            if source == .sidecar, !sidecarMayActivate(id) { return }
            if source == .user { userPickedSubtitle = true; subtitlePickCount += 1 }
            setSubtitleTrack("ext:\(id)", announce: source == .user)
            if source == .user { rememberPick(audio: false, id: "ext:\(id)") }
        }
        if externalSubtitles.contains(where: { $0.id == id }) {
            activateNow()
            if source == .user { rereadSubtitleIfChanged(id) }
            return
        }
        if source == .user { driveWait?.subtitles.append(reference) }
        let generation = loadGeneration
        let forced = preferences.rememberedSubtitleEncoding(for: fileURL)
        let hints = preferences.encodingLanguageHints
        // A frame-numbered file needs the frame rate of the video, which is still being looked at when both are opened together.
        let countsFrames = fileURL.pathExtension.lowercased() == "sub"
        Task.detached(priority: .userInitiated) { [weak self] in
            let frameRate = countsFrames ? await self?.frameRateOnceKnown(generation) : nil
            let stamp = SubtitleFileStamp.of(fileURL)
            let result = Result { try SubtitleFile.loadDetailed(fileURL, languages: hints, forced: forced, stream: stream, frameRate: frameRate) }
            // A multi-language index the viewer chose lists its other languages too.
            let kind = fileURL.pathExtension.lowercased()
            let others = source == .user && (kind == "idx" || kind == "smi") ? SubtitleSidecars.tracks(of: SubtitleSidecars.File(url: fileURL)) : []
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                switch result {
                case .success(let loaded):
                    if !self.externalSubtitles.contains(where: { $0.id == id }) {
                        let track = SubtitleTrack()
                        track.add(loaded.cues)
                        self.addExternalSubtitle(ExternalSubtitle(id: id, url: fileURL, track: track, title: title ?? others.first?.title, decoded: loaded.decoded, stamp: stamp))
                    }
                    activateNow()
                    for other in others.dropFirst() where kind == "idx" { self.listPictureSubtitle(other) }
                    // A SAMI file of several languages that was opened by hand: the language of Settings, else the first.
                    if kind == "smi", others.count > 1, stream == 0 {
                        let wanted = SubtitleSidecars.ordered(others, wanted: SubtitleSidecars.Wanted(series: nil, preferred: self.preferences.preferredSubtitleLanguage))
                        for other in others.dropFirst() where other.reference != wanted[0].reference { self.loadSubtitleFile(other.reference, activate: false, source: .user, title: other.title) }
                        if wanted[0].stream != 0 { self.loadSubtitleFile(wanted[0].reference, activate: activate, source: .user, title: wanted[0].title) }
                    }
                case .failure(let error):
                    // Nothing is said about a file nobody asked for: the next one beside the video takes its place.
                    guard source == .sidecar else { self.flash(symbol: "exclamationmark.triangle", text: error.localizedDescription); return }
                    guard activate, let next = otherwise.first else { return }
                    if self.carriedSidecarID == id { self.carriedSidecarID = self.continuesSeries(next) ? next.reference.absoluteString : nil }
                    self.loadSubtitleFile(next.reference, source: .sidecar, title: next.title, otherwise: Array(otherwise.dropFirst()))
                }
            }
        }
    }

    private func sidecarMayActivate(_ id: String) -> Bool {
        guard !userPickedSubtitle, !hasOwnSubtitleChoice else { return false }
        if id == carriedSidecarID { return true }
        return !subtitleChosenByPreference && preferences.preferredSubtitleLanguage != "off"
    }

    /// A choice made on this file that can still be followed: a subtitle file that was deleted since no longer holds the others back.
    var hasOwnSubtitleChoice: Bool {
        guard let own = rememberedForFile?.subtitle else { return false }
        guard own.kind == .external, let id = own.id, let file = URL(string: id), file.isFileURL else { return true }
        // A drive that takes its time counts as holding the file.
        return subtitleFileAnswer(file).now() ?? true
    }

    /// Whether a remembered subtitle file is there, asked away from the main thread: its drive may sleep or be gone.
    func subtitleFileAnswer(_ file: URL) -> DriveAnswer<Bool> {
        DriveQuestions.ask(about: file.path) {
            DriveQuestions.looking(at: file)
            return FileManager.default.fileExists(atPath: file.path)
        }
    }

    /// Brings back a remembered subtitle file whose drive owes its answer; nothing picked meanwhile is overruled.
    func restoreSubtitle(_ file: URL, when answer: DriveAnswer<Bool>, activate: Bool = true) {
        let generation = loadGeneration, picks = subtitlePickCount
        Task { [weak self] in
            let there = await answer.later(within: DriveQuestions.limit) == true
            guard let self, self.loadGeneration == generation, !activate || self.subtitlePickCount == picks else { return }
            if there { self.loadSubtitleFile(file, activate: activate, source: .restored) }
            else if activate {
                self.flash(symbol: "exclamationmark.triangle", text: "The subtitle file is not there", duration: 4)
                // What would have been shown without it: the forced or preferred track, or the file beside the video.
                self.rememberedForFile?.subtitle = nil
                self.subtitleChoicesApplied = false
                self.applyTrackChoices(final: true)
                if self.activeExternalSubtitleID == nil, let beside = self.sidecarsByPreference.first {
                    self.loadSubtitleFile(beside.reference, source: .sidecar, title: beside.title, otherwise: Array(self.sidecarsByPreference.dropFirst()))
                }
            }
        }
    }

    private func refreshTracks() {
        guard let engine else { return }
        audioTracks = engine.audioTracks
        embeddedSubtitleTracks = engine.subtitleTracks
        let previousAudio = selectedAudioTrackID
        selectedAudioTrackID = engine.selectedAudioTrackID
        // Pass-through, normalization and the rest of the audio stage depend on which track plays: a new track re-evaluates them.
        if previousAudio != selectedAudioTrackID, hasMedia { audioStage.apply() }
        selectedEmbeddedSubtitleID = engine.selectedSubtitleTrackID
        if !engine.chapters.isEmpty { adoptChapters(from: engine) }
    }

    func refreshCues(at time: Double) {
        var cues: [SubtitleCue] = []
        if let activeExternalSubtitleID, let external = externalSubtitles.first(where: { $0.id == activeExternalSubtitleID }) {
            cues = external.track.cues(at: subtitleClock(time))
        } else if let embedded = engine?.embeddedSubtitles {
            cues = embedded.cues(at: subtitleClock(time))
        }
        if cues != activeCues { activeCues = cues }
        refreshSecondCues(at: time)
    }

    // MARK: - Controls visibility and HUD

    func noteActivity() {
        if !controlsVisible { controlsVisible = true }
        scheduleHide()
    }

    func scheduleHide() {
        hideTimer?.invalidate()
        guard isPlaying, hasMedia else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: preferences.controlsHideDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.pointerIsOnControls, !self.isScrubbing, !self.isPresentingSheet, self.focusedControls.isEmpty else { return }
                self.controlsVisible = false
            }
        }
    }

    func setControlFocus(_ id: String, _ kind: ControlFocusKind, focused: Bool) {
        if focused { focusedControls[id] = kind; noteActivity() } else { focusedControls[id] = nil; scheduleHide() }
    }

    /// A focused button or menu button would press itself on Space; the Play/Pause shortcut must step aside.
    var controlOwnsSpace: Bool { focusedControls.values.contains(.button) }
    /// A focused slider uses the arrow keys itself.
    var controlOwnsArrows: Bool { focusedControls.values.contains(.slider) }

    /// What Escape does, one layer per press: the playlist panel closes first, then full screen exits.
    /// Returns false when Escape is not ours to handle (the system exits full screen).
    @discardableResult
    func handleEscape() -> Bool {
        if showsPlaylist, !listPanel.filter.isEmpty { listPanel.filter = ""; return true }
        if showsPlaylist { showsPlaylist = false; return true }
        if showsTranscript {
            // With the search field in use Escape belongs to it first: it clears the search, then lets go of the keyboard.
            if transcript.escape() { return true }
            showsTranscript = false
            return true
        }
        return false
    }

    /// How long a message stays: the time the caller asked for, but for a sentence at least the time to read it (about 15 characters a second
    /// and a moment to notice it), at most 12 seconds. Short values ("Paused", "160%") keep their own brief time.
    nonisolated static func hudDwell(for text: String?, requested: TimeInterval) -> TimeInterval {
        guard let text, text.count > 24 else { return requested }
        return max(requested, min(12, Double(text.count) / 15 + 0.4))
    }

    /// Takes a message that no longer holds off the screen, if it is the one showing.
    func clearFlash(symbol: String) { if hud?.symbol == symbol { hud = nil } }

    /// `repeating` is for a value a held key changes thirty times a second (the volume): the message is always current, but VoiceOver is told
    /// the first value and then the latest one, not every step.
    func flash(symbol: String, text: String? = nil, spoken: String? = nil, duration: TimeInterval = 0.9, repeating: Bool = false) {
        let words = spoken ?? Announcer.text(symbol: symbol, text: text)
        if repeating { Announcer.postCoalesced(words) } else { Announcer.post(words) }
        hud = HUDMessage(symbol: symbol, text: text)
        hudTimer?.invalidate()
        // Common modes: the message must also leave while a menu is open or a control is being dragged.
        let timer = Timer(timeInterval: Self.hudDwell(for: text, requested: duration), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hud = nil }
        }
        RunLoop.main.add(timer, forMode: .common)
        hudTimer = timer
    }

    // MARK: - PlaybackEngineDelegate

    func engineDidBecomeReady(_ engine: PlaybackEngine) {
        guard engine === self.engine else { return }
        skipsInARow = 0
        openStep = 0   // it did open: what happens from here on is no reason to skip it
        status = .ready
        networkDidBecomeReady()
        // Open Recent lists what opened; a file that failed would only fail again from there.
        if let url { RecentFiles.shared.note(url) }
        // Asked before the length: the reading may end at any moment, and then the length asked for afterward is the true one.
        let lengthIsOpen = (engine as? HybridEngine)?.awaitsTimeline == true
        duration = engine.duration
        naturalSize = projection.shownSize(for: engine.naturalSize)
        prepareThumbnails()
        refreshTracks()
        loadMusicContext()
        applyBookSpeed()
        applyTrackChoices(final: (engine as? NativeEngine)?.tracksAreKnown ?? true)
        audioStage.engineReady()
        windowController?.mediaDidLoad()
        // (What a recording or a download has so far is not all of it: a place close to its end is one to go back to, and one past it is still to come.)
        let stillGrows = (engine as? HybridEngine)?.isStillGrowing == true
        // A song starts at its beginning, whatever is stored for it (a place given on the command line is not the stored one, and is kept).
        if let url, let info, !lengthIsOpen, !stillGrows, BookSpeed.isSong(url: url, info: info, length: duration), pendingSeek == preferences.savedPosition(for: url) { pendingSeek = nil }
        if let seek = pendingSeek, seek > 5, duration == 0 || seek < duration - (stillGrows ? 1 : 10) {
            engine.seek(to: seek)
            currentTime = seek
            flash(symbol: "clock.arrow.circlepath", text: "Resumed at \(TimeFormatting.clock(seek))")
        } else if let seek = pendingSeek, seek > 5, lengthIsOpen {
            awaitedPlace = seek
            flash(symbol: "clock.arrow.circlepath", text: "Finding your place…", duration: 3)
        } else if let seek = pendingSeek, duration > 0, !stillGrows, let url {
            // The file is now shorter than the saved point; drop it so it is not carried around forever.
            if preferences.savedPosition(for: url) == seek { preferences.savePosition(nil, for: url) }
        } else if pendingSeek == nil, fallbackSeek == nil, let start = discPartStart {
            // A scene chosen in the disc's menu: the engine starts a title at its beginning.
            engine.seek(to: start)
            currentTime = start
        }
        pendingSeek = nil
        let placeKept = fallbackSeek != nil
        if let position = fallbackSeek {
            fallbackSeek = nil
            let target = duration > 0 ? min(position, max(0, duration - 0.1)) : position
            engine.seek(to: target)
            currentTime = target
        }
        noteSource(.ready)
        if pendingPlay {
            pendingPlay = false
            engine.play()
        }
        announceSeriesCarry()
        sayFolderIsClosed()
        NowPlayingController.shared.update(for: self)
        launchSession?.mediaReady(self, placeKept: placeKept)
        guard networkPlayback.isOver, !pausedByViewer else { return }
        // Not from in here: the next film would take the place of an engine that is still being started.
        Task { [weak self] in if let self, self.engine === engine, !self.reachedEnd { self.engineDidReachEnd(engine) } }
    }

    /// Dolby Vision that is on screen without being processed: say so, for longer than a usual message.
    func engine(_ engine: PlaybackEngine, hdrNotice text: String) {
        guard engine === self.engine else { return }
        if text == ResilienceWording.waitingForDrive || text == HybridEngine.findingPlace { showDriveMessage(text); return }
        flash(symbol: "exclamationmark.triangle", text: text, duration: 6)
    }

    func engineAudioEnhancementAvailabilityDidChange(_ engine: PlaybackEngine) {
        guard engine === self.engine else { return }
        enhancementEngineNote = engine.audioEnhancementUnavailableReason
        if enhancementEngineNote != nil, volume > 1 {
            // The boost found nothing to work on (a stream, or no sound): the slider now stops at 100 % and this says why.
            flash(symbol: "exclamationmark.triangle", text: "This video cannot be played louder than 100%", duration: 4)
        }
    }

    func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {
        guard engine === self.engine else { return }
        if !isScrubbing { currentTime = time }
        keepPlaceWhilePlaying()
        gaplessTick(at: time)
        if let launchSession, launchSession.timeDidChange(time, in: self) { return }
        if handleLoopTick(time) { return }
        refreshSkipMarkers()
        if engine.duration > 0, duration == 0 || (engine as? HybridEngine)?.hasJoinedTimeline == true && abs(engine.duration - duration) > 0.5 {
            let grew = duration > 0
            duration = engine.duration
            if let found = engine.info?.duration, found > 0, info?.duration == 0 { info?.duration = found }   // the file said none
            if grew { prepareThumbnails() }   // the pictures over the timeline were set up for the shorter length
        }
        if reachAwaitedPlace() { return }
        refreshLiveTimeline(from: engine)
        if naturalSize == .zero, engine.naturalSize != .zero {
            naturalSize = projection.shownSize(for: engine.naturalSize)
            windowController?.mediaDidLoad()
        }
        refreshCues(at: time)
        if ProcessInfo.processInfo.systemUptime - lastNowPlayingUpdate > 1 {
            lastNowPlayingUpdate = ProcessInfo.processInfo.systemUptime
            NowPlayingController.shared.update(for: self)
        }
    }

    func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {
        guard engine === self.engine else { return }
        let stopped = self.isPlaying && !isPlaying
        self.isPlaying = isPlaying
        // Playing again, whoever started it (the Picture in Picture window drives the native player itself): a new pass, and no longer paused.
        if isPlaying { reachedEnd = false; pausedByViewer = false }
        // Paused (by the viewer, the system or the Mac's sleep): keep the place, in case Reel never gets to close the file.
        if isPlaying { noteSource(.playing) } else if stopped, !isScrubbing { noteSource(.paused) }
        if stopped, !isScrubbing { saveResumePoint() }
        if stopped, !pausedByViewer, !reachedEnd { stoppedByItselfAt = Date() }
        projection.wake()
        if !isPlaying { cancelPreparedScheduleIfPaused(engine) }
        if isPlaying { scheduleHide() } else { controlsVisible = true }
        NowPlayingController.shared.update(for: self)
    }

    /// The Chromecast or TV this window is sending to, if it is.
    var receiverName: String? {
        if streamState.cast.isActive { return streamState.cast.deviceName }
        return streamState.dlna.isActive ? streamState.dlna.deviceName : nil
    }

    func engineDidReachEnd(_ engine: PlaybackEngine) {
        guard engine === self.engine, let url else { return }
        // The knob is still held at the right edge: nothing moves on under the drag; `endScrub` decides.
        if isScrubbing { endedWhileScrubbing = true; cancelPreparedTrack(); return }
        awaitedPlace = nil
        if networkEndedUnexpectedly() { return }
        RecordingRegistry.shared.noteReachedEnd(self)
        let handOver = discDepartureAtEnd
        // A title that hands over to another title, or a disc that went to its menu before anything played, is followed. A title that
        // ends by going back to the menu has ended: a stop, a loop or the next file comes first.
        if let handOver, handOver != .menu || currentTime < 1 { openingByItself { follow(handOver) }; return }
        if !url.isFileURL { PodcastStore.shared.markFinished(streamURL: url) }
        // A download that stopped coming, before everything that takes this for the end: a sleep timer and Stop After Current stop here anyway, and
        // go on waiting for the real end. (A loop or Repeat One would start over; Stop After Current and the timer do not.)
        let stopsHere = SleepTimer.shared.waitsForEnd(of: self) || stopsAfterCurrent
        if let hybrid = engine as? HybridEngine, hybrid.lacksTheRest(at: currentTime), stopsHere || !loopEnabled && playlist.repeatMode != .one {
            // An A–B loop whose B is where the download stands wraps there.
            if !stopsHere, handleLoopAtEnd() { cancelPreparedTrack(); return }
            SleepTimer.shared.videoStandsStill(in: self)
            // Not the end of the film: its place is kept, nothing else opens, and Play goes on from there.
            hybrid.readsOnAtPlay = true
            cancelPreparedTrack()
            isPlaying = false
            controlsVisible = true
            saveResumePoint()
            flash(symbol: "hourglass", text: "The rest of this file has not arrived yet", duration: 4)
            return
        }
        // "End of Current Video" on the sleep timer: stop here, no loop and no next file.
        if SleepTimer.shared.videoDidEnd(in: self) {
            cancelPreparedTrack()
            reachedEnd = true
            preferences.savePosition(nil, for: url)
            noteSource(.ended)
            isPlaying = false
            controlsVisible = true
            return
        }
        // "Stop After Current" in the playlist: stop here once, no loop and no next file.
        if stopAfterCurrentDidEnd() {
            cancelPreparedTrack()
            reachedEnd = true
            preferences.savePosition(nil, for: url)
            noteSource(.ended)
            isPlaying = false
            controlsVisible = true
            return
        }
        if handleLoopAtEnd() { cancelPreparedTrack(); return }
        reachedEnd = true
        preferences.savePosition(nil, for: url)
        LibraryHistory.shared.noteFinished(url)
        noteSource(.ended)
        if adoptPreparedAtEnd() { return }
        if loopEnabled {
            reachedEnd = false   // a new pass: Play must go on from the place it is at, and that place is kept
            engine.seek(to: 0)
            noteSource(.moved(0))
            engine.play()
        } else if playlist.repeatMode == .one || (playlist.repeatMode == .all && playlist.count == 1) {
            reachedEnd = false
            engine.seek(to: 0)
            noteSource(.moved(0))
            engine.play()
        } else if let receiver = receiverName {
            // Opening the next file here would end the stream the Chromecast or TV is still playing from: the window waits on its last picture
            // (the Chromecast goes on through the playlist by itself), and nothing that ends playback (quit, sleep) runs.
            isPlaying = false
            controlsVisible = true
            flash(symbol: "tv", text: "Waiting here while \(receiver) plays", duration: 4)
        } else if playlist.continuesAutomatically, preferences.autoAdvance, playlist.hasNext {
            if !openingByItself({ stepInPlaylist(forward: true) }) {
                isPlaying = false
                controlsVisible = true
            }
        } else if let handOver, launchSession?.options.playAndExit != true, !EndOfPlaylistAction.shared.isChosen {
            openingByItself { follow(handOver) }   // nothing is waiting: the disc's menu, as on a player
        } else {
            isPlaying = false
            controlsVisible = true
            launchSession?.playbackDidFinish(in: self)
            EndOfPlaylistAction.shared.playlistDidEnd(in: self)
        }
    }

    /// The native engine is playing and the viewer turned the picture adjustments on: the same file continues in the extended engine, which has the
    /// GPU stage, from the same place (tracks and the paused or playing state carry over, as in the fallback below).
    func switchToExtendedEngineForPicture() {
        guard engineKind == .native, let engine, let info else { return }
        let wasPlaying = isPlaying || pendingPlay
        let position = engine.currentTime
        carryTrackPicksToNextEngine()
        shutdownEngine(savePosition: false)
        pendingPlay = wasPlaying
        if position > 0.05 { fallbackSeek = position }
        startEngine(kind: .extended, info: info)
    }

    func engine(_ engine: PlaybackEngine, didFail error: Error) {
        guard engine === self.engine else { return }
        // (Not for a drive that is gone: the other engine cannot read the file either, and that would count as a file that does not open.)
        if engineKind == .native, !triedExtendedFallback, !ResilienceWording.isDriveGone(error), let info {
            // AVFoundation refused; FFmpeg usually knows what to do with it.
            triedExtendedFallback = true
            let wasPlaying = pendingPlay || isPlaying || (error as NSError).userInfo[NativeEngine.playWantedKey] as? Bool == true
            // A jump that was still on its way counts: the player's clock reads the old place until it lands.
            // (A knob still held on the timeline says where the viewer is going.)
            let position = isScrubbing ? scrubTime : (engine as? NativeEngine)?.wantedTime ?? engine.currentTime
            carryTrackPicksToNextEngine()
            if position > 0.05 { currentTime = position }   // the place that is saved is the one the film goes on at
            shutdownEngine(savePosition: true)   // the other engine may not be able to read it either
            pendingPlay = wasPlaying
            // The replacement picks up where AVFoundation stopped (when that was a real way in).
            if position > 0.05 { fallbackSeek = position }
            startEngine(kind: .extended, info: info)
            return
        }
        let neverStarted = status != .ready
        // (A knob still held on the timeline says where the viewer is going.)
        if !neverStarted { keepLostPlace(isScrubbing ? scrubTime : currentTime); noteSource(.failed(isScrubbing ? scrubTime : currentTime)) }
        if networkPlaybackFailed(error) { return }
        // The place is kept: a drive that went away comes back, and closing a failed window saves nothing.
        saveResumePoint()
        status = .failed(error.localizedDescription)
        // A source that is gone ends its stream and cast; when only a part went, the rest goes on being sent.
        var partOnly = false
        if case .partLost = error as? LiveError { partOnly = true }
        if live != nil, !partOnly { streamState.sourceFailed(error.localizedDescription) }
        isPlaying = false
        controlsVisible = true
        // A file that never got going is skipped like one that could not be probed; one that failed while playing keeps its card.
        if neverStarted { failedToOpen(error.localizedDescription) }
        // (Also after a Try Again that came too early.)
        if neverStarted ? networkPlayback.resumeAt != nil : ResilienceWording.isDriveGone(error) { waitForLostDrive() }
    }

    /// The captions the viewer chose have not been found again yet: nothing shows, and that is not their pick.
    private var awaitsCarriedCaptions: Bool { selectedEmbeddedSubtitleID == nil && carriedSubtitleChoice?.id?.hasPrefix("cc:") == true }

    /// The new engine starts from its own defaults; what the viewer picked on this one (and what the language preference chose)
    /// is decided again once the new engine lists its tracks.
    private func carryTrackPicksToNextEngine() {
        // (One that is still being carried, because the engine in between never got going, stays as it is.)
        func pick(_ id: String?, audio: Bool) -> TrackChoice {
            let cands = candidates(audio: audio)
            var choice = TrackMatching.choice(for: id, in: cands)
            choice.place = cands.first { $0.id == id }?.place
            return choice
        }
        if userPickedAudio, audioChoicesApplied || carriedAudioChoice == nil, let id = selectedAudioTrackID { carriedAudioChoice = pick(id, audio: true) }
        if activeExternalSubtitleID != nil {
            carriedSubtitleChoice = nil
        } else if userPickedSubtitle, subtitleChoicesApplied || carriedSubtitleChoice == nil, !awaitsCarriedCaptions {
            carriedSubtitleChoice = pick(selectedEmbeddedSubtitleID, audio: false)
        }
        if let id = second.menuID, !id.hasPrefix("ext:"), second.carried == nil { second.carried = pick(id, audio: false) }
        audioChoicesApplied = false
        subtitleChoicesApplied = false
    }

    /// The engine now plays other streams (another program, another video track): the track lists are new, so the remembered picks and language
    /// preferences are applied to them again, and `info` follows what the engine plays.
    func streamsDidChange(resetChoices: Bool) {
        if let updated = engine?.info { info = updated }
        if resetChoices {
            userPickedAudio = false
            userPickedSubtitle = false
            audioChoicesApplied = false
            subtitleChoicesApplied = false
            subtitleChosenByPreference = false
            subtitleWhy = nil
        }
        refreshTracks()
        if resetChoices { applyTrackChoices(final: true) }
    }

    func engineTracksDidChange(_ engine: PlaybackEngine) {
        guard engine === self.engine else { return }
        refreshTracks()
        applyTrackChoices(final: (engine as? NativeEngine)?.tracksAreKnown ?? false)
        applyLateCaptionChoice()
    }

    /// Closed captions are found a moment after the file opens, when the other choices have already been made: a caption channel the viewer chose
    /// for this file before (and nothing else since) comes back as soon as it is listed.
    private func applyLateCaptionChoice() {
        guard !userPickedSubtitle || carriedSubtitleChoice != nil, activeExternalSubtitleID == nil, selectedEmbeddedSubtitleID == nil,
              let choice = carriedSubtitleChoice ?? rememberedForFile?.subtitle, choice.kind == .track, let id = choice.id, id.hasPrefix("cc:"),
              embeddedSubtitleTracks.contains(where: { $0.id == id }) else { return }
        setSubtitleTrack(id, announce: false)
        refreshTracks()
    }
}

extension PlayerModel {
    /// View ▸ Actual Size, Half Size, Double Size and Fit to Screen.
    var canUseSizeCommands: Bool { canResizeWindow && !isMiniPlayer }
}
