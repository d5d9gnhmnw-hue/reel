import AppKit
import AVFoundation
import Observation
import SwiftUI

extension HDRReportInput {
    /// Gathers the live facts. `patternWindow` marks which screen holds the test pattern, if it is open.
    @MainActor
    static func current(patternWindow: NSWindow? = nil, layerRequest: String? = nil) -> HDRReportInput {
        var model = [UInt8](repeating: 0, count: 128)
        var size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        var input = HDRReportInput()
        input.appVersion = Platform.appVersion
        input.build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "dev"
        input.osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        input.modelIdentifier = String(cString: model)
        input.screens = NSScreen.screens.map { s in
            Screen(name: s.localizedName.isEmpty ? "Display" : s.localizedName, width: Int(s.frame.width), height: Int(s.frame.height),
                   scale: Int(s.backingScaleFactor), refreshRate: s.maximumFramesPerSecond,
                   potentialHeadroom: Double(s.maximumPotentialExtendedDynamicRangeColorComponentValue),
                   currentHeadroom: Double(s.maximumExtendedDynamicRangeColorComponentValue),
                   referenceHeadroom: Double(s.maximumReferenceExtendedDynamicRangeColorComponentValue),
                   holdsPattern: patternWindow?.screen === s)
        }
        input.layerRequest = layerRequest ?? {
            let layer = AVSampleBufferDisplayLayer()
            EDR.requestFullRange(on: layer)
            return "\"\(layer.preferredDynamicRange.rawValue)\" (full HDR range)"
        }()
        input.eligibleForHDRPlayback = AVPlayer.eligibleForHDRPlayback
        input.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        input.thermalState = thermal
        input.interface = interfaceHighlights(on: patternWindow?.screen ?? NSScreen.main, lowPowerMode: input.lowPowerMode)
        let manager = WindowManager.shared
        let playing = [manager.current].compactMap { $0 } + manager.controllers.map(\.model)
        if let player = playing.first(where: { $0.hasMedia && $0.engine != nil }), let engine = player.engine {
            let hdr = engine.hdrStatus
            let entry = LastPlayedVideo.entry(fileName: player.url?.lastPathComponent ?? "unknown", engine: engine.kind, hdr: hdr)
            input.video = Video(fileName: entry.fileName, engine: entry.engine, hdrFormat: entry.hdrFormat,
                                dynamicRange: entry.dynamicRange, dynamicHDR: entry.dynamicHDR)
        } else if let last = LastPlayedVideo.latest {
            input.video = Video(fileName: last.fileName, engine: last.engine, hdrFormat: last.hdrFormat,
                                dynamicRange: last.dynamicRange, dynamicHDR: last.dynamicHDR, isLastPlayed: true)
        }
        return input
    }
}

extension HDRReportInput {
    /// The setting, the headroom of the screen and the peak the interface would ask for there, as the app resolves them.
    @MainActor
    static func interfaceHighlights(on screen: NSScreen?, lowPowerMode: Bool, headroom: Double? = nil, a11y: ReelA11y? = nil,
                                    strength: InterfaceHDRStrength? = nil) -> InterfaceHighlights {
        let a11y = a11y ?? ReelA11y.current, strength = strength ?? Preferences.shared.interfaceHDR
        let live = headroom == nil && HDRInterface.simulatedHeadroom == nil ? EDR.display(of: screen).currentHeadroom : 1
        let headroom = headroom ?? HDRInterface.simulatedHeadroom ?? EDR.display(of: screen).potentialHeadroom
        let peak = HDRInterface.resolve(strength: strength, displayHeadroom: headroom, liveHeadroom: live, a11y: a11y, lowPowerMode: lowPowerMode).peak
        return InterfaceHighlights(setting: strength.label, displayHeadroom: headroom, peak: peak,
                                   offReasons: peak > 1 ? [] : HDRInterface.offReasons(strength: strength, displayHeadroom: headroom, a11y: a11y, lowPowerMode: lowPowerMode))
    }
}

/// Live state behind the window: refreshed twice a second and when the window changes screens.
@MainActor
@Observable
final class HDRPatternModel {
    var displayName = ""
    var isHDRCapable = false
    var potentialHeadroom = 1.0
    var currentHeadroom = 1.0
    var layerRequest = ""
    var eligible = false
    var verdict: HDRVerdict = .checking
    var copied = false

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var layerProvider: () -> AVSampleBufferDisplayLayer? = { nil }
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastScreen: NSScreen?
    @ObservationIgnored private var stuckSince = Date()

    /// Models alive right now (a closed window must not keep its model).
    nonisolated(unsafe) static var liveCount = 0
    init() { Self.liveCount += 1 }
    deinit { Self.liveCount -= 1 }

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func refresh() {
        let screen = window?.screen ?? NSScreen.main
        if screen !== lastScreen { lastScreen = screen; stuckSince = Date() }
        let d = EDR.display(of: screen)
        displayName = d.name.isEmpty ? "Display" : d.name
        isHDRCapable = d.isHDRCapable
        potentialHeadroom = d.potentialHeadroom
        currentHeadroom = d.currentHeadroom
        eligible = AVPlayer.eligibleForHDRPlayback
        if let layer = layerProvider() {
            layerRequest = EDR.requestsFullRange(layer) ? "full HDR range (\"\(layer.preferredDynamicRange.rawValue)\")" : "\"\(layer.preferredDynamicRange.rawValue)\" (not full range)"
        }
        if d.currentHeadroom > 1.05 { stuckSince = Date() }
        verdict = HDRVerdict.choose(isHDRCapable: d.isHDRCapable, currentHeadroom: d.currentHeadroom,
                                    secondsWithoutHeadroom: Date().timeIntervalSince(stuckSince))
    }

