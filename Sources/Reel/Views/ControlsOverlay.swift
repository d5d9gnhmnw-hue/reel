import SwiftUI

/// The floating glass control bar: transport, scrubber, volume, tracks, speed, PiP, full screen.
/// When the window is narrow the lowest-priority controls move into a "More" menu (see ControlBarLayout).
struct ControlsOverlay: View {
    @Bindable var model: PlayerModel
    /// Width of the row of buttons (the bar minus its padding); the window decides it.
    var innerWidth: CGFloat = ControlBarLayout.maximumBarWidth
    @Environment(\.reelA11y) private var a11y
    @FocusState private var volumeFocused: Bool
    @Environment(\.controlFocusReporter) private var focusReporter

    private var hasTracks: Bool { !model.audioTracks.isEmpty || !model.subtitleTracks.isEmpty }
    private var plan: ControlBarLayout.Plan { ControlBarLayout.plan(innerWidth: innerWidth, hasTracks: hasTracks, hasAirPlay: AirPlayActions.showsButton(for: model)) }

    var body: some View {
        let plan = plan
        VStack(spacing: 6) {
            if model.isLive {
                LiveBarRow(model: model)
            } else {
            HStack(spacing: 10) {
                Text(TimeFormatting.clock(model.displayTime, forceHours: model.duration >= 3600))
                    .timeStyle()
                    .frame(width: model.duration >= 3600 ? 62 : 44, alignment: .trailing)
                    .accessibilityHidden(true)
                Scrubber(model: model)
                    .frame(height: 22)
                if model.liveTimeline != nil {
                    LiveEdgeButton(model: model)
                } else {
                Text("-" + TimeFormatting.clock(model.remainingTime, forceHours: model.duration >= 3600))
                    .timeStyle()
                    .frame(width: model.duration >= 3600 ? 68 : 50, alignment: .leading)
                    .accessibilityHidden(true)
                }
            }
            }
            HStack(spacing: ControlBarLayout.spacing) {
                // Left: playlist and transport.
                ForEach([ControlBarLayout.Item.previous, .skipBack, .playPause, .skipForward, .next].filter(plan.visible.contains), id: \.self) { item in
                    control(item)
                }

                Spacer(minLength: 8)
                if plan.showsTitle { titleBlock }
                Spacer(minLength: plan.showsTitle ? 8 : 0)

                // Right: sound, tracks, speed, playlist, PiP, full screen, and whatever did not fit.
                ForEach([ControlBarLayout.Item.mute, .volumeSlider, .tracks, .speed, .playlist, .pip, .airplay, .fullScreen].filter(plan.visible.contains), id: \.self) { item in
                    control(item)
                }
                if plan.needsMore { moreMenu(plan.overflow) }
            }
        }
        .padding(.horizontal, ControlBarLayout.innerPadding)
        .padding(.vertical, 10)
        .frame(maxWidth: ControlBarLayout.maximumBarWidth)
        .reelGlass(cornerRadius: Radius.surface, tint: Color.black.opacity(SolidSurface.barTint), interactive: true, underlay: false)
        .onHover { model.isHoveringControls = $0; if $0 { model.noteActivity() } else { model.scheduleHide() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback controls")
        .onAppear { AirPlayRoutes.shared.startWatching() }
        .onDisappear { AirPlayRoutes.shared.stopWatching() }
    }

    // MARK: Controls

    @ViewBuilder
    private func control(_ item: ControlBarLayout.Item) -> some View {
        switch item {
        case .previous:
            let can = model.canOpenPrevious
            BarButton(symbol: "backward.end.fill", help: "Previous", iconSize: 13, action: { model.openPrevious() })
                .disabled(!can)
                .opacity(can ? 1 : 0.35)
        case .skipBack:
            BarButton(symbol: "gobackward.\(Int(Preferences.shared.skipInterval))", help: "Skip back", iconSize: 17,
                      hint: "Goes back \(Int(Preferences.shared.skipInterval)) seconds", action: model.skipBackward)
                .disabled(model.isLive || model.isFailed)
                .opacity(model.isLive || model.isFailed ? 0.35 : 1)
        case .playPause:
            BarButton(symbol: model.playIsWanted ? "pause.fill" : "play.fill", help: model.playIsWanted ? "Pause" : "Play", size: 42, iconSize: 24,
                      highlight: .playGlyph, action: model.togglePlayPause)
        case .skipForward:
            BarButton(symbol: "goforward.\(Int(Preferences.shared.skipInterval))", help: "Skip forward", iconSize: 17,
                      hint: "Goes forward \(Int(Preferences.shared.skipInterval)) seconds", action: model.skipForward)
                .disabled(model.isLive || model.isFailed)
                .opacity(model.isLive || model.isFailed ? 0.35 : 1)
        case .next:
            let can = model.canOpenNext
            BarButton(symbol: "forward.end.fill", help: "Next", iconSize: 13, action: { model.openNext() })
                .disabled(!can)
                .opacity(can ? 1 : 0.35)
        case .mute:
            BarButton(symbol: volumeSymbol, help: model.isMuted ? "Unmute" : "Mute", iconSize: 15, action: model.toggleMute)
        case .volumeSlider:
            volumeSlider
        case .tracks:
            TrackMenu(model: model)
        case .speed:
            SpeedMenu(model: model)
                .disabled(model.isLive || model.isFailed)
                .opacity(model.isLive || model.isFailed ? 0.35 : 1)
        case .playlist:
            BarButton(symbol: "list.bullet", help: model.showsPlaylist ? "Hide playlist" : "Show playlist", iconSize: 15,
                      isActive: model.showsPlaylist, action: model.togglePlaylist)
        case .pip:
            BarButton(symbol: "pip.enter", help: model.canPictureInPicture ? "Picture in Picture" : model.isFailed ? MenuReasons.failed : model.isLive ? MenuReasons.noPictureInPictureLive : MenuReasons.noPictureInPictureMusic,
                      iconSize: 15) { model.windowController?.pictureInPicture.toggle() }
                .disabled(!model.canPictureInPicture)
                .opacity(model.canPictureInPicture ? 1 : 0.35)
        case .airplay:
            AirPlayBarButton(model: model)
        case .fullScreen:
            BarButton(symbol: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      help: model.isFullScreen ? "Exit full screen" : "Full screen", iconSize: 15) {
                model.windowController?.toggleFullScreen()
            }
        }
    }

    private var titleBlock: some View {
        VStack(spacing: 1) {
            Text(model.title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if let index = model.currentChapterIndex {
                Text(model.chapters[index].displayTitle(index: index))
                    .font(.system(size: 11))
                    .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
                    .lineLimit(1)
            } else if let info = model.info?.primaryVideo, model.engineKind != nil {
                Text(streamSummary(info))
                    .font(.system(size: 11))
                    .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.hdrWhite)
        .frame(maxWidth: 320)
        .accessibilityElement(children: .combine)
    }

    /// 0 to 200 %. The half above 100 % is the volume boost: the 100 % mark is a small tick behind the thumb and the filled part turns orange
    /// while the volume is above it (color, not a different size: the slider is 80 pt wide either way).
    private var volumeSlider: some View {
        let boosted = !model.isMuted && model.effectiveVolume > 1.0005
        return Slider(value: Binding(get: { model.isMuted ? 0 : model.effectiveVolume }, set: { model.volume = $0 }), in: 0...model.volumeCeiling)
            .hdrControl()
            .controlSize(.mini)
            .frame(width: 80)
            .background { Capsule().fill(.hdrWhite(0.55)).frame(width: 1.5, height: 8).accessibilityHidden(true) }
            .padding(.leading, 4)
            .tint(HDRForeground(boosted ? Color.orange : Color.white))
            .focused($volumeFocused)
            .overlay { if volumeFocused { BarFocusRing(cornerRadius: 6) } }
            .onChange(of: volumeFocused) { _, focused in focusReporter?.report("Volume", .slider, focused) }
            .accessibilityLabel("Volume")
            .accessibilityValue("\(Int(((model.isMuted ? 0 : model.effectiveVolume) * 100).rounded())) percent" + (boosted ? ", boosted above full volume" : ""))
            .accessibilityHint("Above 100 percent boosts the sound")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: model.adjustVolume(by: 0.05, announce: false)
                case .decrement: model.adjustVolume(by: -0.05, announce: false)
                @unknown default: break
                }
            }
    }

    /// Everything that did not fit, as one menu.
    private func moreMenu(_ overflow: [ControlBarLayout.Item]) -> some View {
        Menu {
            ForEach(overflow, id: \.self) { item in
                switch item {
                case .previous: Button("Previous") { model.openPrevious() }.disabled(!model.canOpenPrevious)
                case .next: Button("Next") { model.openNext() }.disabled(!model.canOpenNext)
                case .skipBack: Button("Skip Back") { model.skipBackward() }
                case .skipForward: Button("Skip Forward") { model.skipForward() }
                case .playPause: Button(model.playIsWanted ? "Pause" : "Play") { model.togglePlayPause() }
                case .mute: Button(model.isMuted ? "Unmute" : "Mute") { model.toggleMute() }
                case .volumeSlider:
                    Button("Volume Up") { model.adjustVolume(by: 0.05) }
                    Button("Volume Down") { model.adjustVolume(by: -0.05) }
                case .tracks:
                    Menu("Audio and Subtitles") { TrackMenuContent(model: model) }
                case .speed:
                    Menu("Playback Speed") { SpeedMenuContent(model: model) }
                case .playlist: Button(model.showsPlaylist ? "Hide Playlist" : "Show Playlist") { model.togglePlaylist() }
                case .pip: Button("Picture in Picture") { model.windowController?.pictureInPicture.toggle() }.disabled(!model.canPictureInPicture)
                case .airplay: Button("AirPlay…") { AirPlayActions.chooseDestination(for: model) }
                case .fullScreen: Button(model.isFullScreen ? "Exit Full Screen" : "Full Screen") { model.windowController?.toggleFullScreen() }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").hdrSymbol()
                .font(.system(size: 15, weight: .medium))
                .frame(width: ControlBarLayout.moreWidth, height: 34)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .foregroundStyle(.hdrWhite(0.85))
        .help("More controls")
        .accessibilityLabel("More controls")
        .accessibilityHint("Opens a menu with the controls that do not fit in this window")
        .barFocus("More controls")
    }

    private var volumeSymbol: String {
        if model.isMuted || model.volume == 0 { return "speaker.slash.fill" }
        if model.volume < 0.34 { return "speaker.wave.1.fill" }
        if model.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func streamSummary(_ v: StreamInfo) -> String {
        var parts = [v.codecDisplayName]
        if v.height > 0 { parts.append(v.height >= 2000 ? "4K" : "\(v.height)p") }
        if v.isHDR { parts.append("HDR") }
        if let engine = model.engineKind { parts.append(engine == .native ? "native" : (model.usesHardwareDecoding == false ? "software" : "VideoToolbox")) }
        return parts.joined(separator: " · ")
    }
}

extension View {
    /// Reports keyboard focus of a menu button to the model so Space presses it instead of pausing.
    func barFocus(_ id: String) -> some View { modifier(BarFocusModifier(id: id)) }
}

private struct BarFocusModifier: ViewModifier {
    let id: String
    @FocusState private var focused: Bool
    @Environment(\.controlFocusReporter) private var reporter

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .focusEffectDisabled()
            .onChange(of: focused) { _, now in reporter?.report(id, .button, now) }
            .overlay { if focused { BarFocusRing(cornerRadius: 8) } }
    }
}

/// Audio and subtitle track picker.
struct TrackMenu: View {
    @Bindable var model: PlayerModel

    var body: some View {
        Menu {
            TrackMenuContent(model: model)
        } label: {
            Image(systemName: model.selectedSubtitleTrackID == nil ? "captions.bubble" : "captions.bubble.fill").hdrSymbol()
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 34)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .foregroundStyle(.hdrWhite(0.85))
        .help("Audio and subtitle tracks")
        .accessibilityLabel("Audio and subtitles")
        .accessibilityValue(model.selectedSubtitleTrackID == nil ? "Subtitles off" : "Subtitles on")
        .accessibilityHint("Opens a menu to choose the audio track and subtitles")
        .barFocus("Audio and subtitles")
    }
}

/// The items of the track picker (shared by the bar button and the More menu).
struct TrackMenuContent: View {
    @Bindable var model: PlayerModel

    var body: some View {
        Group {
            if !model.audioTracks.isEmpty {
                Section("Audio") {   // HDR-exempt: in a menu, which macOS draws
                    ForEach(model.audioTracks) { track in
                        Toggle(track.title, isOn: Binding(get: { model.selectedAudioTrackID == track.id }, set: { _ in model.selectAudioTrack(track.id) }))
                    }
                }
            }
            Section("Subtitles") {   // HDR-exempt: in a menu, which macOS draws
                Toggle("Off", isOn: Binding(get: { model.selectedSubtitleTrackID == nil }, set: { _ in model.selectSubtitleTrack(nil) }))
                ForEach(model.subtitleTracks) { track in
                    Toggle(track.title, isOn: Binding(get: { model.selectedSubtitleTrackID == track.id }, set: { _ in model.selectSubtitleTrack(track.id) }))
                        .disabled(track.disabledReason != nil)
                        .help(track.disabledReason ?? "")
                }
                Button("Load Subtitle File…") { WindowManager.shared.showSubtitlePanel() }
                if model.folderRefusal != nil { Text(PlayerModel.folderIsClosedMenuLine) }   // HDR-exempt: in a menu, which macOS draws
            }
        }
    }
}

struct SpeedMenu: View {
    @Bindable var model: PlayerModel
    @Environment(\.hdrInterface) private var hdr

    var body: some View {
        Menu {
            SpeedMenuContent(model: model)
        } label: {
            StableText(PlayerModel.rateLabel(model.rate), among: PlayerModel.rateSteps.map(PlayerModel.rateLabel))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(width: 46, height: 34)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .foregroundStyle(model.rate == 1 ? hdr.white(0.85) : hdr.color(.activeButton))
        .help("Playback speed")
        .accessibilityLabel("Playback speed")
        .accessibilityValue(model.rate == 1 ? "normal" : PlayerModel.rateLabel(model.rate).replacingOccurrences(of: "×", with: " times"))
        .accessibilityHint("Opens a menu of playback speeds")
        .barFocus("Playback speed")
    }
}

struct SpeedMenuContent: View {
    @Bindable var model: PlayerModel

    var body: some View {
        ForEach(PlayerModel.rateSteps, id: \.self) { rate in
            Toggle(PlayerModel.rateLabel(rate), isOn: Binding(get: { model.rate == rate }, set: { _ in model.rate = rate }))
        }
    }
}
