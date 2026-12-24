import AppKit
import AVFoundation
import AVKit
import Observation
import SwiftUI

/// The route picker button of the control bar. A subclass only so the window can find it to open it from the menu.
final class ReelRoutePickerView: AVRoutePickerView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        AirPlayPickerRegistry.update(self)
    }

    /// The button inside, which `performClick` can press.
    var pickerButton: NSButton? { subviews.compactMap { $0 as? NSButton }.first }
}

@MainActor
enum AirPlayPickerRegistry {
    private static var pickers: [ObjectIdentifier: WeakPicker] = [:]
    private struct WeakPicker { weak var view: ReelRoutePickerView? }

    static func update(_ view: ReelRoutePickerView) {
        pickers = pickers.filter { $0.value.view != nil }
        if let window = view.window { pickers[ObjectIdentifier(window)] = WeakPicker(view: view) }
    }

    static func picker(in window: NSWindow) -> ReelRoutePickerView? { pickers[ObjectIdentifier(window)]?.view }
}

final class TransientPickerCloser: NSObject, AVRoutePickerViewDelegate {
    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        MainActor.assumeIsolated {
            routePickerView.removeFromSuperview()
            if AirPlayActions.transient === routePickerView { AirPlayActions.transient = nil }
        }
    }
}

/// The bar's AirPlay button: Apple's own picker, fixed at the size of the other bar buttons.
struct AirPlayPickerButton: NSViewRepresentable {
    /// The native engine's player; nil for the extended engine (its sound follows the Mac's sound output).
    let player: AVPlayer?

    func makeNSView(context: Context) -> ReelRoutePickerView {
        let view = ReelRoutePickerView(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(NSColor.white.withAlphaComponent(0.85), for: .normal)   // HDR-exempt: raised with the button
        view.setRoutePickerButtonColor(NSColor.white, for: .normalHighlighted)   // HDR-exempt: raised with the button
        view.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .active)   // HDR-exempt: raised with the button
        view.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .activeHighlighted)   // HDR-exempt: raised with the button
        view.player = player
        return view
    }

    func updateNSView(_ view: ReelRoutePickerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// The control bar item.
struct AirPlayBarButton: View {
    let model: PlayerModel

    var body: some View {
        AirPlayPickerButton(player: (model.engine as? NativeEngine)?.player)
            .hdrControl()
            .frame(width: 34, height: 34)
            .help(AirPlayActions.buttonHelp(for: model))
            .accessibilityLabel("AirPlay")
            .accessibilityHint(AirPlayActions.buttonHelp(for: model))
            .accessibilityAddTraits(.isButton)
    }
}

/// What the AirPlay menu and button do for a player window.
@MainActor
enum AirPlayActions {
    static func capability(for model: PlayerModel?) -> AirPlayCapability {
        guard let model, model.hasMedia else { return .nothingOpen }
        return .of(engine: model.engineKind, hasPicture: model.info?.primaryVideo != nil)
    }

    /// Whether the control bar shows the AirPlay button: a destination was found and something is open.
    static func showsButton(for model: PlayerModel) -> Bool { model.hasMedia && AirPlayRoutes.shared.routesAvailable }

    static func buttonHelp(for model: PlayerModel) -> String {
        switch capability(for: model) {
        case .soundOnly(let hasPicture): hasPicture ? "AirPlay: sound only. \(AirPlayText.needsConverting) to send the picture" : "AirPlay"
        default: "AirPlay"
        }
    }

    static func externalPlaybackActive(for model: PlayerModel?) -> Bool { (model?.engine as? NativeEngine)?.player.isExternalPlaybackActive ?? false }

    /// The statistics row text.
    static func statisticsLine(engine: EngineKind?, hasPicture: Bool, externalPlaybackActive: Bool) -> String? {
        AirPlayText.statistics(capability: .of(engine: engine, hasPicture: hasPicture), externalPlaybackActive: externalPlaybackActive,
                               routesAvailable: AirPlayRoutes.shared.routesAvailable, output: AirPlayRoutes.shared.output ?? AudioOutputRoute.current())
    }

    static func status(for model: PlayerModel?) -> String {
        AirPlayText.menuStatus(capability: capability(for: model), externalPlaybackActive: externalPlaybackActive(for: model),
                               routesAvailable: AirPlayRoutes.shared.routesAvailable, output: AirPlayRoutes.shared.output)
    }

    /// Opens the destination list: presses the bar's button when it is in the window, otherwise a button placed at the window's lower right.
    static var transient: ReelRoutePickerView?
    /// Takes the invisible button away again when its list closes, so that a click there reaches the video.
    private static let closer = TransientPickerCloser()
    /// Opens the list. Replaced in tests, which must show nothing.
    static var press: (NSButton) -> Void = { $0.performClick(nil) }

    static func chooseDestination(for model: PlayerModel) {
        guard model.hasMedia, let window = model.windowController?.window, let content = window.contentView else { return }
        model.noteActivity()
        openList(in: window, content: content, player: (model.engine as? NativeEngine)?.player)
    }

    static func openList(in window: NSWindow, content: NSView, player: AVPlayer?) {
        if let picker = AirPlayPickerRegistry.picker(in: window), picker.window === window, let button = picker.pickerButton {
            // It may still hold the player of the file that was open before.
            if picker.player !== player { picker.player = player }
            press(button)
            return
        }
        transient?.removeFromSuperview()
        let picker = ReelRoutePickerView(frame: NSRect(x: content.bounds.maxX - 64, y: 64, width: 34, height: 34))
        picker.autoresizingMask = [.minXMargin, .maxYMargin]
        picker.isRoutePickerButtonBordered = false
        picker.alphaValue = 0.01
        picker.player = player
        picker.delegate = closer
        content.addSubview(picker)
        transient = picker
        if let button = picker.pickerButton { press(button) }
    }

    // MARK: Converting

    /// The state of the one conversion at a time: shown in the menu status while it runs.
    static func convertForAirPlay(_ model: PlayerModel) {
        guard let source = model.url, source.isFileURL, AirPlayConversion.shared.isRunning == false, let provider = AirPlayPreparation.provider, provider.unavailableReason == nil else { return }
        // Held weakly: the conversion takes minutes and the window may be closed meanwhile.
        AirPlayConversion.shared.run(source: source, provider: provider) { [weak model] copy in
            guard let copy, let model, !model.hasShutDown else { return }
            // Only the window that still shows the film moves to the copy, from where it is now.
            guard model.url == source else {
                model.flash(symbol: "airplayvideo", text: "The AirPlay copy is ready: \(copy.lastPathComponent)", duration: 4)
                return
            }
            let time = model.currentTime
            model.open(copy, autoplay: true)
            if time > 1 { model.fallbackSeek = time }
        }
    }
}

/// A conversion in progress.
@MainActor
@Observable
final class AirPlayConversion {
    static let shared = AirPlayConversion()

    private(set) var isRunning = false
    private(set) var progress: Double = 0
    private(set) var failure: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func run(source: URL, provider: any AirPlayPreparing, finished: @escaping @MainActor (URL?) -> Void) {
        guard !isRunning else { return }
        isRunning = true
        progress = 0
        failure = nil
        task = Task { @MainActor in
            defer { isRunning = false; task = nil }
            do {
                let copy = try await provider.prepareAirPlayCopy(of: source) { value in Task { @MainActor in AirPlayConversion.shared.progress = value } }
                finished(copy)
            } catch is CancellationError {
                finished(nil)
            } catch {
                failure = error.localizedDescription
                finished(nil)
            }
        }
    }

    func cancel() { task?.cancel() }
}
