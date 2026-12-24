import AppKit
import Observation
import SwiftUI

/// What the log window shows: the ring's lines at the chosen level, matching the search, refreshed a few times a second while the
/// window is open and not at all otherwise.
@MainActor
@Observable
final class LogViewModel {
    var level: LogLevel {
        didSet {
            guard level != oldValue else { return }
            defaults.set(level.rawValue, forKey: Self.levelKey)
            if isOpen { LogStore.setViewerLevel(level) }
            refresh(force: true)
        }
    }
    var query = "" { didSet { refresh(force: true) } }
    /// A family of subsystems ("Video", "FFmpeg") the list is limited to; nil shows all.
    var subsystem: String? { didSet { if subsystem != oldValue { refresh(force: true) } } }
    /// Scrolls to the newest line as lines arrive. Pause freezes the list instead.
    var follows = true
    private(set) var subsystems: [String] = []
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            frozen = isPaused ? store.snapshot() : nil
            refresh(force: true)
        }
    }
    private(set) var lines: [LogLine] = []
    private(set) var totalInRing = 0
    private(set) var dropped = 0
    private(set) var isOpen = false

    @ObservationIgnored private let store: LogStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var seenGeneration = -1
    /// What the window showed when it was paused: new lines keep going into the ring but not onto the screen.
    @ObservationIgnored private var frozen: [LogLine]?
    private static let levelKey = "logLevel"

    init(store: LogStore = .shared, defaults: UserDefaults = StateIsolation.defaults) {
        self.store = store
        self.defaults = defaults
        level = LogLevel(rawValue: defaults.object(forKey: Self.levelKey) as? Int ?? LogLevel.warning.rawValue) ?? .warning
    }

    /// Starts following the store. FFmpeg's level rises to what the picker asks for for as long as the window is open.
    func open() {
        guard !isOpen else { return }
        isOpen = true
        LogStore.setViewerLevel(level)
        refresh(force: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(force: false) }
        }
    }

    /// Stops following; FFmpeg goes back to warnings only.
    func close() {
        guard isOpen else { return }
        isOpen = false
        timer?.invalidate()
        timer = nil
        LogStore.setViewerLevel(nil)
    }

    func refresh(force: Bool) {
        if isPaused && !force { return }
        let generation = store.generation
        guard force || generation != seenGeneration else { return }
        seenGeneration = generation
        let all = frozen ?? store.snapshot()
        totalInRing = all.count
        dropped = store.dropped
        subsystems = LogFormat.families(in: all)
        if let subsystem, !subsystems.contains(subsystem) { subsystems.append(subsystem) }
        lines = LogFormat.filter(all, level: level, subsystem: subsystem, query: query)
    }

    func clear() {
        store.clear()
        if isPaused { frozen = [] }
        refresh(force: true)
    }

    /// The text of the lines now shown.
    var shownText: String { LogFormat.text(lines, level: level) }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shownText, forType: .string)
    }

    /// Export Log…: a save panel with the two choices that matter (how far back, and whether file names stay in), then the file.
    func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Reel Log.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let choices = LogExportChoices()
        let host = NSHostingView(rootView: LogExportAccessory(choices: choices).reelHDREnvironment())
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 62)
        panel.accessoryView = host
        let lines = frozen ?? store.snapshot()
        let (level, subsystem, query) = (self.level, self.subsystem, self.query)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let text = LogExport.text(lines: lines, level: level, subsystem: subsystem, query: query, range: choices.range, includeFileNames: choices.includeFileNames,
                                      header: DiagnosticReport.text(), now: Date())
            do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { ReelAlert.tell(error) }
        }
    }
}

struct LogView: View {
    @Bindable var model: LogViewModel

