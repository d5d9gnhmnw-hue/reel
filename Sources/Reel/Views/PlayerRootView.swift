import SwiftUI
import UniformTypeIdentifiers

/// Everything inside a player window: video, subtitles, HUD, floating controls.
struct PlayerRootView: View {
    @Bindable var model: PlayerModel

    var body: some View {
        // The accessibility environment is injected here so the content below can read it.
        PlayerRootContent(model: model)
            .reelHDREnvironment()
            .preferredColorScheme(.dark)
            .reelA11yEnvironment()
            .environment(\.controlFocusReporter, ControlFocusReporter { [weak model] id, kind, focused in model?.setControlFocus(id, kind, focused: focused) })
    }
}

private struct PlayerRootContent: View {
    @Bindable var model: PlayerModel
    @State private var isTargeted = false
    /// Measured sizes of the statistics panel and the center message, so the message can step aside (PlayerLayout.hudFrame).
    @State private var statisticsSize = CGSize.zero
    /// The statistics panel with every row, measured from a hidden copy, so the layout decision does not depend on what is drawn now.
    @State private var statisticsFullSize = CGSize.zero
    @State private var hudSize = CGSize.zero
    @State private var sleepSize = CGSize.zero
    @State private var skipPillSize = CGSize(width: 150, height: SkipMarkerPill.height)
    @Environment(\.reelA11y) private var a11y
    /// A file has been opening long enough to say so. (From one film to the next it is a tenth of a second: a spinner would only flash.)
    /// Kept here: the two places that show the spinner take turns while one file opens.
    @State private var spinnerDue = false

