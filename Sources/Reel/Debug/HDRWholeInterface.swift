import AppKit
import CoreGraphics
import SwiftUI

/// The player's own interface views, rendered off screen with sample content, so `--hdr-ui-report` and the tests can read
/// back how bright every part really draws (see `HDRInterfaceProbe`). Nothing here touches a window or the real settings.
@MainActor
enum HDRWholeInterface {
    struct Scene {
        let name: String
        let size: CGSize
        let make: @MainActor (PlayerModel) -> AnyView
        /// Why part of the scene stays at SDR white even though nothing in it is skipped (shown in the report).
        var note: String?
        /// The least share of near-white pixels that must be boosted when `note` is set (default 0.8). A panel full of system sliders has less.
        var minimumShare: Double?
    }

    /// An off-screen render draws the system's own controls (a slider's thumb, the bordered and glass buttons) only after AppKit's text machinery has
    /// been used once in the process (a window's shared field editor); before that they are simply missing from the picture. Without this, the readings of
    /// the Control bar and the Welcome view depended on whether anything else had touched AppKit earlier in the same process (the tests run many classes
    /// in one process, `--hdr-ui-report` runs in an app that has windows). Every reading now starts from the state a real window is in.
    private static let appKitIsInUse: Void = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 40), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 10, y: 8, width: 100, height: 24))
        window.contentView?.addSubview(field)
        _ = window.fieldEditor(true, for: field)
    }()

    /// A model with a title, chapters, readouts and a timeline position, but no engine and no file.
    static func sampleModel() -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.chapters = [ChapterInfo(start: 0, end: 200, title: "Opening"), ChapterInfo(start: 200, end: 420, title: "The Heist"),
                          ChapterInfo(start: 420, end: 600, title: "Aftermath")]
        var stats = PlaybackStatistics(engine: .extended)
        stats.videoCodec = "HEVC (Main 10) · 3840×2160 · 23.98 fps"
        stats.decoder = "VideoToolbox (hardware)"
        stats.hardwareDecoding = true
        stats.pixelFormat = "x420"
        stats.framesDelivered = 1234
        stats.deliveryRate = 23.98
        stats.droppedFrames = 0
        stats.audioCodec = "E-AC-3 · 5.1"
        stats.bitRate = "18.4 Mbit/s"
        model.showSampleReadouts(statistics: stats, system: SystemMonitor.Sample(processCPU: 42, systemCPU: 11, gpuUtilization: 23, memoryFootprint: 600_000_000), time: 213, duration: 600)
        model.abLoop = ABLoop(a: 120, b: 300)
        model.bookmarks = [Bookmark(time: 90, name: "The Heist begins"), Bookmark(time: 450, name: nil)]
        model.playlist = .explicit([URL(fileURLWithPath: "/tmp/Episode 1.mkv"), URL(fileURLWithPath: "/tmp/Episode 2.mkv")])
        return model
    }

    /// Every part of the player interface, one scene each. Subtitles, video and picture content are not here on purpose.
    static var scenes: [Scene] {
        [
            Scene(name: "Control bar", size: CGSize(width: 900, height: 110), make: { AnyView(ControlsOverlay(model: $0).padding(10)) },
                  note: "the volume slider's thumb is drawn by the system", minimumShare: 0.85),
            Scene(name: "Timeline with hover preview", size: CGSize(width: 700, height: 120)) {
                $0.pinnedHoverFraction = 0.4
                return AnyView(Scrubber(model: $0).frame(height: 22).padding(.horizontal, 30).padding(.top, 60))
            },
            Scene(name: "Statistics overlay", size: CGSize(width: 520, height: 420)) { AnyView(StatisticsOverlay(model: $0).padding(10)) },
            Scene(name: "Playlist panel (empty)", size: CGSize(width: 340, height: 296)) { _ in
                AnyView(PlaylistPanel(model: PlayerModel(preferences: Preferences(defaults: MemoryDefaults())), drawsSearchAsText: true).frame(width: PlaylistPanel.width, height: 276).padding(5))
            },
            Scene(name: "Transcript panel", size: CGSize(width: 340, height: 360)) { _ in
                let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
                let track = SubtitleTrack()
                track.add([SubtitleCue(start: 12, end: 15, text: "Reel plays everything."), SubtitleCue(start: 16, end: 19, text: "Second line across two rows, which is long enough to be cut after the second one."),
                           SubtitleCue(start: 21, end: 23, text: "今日は天気がいいですね"), SubtitleCue(start: 24, end: 26, text: "مرحبا بالعالم")])
                model.transcript.refresh(track: track, reason: nil, time: 17)
                model.transcript.select(1)
                model.transcript.query = "line"
                return AnyView(TranscriptPanelView(model: model, panel: model.transcript, drawsSearchAsText: true).frame(width: PlaylistPanel.width, height: 340).padding(5))
            },
            Scene(name: "Playlist rows", size: CGSize(width: 340, height: 160)) { _ in
                AnyView(VStack(spacing: 0) {
                    PlaylistRow(url: URL(fileURLWithPath: "/tmp/Episode 1.mkv"), isCurrent: true, isPlaying: true, isSelected: false, liveDuration: 600)
                    PlaylistRow(url: URL(fileURLWithPath: "/tmp/Episode 2.mkv"), isCurrent: false, isPlaying: false, isSelected: false)
                }.padding(.horizontal, 8))
            },
            Scene(name: "Welcome view", size: CGSize(width: 700, height: 420), make: { AnyView(WelcomeView(model: $0)) },
                  note: "the two buttons are glass buttons drawn by the system", minimumShare: 0.9),
            Scene(name: "Center message (volume)", size: CGSize(width: 220, height: 90)) { _ in
                AnyView(HUDView(message: PlayerModel.HUDMessage(symbol: "speaker.wave.2.fill", text: "75%")).padding(14))
            },
            Scene(name: "Projection compass", size: CGSize(width: 90, height: 90)) { _ in
                AnyView(ProjectionCompass(look: ProjectionLook(yaw: 0.7, pitch: 0.2, fov: ProjectionLook.defaultFOV)).padding(20))
            },
            Scene(name: "Center message (play)", size: CGSize(width: 140, height: 90)) { _ in
                AnyView(HUDView(message: PlayerModel.HUDMessage(symbol: "play.fill", text: nil)).padding(14))
            },
            Scene(name: "Error card", size: CGSize(width: 520, height: 220)) { _ in
                AnyView(FailureCard(message: "The file is damaged or is not a video.", fileName: "Holiday.mkv"))
            },
            Scene(name: "Audio artwork", size: CGSize(width: 420, height: 300)) { AnyView(AudioArtwork(model: $0)) },
            Scene(name: "Equalizer panel", size: EqualizerView.size, make: { model in
                model.preferences.audio.choose(.rock)
                return AnyView(EqualizerView(audio: model.preferences.audio))
            }, note: "the switch, the preset pop-up and the two buttons are drawn by the system"),
            Scene(name: "Music Now Playing", size: CGSize(width: 640, height: 400)) { model in
                model.music.tags = MusicTags(["title": "Blue Hour on the Harbor", "artist": "Marlowe Quartet", "album": "Northern Lights, Vol. 2", "track": "3/9", "date": "2024"])
                if let cover = sampleCover() { model.music.art = CoverArt.Art(image: cover, source: "sample", originalSize: CGSize(width: 64, height: 64)); model.music.backdrop = ArtBackdrop.make(from: cover) }
                model.music.lyrics = Lyrics.parse("[00:05.00]The harbor lights come on one by one\n[00:09.00]Water holds the last of the sun\n[00:13.00]We walk the pier until the day is done")
                model.music.showsLyrics = true
                return AnyView(AudioArtwork(model: model))
            },
            Scene(name: "Sync Subtitles sheet", size: CGSize(width: 500, height: 290), make: { model in
                model.subtitleSync.phase = .finished
                model.subtitleSync.message = "Subtitles were 2.4 seconds late and ran 4% fast."
                model.subtitleSync.result = SubtitleSyncResult(method: .words, offset: 2.4, rate: 25.0 / 23.976, snappedRatio: "25/23.976", anchors: 61, inliers: 58, windowsHeard: 3, windowsAgreeing: 3,
                                                               medianResidual: 0.04, piecewise: false, confidence: .high, verdict: .apply)
                model.subtitleSync.applied = AppliedSubtitleSync(key: "sample", offset: 2.4, rate: 25.0 / 23.976, method: .words, snappedRatio: "25/23.976", previousShift: 0, previousRate: 1)
                return AnyView(SyncSubtitlesSheet(model: model).padding(10))
            }, note: "the language pop-up and the two buttons are drawn by the system"),
            Scene(name: "Find Subtitles Online sheet", size: CGSize(width: 580, height: 450), make: { model in
                model.online.phase = .consent
                model.online.query = OnlineSubtitleQuery(movieHash: "8e245d9679d31e12", title: "Sample", year: 2019)
                model.online.fileSize = 734_003_200
                return AnyView(SubtitleSearchSheet(model: model).padding(10))
            }, note: "the language pop-up and the buttons are drawn by the system"),
            Scene(name: "Go to Time sheet", size: CGSize(width: 380, height: 180), make: { AnyView(GoToTimeSheet(model: $0).padding(10)) },
                  note: "the text field and the two buttons are drawn by the system"),
            Scene(name: "Add Bookmark sheet", size: CGSize(width: 380, height: 180), make: { AnyView(BookmarkNameSheet(model: $0, offersName: false).padding(10).environment(\.controlActiveState, .inactive).disabled(true)) },
                  note: "the text field and the two buttons are drawn by the system"),
            Scene(name: "Video Adjustments panel", size: VideoAdjustmentsView.size, make: { model in
                model.look.picture.brightness = 0.1
                model.look.picture.saturation = 1.2
                model.look.picture.sharpen = 0.4
                return AnyView(VideoAdjustmentsView(model: model))
            }, note: "the switch, the eight slider thumbs, the checkbox and the two buttons are drawn by the system, so about half the near-white area is theirs", minimumShare: 0.4),
            Scene(name: "DVD menu buttons", size: CGSize(width: 420, height: 240)) { _ in
                AnyView(DiscMenuOverlay(state: DVDMenuState(inMenu: true, buttons: [DVDButtonRect(x0: 100, y0: 180, x1: 340, y1: 260, number: 1), DVDButtonRect(x0: 380, y0: 180, x1: 620, y1: 260, number: 2)], selected: 1,
                                                            selectColor: DVDButtonColor(red: 1, green: 1, blue: 1, alpha: 1), actionColor: DVDButtonColor(red: 1, green: 0.8, blue: 0, alpha: 1)),
                                        pictureRect: CGRect(x: 0, y: 0, width: 420, height: 240), select: { _ in }, activate: { _ in }).background(Color.black))
            },
            Scene(name: "Drop target", size: CGSize(width: 420, height: 240)) { _ in AnyView(DropTargetOverlay()) },
            Scene(name: "Live pills", size: CGSize(width: 300, height: 90)) { _ in
                AnyView(HStack(spacing: 10) { LivePill(isRunning: true); LivePill(isRunning: false) }.padding(14))
            },
            Scene(name: "Live source failure", size: CGSize(width: 520, height: 240)) { _ in
                AnyView(LiveFailureCard(message: LiveError.denied(.camera).errorDescription ?? "", title: "FaceTime HD Camera", settingsKind: .camera))
            },
            Scene(name: "Open Capture Device sheet", size: CGSize(width: 500, height: 392), make: { model in
                AnyView(CaptureDeviceSheet(model: model, catalog: FakeDeviceCatalog.sample).padding(10).environment(\.controlActiveState, .inactive).disabled(true))
            }, note: "the pop-up menus and the buttons are drawn by the system"),
            Scene(name: "Stream to Network sheet", size: CGSize(width: 480, height: 590), make: { model in
                model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "192.168.1.20", isLoopback: false)]
                model.streamState.selectedAddress = "192.168.1.20"
                return AnyView(StreamToNetworkSheet(model: model).padding(10).environment(\.controlActiveState, .inactive).disabled(true))
            }, note: "the pop-up menus and the buttons are drawn by the system"),
            Scene(name: "Stream sheet (TV tab)", size: CGSize(width: 480, height: 590), make: { model in
                model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "192.168.1.20", isLoopback: false)]
                model.streamState.selectedAddress = "192.168.1.20"
                model.streamState.sheetMode = .dlna
                return AnyView(StreamToNetworkSheet(model: model).padding(10).environment(\.controlActiveState, .inactive).disabled(true))
            }, note: "the pop-up menus and the buttons are drawn by the system"),
            // A live stream with a rewind buffer: the LIVE button at the newest picture and 90 seconds behind it, in the control bar and on its own.
            Scene(name: "Live edge button", size: CGSize(width: 260, height: 60)) { model in
                let behind = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
                model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 213)
                behind.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 303)
                behind.showSampleReadouts(statistics: PlaybackStatistics(engine: .extended), system: SystemMonitor.Sample(processCPU: 0, systemCPU: 0, gpuUtilization: 0, memoryFootprint: 0), time: 213, duration: 600)
                return AnyView(HStack(spacing: 16) { LiveEdgeLabel(model: model); LiveEdgeLabel(model: behind) }.padding(14))
            },
            Scene(name: "Control bar (live)", size: CGSize(width: 900, height: 110), make: { model in
                model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 213)
                return AnyView(ControlsOverlay(model: model).padding(10))
            }, note: "the volume slider's thumb is drawn by the system", minimumShare: 0.85),
            Scene(name: "Control bar (Mini width)", size: CGSize(width: 260, height: 110), make: { AnyView(ControlsOverlay(model: $0).padding(10)) },
                  note: "the volume slider's thumb is drawn by the system; at this width the controls crowd together", minimumShare: 0.65),
            Scene(name: "End of playlist notice", size: CGSize(width: 420, height: 80), make: { _ in AnyView(EndActionPill().padding(14)) }, note: "the glass behind the notice is drawn by the system"),
            // The other windows (Library, log, Keyboard Shortcuts and its editor). ImageRenderer cannot draw a window's scrolling lists, search fields and
            // pop-ups, so each scene is the window's own rows and strips laid out in a plain stack, with sample content and private storage.
            Scene(name: "Library cells", size: CGSize(width: 620, height: 190)) { _ in
                let model = SampleWindows.libraryModelNow()
                let items = Array(model.groups.flatMap(\.items).prefix(3))
                model.selection = Set(items.prefix(1).map(\.id))      // one cell selected: its white outline is the brightest mark
                return AnyView(HStack(alignment: .top, spacing: 12) { ForEach(items) { LibraryCell(item: $0, model: model).frame(width: 168) } }.padding(12))
            },
            Scene(name: "Library list rows", size: CGSize(width: 900, height: 150)) { _ in
                let model = SampleWindows.libraryModelNow()
                let items = Array(model.groups.flatMap(\.items).prefix(3))
                model.selection = Set(items.prefix(1).map(\.id))
                return AnyView(VStack(spacing: 0) {
                    LibraryListHeader(model: model)
                    ForEach(items) { LibraryListRow(item: $0, model: model) }
                }.frame(width: 900).padding(8))
            },
            Scene(name: "Log lines", size: CGSize(width: 820, height: 190)) { _ in
                let model = SampleWindows.logModel()
                return AnyView(VStack(alignment: .leading, spacing: 2) { ForEach(model.lines) { LogLineView(line: $0, level: model.level) } }.padding(10))
            },
            Scene(name: "Keyboard Shortcuts rows", size: CGSize(width: 560, height: 230)) { _ in
                AnyView(VStack(spacing: 0) { ForEach(Array(SampleWindows.shortcutRows().prefix(6))) { ShortcutRowView(row: $0).frame(height: KeyboardShortcutsView.rowHeight) } })
            },
            Scene(name: "Shortcut editor rows", size: CGSize(width: 560, height: 290)) { _ in
                let editor = SampleWindows.shortcutEditor()
                return AnyView(VStack(spacing: 0) {
                    ForEach(Array(editor.shortcuts.prefix(6))) { ShortcutEditorRow(editor: editor, entry: $0).frame(height: KeyboardShortcutsView.rowHeight) }
                    ShortcutEditorStrip(editor: editor).frame(height: ShortcutEditorStrip.height)
                })
            },
            Scene(name: "Shortcut editor (recording)", size: CGSize(width: 560, height: 120)) { _ in
                let editor = SampleWindows.shortcutEditor(.recording)
                return AnyView(VStack(spacing: 0) {
                    ForEach(Array(editor.shortcuts.filter { $0.id == editor.recordingID })) { ShortcutEditorRow(editor: editor, entry: $0).frame(height: KeyboardShortcutsView.rowHeight) }
                    ShortcutEditorStrip(editor: editor).frame(height: ShortcutEditorStrip.height)
                })
            },
            Scene(name: "Shortcut editor (conflict)", size: CGSize(width: 560, height: 130), make: { _ in
                let editor = SampleWindows.shortcutEditor(.conflict)
                let rows = [editor.pending?.target, editor.pending?.other].compactMap { $0 }
                return AnyView(VStack(spacing: 0) {
                    ForEach(rows) { ShortcutEditorRow(editor: editor, entry: $0).frame(height: KeyboardShortcutsView.rowHeight) }
                    ShortcutEditorStrip(editor: editor).frame(height: ShortcutEditorStrip.height)
                })
            }, note: "the Replace and Cancel buttons are drawn by the system"),
        ]
    }

    /// A small two-color gradient standing in for album art.
    private static func sampleCover() -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: [CGColor(red: 0.1, green: 0.45, blue: 0.8, alpha: 1), CGColor(red: 0.9, green: 0.35, blue: 0.4, alpha: 1)] as CFArray, locations: [0, 1])
        else { return nil }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 64, y: 64), options: [])
        return context.makeImage()
    }

    /// The window state the interface is in at Maximum on a display with `headroom`.
    static func maximum(headroom: Double) -> HDRInterface {
        HDRInterface.resolve(strength: .maximum, displayHeadroom: headroom, a11y: ReelA11y(), lowPowerMode: false)
    }

    struct Reading {
        let name: String
        /// The brightest pixel with the interface off, and on.
        let offPeak: Double
        let onPeak: Double
        /// Pixels that are near white with the interface off, and how many of those are above SDR white with it on.
        let nearWhite: Int
        let boosted: Int
        var share: Double { nearWhite == 0 ? 0 : Double(boosted) / Double(nearWhite) }
    }

    static let nearWhite: Float = 0.7
    static let aboveWhite: Float = 1.05

    /// Renders `scene` with the interface off and with `hdr`, and compares the two pixel by pixel.
    static func read(_ scene: Scene, hdr: HDRInterface) -> Reading? {
        _ = appKitIsInUse
        let model = sampleModel()
        let view = scene.make(model)
        guard let off = HDRInterfaceProbe.pixelPeaks(of: view, size: scene.size, hdr: .off),
              let on = HDRInterfaceProbe.pixelPeaks(of: view, size: scene.size, hdr: hdr),
              off.peaks.count == on.peaks.count else { return nil }
        var near = 0, boosted = 0
        // Near white means every channel is (a white or gray mark, not a colored one); the same pixel must have every channel above SDR white.
        for i in 0..<off.floors.count where off.floors[i] >= nearWhite {
            near += 1
            if on.floors[i] >= aboveWhite { boosted += 1 }
        }
        return Reading(name: scene.name, offPeak: Double(off.peaks.max() ?? 0), onPeak: Double(on.peaks.max() ?? 0), nearWhite: near, boosted: boosted)
    }

    static func reportLines(headroom: Double) -> [String] {
        let hdr = maximum(headroom: headroom)
        var lines = ["Whole interface · Maximum on a simulated \(String(format: "%.0f×", headroom)) display (interface peak \(String(format: "%.2f×", hdr.peak)) SDR white)",
                     "  Each view is drawn off screen twice, with the interface off and on. \"Near white\" = a pixel with every channel at or above \(nearWhite) of SDR white with it off;",
                     "  \"above white\" = that same pixel with every channel at or above \(aboveWhite) with it on."]
        for scene in scenes {
            guard let r = read(scene, hdr: hdr) else { lines.append("  \(scene.name): could not render"); continue }
            lines.append("  \(scene.name.padding(toLength: 30, withPad: " ", startingAt: 0)) rendered peak \(String(format: "%5.2f", r.onPeak)) (off: \(String(format: "%.2f", r.offPeak))) · near-white pixels now above SDR white: \(r.boosted) of \(r.nearWhite) (\(String(format: "%.1f%%", r.share * 100)))" + (scene.note.map { " [\($0)]" } ?? ""))
        }
        lines.append("  Not in this list on purpose: subtitles, video, hover-preview pictures, thumbnails, the HDR test pattern, menus and the title bar.")
        lines.append("")
        return lines
    }
}
