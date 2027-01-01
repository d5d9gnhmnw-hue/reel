import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The state of one File ▸ Export ▸ Animated GIF… sheet.
@MainActor
@Observable
final class GifExportModel {
    enum Phase: Equatable { case idle, running(Double), done(String), failed(String) }

    let source: URL
    let rangeStart: Double
    let rangeEnd: Double
    let aspect: Double
    var width = GifExporter.widths[1]
    var frameRate = GifExporter.frameRates[1]
    private(set) var phase = Phase.idle
    private(set) var savedURL: URL?
    private var interrupt: IOInterruptToken?
    private var activityID: UUID?

    /// The window has Video menu changes (rotate, flip, crop, picture): the GIF is made from the file as it is, and says so.
    var windowLookIsSet = false
    /// What the window shows that goes into the GIF, and what cannot (a plain list).
    var picture = ConvertPicture.neutral
    var adjustments: PictureAdjustments?
    var burnStreams: [Int] = []
    var subtitleStyle = ConvertSubtitleStyle()
    var notSent: [String] = []

    /// One line for the sheet: what is applied and what is not.
    var lookNote: String {
        var applied: [String] = []
        if !picture.isNeutral { applied.append("rotate, flip and crop") }
        if let adjustments { applied.append("picture sliders (\(adjustments.activeNames))") }
        if !burnStreams.isEmpty { applied.append(burnStreams.count == 1 ? "the subtitle" : "both subtitles") }
        var text = applied.isEmpty ? "Two passes: the best 256 colors for this range, then the pictures." : "Applied: " + applied.joined(separator: ", ") + "."
        if !notSent.isEmpty { text += " Not sent: " + notSent.joined(separator: ", ") + "." }
        return text
    }

    init(source: URL, rangeStart: Double, rangeEnd: Double, aspect: Double) {
        self.source = source
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.aspect = aspect > 0.1 ? aspect : 16.0 / 9.0
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }
    /// What goes into the GIF: the range, at most 30 s of it.
    var seconds: Double { min(GifExporter.maximumSeconds, max(0, rangeEnd - rangeStart)) }
    var isCut: Bool { rangeEnd - rangeStart > GifExporter.maximumSeconds + 0.01 }
    var height: Int { max(2, Int((Double(width) / aspect).rounded()) & ~1) }
    var frames: Int { max(1, Int((seconds * Double(frameRate)).rounded())) }

    var rangeText: String {
        let base = "\(TimeFormatting.clock(rangeStart)) – \(TimeFormatting.clock(rangeEnd)) · \(String(format: "%.1f", seconds)) s"
        return isCut ? base + " (the first 30 s are used)" : base
    }

    var estimateText: String {
        let bytes = GifExporter.estimatedBytes(width: width, aspect: aspect, frameRate: frameRate, seconds: seconds)
        return "About \(ConvertEstimate.describe(bytes: Int64(bytes))) · \(frames) pictures · \(width) × \(height). The picture decides: flat color is far smaller."
    }

    func suggestedName() -> String { source.deletingPathExtension().lastPathComponent + ".gif" }

    /// The options the exporter runs with.
    func exportOptions() -> GifExporter.Options {
        var options = GifExporter.Options()
        options.width = width
        options.frameRate = frameRate
        options.start = rangeStart
        options.end = rangeEnd
        options.picture = picture
        options.adjustments = adjustments
        options.burnStreams = burnStreams
        options.subtitleStyle = subtitleStyle
        return options
    }

