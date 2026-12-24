import AppKit
import SwiftUI

/// Audio ▸ Equalizer…: ten vertical sliders and a preamp, a preset menu, the curve they draw, an on/off switch that keeps the curve, and Reset.
/// Every change reaches the sound that is playing (the extended engine replaces its queued sound a fraction of a second after the sliders stop; the
/// native engine's tap follows at once). One fixed size: nothing in it changes size with the values.
struct EqualizerView: View {
    let audio: AudioSettings
    var onClose: () -> Void = {}

    static let size = CGSize(width: 620, height: 450)
    static let curveHeight: CGFloat = 112
    static let sliderHeight: CGFloat = 170
    static let columnWidth: CGFloat = 50

    var body: some View {
        VStack(spacing: 0) {
            header
            HDRDivider()
            curve
                .padding(.horizontal, 20)
                .padding(.top, 12)
            sliders
                .padding(.horizontal, 12)
                .padding(.top, 6)
            Spacer(minLength: 0)
            HDRDivider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .onExitCommand { onClose() }
    }

    /// Save Preset…: asks for the name over the Equalizer window, and says so when it cannot be used.
    private func savePreset() {
        let (alert, name) = PresetName.makeAlert()
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn, !audio.saveCurrent(as: name.text) else { return }
            let refusal = ReelAlert()
            refusal.messageText = "That name cannot be used"
            refusal.informativeText = "Use a name that is not one of the built-in presets, up to 40 characters."
            if let window = EqualizerWindow.current { refusal.beginSheetModal(for: window) } else { _ = refusal.runModal() }
        }
        if let window = EqualizerWindow.current { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Toggle("Equalizer on", isOn: Binding(get: { audio.equalizer.enabled }, set: { audio.equalizer = audio.equalizer.switched($0) }))
                .hdrControl()
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Equalizer on")
            Text("On")
                .foregroundStyle(.hdrWhite(audio.equalizer.enabled ? 0.9 : 0.5))
                .frame(width: 24, alignment: .leading)
                .accessibilityHidden(true)
            Menu {
                ForEach(EqualizerPreset.allCases, id: \.self) { preset in
                    Button(action: { audio.choose(preset) }) {
                        if audio.presetTitle == preset.title { Label(preset.title, systemImage: "checkmark") } else { Text(preset.title) }
                    }
                }
                if !audio.savedPresets.isEmpty {
                    Divider()
                    ForEach(audio.savedPresets) { saved in
                        Button(action: { audio.choose(saved: saved) }) {
                            if audio.presetTitle == saved.name { Label(saved.name, systemImage: "checkmark") } else { Text(saved.name) }
                        }
                    }
                    Divider()
                    Menu("Delete Preset") {
                        ForEach(audio.savedPresets) { saved in Button(saved.name) { audio.delete(saved: saved) } }
                    }
                }
                Divider()
                Button("Save Preset…") { savePreset() }
            } label: {
                Text(audio.presetTitle).lineLimit(1)
            }
            .frame(width: 210)
            .accessibilityLabel("Preset")
            .accessibilityValue(audio.presetTitle)
            Spacer(minLength: 0)
            Button("Reset") { audio.reset() }
                .frame(width: 80)
                .disabled(audio.equalizer.isFlat)
                .accessibilityHint("Puts every slider and the preamp back to zero")
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    // MARK: Curve

    private var curve: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.hdrWhite(0.05))
            ForEach([-12.0, -6.0, 0.0, 6.0, 12.0], id: \.self) { db in
                Path { p in
                    let y = Self.y(db: db, height: Self.curveHeight)
                    p.move(to: CGPoint(x: 8, y: y)); p.addLine(to: CGPoint(x: Self.size.width - 48, y: y))
                }
                .stroke(.hdrWhite(db == 0 ? 0.3 : 0.12), lineWidth: db == 0 ? 1 : 0.5)
            }
            ResponseCurve(curve: audio.equalizer, height: Self.curveHeight)
                .stroke(.hdr(Color.accentColor).opacity(audio.equalizer.enabled ? 1 : 0.35), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .padding(.horizontal, 8)
        }
        .frame(height: Self.curveHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Frequency response of the equalizer")
        .accessibilityValue(responseDescription)
    }

    static func y(db: Double, height: CGFloat) -> CGFloat {
        let range = 18.0
        return height / 2 - CGFloat(max(-range, min(range, db)) / range) * (height / 2 - 6)
    }

    private var responseDescription: String {
        let c = audio.equalizer
        guard c.enabled else { return "Off" }
        if c.isFlat { return "Flat" }
        let parts = zip(EqualizerCurve.labels, c.gains).filter { $0.1 != 0 }.map { "\($0.0) hertz \(Self.signed($0.1)) decibels" }
        return (c.preampDB == 0 ? "" : "preamp \(Self.signed(c.preampDB)) decibels, ") + parts.joined(separator: ", ")
    }

    // MARK: Sliders

    private var sliders: some View {
        HStack(spacing: 0) {
            column(title: "Preamp", value: Binding(get: { audio.equalizer.preampDB }, set: { setPreamp($0) }), range: EqualizerCurve.preampRange)
            Rectangle().fill(.hdrWhite(0.15)).frame(width: 1, height: Self.sliderHeight + 40)
            ForEach(0..<EqualizerCurve.bandCount, id: \.self) { band in
                column(title: EqualizerCurve.labels[band], value: Binding(get: { audio.equalizer.gains[band] }, set: { setGain($0, band: band) }), range: EqualizerCurve.gainRange)
            }
        }
    }

    private func column(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 6) {
            Text(Self.signed(value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.hdrWhite(audio.equalizer.enabled ? 0.9 : 0.5))
                .frame(width: Self.columnWidth, height: 16)
            EqualizerSlider(value: value, range: range, height: Self.sliderHeight, enabled: audio.equalizer.enabled)
                .accessibilityLabel(title == "Preamp" ? "Preamp" : "\(title) hertz")
                .accessibilityValue("\(Self.signed(value.wrappedValue)) decibels")
            Text(title)
                .font(.caption)
                .foregroundStyle(.hdrWhite(0.7))
                .frame(width: Self.columnWidth, height: 16)
                .accessibilityHidden(true)
        }
        .frame(width: Self.columnWidth)
    }

    private func setGain(_ value: Double, band: Int) {
        var c = audio.equalizer
        c.gains[band] = value
        // Moving a slider is a choice to hear it: the switch turns on.
        c.enabled = true
        audio.equalizer = c
    }

    private func setPreamp(_ value: Double) {
        var c = audio.equalizer
        c.preampDB = value
        c.enabled = true
        audio.equalizer = c
    }

    /// "+3.5", "−6", "0"
    static func signed(_ value: Double) -> String {
        if value == 0 { return "0" }
        let text = value == value.rounded() ? String(format: "%.0f", abs(value)) : String(format: "%.1f", abs(value))
        return (value < 0 ? "−" : "+") + text
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text("Applies to everything you play. The low-frequency channel of surround sound is not filtered.")
                .font(.footnote)
                .foregroundStyle(.hdrTertiary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(height: 34)
    }
}

/// A vertical slider drawn with HDR styles: drag it, click the track, or use the arrow keys (accessibility adjust); double-click puts it back to zero.
struct EqualizerSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let height: CGFloat
    var enabled = true
    private let knob: CGFloat = 16
    static let step = 0.5

    private func y(for v: Double) -> CGFloat {
        let t = (v - range.lowerBound) / (range.upperBound - range.lowerBound)
        return (1 - CGFloat(t)) * (height - knob) + knob / 2
    }

    private func value(atY y: CGFloat) -> Double {
        let t = 1 - Double(max(0, min(1, (y - knob / 2) / (height - knob))))
        let raw = range.lowerBound + t * (range.upperBound - range.lowerBound)
        return (raw / Self.step).rounded() * Self.step
    }

    var body: some View {
        let level = enabled ? 1.0 : 0.5
        ZStack(alignment: .top) {
            Capsule().fill(.hdrWhite(0.22 * level)).frame(width: 4, height: height - knob).offset(y: knob / 2)
            // The zero mark.
            Rectangle().fill(.hdrWhite(0.5 * level)).frame(width: 14, height: 1).offset(y: y(for: 0) - 0.5)
            Circle().fill(.hdrWhite(0.95 * level)).frame(width: knob, height: knob).offset(y: y(for: value) - knob / 2)
        }
        .frame(width: 28, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value = max(range.lowerBound, min(range.upperBound, self.value(atY: $0.location.y))) })
        .simultaneousGesture(TapGesture(count: 2).onEnded { value = 0 })
        .accessibilityElement()
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1.0 : -1.0
            value = max(range.lowerBound, min(range.upperBound, value + delta))
        }
    }
}

