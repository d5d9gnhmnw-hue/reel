import SwiftUI

/// Playback ▸ Stream to Network…: says what will be shared and with whom, and starts it. Fixed size.
struct StreamToNetworkSheet: View {
    @Bindable var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var starting = false

    /// The equalizer, Stereo Mode or Normalize Volume is doing something to the sound this Mac plays.
    private static var audioStageActive: Bool {
        let audio = Preferences.shared.audio
        return audio.equalizer.isActive || audio.stereoMode != .stereo || audio.normalizeVolume
    }

    private var state: StreamWindowState { model.streamState }

    /// What will be sent and what is done to it. Read by the tests too.
    var planText: String {
        if model.live != nil {
            let info = model.liveEngine?.startInfo
            let picture = info?.hasVideo == false ? "" : "The picture of this live source goes out, converted by the hardware encoder. "
            let turned = info?.hasVideo != false && !model.look.geometry.isDefault ? " Turn, mirror and crop from the Video menu are not applied to a live source." : ""
            return picture + (info?.hasAudio == true ? "Its sound goes out too, as AAC." : "This source has no sound.") + turned
        }
        guard let info = model.info else { return "Open a video first." }
        _ = state.planRevision   // read, so the text is rebuilt when the key-picture measurement arrives
        if let refusal = StreamPlan.refusal(for: info) { return refusal }
        // On the Chromecast tab: what goes to the chosen device, the plan `StreamWindowState.start` makes.
        let receiver = state.sheetMode == .chromecast ? state.cast.selectedDevice.flatMap { CastReceiverProfile.profile(model: $0.model) } : nil
        let plan = model.streamPlan(info: info, forceEncode: state.forceEncode, fromDisc: model.discSource != nil, h264Only: receiver?.assess(info).convertToH264 ?? false, receiver: receiver)
        let subtitles = model.selectedEmbeddedSubtitleID != nil || model.activeExternalSubtitleID != nil || model.second.menuID != nil || !model.externalSubtitles.isEmpty
        // What the window shows that cannot be sent (a subtitle that is not a track of the file, say): said plainly, never dropped quietly.
        let notSent = model.gifSubtitleHandOver.notSent.map { "Not sent: \($0)." }
        return ([plan.summary] + plan.notes(windowHasSubtitles: subtitles, audioStageActive: Self.audioStageActive, hasClosedCaptions: model.hasEmbeddedClosedCaptions, videoCodec: info.primaryVideo?.codecName ?? "h264") + notSent).joined(separator: " ")
    }

    private var primaryTitle: String {
        if state.isActive { return "Stop" }
        return state.sheetMode == .chromecast ? "Cast" : state.sheetMode == .dlna ? "Send" : "Start"
    }

    static let height: CGFloat = 566

