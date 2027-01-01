import AppKit
import SwiftUI

/// Video ▸ Video Adjustments…: a small floating panel for the front window's video. Five color sliders, three filters, presets, an on/off switch that
/// keeps the values, and Reset. Everything is live: the picture changes while a slider moves, playing or paused.
///
/// Fixed size, so nothing moves when a value changes: value text has a fixed width and the per-slider reset sits in a reserved place.
struct VideoAdjustmentsView: View {
    static let size = CGSize(width: 340, height: 548)

    @Bindable var model: PlayerModel
    @Environment(\.reelA11y) private var a11y

    private var picture: PictureAdjustments { model.look.picture }
    private var reason: String? { model.pictureUnavailableReason }
    private var disabled: Bool { reason != nil || !model.canChangeVideo }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header.disabled(disabled)
            Group {
                row("Brightness", value: percent(picture.brightness, signed: true), neutral: picture.brightness == 0,
                    binding: edit(\.brightness), range: PictureAdjustments.brightnessRange, reset: 0)
                row("Contrast", value: percent(picture.contrast), neutral: picture.contrast == 1,
                    binding: edit(\.contrast), range: PictureAdjustments.contrastRange, reset: 1)
                row("Saturation", value: percent(picture.saturation), neutral: picture.saturation == 1,
                    binding: edit(\.saturation), range: PictureAdjustments.saturationRange, reset: 1)
                row("Hue", value: String(format: "%+.0f°", picture.hue), neutral: picture.hue == 0,
                    binding: edit(\.hue), range: PictureAdjustments.hueRange, reset: 0)
                row("Gamma", value: String(format: "%.2f", picture.gamma), neutral: picture.gamma == 1,
                    binding: edit(\.gamma), range: PictureAdjustments.gammaRange, reset: 1)
            }
            .disabled(disabled)
            Text("Filters")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.hdrWhite(0.7))
                .textCase(.uppercase)
                .padding(.top, 2)
                .accessibilityAddTraits(.isHeader)
            Group {
                row("Sharpen", value: percent(picture.sharpen), neutral: picture.sharpen == 0,
                    binding: edit(\.sharpen), range: PictureAdjustments.filterRange, reset: 0)
                row("Denoise", value: percent(picture.denoise), neutral: picture.denoise == 0,
                    binding: edit(\.denoise), range: PictureAdjustments.filterRange, reset: 0)
                row("Deband", value: percent(picture.deband), neutral: picture.deband == 0,
                    binding: edit(\.deband), range: PictureAdjustments.filterRange, reset: 0)
            }
            .disabled(disabled)
            Spacer(minLength: 0)
            footer
        }
        .padding(18)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video Adjustments")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Toggle("Adjustments", isOn: Binding(get: { model.look.pictureOn }, set: { model.setPictureOn($0) }))
                .hdrControl()
                .toggleStyle(.switch)
                .controlSize(.small)
                .foregroundStyle(.hdrWhite)
                .disabled(picture.isNeutral)
                .accessibilityLabel("Apply adjustments")
                .frame(width: 140, alignment: .leading)
            Spacer(minLength: 0)
            Menu("Preset") {
                ForEach(PictureAdjustments.Preset.allCases) { preset in
                    Button(preset.title) { model.applyPreset(preset) }
                }
            }
            .hdrControl()
            .menuStyle(.button)
            .fixedSize()
            .frame(width: 100, alignment: .trailing)
            .accessibilityLabel("Preset")
        }
        .frame(height: 24)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(statusText)
                .font(.system(size: 11))
                .foregroundStyle(reason == nil ? .hdrWhite(0.7) : .hdr(Color.orange))
                .lineLimit(3)
                .frame(height: 44, alignment: .topLeading)
                .accessibilityLabel("Status")
                .accessibilityValue(statusText)
            HStack {
                Toggle("Every video", isOn: Binding(get: { Preferences.shared.pictureForEveryVideo }, set: { on in
                    Preferences.shared.pictureForEveryVideo = on
                    if on { Preferences.shared.everyVideoPicture = model.look.picture } else { WindowManager.shared.controllers.forEach { $0.model.takeOwnPictureBack() } }
                }))
                .hdrControl()
                .toggleStyle(.checkbox)
                .foregroundStyle(.hdrWhite(0.85))
                .help("Use one set of sliders for every video. What a video had of its own comes back when this is off.")
                .disabled(!model.canChangeVideo || (disabled && !Preferences.shared.pictureForEveryVideo))
                .accessibilityLabel("Apply to every video")
                Spacer(minLength: 0)
                Button("Reset All") { model.resetPicture() }
                    .frame(width: 100)
                    .disabled(!model.canResetPicture)
                    .accessibilityLabel("Reset all adjustments")
            }
        }
    }

    private var statusText: String {
        if let reason { return reason }
        if !model.canChangeVideo { return MenuReasons.noVideo }
        if picture.isNeutral { return "Nothing is adjusted: the picture goes to the display exactly as decoded." }
        if !model.look.pictureOn { return "Adjustments are off. The values are kept." }
        return model.engine?.pictureProcessingSummary ?? "Adjusted on the GPU."
    }

    private func percent(_ v: Double, signed: Bool = false) -> String { String(format: signed ? "%+.0f%%" : "%.0f%%", v * 100) }

    private func edit(_ path: WritableKeyPath<PictureAdjustments, Double>) -> Binding<Double> {
        Binding(get: { model.look.picture[keyPath: path] }, set: { value in
            var next = model.look.picture
            // The slider's own rounding leaves "almost neutral" values; the middle detent is exact.
            next[keyPath: path] = value
            model.setPicture(next)
        })
    }

    /// One slider: name, slider, value. Double-clicking the name or the value sets it back; the small arrow does the same and sits in a reserved place.
    private func row(_ name: String, value: String, neutral: Bool, binding: Binding<Double>, range: ClosedRange<Double>, reset: Double) -> some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(.hdrWhite)
                .frame(width: 68, alignment: .leading)
                .onTapGesture(count: 2) { binding.wrappedValue = reset }
            Slider(value: binding, in: range)
                .hdrControl()
                .controlSize(.small)
                .accessibilityLabel(name)
                .accessibilityValue(value)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(neutral ? .hdrWhite(0.6) : .hdr(Color.accentColor))
                .frame(width: 46, alignment: .trailing)
                .onTapGesture(count: 2) { binding.wrappedValue = reset }
            Button { binding.wrappedValue = reset } label: {
                Image(systemName: "arrow.counterclockwise").hdrSymbol()
                    .font(.system(size: 10, weight: .regular))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.hdrWhite(0.8))
            .opacity(neutral ? 0 : 1)
            .disabled(neutral)
            .accessibilityLabel("Reset \(name)")
            .help("Reset \(name)")
        }
        .frame(height: 24)
    }
}