/// The curve of the equalizer from 20 Hz to 20 kHz (log scale) as a line.
struct ResponseCurve: Shape {
    var curve: EqualizerCurve
    var height: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let points = 140
        let low = log10(20.0), high = log10(20_000.0)
        for i in 0..<points {
            let t = Double(i) / Double(points - 1)
            let f = pow(10, low + (high - low) * t)
            let db = curve.enabled ? curve.response(at: f, sampleRate: 48_000) : 0
            let point = CGPoint(x: rect.minX + CGFloat(t) * rect.width, y: EqualizerView.y(db: db, height: height))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

/// The name typed for a new preset.
@MainActor
@Observable
final class PresetName {
    var text = ""
    @ObservationIgnored fileprivate weak var alert: ReelAlert?

    static func makeAlert() -> (alert: ReelAlert, name: PresetName) {
        let alert = ReelAlert(), name = PresetName()
        alert.messageText = "Save Preset"
        alert.informativeText = "Saves the current curve under this name."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        name.alert = alert
        alert.accessory = AnyView(PresetNameField(name: name))
        return (alert, name)
    }

    fileprivate func submit() { alert?.press(alert?.defaultButton) }
}

private struct PresetNameField: View {
    @Bindable var name: PresetName
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $name.text)
            .hdrControl()
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onSubmit { name.submit() }
            .onAppear { focused = true }
    }
}

/// Owns the one Equalizer window. Opening it again brings the same window forward.
@MainActor
enum EqualizerWindow {
    private static var window: NSWindow?

    static var isOpen: Bool { window != nil }
    static var current: NSWindow? { window }

    static func show(settings: AudioSettings? = nil) {
        let settings = settings ?? Preferences.shared.audio
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let hosting = NSHostingController(rootView: EqualizerView(audio: settings) { window?.close() }.reelA11yEnvironment().reelHDREnvironment())
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: EqualizerView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Equalizer"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(EqualizerView.size)
        panel.contentMinSize = EqualizerView.size
        panel.contentMaxSize = EqualizerView.size
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil }
        }
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    static func close() { window?.close() }
}
