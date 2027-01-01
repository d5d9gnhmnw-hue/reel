import SwiftUI

struct SettingsView: View {
    enum Pane: String, CaseIterable {
        case playback, window, gestures, audio, music, video, subtitles, style, network, online, export, plex

        static var allCases: [Pane] {
            let all: [Pane] = [.playback, .window, .gestures, .audio, .music, .video, .subtitles, .style, .network, .online, .export]
            return PlexFeature.isShown ? all + [.plex] : all
        }

        var title: String {
            switch self {
            case .playback: "Playback"
            case .window: "Window and Controls"
            case .gestures: "Gestures"
            case .audio: "Audio"
            case .music: "Music"
            case .video: "Video"
            case .subtitles: "Subtitles"
            case .style: "Subtitle Style"
            case .network: "Network"
            case .online: "Online Subtitles"
            case .export: "Convert and Record"
            case .plex: PlexFeature.name
            }
        }

        var symbol: String {
            switch self {
            case .playback: "play.circle"
            case .window: "macwindow"
            case .gestures: "hand.draw"
            case .audio: "speaker.wave.2"
            case .music: "music.note"
            case .video: "slider.horizontal.3"
            case .subtitles: "captions.bubble"
            case .style: "textformat"
            case .network: "externaldrive.connected.to.line.below"
            case .online: "magnifyingglass"
            case .export: "square.and.arrow.up"
            case .plex: "play.rectangle.on.rectangle"
            }
        }
    }

    /// Tall enough for the longest pane; the snapshot gate and GestureRouterTests.testEverySettingsTabFitsItsWindow check that every pane fits without scrolling.
    static let height: CGFloat = 755
    /// The sidebar and the pane beside it. Eleven panes do not fit a row of tabs, so the window lists them in a sidebar, grouped by what they are for.
    static let sidebarWidth: CGFloat = 210
    static let paneWidth: CGFloat = 600
    static let width: CGFloat = sidebarWidth + paneWidth

    @Bindable private var prefs = Preferences.shared
    @Bindable private var second = SecondSubtitleSettings.shared
    @State private var pane: Pane

    /// Told when the viewer picks another pane, so the window can open on it next time.
    private let onPaneChange: (Pane) -> Void

    /// `pane` lets the snapshot gate open each pane; the app opens the one used last (`SettingsWindow`).
    init(pane: Pane = .playback, onPaneChange: @escaping (Pane) -> Void = { _ in }) {
        _pane = State(initialValue: pane)
        self.onPaneChange = onPaneChange
    }