    func export(to destination: URL) {
        guard !isRunning else { return }
        let options = exportOptions()
        let token = IOInterruptToken()
        interrupt = token
        let id = UUID()
        activityID = id
        ConversionActivity.shared.begin(id: id, title: destination.lastPathComponent, encoder: EncoderReport.video(encoder: "gif"))
        phase = .running(0)
        let exporter = GifExporter(source: source, destination: destination, options: options, interrupt: token)
        let started = Date()
        exporter.onProgress = { [weak self, weak exporter] fraction in
            let hardware = exporter?.hardwareDecode
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.phase = .running(fraction)
                let wall = Date().timeIntervalSince(started)
                ConversionActivity.shared.update(id: id, speed: wall > 0.2 ? fraction * options.seconds * 2 / wall : 0, hardware: hardware, fraction: fraction)
            }
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try exporter.run() }
            await self?.finish(outcome, destination: destination, id: id)
        }
    }

    private func finish(_ outcome: Result<GifExporter.Result, Error>, destination: URL, id: UUID) {
        ConversionActivity.shared.end(id: id)
        interrupt = nil
        switch outcome {
        case .success(let result):
            savedURL = result.url
            // Two lines show, and a long name fills both: the damage comes first.
            phase = .done((result.leftOutPictures ? "Damaged pictures were left out.\n" : "") + "Saved \(result.url.lastPathComponent) · \(ConvertEstimate.describe(bytes: Int64(result.bytes))) · \(result.frames) pictures")
        case .failure(let error):
            if let e = error as? ConvertError, e == .cancelled { phase = .idle } else { phase = .failed(error.localizedDescription) }
        }
    }

    func cancel() { interrupt?.cancel() }
}

struct GifExportSheet: View {
    static let size = CGSize(width: 460, height: 330)
    @Bindable var model: GifExportModel
    let onClose: () -> Void
    let onExport: () -> Void
    let onReveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Export Animated GIF")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Text(model.source.lastPathComponent)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 10) {
                Text("Range").foregroundStyle(.hdrWhite(0.8)).frame(width: 70, alignment: .leading)
                Text(model.rangeText)
                    .foregroundStyle(.hdrWhite)
                    .lineLimit(1)
                    .accessibilityLabel("Range to export")
            }
            .frame(height: 24)
            HStack(spacing: 10) {
                Text("Width").foregroundStyle(.hdrWhite(0.8)).frame(width: 70, alignment: .leading)
                Picker("Width", selection: $model.width) {
                    ForEach(GifExporter.widths, id: \.self) { Text("\($0) pixels").tag($0) }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 150, alignment: .leading)
                .accessibilityLabel("GIF width")
                Spacer(minLength: 0)
            }
            .frame(height: 26)
            HStack(spacing: 10) {
                Text("Speed").foregroundStyle(.hdrWhite(0.8)).frame(width: 70, alignment: .leading)
                Picker("Frame rate", selection: $model.frameRate) {
                    ForEach(GifExporter.frameRates, id: \.self) { Text("\($0) pictures a second").tag($0) }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 210, alignment: .leading)
                .accessibilityLabel("GIF frame rate")
                Spacer(minLength: 0)
            }
            .frame(height: 26)
            Text(model.estimateText)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 38, alignment: .topLeading)
            Group {
                switch model.phase {
                case .idle: Text(model.lookNote).foregroundStyle(.hdrWhite(0.6))
                case .running(let fraction):
                    ProgressView(value: fraction).accessibilityLabel("GIF export progress").accessibilityValue("\(Int(fraction * 100)) percent")
                case .done(let text): Text(text).foregroundStyle(.hdrWhite)
                case .failed(let why): Text(why).foregroundStyle(.hdr(Color.orange))
                }
            }
            .font(.callout)
            .lineLimit(2)
            .frame(height: 38, alignment: .topLeading)
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Button(model.isRunning ? "Cancel" : "Close") { if model.isRunning { model.cancel() } else { onClose() } }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Button("Show in Finder", action: onReveal)
                    .disabled(model.savedURL == nil || model.isRunning)
                    .frame(width: 130)
                Spacer(minLength: 0)
                Button("Export…", action: onExport)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isRunning || model.seconds < 0.5)
                    .frame(width: 90)
            }
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    }
}

@MainActor
enum GifExportPresenter {
    private static var active: NSWindow?