    /// The film comes from a source that has a picture of it (never a file or a web address).
    private var opensTitle: Bool { model.url?.isSourceItem == true }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if model.hasMedia {
                    VideoSurface(layer: model.engine?.layer, framing: model.framing, naturalSize: model.framedNaturalSize,
                                 geometry: model.look.geometry, sourceSize: model.naturalSize,
                                 projection: model.projection, projectionRevision: model.projection.revision)
                    if model.isAudioOnly {
                        // The menu is on the view itself: a layer over it would take the clicks on the lyrics.
                        AudioArtwork(model: model)
                            .contentShape(Rectangle())
                            .contextMenu { PlayerContextMenuItems(model: model) }
                    }
                    if model.projection.looksAround, barShown {
                        VStack {
                            HStack {
                                Spacer()
                                ProjectionCompass(look: model.projection.look)
                                    .padding(.trailing, model.showsSidePanel ? panelWidth(in: geometry.size) + 24 : 16)
                                    .padding(.top, 36)
                            }
                            Spacer()
                        }
                        .transition(a11y.reduceMotion ? .identity : .opacity)
                    }
                    if barShown, !a11y.solidSurfaces {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            ControlsDimming()
                        }
                        .transition(a11y.reduceMotion ? .identity : .opacity)
                    }
                    // Right-click on the picture. Everything drawn after this (bar, panels, pills) takes its own clicks first.
                    if !model.isAudioOnly {
                        PlayerContextMenuArea(model: model)
                            .accessibilityHidden(true)
                    }
                    SubtitleOverlay(cues: model.showsLyricsColumn ? [] : model.activeCues, videoRect: videoRect(in: geometry.size), pictureRect: pictureRect(in: geometry.size), scale: Preferences.shared.subtitleScale,
                                    bottomInset: barShown ? ControlBarLayout.reservedHeight : 0,
                                    trailingInset: subtitlePlacement(in: geometry.size).trailingInset,
                                    leadingInset: statisticsAvoidance(in: geometry.size).subtitleLeadingInset,
                                    abovePanel: subtitlePlacement(in: geometry.size).abovePanel,
                                    secondaryCues: model.secondCues, secondaryPlacement: secondPlacement(in: geometry.size),
                                    secondaryStyle: SecondSubtitleSettings.shared.style, secondaryFontSize: secondFontSize(in: geometry.size),
                                    topPlacement: topLinesPlacement(in: geometry.size))
                        // Drawn over the panel when the window is too narrow to put the text beside it.
                        .zIndex(subtitlePlacement(in: geometry.size).abovePanel ? 5 : 0)
                    if model.discMenu.interactive {
                        DiscMenuOverlay(state: model.discMenu, pictureRect: discPictureRect(in: geometry.size),
                                        geometry: model.look.geometry, naturalSize: model.naturalSize,
                                        select: { model.hoverDiscButton($0) }, activate: { model.pressDiscButton($0) })
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                    }
                    if model.status == .loading, !opensTitle, spinnerDue { LoadingIndicator(model: model) }
                } else if model.status == .loading, !opensTitle {
                    // Something is being opened (a slow address, the next file of a playlist): black and the spinner, not the welcome screen.
                    if spinnerDue { LoadingIndicator(model: model) }
                } else if model.status == .ready || model.status == .loading {
                    // Ready without an engine: the other engine is being made. The black behind stays.
                    Color.clear
                } else {
                    WelcomeView(model: model)
                        // The playlist panel takes the right side; the welcome content centers in what is left.
                        .padding(.trailing, model.showsSidePanel ? panelWidth(in: geometry.size) + 24 : 0)
                }
                if opensTitle, model.status == .loading { SourceOpening(model: model) }
                if case .failed(let message) = model.status, let live = model.live {
                    LiveFailureCard(message: message, title: live.title, settingsKind: model.liveFailureSettingsKind)
                } else if case .failed(let message) = model.status, let card = model.sourceCard(for: message) {
                    SourceFailureCard(card: card, mayAlsoSay: model.networkPlayback.cardMayAlsoSay) { model.retryFailedOpen() }
                } else if case .failed(let message) = model.status {
                    let address = model.failedAddress
                    FailureCard(message: message, fileName: address?.lastPathComponent ?? "", fileURL: address, isRemote: address.map { !$0.isFileURL } ?? false,
                                retry: address == nil ? nil : { model.retryFailedOpen() }, mayAlsoSay: model.networkPlayback.cardMayAlsoSay)
                }
                if model.showsStatistics, model.hasMedia, !topPills(in: geometry.size).hideStatistics {
                    VStack {
                        HStack {
                            StatisticsOverlay(model: model, maxHeight: statisticsAvoidance(in: geometry.size).maxPanelHeight, maxWidth: geometry.size.width - PlayerLayout.statisticsOrigin.x - 16)
                                .onGeometryChange(for: CGSize.self) { $0.size } action: { statisticsSize = $0 }
                                .blocksGestures(model, "statistics")
                                .background(alignment: .topLeading) {
                                    StatisticsOverlay(model: model, maxWidth: geometry.size.width - PlayerLayout.statisticsOrigin.x - 16).hidden().allowsHitTesting(false).accessibilityHidden(true)
                                        .onGeometryChange(for: CGSize.self) { $0.size } action: { statisticsFullSize = $0 }
                                }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.top, PlayerLayout.statisticsOrigin.y)
                    .padding(.leading, PlayerLayout.statisticsOrigin.x)
                }
                if let hud = model.hud {
                    let frame = hudFrame(in: geometry.size)
                    HUDView(message: hud, windowWidth: geometry.size.width)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { hudSize = $0 }
                        .offset(x: frame.midX - geometry.size.width / 2, y: frame.midY - geometry.size.height / 2)
                        .transition(a11y.reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.9)))
                }
                if let pill = model.skipPill, model.hasMedia, let frame = skipPillFrame(in: geometry.size) {
                    SkipMarkerPill(content: pill) { model.performSkipPill() }
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { skipPillSize = $0 }
                        .blocksGestures(model, "skip")
                        .offset(x: frame.midX - geometry.size.width / 2, y: frame.midY - geometry.size.height / 2)
                        .transition(a11y.reduceMotion ? .identity : .opacity)
                }
                if model.sleepOfferVisible, let frame = topPills(in: geometry.size).sleep {
                    SleepOrEndPill()
                        .blocksGestures(model, "sleep")
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { sleepSize = $0 }
                        .position(x: frame.midX, y: frame.midY)
                        .transition(a11y.reduceMotion ? .identity : .opacity)
                }
                VStack(spacing: 0) {
                    Spacer()
                    if barShown {
                        ControlsOverlay(model: model, innerWidth: ControlBarLayout.innerWidth(container: geometry.size.width, trailingInset: barTrailingInset(in: geometry.size)))
                            .padding(.horizontal, ControlBarLayout.outerMargin)
                            .padding(.bottom, 18)
                            .padding(.trailing, barTrailingInset(in: geometry.size))
                            .transition(a11y.reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                if model.showsSidePanel {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Group {
                            if model.showsTranscript { TranscriptPanelView(model: model, panel: model.transcript, containerWidth: geometry.size.width) } else { PlaylistPanel(model: model) }
                        }
                            .frame(width: panelWidth(in: geometry.size))
                            .padding(.top, PlayerLayout.panelTop(in: geometry.size, bottomPadding: panelBottomPadding(in: geometry.size)))
                            .padding(.bottom, panelBottomPadding(in: geometry.size))
                            .padding(.trailing, 12)
                            .transition(a11y.reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
                // Over the side panel (drawn last): in a window too narrow for both, the pills win, they are what must never go unseen.
                if model.hasMedia, topPills(in: geometry.size).column != .zero {
                    let frame = topPills(in: geometry.size).column
                    LivePills(model: model)
                        .frame(width: frame.width, height: frame.height, alignment: .topTrailing)
                        .blocksGestures(model, "live")
                        .position(x: frame.midX, y: frame.midY)
                }
                if isTargeted { DropTargetOverlay() }
            }
            // Whatever is wider than the window (the control bar in a very narrow one) must not stretch the stack and push the panel out.
            .frame(width: geometry.size.width, height: geometry.size.height)
            .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.controlsVisible)
            .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.25), value: model.showsSidePanel)
            .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.hud)
            .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.sleepOfferVisible)
            .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.skipPill)
            .task(id: model.status == .loading) {
                spinnerDue = false
                guard model.status == .loading, (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
                spinnerDue = true
            }
            .onContinuousHover { phase in
                if case .active = phase { model.noteActivity() }
            }
            .onTapGesture(count: 2) { model.windowController?.toggleFullScreen() }
            .dropDestination(for: URL.self) { urls, _ in
                WindowManager.shared.drop(PlaylistImport.inDragOrder(urls), on: model)
            } isTargeted: { isTargeted = $0 }
            // One sheet can hand over to another (Find Subtitles Online to Sync): the flag follows whether any of them is up.
            .onChange(of: model.anySheetShown) { _, showing in model.isPresentingSheet = showing }
            .hdrSheet(isPresented: $model.showsMediaInfo) {
                MediaInfoView(model: model)
            }
            .hdrSheet(isPresented: $model.showsGenerateSheet) {
                GenerateSubtitlesSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsTranslateSheet) {
                TranslateSubtitlesSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsSyncSheet) {
                SyncSubtitlesSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsOnlineSearch) {
                SubtitleSearchSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsGoToTime) {
                GoToTimeSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsCaptureSheet) {
                CaptureDeviceSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsStreamSheet) {
                StreamToNetworkSheet(model: model)
            }
            .hdrSheet(isPresented: $model.showsBookmarkName) {
                BookmarkNameSheet(model: model)
            }
        }
    }

    private var barShown: Bool { model.hasMedia && (model.controlsVisible || !model.isPlaying) }

    /// Room the control bar leaves for the playlist panel beside it.
    private func barTrailingInset(in size: CGSize) -> CGFloat {
        model.showsSidePanel && insetsControls(in: size) ? panelWidth(in: size) + 12 : 0
    }

    private func subtitlePlacement(in size: CGSize) -> SubtitleLayout.Placement {
        guard model.showsSidePanel else { return SubtitleLayout.Placement(trailingInset: 0, abovePanel: false) }
        let rect = videoRect(in: size)
        let fontSize = SubtitleOverlay(cues: [], videoRect: rect, pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale).fontSize
        return PlayerLayout.subtitlePlacement(in: size, videoMinX: rect.minX, barShown: barShown, subtitleFontSize: fontSize, panel: model.panelSpec)
    }

    /// What the subtitle and the statistics panel do about each other (nothing while the panel is off or not measured yet).
    private func statisticsAvoidance(in size: CGSize) -> PlayerLayout.StatisticsAvoidance {
        guard model.showsStatistics, model.hasMedia, statisticsFullSize != .zero else {
            return PlayerLayout.StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: nil)
        }
        let rect = videoRect(in: size)
        let placement = subtitlePlacement(in: size)
        let overlay = SubtitleOverlay(cues: [], videoRect: rect, pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale,
                                      bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel)
        return PlayerLayout.statisticsAvoidance(in: size, panel: statisticsFullSize, subtitleBottomPadding: overlay.bottomPadding,
                                                subtitleFontSize: overlay.fontSize, trailingInset: placement.trailingInset,
                                                extraHeight: secondPlacement(in: size).extraHeight)
    }

    private func secondFontSize(in size: CGSize) -> CGFloat {
        SecondSubtitleLayout.fontSize(videoHeight: SubtitleOverlay.letterBase(videoRect: videoRect(in: size), film: pictureRect(in: size)), scale: SecondSubtitleSettings.shared.scale)
    }

    /// Lines that their author put at the top: below the title of the window and the sleep offer, beside the panels.
    private func topLinesPlacement(in size: CGSize) -> SecondSubtitleLayout.Placement {
        let statistics = model.showsStatistics && model.hasMedia && statisticsFullSize != .zero ? CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsFullSize) : nil
        let side = subtitlePlacement(in: size)
        let place = SecondSubtitleLayout.topLines(videoRect: videoRect(in: size), statistics: statistics, trailingInset: side.trailingInset,
                                                  under: model.sleepOfferVisible ? topPills(in: size).sleep?.maxY ?? 0 : 0)
        // No room for a line beside an open panel: they stay with the ordinary lines (where the second track goes then, too).
        let isNarrow = place.leadingInset + place.trailingInset > 0 && size.width - place.leadingInset - place.trailingInset < SubtitleLayout.minimumBesidePanel
        return side.abovePanel || isNarrow ? SecondSubtitleLayout.Placement(mode: .hidden) : place
    }

    /// Where the second subtitle track goes (nothing while it is off): at the top, or stacked above the main track, never over the statistics panel,
    /// the playlist panel, the sleep offer or the main track.
    private func secondPlacement(in size: CGSize) -> SecondSubtitleLayout.Placement {
        guard model.hasMedia, model.second.menuID != nil else { return SecondSubtitleLayout.Placement(mode: .hidden) }
        let rect = videoRect(in: size)
        let placement = subtitlePlacement(in: size)
        let main = SubtitleOverlay(cues: [], videoRect: rect, pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel)
        let mainTop = BottomAnchoredLayout.top(viewHeight: size.height, bottomPadding: main.bottomPadding, height: SubtitleLayout.textBlockHeight(fontSize: main.fontSize, lines: 2), minTop: main.topLimit)
        let statistics = model.showsStatistics && statisticsFullSize != .zero ? CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsFullSize) : nil
        return SecondSubtitleLayout.placement(position: SecondSubtitleSettings.shared.position, container: size, videoRect: rect, secondFontSize: secondFontSize(in: size), mainTop: mainTop,
                                              trailingInset: placement.trailingInset, abovePanel: placement.abovePanel, statistics: statistics, sleepOffer: model.sleepOfferVisible)
    }

    /// The pills at the top (Record mark, Live, Streaming, sleep offer) placed clear of each other, the statistics panel and the side panel.
    private func topPills(in size: CGSize) -> TopPillLayout.Placement {
        let column = TopPillLayout.columnSize(record: RecordingRegistry.shared.isRecording(model), live: model.showsFloatingLivePill, streaming: model.streamState.isActive)
        let statistics = model.showsStatistics && model.hasMedia && statisticsSize != .zero ? CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsSize) : nil
        let panel = model.showsSidePanel ? PlayerLayout.panelFrame(in: size, bottomPadding: panelBottomPadding(in: size), panel: model.panelSpec) : nil
        let sleep = model.sleepOfferVisible ? (sleepSize == .zero ? CGSize(width: 360, height: SkipMarkerPill.height) : sleepSize) : nil
        return TopPillLayout.place(container: size, column: column, sleep: sleep, statistics: statistics, panel: panel, bottomReserved: barShown ? ControlBarLayout.reservedHeight : 0)
    }

    /// The Skip pill: bottom trailing above the control bar, left of the playlist panel and above the subtitle block.
    private func skipPillFrame(in size: CGSize) -> CGRect? {
        var band: CGRect?
        if model.selectedEmbeddedSubtitleID != nil || model.activeExternalSubtitleID != nil || model.second.menuID != nil {
            let rect = videoRect(in: size)
            let placement = subtitlePlacement(in: size)
            let overlay = SubtitleOverlay(cues: [], videoRect: rect, pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale,
                                          bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel)
            band = PlayerLayout.subtitleBand(container: size, videoWidth: rect.width, bottomPadding: overlay.bottomPadding, fontSize: overlay.fontSize,
                                             leadingInset: statisticsAvoidance(in: size).subtitleLeadingInset, trailingInset: placement.trailingInset)
        }
        var avoid: [CGRect] = []
        // The second subtitle track: stacked above the main block (the band grows upward) or at the top of the picture.
        let second = secondPlacement(in: size)
        if second.mode == .aboveMain, var stacked = band { stacked.origin.y -= second.extraHeight; stacked.size.height += second.extraHeight; band = stacked }
        if second.mode == .top { avoid.append(SecondSubtitleLayout.topBand(second, container: size, videoWidth: videoRect(in: size).width, fontSize: secondFontSize(in: size))) }
        if model.showsSidePanel {
            let placement = subtitlePlacement(in: size)
            let overlay = SubtitleOverlay(cues: [], videoRect: videoRect(in: size), pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale)
            let bottom = PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize,
                                                         subtitlesAbovePanel: model.hasMedia && placement.abovePanel, panel: model.panelSpec)
            avoid.append(PlayerLayout.panelFrame(in: size, bottomPadding: bottom, panel: model.panelSpec))
        }
        if model.showsStatistics, model.hasMedia, statisticsSize != .zero {
            avoid.append(CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsSize))
        }
        let pills = topPills(in: size)
        if pills.column != .zero { avoid.append(pills.column) }
        if let sleep = pills.sleep { avoid.append(sleep) }
        return PlayerLayout.skipPillFrame(container: size, pill: skipPillSize, barShown: barShown,
                                          trailingInset: model.showsSidePanel ? panelWidth(in: size) + 12 : 0, subtitleBand: band, avoid: avoid)
    }

    /// The panel keeps its width unless the window is very narrow.
    private func panelWidth(in size: CGSize) -> CGFloat {
        showsStartPage ? PlayerLayout.startPagePanelWidth(in: size, panel: model.panelSpec) : PlayerLayout.panelWidth(in: size, panel: model.panelSpec)
    }

    /// Not while a film is being opened: from one film of a list to the next the panel would jump.
    private var showsStartPage: Bool { !model.hasMedia && model.status != .loading && model.status != .ready }

    /// The control bar steps aside for the panel when the window is wide enough for both; otherwise the panel stops above the bar.
    private func insetsControls(in size: CGSize) -> Bool { PlayerLayout.insetsControls(in: size, panel: model.panelSpec) }

    private func panelBottomPadding(in size: CGSize) -> CGFloat {
        let placement = subtitlePlacement(in: size)
        let overlay = SubtitleOverlay(cues: [], videoRect: videoRect(in: size), pictureRect: pictureRect(in: size), scale: Preferences.shared.subtitleScale)
        return PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize,
                                               subtitlesAbovePanel: model.showsSidePanel && model.hasMedia && placement.abovePanel, panel: model.panelSpec)
    }

    /// The center message, moved aside when the middle of the window is taken by the statistics or the playlist panel.
    private func hudFrame(in size: CGSize) -> CGRect {
        var avoid: [CGRect] = []
        if model.showsStatistics, model.hasMedia, statisticsSize != .zero {
            avoid.append(CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsSize))
        }
        if model.showsSidePanel {
            avoid.append(PlayerLayout.panelFrame(in: size, bottomPadding: panelBottomPadding(in: size), panel: model.panelSpec))
        }
        return PlayerLayout.hudFrame(container: size, hud: hudSize == .zero ? CGSize(width: 110, height: 52) : hudSize, avoid: avoid)
    }

    /// Where the video sits inside the view (for subtitle placement): the aspect-fit picture, or with Fill, zoom or an aspect
    /// override the part of it that is inside the window, so text is never laid out where it cannot be seen.
    private func videoRect(in size: CGSize) -> CGRect {
        SubtitleRects.videoRect(natural: model.framedNaturalSize, framing: model.framing, looksAround: model.projection.looksAround, in: size)
    }

    /// The whole picture as shown (turned, mirrored and cropped as the owner set it, and as framed) that the disc menu's buttons are placed on.
    private func discPictureRect(in size: CGSize) -> CGRect {
        model.framing.isDefault ? videoRect(in: size) : (model.framing.pictureRect(natural: model.framedNaturalSize, in: size) ?? videoRect(in: size))
    }

    /// The whole picture, which bitmap subtitles are positioned against (nil when it is the same as `videoRect`).
    private func pictureRect(in size: CGSize) -> CGRect? {
        // Bitmap subtitles are positioned against the file's own picture: after a turn, flip or crop that picture is not what is on screen, so
        // they are laid out like text against the visible picture instead. A 360 or 180 picture has no flat picture to place them on.
        model.framing.isDefault || model.projection.looksAround || !model.look.geometry.isDefault ? nil : model.framing.pictureRect(natural: model.framedNaturalSize, in: size)
    }
}