    /// The sidebar's groups, in order. Every pane is in exactly one (a test checks).
    static var groups: [(title: String, panes: [Pane])] { [
        ("General", [.playback, .window, .gestures]),
        ("Picture and Sound", [.video, .audio, .music]),
        ("Subtitles", [.subtitles, .style, .online]),
        ("Files and Network", [.export, .network] + (PlexFeature.isShown ? [.plex] : [])),
    ] }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { pane }, set: { if let new = $0 { pane = new } })) {
                ForEach(Self.groups, id: \.title) { group in
                    Section {
                        ForEach(group.panes, id: \.self) { item in
                            HDRSidebarLabel(title: item.title, symbol: item.symbol)
                                .tag(item)
                                .accessibilityLabel(item.title)
                        }
                    } header: {
                        Text(group.title).hdrControl(inLightWindows: false)
                    }
                }
            }
            .accessibilityLabel("Settings sections")
            // The sidebar stays: System Settings has no button to hide it.
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(Self.sidebarWidth)
        } detail: {
            detail
                .navigationSplitViewColumnWidth(Self.paneWidth)
                .navigationTitle(pane.title)
                // Nothing but space: it gives the window its unified toolbar, where the pane's title stands as in System Settings.
                .toolbar { ToolbarSpacer(.flexible) }
        }
        // As tall as the window, which is `height` unless the screen is smaller; the panes and the sidebar scroll then.
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .onChange(of: pane) { _, now in onPaneChange(now) }
        .onChange(of: prefs.showStatistics) { _, on in WindowManager.shared.applyShowStatistics(on) }
        .onChange(of: prefs.nightMode) { _, _ in WindowManager.shared.applyAudioEnhancement() }
        .onChange(of: prefs.dialogueBoost) { _, _ in WindowManager.shared.applyAudioEnhancement() }
    }

    @ViewBuilder private var detail: some View {
        switch pane {
        case .playback: playback
        case .window: window
        case .gestures: gestures
        case .audio: audioPane
        case .music: musicPane
        case .video: video
        case .subtitles: subtitles
        case .style: style
        case .online: Form { OnlineSubtitlesSettingsSection() }.formStyle(.grouped)
        case .export: ExportSettingsPane()
        case .network: NetworkSettingsPane()
        case .plex: PlexSettingsPane()
        }
    }

    private var playback: some View {
        Form {
            Section(header: Text("Resuming").hdrControl(words: true)) {
                labeledToggle("Resume where playback stopped", $prefs.resumePlayback)
                labeledToggle("Show unfinished videos on the welcome screen", $prefs.showContinueWatching)
                    .disabled(!prefs.resumePlayback)
            }
            Section {
                Picker("Skip interval", selection: $prefs.skipInterval) {
                    Text("5 seconds").tag(5.0)
                    Text("10 seconds").tag(10.0)
                    Text("15 seconds").tag(15.0)
                    Text("30 seconds").tag(30.0)
                }
                .hdrControl(words: true)
                .accessibilityLabel("Skip interval")
                labeledToggle("Skip intros and recaps automatically", $prefs.skipIntrosAutomatically)
                labeledToggle("Skip credits automatically", $prefs.skipCreditsAutomatically)
            } header: {
                Text("Skipping").hdrControl(words: true)
            } footer: {
                Text("Needs chapters named like an intro, recap or credits. A Watch Intro button stays for five seconds after a skip.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                labeledToggle("Play the next file when one ends", $prefs.autoAdvance)
                labeledToggle("Queue the following files from the same folder", $prefs.queueNextEpisodes)
                labeledToggle("Remember audio, subtitle and picture choices per video", $prefs.rememberTracks)
                labeledToggle("Carry audio, subtitle and picture choices to the next episode", $prefs.carrySeriesChoices)
                    .disabled(!prefs.rememberTracks)
                labeledToggle("Carry the playback speed too", $prefs.carrySeriesSpeed)
                    .disabled(!prefs.carrySeriesChoices || !prefs.rememberTracks)
            } header: {
                Text("Next Episode").hdrControl(words: true)
            } footer: {
                Text("A file with no choices of its own starts with your choices from the last episode in the same folder: audio and subtitles by language, delays and picture size. Files you chose for before keep their own.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section(header: Text("Discs").hdrControl(words: true)) {
                Picker("Open a DVD at", selection: $prefs.discStartsAtMenu) {
                    Text("Main Title").tag(false)
                    Text("Disc Menu").tag(true)
                }
                .hdrControl(words: true)
                .accessibilityLabel("Open a DVD at")
                .help("A DVD without a menu always plays its main title. A Blu-ray plays its main title.")
            }
        }
        .formStyle(.grouped)
    }

    private var window: some View {
        Form {
            Section(header: Text("Window").hdrControl(words: true)) {
                labeledToggle("Remember window size and position", $prefs.rememberWindow)
                labeledToggle("Open several files as one playlist", $prefs.openMultipleAsPlaylist)
                labeledToggle("Pause when the window is minimized", $prefs.pauseWhenMinimized)
                labeledToggle("Pause when the screen locks", $prefs.pauseWhenScreenLocks)
                    .help("Also when the screen is put to sleep or another user takes over the Mac. Music plays on.")
            }
            Section {
                labeledToggle("Show Playback Statistics (decoder, hardware use, CPU/GPU)", $prefs.showStatistics)
            } header: {
                Text("Statistics").hdrControl(words: true)
            } footer: {
                Text("View ▸ Show Playback Statistics shows what the display is delivering. HDR video always plays at the display's full brightness.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    LabeledContent("Interface HDR brightness") {
                        Picker("Interface HDR brightness", selection: $prefs.interfaceHDR) {
                            ForEach(InterfaceHDRStrength.allCases) { Text($0.label).tag($0) }
                        }
                        .hdrControl(words: true)
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 300)
                        .accessibilityLabel("Interface HDR brightness")
                    }
                    HDRDisplayLine()
                }
                LabeledContent("Hide controls after") {
                    Slider(value: $prefs.controlsHideDelay, in: 1...6, step: 0.5) {
                        Text("Hide controls after")
                    } minimumValueLabel: { Text("1 s") } maximumValueLabel: { Text("6 s") }
                        .hdrControl(words: true)
                        .labelsHidden()
                        .frame(width: 300)
                        .accessibilityValue("\(prefs.controlsHideDelay.formatted()) seconds")
                }
            } header: {
                Text("Interface").hdrControl(words: true)
            } footer: {
                Text("On an HDR display, Reel's whole interface is drawn brighter than white, in every window and at all times, at the level you choose. Subtitles, the video and the system's own menus are not affected.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    private var gestures: some View {
        Form {
            Section {
                labeledToggle(NonMenuShortcuts.Gesture.seek.settingsTitle, $prefs.gestureSeek)
                labeledToggle(NonMenuShortcuts.Gesture.volume.settingsTitle, $prefs.gestureVolume)
                labeledToggle(NonMenuShortcuts.Gesture.pinchZoom.settingsTitle, $prefs.gesturePinchZoom)
                labeledToggle(NonMenuShortcuts.Gesture.smartMagnify.settingsTitle, $prefs.gestureSmartMagnify)
                labeledToggle(NonMenuShortcuts.Gesture.swipePlaylist.settingsTitle, $prefs.gestureSwipePlaylist)
            } header: {
                Text("Trackpad and Mouse Wheel").hdrControl(words: true)
            } footer: {
                Text("Gestures work over the picture only, not over the control bar or a panel. The three-finger swipe needs \"Swipe between pages\" in System Settings ▸ Trackpad ▸ More Gestures. Every gesture also has a key or menu item; Help ▸ Keyboard Shortcuts lists them all.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    /// Equalizer, stereo mode, Normalize Volume, output device and pass-through: the same switches as Audio ▸ in the menu bar.
    private var musicPane: some View {
        Form {
            Section {
                MusicSettingsRows(music: MusicPreferences.shared)
            } footer: {
                Text("Songs join without a gap, or fade into each other. ReplayGain tags are used by Normalize Volume; Settings ▸ Audio says which kind.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    /// The downmix, Night Mode and Dialogue Boost switches and the preferred language sit in the Audio pane with the rest of the sound.
    private var audioPane: some View {
        AudioSettingsPane(audio: prefs.audio) {
            labeledToggle("Downmix surround audio to stereo", $prefs.downmixToStereo)
            labeledToggle("Night Mode (quiet parts come up, loud parts stay down)", $prefs.nightMode)
            labeledToggle("Dialogue Boost (center channel +5 dB, surround sound only)", $prefs.dialogueBoost)
        } language: {
            LabeledContent("Preferred audio language") {
                languagePicker("Preferred audio language", $prefs.preferredAudioLanguage, includesOff: false)
            }
        }
    }

    private var video: some View {
        Form {
            Section {
                labeledToggle("Use the Video Adjustments sliders for every video", $prefs.pictureForEveryVideo)
                    .onChange(of: prefs.pictureForEveryVideo) { _, on in
                        if !on { WindowManager.shared.controllers.forEach { $0.model.takeOwnPictureBack() } }
                        else if let front = WindowManager.shared.current, front.hasMedia { prefs.everyVideoPicture = front.look.picture }   // (with nothing open the last set comes back)
                    }
                Button("Forget All Saved Video Adjustments") { prefs.forgetAllVideoLooks() }
                    .accessibilityLabel("Forget all saved video adjustments")
            } header: {
                Text("Video Adjustments").hdrControl(words: true)
            } footer: {
                Text("Video ▸ Video Adjustments sets the picture. Reel remembers it, rotation, flips and crop for each video. With the first switch on, one set of sliders applies to every video. Adjusting moves a native-engine file to the extended engine.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                Picker("Engine", selection: $prefs.engineMode) {
                    ForEach(EngineSelector.Mode.allCases) { mode in Text(mode.label).tag(mode) }
                }
                .hdrControl(words: true)
                .pickerStyle(.radioGroup)
                labeledToggle("Hardware decoding (VideoToolbox) in the extended engine", $prefs.hardwareDecoding)
                labeledToggle("Use the macOS Dolby Vision decoder for MKV files", $prefs.systemDolbyVision)
            } header: {
                Text("Decoding").hdrControl(words: true)
            } footer: {
                Text("Automatic plays MP4 and MOV through AVFoundation, as QuickTime Player does, and decodes everything else (MKV, AVI, WebM, TS…) with FFmpeg. Dolby Vision profile 5 needs the native engine or, in MKV files, the macOS decoder. The decoder switches apply to files opened from now on.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    private var subtitles: some View {
        Form {
            Section {
                labeledToggle("Load matching subtitle files next to the video", $prefs.autoLoadSubtitles)
            } header: {
                Text("Subtitle Files").hdrControl(words: true)
            } footer: {
                Text("Generate, Translate and Sync are in the Subtitles menu. The style applies to text subtitles in both engines. The system may draw them in its own style instead: for films from a server, in Picture in Picture and on an Apple TV.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                LabeledContent("Preferred subtitle language") {
                    languagePicker("Preferred subtitle language", $prefs.preferredSubtitleLanguage, includesOff: true)
                }
                labeledToggle("Show forced subtitles when the sound is in that language", $prefs.forcedSubtitleRule)
                    .disabled(prefs.preferredSubtitleLanguage == "off")
                labeledToggle("Translate the next episode's subtitles the same way", $prefs.carrySeriesTranslation)
                    .disabled(!prefs.carrySeriesChoices || !prefs.rememberTracks)
                    .help("After you translate a track with Subtitles ▸ Translate Subtitles…, the next episode in the same folder is translated the same way if that language pair is on this Mac. Off: it starts with the original track.")
            } header: {
                Text("Languages").hdrControl(words: true)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Forced subtitles translate only foreign speech and signs. When the sound is in your language and the file has such a track, it is shown on its own; a choice you made for that video always wins.")
                    Text("Used when a video has no remembered choice. System default leaves the file's own defaults alone; Off never turns subtitles on by itself; only a forced track that the file itself starts with stays on.")
                }
                .foregroundStyle(.hdrSecondary)
            }
            Section {
                labeledToggle("Use the caption's own style", $prefs.captionOwnStyle)
                    .help("Closed captions can ask for colored, italic or underlined words. This shows them as sent; the size, position and background stay yours.")
                labeledToggle("Look for closed captions in streams", $prefs.captionsInStreams)
            } header: {
                Text("Closed Captions").hdrControl(words: true)
            } footer: {
                Text("Own style shows colored, italic and underlined words as the broadcaster sent them; size, position and background stay yours. Looking in a stream opens a second connection to the same address for the first seconds, to find out whether it carries captions. Off: captions are found only in files on this Mac.")
                    .foregroundStyle(.hdrSecondary)
            }
        }
        .formStyle(.grouped)
    }

    private var style: some View {
        Form {
            Section {
                SubtitlePreview(scale: prefs.subtitleScale, style: prefs.subtitleStyle)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                LabeledContent("Text size") {
                    Slider(value: $prefs.subtitleScale, in: 0.6...1.8, step: 0.1) {
                        Text("Text size")
                    } minimumValueLabel: { Text("A").font(.caption).accessibilityLabel("Smaller") } maximumValueLabel: { Text("A").font(.title3).accessibilityLabel("Larger") }
                        .hdrControl(words: true)
                        .labelsHidden()
                        .frame(width: 220)
                        .accessibilityValue("\(Int((prefs.subtitleScale * 100).rounded())) percent")
                }
                LabeledContent("Text color") {
                    HStack(spacing: 8) {
                        ForEach(SubtitleStyle.TextColor.allCases) { choice in
                            Button { prefs.subtitleTextColor = choice } label: {
                                Circle()
                                    .fill(.hdr(choice.color))
                                    .frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(.hdr(Color.secondary.opacity(0.5)), lineWidth: 0.5))
                                    .padding(3)
                                    .overlay(Circle().strokeBorder(.hdr(.accentColor), lineWidth: 2).opacity(prefs.subtitleTextColor == choice ? 1 : 0))
                            }
                            .buttonStyle(.plain)
                            .help(choice.label)
                            .accessibilityLabel("\(choice.label) text")
                            .accessibilityValue(prefs.subtitleTextColor == choice ? "selected" : "")
                            .accessibilityAddTraits(prefs.subtitleTextColor == choice ? [.isButton, .isSelected] : .isButton)
                        }
                    }
                }
                LabeledContent("Background") {
                    Picker("Background", selection: $prefs.subtitleBackground) {
                        ForEach(SubtitleStyle.Background.allCases) { Text($0.label).tag($0) }
                    }
                    .hdrControl(words: true)
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
                LabeledContent("Position") {
                    Slider(value: $prefs.subtitleBottomMargin, in: SubtitleStyle.marginRange, step: 0.01) {
                        Text("Position")
                    } minimumValueLabel: { Text("Low").font(.caption) } maximumValueLabel: { Text("High").font(.caption) }
                        .hdrControl(words: true)
                        .labelsHidden()
                        .frame(width: 220)
                        .accessibilityValue("\(Int((prefs.subtitleBottomMargin * 100).rounded())) percent from the bottom")
                }
                HStack {
                    Spacer()
                    Button("Reset Style") {
                        prefs.subtitleScale = 1
                        prefs.subtitleTextColor = .white   // HDR-exempt: the color of the subtitles, not of the interface
                        prefs.subtitleBackground = .box
                        prefs.subtitleBottomMargin = SubtitleStyle.defaultMargin
                    }
                    .disabled(prefs.subtitleScale == 1 && SubtitleStyle(textColor: prefs.subtitleTextColor, background: prefs.subtitleBackground, bottomMargin: prefs.subtitleBottomMargin) == SubtitleStyle())
                }
            }
            secondTrackSection
        }
        .formStyle(.grouped)
    }

    /// Subtitles ▸ Second Subtitle Track: where it goes, how big and which color (it never follows the main track's size slider).
    private var secondTrackSection: some View {
        Section {
            LabeledContent("Position") {
                Picker("Second track position", selection: $second.position) {
                    ForEach(SecondSubtitleSettings.Position.allCases) { Text($0.label).tag($0) }
                }
                .hdrControl(words: true)
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
            }
            LabeledContent("Text size") {
                Slider(value: $second.scale, in: SecondSubtitleSettings.scaleRange, step: 0.05) {
                    Text("Second track text size")
                } minimumValueLabel: { Text("A").font(.caption).accessibilityLabel("Smaller") } maximumValueLabel: { Text("A").font(.title3).accessibilityLabel("Larger") }
                    .hdrControl(words: true)
                    .labelsHidden()
                    .frame(width: 220)
                    .accessibilityValue("\(Int((second.scale * 100).rounded())) percent")
            }
            LabeledContent("Text color") {
                HStack(spacing: 8) {
                    ForEach(SubtitleStyle.TextColor.allCases) { choice in
                        Button { second.textColor = choice } label: {
                            Circle()
                                .fill(.hdr(choice.color))
                                .frame(width: 18, height: 18)
                                .overlay(Circle().strokeBorder(.hdr(Color.secondary.opacity(0.5)), lineWidth: 0.5))
                                .padding(3)
                                .overlay(Circle().strokeBorder(.hdr(.accentColor), lineWidth: 2).opacity(second.textColor == choice ? 1 : 0))
                        }
                        .buttonStyle(.plain)
                        .help(choice.label)
                        .accessibilityLabel("\(choice.label) second track text")
                        .accessibilityValue(second.textColor == choice ? "selected" : "")
                        .accessibilityAddTraits(second.textColor == choice ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Reset Second Track") { second.reset() }
                    .disabled(second.isDefault)
            }
        } header: {
            Text("Second Subtitle Track").hdrControl(words: true)
        } footer: {
            Text("Applies to text subtitles in both engines. Bitmap subtitles keep the disc's own look.")
                .foregroundStyle(.hdrSecondary)
        }
    }

    /// A switch that names itself: the form's separate caption is not linked to it for assistive technology.
    private func labeledToggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn).accessibilityLabel(title)
    }

    private func languagePicker(_ title: String, _ selection: Binding<String>, includesOff: Bool) -> some View {
        Picker(title, selection: selection) {
            Text("System default").tag("")
            if includesOff { Text("Off").tag("off") }
            Divider()
            ForEach(TrackMatching.languages, id: \.code) { language in
                Text(Locale.current.localizedString(forLanguageCode: language.code) ?? language.code).tag(language.code)
            }
        }
        .hdrControl(words: true)
        .labelsHidden()
        .frame(width: 180, alignment: .trailing)
    }
}

/// A live sample line over a dark picture-like backdrop, drawn by the same view as the real subtitles.
/// The position slider moves the line inside the sample frame in the same proportion as in a video.
struct SubtitlePreview: View {
    let scale: Double
    let style: SubtitleStyle
    static let height: CGFloat = 96

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.42, green: 0.36, blue: 0.3), Color(red: 0.12, green: 0.12, blue: 0.14)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            StyledSubtitleText(text: "Subtitles look like this", fontSize: 13.5 * scale, style: style)
                .padding(.bottom, Self.height * style.bottomMargin)
        }
        .frame(height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Subtitle preview")
        .accessibilityValue("Sample text: Subtitles look like this")
    }
}