    /// The sheet's model for the open video: what the GIF is made from and how the window's look goes into it (not at all while projected).
    static func makeModel(for player: PlayerModel, url: URL, rangeStart a: Double, rangeEnd b: Double) -> GifExportModel {
        let video = player.info?.primaryVideo
        // The shape of the GIF is the shape of the cropped, turned picture.
        var aspect = video.map { $0.height > 0 ? Double($0.width) * max(0.1, $0.sampleAspectRatio) / Double($0.height) : 0 } ?? 0
        // A file stored sideways is shown upright, and so is its GIF.
        var shownPicture = player.convertPicture
        shownPicture.rotationDegrees = (shownPicture.rotationDegrees + player.fileTurnsClockwise * 90) % 360
        if let video, video.width > 0, video.height > 0, !shownPicture.isNeutral {
            let size = OutputPictureStage.outputSize(sourceWidth: video.width, sourceHeight: video.height, sampleAspect: video.sampleAspectRatio, picture: shownPicture, width: 1000)
            aspect = Double(size.0) / Double(max(1, size.1))
        }
        let model = GifExportModel(source: url, rangeStart: a, rangeEnd: b, aspect: aspect)
        model.windowLookIsSet = !player.projection.isActive && !player.look.isDefault
        model.picture = player.convertPicture
        model.adjustments = player.convertAdjustments
        let subtitles = player.gifSubtitleHandOver
        model.burnStreams = subtitles.streams
        model.notSent = subtitles.notSent
        model.subtitleStyle = player.convertSubtitleStyle
        return model
    }

    static func present(model player: PlayerModel) {
        guard active == nil, let url = player.url, player.abLoop.isActive, let a = player.abLoop.a, let b = player.abLoop.b else { return }
        let model = makeModel(for: player, url: url, rangeStart: a, rangeEnd: b)
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: GifExportSheet.size), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        player.isPresentingSheet = true
        let close: () -> Void = { [weak player] in
            model.cancel()
            if let host = panel.sheetParent { host.endSheet(panel) } else { panel.close() }
            active = nil
            player?.isPresentingSheet = false
        }
        panel.contentViewController = NSHostingController(rootView: GifExportSheet(model: model, onClose: close, onExport: {
            guard let destination = askForDestination(model: model) else { return }
            ExportPreferences.shared.rememberExportFolder(destination.deletingLastPathComponent())
            model.export(to: destination)
        }, onReveal: {
            if let saved = model.savedURL { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
        }).reelA11yEnvironment().reelHDREnvironment())
        panel.setContentSize(GifExportSheet.size)
        active = panel
        if let parent = player.windowController?.window ?? NSApp.keyWindow { parent.beginSheet(panel) } else { panel.center(); panel.makeKeyAndOrderFront(nil) }
    }

    /// Closes the sheet without exporting (the snapshot run).
    static func dismiss() {
        guard let panel = active else { return }
        if let host = panel.sheetParent { host.endSheet(panel) } else { panel.close() }
        active = nil
    }

    private static func askForDestination(model: GifExportModel) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Animated GIF"
        panel.prompt = "Save"
        panel.nameFieldStringValue = model.suggestedName()
        let saved = ExportPreferences.shared.exportFolderPath
        panel.directoryURL = !saved.isEmpty && FileManager.default.fileExists(atPath: saved) ? URL(fileURLWithPath: saved, isDirectory: true) : model.source.deletingLastPathComponent()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType.gif]
        guard panel.runModal() == .OK, var url = panel.url else { return nil }
        if url.pathExtension.lowercased() != "gif" { url.deletePathExtension(); url.appendPathExtension("gif") }
        return url
    }
}

extension PlayerModel {
    /// Why File ▸ Export ▸ Animated GIF… is off (nil when it is on).
    var gifExportReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia, live == nil else { return MenuReasons.noVideo }
        if isPresentingSheet { return MenuReasons.busy }
        if let fromSourceReason { return fromSourceReason }
        return GifExporter.refusal(info: info, rangeStart: abLoop.isActive ? abLoop.a : nil, rangeEnd: abLoop.isActive ? abLoop.b : nil)
    }
}