/// The spinner of a file being opened, with a line under it when the wait is for the cloud.
struct LoadingIndicator: View {
    let model: PlayerModel

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.large).tint(HDRForeground(.white))
            if model.isDownloadingFromCloud {
                Text("Downloading from the cloud\u{2026}").font(.callout).foregroundStyle(.hdrSecondary)
            }
        }
    }
}

/// The outline and label shown over the window while files are dragged onto it.
struct DropTargetOverlay: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.hdr(.accentColor), lineWidth: 3)
            .padding(8)
            .overlay {
                Label { Text("Drop to play") } icon: { Image(systemName: "arrow.down.circle.fill").hdrSymbol().accessibilityHidden(true) }
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.hdrPrimary)
                    .padding(16)
                    .reelGlass(cornerRadius: Radius.card)
            }
    }
}

/// Sound-only files show the Now Playing view: album art, tags, format line and lyrics (Music/MusicNowPlayingView.swift).
struct AudioArtwork: View {
    let model: PlayerModel

    var body: some View { MusicNowPlayingView(model: model) }
}

/// What a failed open says, in plain words with a next step. The raw reason from the decoder stays as a last, smaller line.
enum FailureWording {
    static func plain(for message: String, fileExists: Bool, isRemote: Bool = false, fileName: String = "") -> String {
        let text = message.lowercased()
        // Before "not there": nobody knows that. (The second is a drive that went silent while the file played.)
        if message == ResilienceWording.noAnswer || !isRemote && text.contains("stopped responding") { return ResilienceWording.driveSilent }
        if !fileExists && !isRemote || text.contains("no such file") || text.contains("not found") {
            return "The file is not there any more. It may have been moved, renamed or be on a drive that is not connected."
        }
        if isRemote, ["could not connect", "could not reach", "timed out", "did not answer", "offline", "not connected to the internet", "connection refused", "connection reset", "network",
                      "host", "connection to", "input/output error", "connection was lost", "can no longer be read"].contains(where: text.contains) {
            return "Reel could not reach the server. Check your network connection and the address, then try again."
        }
        if isRemote, message.hasPrefix(PlayerModel.serverAnswersAgain) { return "The server is back, but it no longer gives out this film." }
        if UTType(filenameExtension: (fileName as NSString).pathExtension)?.conforms(to: .midi) == true { return "Reel cannot play MIDI files." }
        // The two cases the engine words itself (a file with headers and no media; a drive that went away mid-play).
        if text.contains("no picture or sound that can be played") { return ResilienceWording.nothingToPlay }
        if text.contains("can no longer be read") || text.contains("input/output error") { return ResilienceWording.driveGone }
        if text.contains("invalid data") || text.contains("not recognized") || text.contains("could not be opened") || text.contains("cannot open")
            || text.contains("no video or audio") {
            return "Reel does not recognize this file as a video or audio file. It may be damaged or not finished downloading."
        }
        if text.contains("permission") || text.contains("not permitted") {
            return "Reel is not allowed to read this file. Check its permissions. If macOS asked about this folder and the answer was no, allow Reel in System Settings > Privacy & Security > Files & Folders, then open it again."
        }
        return "Reel could not open this file."
    }
}

