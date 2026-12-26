import AVFoundation
import SwiftUI

/// What File ▸ Open Other ▸ Capture Device… knows: the devices it lists, the choices made so far, and whether Open can go. All plain logic, so the tests
/// drive it with a fake catalog.
@MainActor
@Observable
final class CaptureSheetState {
    static let noSound = ""

    let catalog: LiveDeviceCatalog
    var kind: LiveSourceKind = .camera { didSet { if kind != oldValue { clearMessage() } } }
    private(set) var cameras: [LiveDevice] = []
    private(set) var microphones: [LiveDevice] = []
    var cameraID = ""
    var formatID = ""
    var frameRate = 30.0
    /// The microphone that goes with the camera ("" for none).
    var cameraSoundID = CaptureSheetState.noSound
    var microphoneID = ""
    /// Play what the microphone or capture card hears (off for the Mac's own microphone by default would defeat a microphone source, so on).
    var playsSound = true
    var includeSystemSound = false
    var screenSelection: ScreenCaptureBackend.Selection?
    var screenRate = 30.0
    private(set) var isOpening = false
    private(set) var failure: LiveError?
    private(set) var isChoosingScreen = false

    /// Replaced in tests: shows the system picker.
    var chooseScreen: () async -> ScreenCaptureBackend.Selection? = { await ScreenPicker.shared.choose() }

    init(catalog: LiveDeviceCatalog = SystemLiveDeviceCatalog()) {
        self.catalog = catalog
        refresh()
    }

    var selectedCamera: LiveDevice? { cameras.first { $0.id == cameraID } }
    var selectedMicrophone: LiveDevice? { microphones.first { $0.id == microphoneID } }
    var formats: [LiveFormat] { selectedCamera?.formats ?? [] }
    var selectedFormat: LiveFormat? { formats.first { $0.id == formatID } }
    var rates: [Double] { selectedFormat?.frameRates ?? [] }
    static let screenRates: [Double] = [15, 24, 30, 60]

    /// Reads the devices again (the sheet opened, or something was plugged in or out) and keeps the choices that still exist.
    func refresh() {
        cameras = catalog.cameras()
        microphones = catalog.microphones()
        if !cameras.contains(where: { $0.id == cameraID }) { selectCamera(cameras.first?.id ?? "") }
        if !microphones.contains(where: { $0.id == microphoneID }) { microphoneID = microphones.first?.id ?? "" }
        if cameraSoundID != Self.noSound, !microphones.contains(where: { $0.id == cameraSoundID }) { cameraSoundID = Self.noSound }
    }

    func selectCamera(_ id: String) {
        cameraID = id
        guard let choice = LiveFormatList.defaultChoice(for: formats) else { formatID = ""; return }
        formatID = choice.format.id
        frameRate = choice.rate
    }

    /// A new size keeps the frame rate when the size can run at it, else the closest one.
    func selectFormat(_ id: String) {
        formatID = id
        guard let format = selectedFormat, !format.frameRates.isEmpty else { return }
        if !format.frameRates.contains(where: { abs($0 - frameRate) < 0.01 }) {
            frameRate = format.frameRates.min { abs($0 - frameRate) < abs($1 - frameRate) } ?? frameRate
        }
    }

    var hasDevice: Bool {
        switch kind {
        case .camera: !cameras.isEmpty
        case .microphone: !microphones.isEmpty
        case .screen: true
        }
    }

    var canOpen: Bool {
        guard !isOpening, !isChoosingScreen else { return false }
        switch kind {
        case .camera: return selectedCamera != nil
        case .microphone: return selectedMicrophone != nil
        case .screen: return screenSelection != nil
        }
    }

    /// The line under the choices: a permission problem, a missing device, or a hint. Always one line (the sheet reserves room for it).
    var message: String {
        if let failure { return failure.errorDescription ?? "" }
        let access = catalog.access(for: kind)
        if kind != .screen, access == .denied || access == .restricted { return access.sentence(for: kind) }
        switch kind {
        case .camera:
            if cameras.isEmpty { return "No camera found. Connect a camera or a capture card." }
            if let sound = microphones.first(where: { $0.id == cameraSoundID }), sound.isBuiltIn { return "Use headphones: the built-in microphone would pick up the speakers." }
            return "The picture goes straight from the device to the display, with no copy."
        case .microphone:
            if microphones.isEmpty { return "No microphone found." }
            if selectedMicrophone?.isBuiltIn == true, playsSound { return "Use headphones: the built-in microphone would pick up the speakers." }
            return "Sound only. The window shows its level in Playback Statistics."
        case .screen:
            if screenSelection == nil { return "macOS asks which screen or window to share, and shows it only to Reel." }
            return includeSystemSound ? "The Mac's sound is captured for streaming, not played a second time." : "The picture goes from the screen to the window, with no copy."
        }
    }