    static let minimumSize = CGSize(width: 680, height: 380)
    static let defaultSize = CGSize(width: 820, height: 520)

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            HDRDivider()
            lineList
            HDRDivider()
            footer
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onAppear { model.open() }
        .onDisappear { model.close() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("Level", selection: $model.level) {
                ForEach(LogLevel.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .hdrControl()
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)
            .accessibilityLabel("Log level")
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").hdrSymbol().foregroundStyle(.hdrSecondary).accessibilityHidden(true)
                TextField("Search", text: $model.query)
                    .hdrControl()
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search the log")
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").hdrSymbol().foregroundStyle(.hdrSecondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(0.08)))
            Picker("Subsystem", selection: $model.subsystem) {
                Text("All subsystems").tag(String?.none)
                ForEach(model.subsystems, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .hdrControl()
            .labelsHidden()
            .frame(width: 150)
            .accessibilityLabel("Log subsystem")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var lineList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.lines) { line in
                        LogLineView(line: line, level: model.level)
                            .id(line.id)
                    }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: model.lines.last?.id) { _, last in
                if let last, !model.isPaused, model.follows { proxy.scrollTo(last, anchor: .bottom) }
            }
            .overlay {
                if model.lines.isEmpty {
                    Text(model.totalInRing == 0 ? "No messages yet" : "No messages at this level or search")
                        .foregroundStyle(.hdrSecondary)
                }
            }
        }
        .accessibilityLabel("Log messages")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack {
            Text(summary)
                .font(.footnote)
                .foregroundStyle(.hdrSecondary)
                .monospacedDigit()
            Spacer()
            Toggle(isOn: $model.follows) { Text("Follow") }
                .hdrControl()
                .toggleStyle(.button)
                .controlSize(.small)
                .accessibilityLabel("Follow the newest message")
            Toggle(isOn: $model.isPaused) {
                StableText(model.isPaused ? "Resume" : "Pause", among: ["Pause", "Resume"])
            }
            .hdrControl()
            .toggleStyle(.button)
            .controlSize(.small)
            .accessibilityLabel("Pause the log")
            Button("Clear") { model.clear() }.controlSize(.small).accessibilityLabel("Clear the log")
            Button("Copy") { model.copy() }.controlSize(.small).accessibilityLabel("Copy the shown lines")
            Button("Export Log…") { model.export() }.controlSize(.small).accessibilityLabel("Export the log to a file")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private var summary: String {
        let shown = model.lines.count
        var text = shown == model.totalInRing ? "\(shown) messages" : "\(shown) of \(model.totalInRing) messages"
        if model.isPaused { text += " · paused" }
        if model.dropped > 0 { text += " · \(model.dropped) older ones dropped" }
        return text
    }
}

struct LogLineView: View {
    let line: LogLine
    let level: LogLevel

    private var color: Color {
        switch line.level {
        case .error: Color(red: 1, green: 0.45, blue: 0.4)
        case .warning: Color(red: 1, green: 0.8, blue: 0.35)
        case .info: Color.white.opacity(0.9)
        case .debug: Color.white.opacity(0.55)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(LogFormat.time(line.time)).foregroundStyle(.hdrSecondary).frame(width: 92, alignment: .leading)
            Text(line.level.tag).foregroundStyle(.hdr(color)).frame(width: 44, alignment: .leading)
            Text(line.subsystem).foregroundStyle(.hdrSecondary).frame(width: 120, alignment: .leading).lineLimit(1).truncationMode(.tail)
            Text(LogFormat.message(of: line, level: level))
                .foregroundStyle(.hdr(color))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 1.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(line.level.label) from \(line.subsystem): \(LogFormat.message(of: line, level: level))")
    }
}

/// Help ▸ Show Log: one window, brought forward when it is already open.
@MainActor
enum LogWindow {
    private static var window: NSWindow?
    private static var model: LogViewModel?

    static var isOpen: Bool { window != nil }
    static var current: NSWindow? { window }
    static var viewModel: LogViewModel? { model }

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let viewModel = LogViewModel()
        let hosting = NSHostingController(rootView: LogView(model: viewModel))
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: LogView.defaultSize), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        panel.title = "Reel Log"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(LogView.defaultSize)
        panel.contentMinSize = LogView.minimumSize
        panel.setFrameAutosaveName("ReelLogWindow")
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated {
                model?.close()
                window = nil
                model = nil
            }
        }
        window = panel
        model = viewModel
        viewModel.open()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