    func copyReport() {
        let text = HDRReport.text(HDRReportInput.current(patternWindow: window, layerRequest: layerRequest.isEmpty ? nil : layerRequest))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Announcer.post("HDR report copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.copied = false }
    }
}

/// Hosts the AVSampleBufferDisplayLayer that shows the pattern, with the same EDR request the engines use.
final class HDRPatternNSView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var port: VideoPort!
    private var sample: CMSampleBuffer?
    private var timer: Timer?
    private var enqueueInFlight = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The frame carries DisplayImmediately, so the synchronizer's clock (stopped) never holds it back.
        port = VideoPort(synchronizer: synchronizer, renderer: displayLayer.sampleBufferRenderer) { [weak self] _ in
            Task { @MainActor in self?.port.flush() }
        }
        wantsLayer = true
        layer = CALayer()
        displayLayer.videoGravity = .resize
        MainActor.assumeIsolated { EDR.requestFullRange(on: displayLayer) }
        layer?.addSublayer(displayLayer)
        if let buffer = HDRPattern.makePixelBuffer() { sample = HDRPattern.makeSampleBuffer(from: buffer) }
        enqueue()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    /// Hands the frame to the renderer unless an earlier enqueue is still waiting for room (the receiver's
    /// enqueue suspends while the renderer is full).
    func enqueue() {
        guard let sample, !enqueueInFlight else { return }
        enqueueInFlight = true
        Task { @MainActor [port] in
            _ = await port?.enqueue(sample)
            self.enqueueInFlight = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSWindow.didChangeScreenNotification, object: window)
        // Cheap insurance against a flushed layer: the same frame, again, twice a second.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.enqueue() }
        }
        screenChanged()
    }

    @objc private func screenChanged() {
        Task { @MainActor [port] in
            await port?.flush(removingDisplayedImage: false)
            self.enqueue()
        }
    }

    deinit {
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        let (port, synchronizer) = (port, synchronizer)
        Task { await port?.detach(from: synchronizer) }
    }
}

private struct HDRPatternSurface: NSViewRepresentable {
    let model: HDRPatternModel
    func makeNSView(context: Context) -> HDRPatternNSView {
        let view = HDRPatternNSView(frame: .zero)
        model.layerProvider = { [weak view] in view?.displayLayer }
        return view
    }
    func updateNSView(_ nsView: HDRPatternNSView, context: Context) {}
}

struct HDRPatternView: View {
    let model: HDRPatternModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HDRPatternSurface(model: model)
                .aspectRatio(CGFloat(HDRPattern.width) / CGFloat(HDRPattern.height), contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.black)
                .overlay(Rectangle().stroke(Color.secondary.opacity(0.5), lineWidth: 1))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("HDR test pattern")
                .accessibilityValue("Four bands at \(HDRPattern.labels.joined(separator: ", "))")
                .accessibilityAddTraits(.isImage)
            HStack(spacing: 0) {
                ForEach(HDRPattern.labels, id: \.self) { label in
                    Text(label).font(.callout).frame(maxWidth: .infinity)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Band brightness")
            .accessibilityValue(HDRPattern.labels.joined(separator: ", "))
            Text(model.verdict.text)
                .font(.headline)
                .foregroundStyle(model.verdict.isGood ? Color.green : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                row("Display", model.displayName)
                row("HDR", model.isHDRCapable ? "HDR capable: up to \(HDRStatus.times(model.potentialHeadroom)) SDR white" : "SDR only")
                row("Headroom now", HDRStatus.times(model.currentHeadroom))
                row("Reel's layer asks for", model.layerRequest)
                row("macOS eligibleForHDRPlayback", model.eligible ? "yes" : "no")
                row("Reel", "\(Platform.appVersion) (build \((Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "dev"))")
            }
            .font(.callout)
            HStack {
                Spacer()
                Button(model.copied ? "Copied" : "Copy Report") { model.copyReport() }
                    .frame(width: 120)
                    .accessibilityLabel("Copy Report")
                    .accessibilityValue(model.copied ? "Copied" : "")
                    .accessibilityHint("Copies the HDR facts for this Mac to the clipboard")
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 600)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing).accessibilityHidden(true)
            Text(value).textSelection(.enabled).accessibilityLabel("\(title): \(value)")
        }
    }
}

/// The observer tokens of a utility window (the HDR pattern, Network); the close handler removes them from inside one of the observer blocks.
/// Only the main queue touches it, so it can be captured by those blocks.
final class ObserverTokens: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []
    func add(_ token: NSObjectProtocol) { tokens.append(token) }
    func removeAll() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
    }
}

/// Owns the single HDR test pattern window.
@MainActor
enum HDRPatternWindow {
    private(set) static var window: NSWindow?
    private static var model: HDRPatternModel?

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let model = HDRPatternModel()
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 640),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        panel.title = "HDR Test Pattern"
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: HDRPatternView(model: model))
        panel.center()
        model.window = panel
        // The center keeps each observer block alive until it is removed, so the blocks hold the model weakly
        // and the close handler removes both observers.
        let tokens = ObserverTokens()
        tokens.add(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak model] _ in
            MainActor.assumeIsolated {
                model?.stop()
                tokens.removeAll()
                window = nil; Self.model = nil
            }
        })
        tokens.add(NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: panel, queue: .main) { [weak model] _ in
            MainActor.assumeIsolated { model?.refresh() }
        })
        window = panel
        Self.model = model
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
        model.start()
    }
}