    /// Whether the line is a problem (shown in color) rather than a hint.
    var messageIsProblem: Bool {
        if failure != nil { return true }
        let access = catalog.access(for: kind)
        return kind != .screen && (access == .denied || access == .restricted)
    }

    /// The System Settings page that fixes the problem, when access is the problem.
    var settingsKind: LiveSourceKind? {
        if let kind = failure?.privacyKind { return kind }
        let access = catalog.access(for: kind)
        return kind != .screen && access == .denied ? kind : nil
    }

    func clearMessage() { failure = nil }

    func request() -> LiveRequest? {
        switch kind {
        case .camera:
            guard let camera = selectedCamera else { return nil }
            var request = LiveRequest(kind: .camera, deviceID: camera.id, width: selectedFormat?.width ?? 0, height: selectedFormat?.height ?? 0, frameRate: frameRate, title: camera.name)
            if cameraSoundID != Self.noSound { request.audioDeviceID = cameraSoundID }
            request.monitorAudio = playsSound
            return request
        case .microphone:
            guard let mic = selectedMicrophone else { return nil }
            return LiveRequest(kind: .microphone, deviceID: mic.id, monitorAudio: playsSound, title: mic.name)
        case .screen:
            guard let selection = screenSelection else { return nil }
            return LiveRequest(kind: .screen, deviceID: nil, width: Int(selection.size.width), height: Int(selection.size.height), frameRate: screenRate, includeSystemAudio: includeSystemSound, title: selection.name)
        }
    }

    func chooseScreenContent() async {
        guard !isChoosingScreen else { return }
        isChoosingScreen = true
        defer { isChoosingScreen = false }
        if let selection = await chooseScreen() { screenSelection = selection; clearMessage() }
    }

    /// Cancel in the sheet: an Open that still waits for macOS's answer opens nothing.
    func cancel() { isCanceled = true }
    @ObservationIgnored private var isCanceled = false

    /// Opens the source in `model`; true when the sheet can close. The window is asked for only once the source can start.
    func open(in model: @autoclosure () -> PlayerModel) async -> Bool {
        guard let request = request(), !isOpening else { return false }
        isOpening = true
        failure = nil
        defer { isOpening = false }
        switch await PlayerModel.liveBackend(for: request, catalog: catalog, screen: screenSelection) {
        case .failure(let error):
            failure = error
            return false
        case .success(let backend):
            guard !isCanceled else { return false }
            model().startLive(backend: backend, request: request)
            return true
        }
    }
}

/// File ▸ Open Other ▸ Capture Device…: cameras and capture cards, microphones, a screen or one window. One fixed-size sheet: the choices change with
/// the kind, the room they take does not.
struct CaptureDeviceSheet: View {
    /// The window the sheet hangs on; the source opens here when it is empty, else in a new window.
    let model: PlayerModel
    @State private var state: CaptureSheetState
    @Environment(\.dismiss) private var dismiss

    init(model: PlayerModel, catalog: LiveDeviceCatalog = LiveDebug.catalog ?? SystemLiveDeviceCatalog()) {
        self.model = model
        _state = State(initialValue: CaptureSheetState(catalog: catalog))
    }