struct FailureCard: View {
    let message: String
    let fileName: String
    var fileURL: URL?
    var isRemote = false
    var retry: (() -> Void)? = nil
    /// Messages the card may come to show: the room for the longest is taken from the start, so that the buttons do not move.
    var mayAlsoSay: [String] = []
    @State var fileExists = true

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").hdrSymbol()
                .font(.system(size: 30))
                .foregroundStyle(.hdr(.yellow))
                .accessibilityHidden(true)
            Text("Can't Play \(fileName)")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            ZStack(alignment: .top) {
                ForEach(mayAlsoSay, id: \.self) { words($0).hidden() }
                words(message)
            }
            HStack(spacing: 10) {
                if let retry { Button("Try Again", action: retry) }
                if isRemote {
                    Button("Open URL…") { WindowManager.shared.showOpenURLSheet() }
                } else {
                    Button("Open Another…") { WindowManager.shared.showOpenPanel() }
                }
            }
            .buttonStyle(.hdrGlass)
            .padding(.top, 4)
        }
        .foregroundStyle(.hdrPrimary)
        .padding(24)
        .reelGlass(cornerRadius: Radius.card, tint: Color.black.opacity(SolidSurface.scrim))
        .padding(.bottom, 80)
        .accessibilityElement(children: .contain)
        .task(id: fileURL) {
            guard let fileURL, fileURL.isFileURL else { return }
            fileExists = await FileFacts.isThere(fileURL)
        }
    }

    /// The plain words and, smaller, the reason as it came.
    private func words(_ message: String) -> some View {
        VStack(spacing: 10) {
            Text(FailureWording.plain(for: message, fileExists: fileExists, isRemote: isRemote, fileName: fileName))
                .font(.callout)
                .foregroundStyle(.hdrSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Text(message)
                .font(.caption)
                .foregroundStyle(.hdrTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
    }
}

/// Where subtitles are placed.
enum SubtitleRects {
    /// The rectangle the subtitles are placed against: the picture as shown (letterboxed or framed) for a flat picture. A 360 or 180 picture
    /// fills the whole view and its subtitles stay at the screen's bottom, whatever direction the viewer looks.
    static func videoRect(natural: CGSize, framing: Framing, looksAround: Bool, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        if looksAround { return CGRect(origin: .zero, size: size) }
        if framing.isDefault {
            guard natural.width > 0, natural.height > 0 else { return CGRect(origin: .zero, size: size) }
            let scale = min(size.width / natural.width, size.height / natural.height)
            let fitted = CGSize(width: natural.width * scale, height: natural.height * scale)
            return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
        }
        return framing.visiblePictureRect(natural: natural, in: size)
    }
}