/// The floating window that hosts the panel; it follows whichever player window is in front.
@MainActor
enum VideoAdjustmentsWindow {
    private static var window: NSPanel?

    static var isOpen: Bool { window?.isVisible == true }
    static var current: NSWindow? { window }

    static func show() {
        if let window { window.orderFront(nil); return }
        let hosting = NSHostingController(rootView: PanelRoot().reelA11yEnvironment().reelHDREnvironment())
        hosting.sizingOptions = []
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: VideoAdjustmentsView.size), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Video Adjustments"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(VideoAdjustmentsView.size)
        panel.contentMinSize = VideoAdjustmentsView.size
        panel.contentMaxSize = VideoAdjustmentsView.size
        if let front = WindowManager.shared.current?.windowController?.window {
            let f = front.frame
            panel.setFrameOrigin(NSPoint(x: f.maxX + 16 > (front.screen?.visibleFrame.maxX ?? 1e9) - VideoAdjustmentsView.size.width ? f.minX + 24 : f.maxX + 16, y: f.maxY - VideoAdjustmentsView.size.height))
        } else { panel.center() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil }
        }
        window = panel
        panel.orderFront(nil)
    }

    static func close() { window?.close() }

    private struct PanelRoot: View {
        private let manager = WindowManager.shared
        var body: some View {
            if let model = manager.current {
                VideoAdjustmentsView(model: model).id(ObjectIdentifier(model))
            } else {
                Text(MenuReasons.noVideo)
                    .foregroundStyle(.hdrWhite(0.7))
                    .frame(width: VideoAdjustmentsView.size.width, height: VideoAdjustmentsView.size.height)
            }
        }
    }
}