    static let size = CGSize(width: 480, height: 372)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open Capture Device")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Picker("Source", selection: $state.kind) {
                ForEach(LiveSourceKind.allCases) { Text($0.label).tag($0) }
            }
            .hdrControl()
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Kind of source")
            VStack(alignment: .leading, spacing: 10) {
                switch state.kind {
                case .camera: cameraChoices
                case .microphone: microphoneChoices
                case .screen: screenChoices
                }
            }
            .frame(width: 440, height: 138, alignment: .topLeading)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: state.messageIsProblem ? "exclamationmark.triangle.fill" : "info.circle").hdrSymbol()
                    .foregroundStyle(state.messageIsProblem ? .hdr(Color.orange) : .hdrWhite(0.6))
                    .accessibilityHidden(true)
                Text(state.message)
                    .font(.callout)
                    .foregroundStyle(state.messageIsProblem ? .hdr(Color.orange) : .hdrWhite(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Status")
                    .accessibilityValue(state.message)
            }
            .frame(width: 440, height: 46, alignment: .topLeading)
            HStack(spacing: 10) {
                Button("Cancel") { state.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Spacer(minLength: 0)
                Button("Open System Settings") {
                    if let kind = state.settingsKind { NSWorkspace.shared.open(kind.privacyPaneURL) }
                }
                .frame(width: 170)
                .opacity(state.settingsKind == nil ? 0 : 1)
                .disabled(state.settingsKind == nil)
                .accessibilityHidden(state.settingsKind == nil)
                .accessibilityHint("Opens the page of System Settings where Reel can be allowed")
                Button("Open") { open() }
                    .keyboardShortcut(.defaultAction)
                    .frame(width: 90)
                    .disabled(!state.canOpen)
            }
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in state.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in state.refresh() }
    }

    private func open() {
        Task { @MainActor in
            if await state.open(in: target) { dismiss() }
        }
    }

    /// Where the source goes is decided when Open is pressed: the sheet's own window when it is empty, else a new one.
    private var target: PlayerModel { WindowManager.shared.windowForLiveSource(from: model) }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.hdrWhite).frame(width: 110, alignment: .leading)
    }

    @ViewBuilder private var cameraChoices: some View {
        if state.cameras.isEmpty {
            emptyState("camera", "No camera or capture card found")
        } else {
            HStack(spacing: 10) {
                label("Camera")
                Picker("Camera", selection: Binding(get: { state.cameraID }, set: { state.selectCamera($0) })) {
                    ForEach(state.cameras) { Text($0.isExternal ? "\($0.name) (external)" : $0.name).tag($0.id) }
                }
                .hdrControl()
                .labelsHidden().frame(width: 320, alignment: .leading)
                .accessibilityLabel("Camera")
            }
            HStack(spacing: 10) {
                label("Size")
                Picker("Size", selection: Binding(get: { state.formatID }, set: { state.selectFormat($0) })) {
                    ForEach(state.formats) { Text($0.label).tag($0.id) }
                }
                .hdrControl()
                .labelsHidden().frame(width: 170, alignment: .leading)
                .accessibilityLabel("Picture size")
                Picker("Frame rate", selection: $state.frameRate) {
                    ForEach(state.rates, id: \.self) { Text(LiveFormatList.rateLabel($0)).tag($0) }
                }
                .hdrControl()
                .labelsHidden().frame(width: 140, alignment: .leading)
                .accessibilityLabel("Frame rate")
            }
            HStack(spacing: 10) {
                label("Sound")
                Picker("Sound", selection: $state.cameraSoundID) {
                    Text("None").tag(CaptureSheetState.noSound)
                    ForEach(state.microphones) { Text($0.name).tag($0.id) }
                }
                .hdrControl()
                .labelsHidden().frame(width: 320, alignment: .leading)
                .accessibilityLabel("Sound with the picture")
            }
        }
    }

    @ViewBuilder private var microphoneChoices: some View {
        if state.microphones.isEmpty {
            emptyState("mic", "No microphone found")
        } else {
            HStack(spacing: 10) {
                label("Microphone")
                Picker("Microphone", selection: $state.microphoneID) {
                    ForEach(state.microphones) { Text($0.isExternal ? "\($0.name) (external)" : $0.name).tag($0.id) }
                }
                .hdrControl()
                .labelsHidden().frame(width: 320, alignment: .leading)
                .accessibilityLabel("Microphone")
            }
            HStack(spacing: 10) {
                label("")
                Toggle("Play the sound", isOn: $state.playsSound)
                    .accessibilityHint("Turn off to watch the level only")
            }
        }
    }

    @ViewBuilder private var screenChoices: some View {
        HStack(spacing: 10) {
            label("Content")
            Button(state.screenSelection == nil ? "Choose Screen or Window…" : "Choose Again…") {
                Task { @MainActor in await state.chooseScreenContent() }
            }
            .frame(width: 190)
            .disabled(state.isChoosingScreen)
            Text(state.screenSelection?.name ?? "Nothing chosen")
                .foregroundStyle(.hdrWhite(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 130, alignment: .leading)
        }
        HStack(spacing: 10) {
            label("Frame rate")
            Picker("Frame rate", selection: $state.screenRate) {
                ForEach(CaptureSheetState.screenRates, id: \.self) { Text(LiveFormatList.rateLabel($0)).tag($0) }
            }
            .hdrControl()
            .labelsHidden().frame(width: 140, alignment: .leading)
            .accessibilityLabel("Frame rate")
        }
        HStack(spacing: 10) {
            label("")
            Toggle("Include the Mac's sound", isOn: $state.includeSystemSound)
        }
    }

    private func emptyState(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).hdrSymbol().font(.system(size: 28, weight: .light)).foregroundStyle(.hdrWhite(0.5)).accessibilityHidden(true)
            Text(text).foregroundStyle(.hdrWhite(0.7))
        }
        .frame(width: 440, height: 110)
    }
}