    var body: some View {
        let height = SheetRoom.height(Self.height)
        return VStack(alignment: .leading, spacing: 12) {
            if height < Self.height {
                // A screen with less room: what is above the buttons scrolls. (The 4 points keep the focus rings whole.)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { choices }.padding(.horizontal, 4)
                }
                .scrollBounceBehavior(.basedOnSize)
                .padding(.horizontal, -4)
            } else {
                choices
                // The buttons sit at the bottom edge on every tab, and the content starts at the top edge: switching tabs moves nothing.
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Button("Copy Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.addressText, forType: .string)
                }
                .disabled(!state.isActive)
                .frame(width: 120)
                Spacer(minLength: 0)
                Button(primaryTitle) {
                    if state.isActive { model.stopStreaming() } else {
                        starting = true
                        Task {
                            if state.sheetMode == .chromecast { await state.cast.cast(model: model) } else if state.sheetMode == .dlna { await state.dlna.send(model: model) } else { await state.start(model: model) }
                            starting = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                // Stop stays clickable while a cast or a send is still preparing its first piece.
                .disabled(!state.isActive && (starting || state.selectedAddress.isEmpty || (state.sheetMode == .chromecast && state.cast.selectedDevice == nil) || (state.sheetMode == .dlna && state.dlna.selectedDevice == nil)))
                .frame(width: 90)
            }
        }
        .padding(20)
        .frame(width: 460, height: height, alignment: .top)
        .onAppear { if !state.isActive { state.refreshChoices() } }
        .task { if let url = model.url, model.live == nil { await state.measureKeyGap(url: url, info: model.info) } }
    }

    @ViewBuilder private var choices: some View {
        @Bindable var state = model.streamState
        Text(state.sheetMode == .network ? "Stream to Network" : state.sheetMode == .dlna ? "Send to a TV (DLNA)" : "Cast to Chromecast")
            .font(.title3.weight(.semibold))
            .foregroundStyle(.hdrWhite)
            .accessibilityAddTraits(.isHeader)
        Picker("Send to", selection: $state.sheetMode) {
            ForEach(StreamWindowState.SheetMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .hdrControl()
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(state.isActive)
        .accessibilityLabel("Where to send the stream")
        .frame(height: 24)
        Text(state.sheetMode == .network
             ? "Reel turns on a small web server on this Mac and sends what is playing to anyone with the address below. Nothing is sent until you press Start, and it stops when you press Stop or close the window."
             : state.sheetMode == .dlna
             ? "Reel sends what is playing to a DLNA TV or receiver, using the web server below. Many TVs cannot play this kind of stream; if yours refuses, use the web address. Nothing is sent until you press Send."
             : "Reel sends what is playing to a Chromecast on your network. The Chromecast fetches it from this Mac, so Reel turns on the web server below for as long as you cast. Nothing is sent until you press Cast.")
            .font(.callout)
            .foregroundStyle(.hdrWhite(0.7))
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: 56, alignment: .topLeading)
        HStack {
            Text("Share on")
                .foregroundStyle(.hdrWhite(0.8))
                .frame(width: 70, alignment: .leading)
            Picker("Share on", selection: $state.selectedAddress) {
                ForEach(state.choices) { Text($0.label).tag($0.address) }
            }
            .hdrControl()
            .labelsHidden()
            .disabled(state.isActive)
            .accessibilityLabel("Network address to share on")
        }
        .frame(height: 26)
        Text(state.addressNote)
            .font(.callout)
            .foregroundStyle(.hdrWhite(0.6))
            .frame(height: 18, alignment: .leading)
        if state.sheetMode == .chromecast { CastDeviceRow(model: model) }
        if state.sheetMode == .dlna { DLNADeviceRow(model: model) }
        Toggle("Always convert the video", isOn: $state.forceEncode)
            .disabled(state.isActive || model.live != nil)
            .foregroundStyle(.hdrWhite(0.8))
            .frame(height: 20)
        Text(planText)
            .font(.callout)
            .foregroundStyle(.hdrWhite(0.7))
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: 56, alignment: .topLeading)
        Group {
            if state.cast.isActive, state.sheetMode == .chromecast {
                Text(state.cast.failure ?? state.cast.playerText)
            } else if state.dlna.isActive, state.sheetMode == .dlna {
                Text(state.dlna.failure ?? state.dlna.playerText)
            } else if state.isActive {
                Text(state.addressText)
                    .textSelection(.enabled)
                    .foregroundStyle(.hdrWhite)
                    .accessibilityLabel("Stream address")
            } else if let failure = state.cast.failure ?? state.dlna.failure ?? state.failure {
                Text(failure).foregroundStyle(.hdr(Color.orange))
            } else {
                Text(" ")
            }
        }
        .font(.callout)
        .lineLimit(2)
        .frame(height: 38, alignment: .topLeading)
    }
}

/// The Chromecast half: the devices found, and while casting the pause and volume controls. Fixed height.
struct CastDeviceRow: View {
    @Bindable var model: PlayerModel
    /// Where the slider is while the owner drags it; the Chromecast moves when they let go.
    @State private var dragging: Double?

    var body: some View {
        @Bindable var cast = model.streamState.cast
        VStack(spacing: 6) {
        HStack(spacing: 10) {
            Text("Device").foregroundStyle(.hdrWhite(0.8)).frame(width: 70, alignment: .leading)
            Picker("Device", selection: $cast.selectedID) {
                if cast.devices.isEmpty { Text("Looking for Chromecasts…").tag("") }
                ForEach(cast.devices) { Text($0.name).tag($0.id) }
            }
            .hdrControl()
            .labelsHidden()
            .frame(width: 130, alignment: .leading)
            .disabled(cast.isActive)
            .accessibilityLabel("Chromecast to cast to")
            Button(cast.isPaused ? "Resume" : "Pause") { cast.togglePause() }
                .disabled(cast.phase != .casting)
                .frame(width: 80)
            HStack(spacing: 4) {
                Image(systemName: "speaker.wave.2.fill").hdrSymbol().font(.callout).foregroundStyle(.hdrWhite(0.6)).accessibilityHidden(true)
                Slider(value: Binding(get: { cast.volume }, set: { cast.setVolume($0) }), in: 0...1)
                    .hdrControl()
                    .disabled(cast.phase != .casting)
                    .accessibilityLabel("Chromecast volume")
            }
            .frame(width: 90)
            Spacer(minLength: 0)
        }
        .frame(height: 26)
        HStack(spacing: 10) {
            Slider(value: Binding(get: { dragging ?? min(cast.position, max(1, cast.duration)) }, set: { dragging = $0 }), in: 0...max(1, cast.duration)) { editing in
                if !editing, let target = dragging { Task { await cast.seek(to: target, model: model); dragging = nil } }
            }
            .hdrControl()
            .disabled(!cast.canSeek)
            .opacity(cast.canSeek ? 1 : 0.4)
            .accessibilityLabel("Chromecast position")
            .accessibilityValue(cast.positionText)
            Text(dragging.map { "\(TimeFormatting.clock($0)) / \(TimeFormatting.clock(cast.duration))" } ?? cast.positionText)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.hdrWhite(cast.canSeek ? 0.8 : 0.35))
                .frame(width: 110, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .frame(height: 26)
        HStack(spacing: 10) {
            Toggle("Play the next playlist items", isOn: $cast.continuesWithPlaylist)
                .foregroundStyle(.hdrWhite(0.8))
                .accessibilityLabel("Continue with the next playlist items on the Chromecast")
            Spacer(minLength: 0)
            Text(cast.upNextText)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.hdrWhite(0.6))
                .frame(maxWidth: 190, alignment: .trailing)
        }
        .frame(height: 22)
        Text(cast.previewNote(model: model).isEmpty ? " " : cast.previewNote(model: model))
            .font(.callout)
            .foregroundStyle(.hdr(Color.orange))
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: 36, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { cast.startDiscovery() }
        .onDisappear { cast.stopDiscovery() }
    }
}

/// The DLNA half: the TVs found (searched for only when the owner presses Search or opens this part), pause and a position slider while sending. Fixed height.
struct DLNADeviceRow: View {
    @Bindable var model: PlayerModel
    @State private var dragging: Double?

    var body: some View {
        @Bindable var dlna = model.streamState.dlna
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text("TV").foregroundStyle(.hdrWhite(0.8)).frame(width: 70, alignment: .leading)
                Picker("TV", selection: $dlna.selectedID) {
                    if dlna.devices.isEmpty { Text(dlna.isSearching ? "Looking for TVs…" : "No TV found").tag("") }
                    ForEach(dlna.devices) { Text($0.name).tag($0.id) }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 130, alignment: .leading)
                .disabled(dlna.isActive)
                .accessibilityLabel("TV to send to")
                Button("Search") { Task { await dlna.search() } }
                    .disabled(dlna.isActive || dlna.isSearching)
                    .frame(width: 80)
                Button(dlna.isPaused ? "Resume" : "Pause") { dlna.togglePause() }
                    .disabled(dlna.phase != .playing)
                    .frame(width: 80)
                Spacer(minLength: 0)
            }
            .frame(height: 26)
            HStack(spacing: 10) {
                Slider(value: Binding(get: { dragging ?? min(dlna.position, max(1, dlna.duration)) }, set: { dragging = $0 }), in: 0...max(1, dlna.duration)) { editing in
                    if !editing, let target = dragging { Task { await dlna.seek(to: target, model: model); dragging = nil } }
                }
                .hdrControl()
                .disabled(!dlna.canSeek)
                .opacity(dlna.canSeek ? 1 : 0.4)
                .accessibilityLabel("TV position")
                .accessibilityValue(dlna.positionText)
                Text(dragging.map { "\(TimeFormatting.clock($0)) / \(TimeFormatting.clock(dlna.duration))" } ?? dlna.positionText)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.hdrWhite(dlna.canSeek ? 0.8 : 0.35))
                    .frame(width: 110, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .frame(height: 26)
        }
        .task { if dlna.devices.isEmpty, !dlna.isActive { await dlna.search() } }
    }
}
