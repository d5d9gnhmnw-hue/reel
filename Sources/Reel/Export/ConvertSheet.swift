import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// File ▸ Convert…, Export Clip… and Extract Audio…: one fixed-size sheet. Every row is always there (a row that does not apply is dimmed),
/// so nothing moves when a choice changes.
struct ConvertSheet: View {
    @Bindable var model: ConvertSheetModel
    var onCancel: () -> Void
    var onConvert: (ConvertSheetModel) -> Void
    var onChooseFile: () -> Void
    /// False in the whole-interface report, which only draws the sheet.
    var readsTheFile = true

    static let size = CGSize(width: 580, height: 600)
    /// The label column, and the second label column of the two-up rows (Size / Frame rate, Deinterlace / HDR).
    static let labelWidth: CGFloat = 80
    static let secondLabelWidth: CGFloat = 80

    /// Extract Audio has no picture or subtitle choices: those rows are left out (not dimmed), and the buttons stay on the bottom edge.
    private var isAudioExtraction: Bool { model.mode == .extractAudio }

    private var plan: ConvertPlan? { model.currentPlan }
    private var canRun: Bool { plan != nil && plan?.blocker == nil && !model.isProbing }

    var body: some View {
        let height = SheetRoom.height(Self.size.height)
        return VStack(alignment: .leading, spacing: 10) {
            header
            if height < Self.size.height {
                // A screen with less room: the choices scroll, the buttons stay in sight. (The 4 points keep the focus rings whole.)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) { choices }.padding(.horizontal, 4)
                }
                .scrollBounceBehavior(.basedOnSize)
                .padding(.horizontal, -4)
            } else {
                choices
                Spacer(minLength: 0)
            }
            buttons
        }
        .padding(20)
        .frame(width: Self.size.width, height: height, alignment: .topLeading)
        .task { if readsTheFile, model.info == nil, model.probeError == nil { await model.probe() } }
    }

    // MARK: Parts

    @ViewBuilder private var choices: some View {
        presetRow
        optionRows
        cutRows
        tracks
        summary
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.mode.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.hdrWhite)
                    .accessibilityAddTraits(.isHeader)
                Text(model.isBatch ? "\(model.batchSources.count) files · these choices apply to every one" : (model.source.isFileURL ? model.source.lastPathComponent : NetworkSource.redacted(model.source)))
                    .font(.callout)
                    .foregroundStyle(.hdrWhite(0.7))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel("Video to convert")
                    .accessibilityValue(model.source.lastPathComponent)
            }
            Spacer(minLength: 0)
            Button("Choose File…", action: onChooseFile)
                .frame(width: 120)
                .disabled(model.isBatch)
        }
        .frame(height: 44)
    }

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(model.mode == .extractAudio ? "Save as" : "Format")
                    .frame(width: Self.labelWidth, alignment: .leading)
                    .foregroundStyle(.hdrWhite(0.85))
                Picker("Format", selection: $model.preset) {
                    ForEach(model.mode.presets) { preset in
                        let size = model.sizeText(for: preset)
                        Text(size.isEmpty ? preset.title : "\(preset.title) — \(size)").tag(preset)
                    }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 440, alignment: .leading)
                .accessibilityLabel("Format")
            }
            Text(model.preset.summary)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .lineLimit(2, reservesSpace: true)
                .padding(.leading, Self.labelWidth + 10)
        }
    }

    private var optionRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !isAudioExtraction {
            HStack(spacing: 10) {
                Text("File type").frame(width: Self.labelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Picker("File type", selection: $model.container) {
                    ForEach(OutputContainer.videoChoices) { Text($0.title).tag($0) }
                }
                .hdrControl()
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 330)
                .disabled(model.preset != .keepQuality)
                .accessibilityLabel("File type")
            }
            }
            HStack(spacing: 10) {
                Text("Quality").frame(width: Self.labelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Text("Smaller").font(.callout).foregroundStyle(.hdrWhite(0.7)).frame(width: 50, alignment: .trailing)
                Slider(value: $model.quality, in: 0...1)
                    .hdrControl()
                    .frame(width: 260)
                    .disabled(!model.preset.usesQualitySlider)
                    .accessibilityLabel("Quality")
                    .accessibilityValue("\(Int(model.quality * 100)) percent")
                Text("Better").font(.callout).foregroundStyle(.hdrWhite(0.7)).frame(width: 50, alignment: .leading)
            }
            if !isAudioExtraction {
            HStack(spacing: 10) {
                Text("Size").frame(width: Self.labelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Picker("Largest picture height", selection: $model.maxHeight) {
                    ForEach(ConvertSheetModel.heightChoices, id: \.self) { h in Text(h == 0 ? "Same as the original" : "At most \(h)p").tag(h) }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 190, alignment: .leading)
                .disabled(!model.preset.reencodesVideo || model.preset.maxHeight != nil)
                .accessibilityLabel("Largest picture height")
                Text("Frame rate").frame(width: Self.secondLabelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Picker("Most pictures a second", selection: $model.maxFrameRate) {
                    ForEach(ConvertSheetModel.frameRateChoices, id: \.self) { Text($0 == 0 ? "Same rate" : "At most \($0) a second").tag($0) }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 150, alignment: .leading)
                .disabled(!model.preset.reencodesVideo)
                .accessibilityLabel("Most pictures a second")
            }
            HStack(spacing: 10) {
                Text("Deinterlace").frame(width: Self.labelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Picker("Deinterlace", selection: $model.deinterlaceMode) {
                    Text("Automatic").tag(DeinterlaceChoice.Mode.automatic)
                    Text("Always").tag(DeinterlaceChoice.Mode.on)
                    Text("Never").tag(DeinterlaceChoice.Mode.off)
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 190, alignment: .leading)
                .disabled(!model.preset.reencodesVideo)
                .help("Automatic looks at the first pictures and deinterlaces only a video that really is interlaced.")
                .accessibilityLabel("Deinterlace")
                Text("HDR").frame(width: Self.secondLabelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Toggle("To standard range", isOn: $model.toneMapHDR)
                    .disabled(!model.preset.reencodesVideo || model.preset == .appleH264)
                    .accessibilityLabel("Convert HDR to standard range")
            }
            }
        }
    }

    private var cutRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Cut").frame(width: Self.labelWidth, alignment: .leading).foregroundStyle(.hdrWhite(0.85))
                Text("From").foregroundStyle(.hdrWhite(0.7))
                TextField("Start", text: $model.fromText)
                    .hdrControl()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100, height: 24)
                    .accessibilityLabel("Start time")
                Text("to").foregroundStyle(.hdrWhite(0.7))
                TextField("End", text: $model.toText)
                    .hdrControl()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100, height: 24)
                    .accessibilityLabel("End time")
                Spacer(minLength: 0)
                Button("Use A–B Loop") { model.useLoopRange() }
                    .frame(width: 120)
                    .disabled(!model.hasLoopRange)
            }
            Text(model.timesAreValid ? "Leave both empty to use the whole video. Times like 1:23:45, 83.5 or 1h2m." : "A time is not in a form Reel knows.")
                .font(.callout)
                .foregroundStyle(model.timesAreValid ? .hdrWhite(0.7) : .hdr(Color.orange))
                .lineLimit(1)
                .padding(.leading, Self.labelWidth + 10)
        }
    }

    private var tracks: some View {
        HStack(alignment: .top, spacing: 16) {
            trackColumn(title: "Sound", streams: model.info?.audioStreams ?? [], selection: $model.audioSelection, emptyText: model.isProbing ? "Reading…" : "No sound tracks")
            if !isAudioExtraction {
            VStack(alignment: .leading, spacing: 6) {
                trackColumn(title: "Subtitles", streams: model.info?.subtitleStreams ?? [], selection: $model.subtitleSelection, emptyText: model.isProbing ? "Reading…" : "No subtitles")
                HStack(spacing: 6) {
                    Text("Draw into picture").font(.callout).foregroundStyle(.hdrWhite(0.85))
                    Picker("Draw a subtitle into the picture", selection: $model.burnSubtitle) {
                        Text("None").tag(Int?.none)
                        ForEach(model.info?.subtitleStreams ?? []) { Text($0.displayName).tag(Int?.some($0.index)) }
                    }
                    .hdrControl()
                    .labelsHidden()
                    .frame(width: 118)
                    .disabled(!model.preset.reencodesVideo || (model.info?.subtitleStreams.isEmpty ?? true))
                    .accessibilityLabel("Draw a subtitle into the picture")
                }
            }
            }
        }
        .frame(height: 124)
    }

    private func trackColumn(title: String, streams: [StreamInfo], selection: Binding<Set<Int>>, emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(.hdrWhite(0.85))
                Spacer(minLength: 0)
                if title == "Sound", model.mode != .extractAudio {
                    Picker("Sound language", selection: Binding(get: { model.audioLanguage }, set: { model.selectAudioLanguage($0) })) {
                        Text("Ticked tracks").tag(String?.none)
                        ForEach(model.languageChoices, id: \.code) { Text("Only \($0.name)").tag(String?.some($0.code)) }
                    }
                    .hdrControl()
                    .labelsHidden()
                    .frame(width: 130)
                    .disabled(model.languageChoices.isEmpty)
                    .accessibilityLabel("Keep the sound in one language")
                }
            }
            .frame(height: 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if streams.isEmpty { Text(emptyText).font(.callout).foregroundStyle(.hdrWhite(0.55)) }
                    ForEach(streams) { stream in
                        let on = selection.wrappedValue.contains(stream.index)
                        Button {
                            if model.mode == .extractAudio, stream.kind == .audio { selection.wrappedValue = [stream.index]; return }
                            if on { selection.wrappedValue.remove(stream.index) } else { selection.wrappedValue.insert(stream.index) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: on ? "checkmark.square.fill" : "square").hdrSymbol()
                                    .foregroundStyle(on ? .hdr(Color.accentColor) : .hdrWhite(0.6))
                                    .frame(width: 16)
                                Text(stream.displayName)
                                    .font(.callout)
                                    .foregroundStyle(.hdrWhite(on ? 0.95 : 0.65))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(title): \(stream.displayName)")
                        .accessibilityValue(on ? "included" : "left out")
                        .accessibilityAddTraits(.isButton)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 252, height: 74)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(0.06)))
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: plan?.blocker != nil || model.probeError != nil ? "exclamationmark.triangle.fill" : "info.circle").hdrSymbol()
                    .foregroundStyle(plan?.blocker != nil || model.probeError != nil ? .hdr(Color.orange) : .hdrWhite(0.6))
                    .accessibilityHidden(true)
                Text(headline)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.hdrWhite(0.9))
                    .lineLimit(1)
                    .accessibilityLabel("Summary")
                    .accessibilityValue(headline)
            }
            ScrollView {
                Text(details)
                    .font(.callout)
                    .foregroundStyle(plan?.blocker != nil ? .hdr(Color.orange) : .hdrWhite(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Details")
                    .accessibilityValue(details)
            }
            .frame(height: 54)
        }
        .padding(10)
        .frame(width: 540, height: 98, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.hdrWhite(0.06)))
        .task(id: model.cutStartKey) { await model.findCutStart() }
    }

    private var headline: String {
        if let e = model.probeError { return e }
        guard let plan else { return model.isProbing ? "Reading the file…" : "Choose a file" }
        if plan.blocker != nil { return "This cannot be done as chosen" }
        let size = plan.estimatedBytes > 0 ? "About \(ConvertEstimate.describe(bytes: plan.estimatedBytes))" : "Size depends on the picture"
        return "\(size) · \(plan.container.title) · \(TimeFormatting.clock(plan.duration, forceHours: plan.duration >= 3600))"
    }

    private var details: String {
        guard let plan else { return "" }
        if let b = plan.blocker { return b }
        var lines = model.notes(of: plan)
        if let note = model.captionPlan?.note { lines.append(note) }
        let dropped = plan.tracks.filter { if case .drop(let why) = $0.action { why != "not chosen" && why != "only the main picture is kept" && why != "no use outside the original file" } else { false } }
        for t in dropped.prefix(3) { if case .drop(let why) = t.action { lines.append("Left out: \(t.title) (\(why)).") } }
        return lines.isEmpty ? "Every track can go into the new file as it is." : lines.joined(separator: "\n")
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .frame(width: 90)
            Spacer(minLength: 0)
            Button(model.mode.actionTitle) { onConvert(model) }
                .keyboardShortcut(.defaultAction)
                .frame(width: 110)
                .disabled(!canRun)
                .help(canRun ? "" : (plan?.blocker ?? "Waiting for the file"))
        }
    }
}

// MARK: - Presenting

/// Opens the sheet on a window (as a real sheet), runs the save panel when the owner presses Convert, and queues the job.
@MainActor
enum ConvertSheetPresenter {
    private static var active: NSWindow?

    /// False when no sheet was made (one is open already and was brought forward, or no file was chosen).
    @discardableResult
    static func present(mode: ConvertSheetModel.Mode, source: URL?, context: ConvertSheetModel.Context = .init(), batch: [URL] = [], over parent: NSWindow? = nil, then: (() -> Void)? = nil) -> Bool {
        guard active == nil else { active?.makeKeyAndOrderFront(nil); return false }
        var url = source
        if url == nil {
            guard let chosen = chooseFile() else { return false }
            url = chosen
        }
        guard let url else { return false }
        let model = ConvertSheetModel(mode: mode, source: url, context: context)
        model.batchSources = batch
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: ConvertSheet.size), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        let close: () -> Void = {
            if let host = panel.sheetParent { host.endSheet(panel) } else { panel.close() }
            active = nil
            then?()
        }
        panel.contentViewController = NSHostingController(rootView: ConvertSheet(model: model, onCancel: close, onConvert: { m in
            if m.isBatch {
                guard let folder = askForFolder(model: m) else { return }
                startBatch(model: m, folder: folder)
                ExportPreferences.shared.rememberExportFolder(folder)
                close()
                ConversionsWindow.show()
                return
            }
            guard let plan = m.currentPlan, plan.blocker == nil, let destination = askForDestination(model: m, plan: plan, over: panel) else { return }
            ConversionQueue.shared.enqueue(m.request(destination: destination), title: destination.deletingPathExtension().lastPathComponent)
            ExportPreferences.shared.rememberExportFolder(destination.deletingLastPathComponent())
            close()
            ConversionsWindow.show()
        }, onChooseFile: {
            if let chosen = chooseFile(over: panel) { Task { await model.choose(source: chosen) } }
        }).reelA11yEnvironment().reelHDREnvironment())
        panel.setContentSize(CGSize(width: ConvertSheet.size.width, height: SheetRoom.height(ConvertSheet.size.height)))
        active = panel
        if let parent = parent ?? NSApp.keyWindow ?? NSApp.mainWindow {
            parent.beginSheet(panel)
        } else {
            panel.title = mode.title
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// Several files: one folder for the new files, chosen once.
    static func askForFolder(model: ConvertSheetModel) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Convert Here"
        panel.message = "Choose the folder for the \(model.batchSources.count) converted files"
        panel.directoryURL = model.startingFolder()
        return panel.runModal() == .OK ? panel.url : nil
    }

    typealias BatchPlanner = @Sendable (ConvertRequest, [URL], URL, IOInterruptToken, @escaping @Sendable (Int) -> Void)
        -> (items: [(request: ConvertRequest, title: String)], skipped: [(name: String, reason: String)])

    /// Makes one request per file from the sheet's choices (probing them off the main thread) and queues them as one batch.
    static func startBatch(model: ConvertSheetModel, folder: URL, queue: ConversionQueue = .shared,
                           planner: @escaping BatchPlanner = { ConvertBatchPlanner.requests(template: $0, sources: $1, folder: $2, interrupt: $3, progress: $4) }) {
        let template = model.request(destination: folder.appendingPathComponent("x"))
        let sources = model.batchSources
        let preparation = queue.beginPreparing(sources.count)
        Task { @MainActor in
            let planned = await Task.detached(priority: .userInitiated) {
                planner(template, sources, folder, preparation.interrupt) { read in Task { @MainActor in queue.prepared(preparation.id, read: read) } }
            }.value
            guard queue.endPreparing(preparation.id) else { return }
            queue.enqueueBatch(planned.items, skipped: planned.skipped)
        }
    }

    /// The items of a playlist as files to convert. A disc menu has no end, so the disc's film stands in for it.
    static func batchSources(_ playlist: [URL]) -> [URL] {
        playlist.map(ConvertSheetModel.withoutDiscMenu)
    }

    /// File ▸ Convert Several Files…: pick the files, then the usual sheet for the first one.
    static func presentBatch(sources given: [URL]? = nil, over parent: NSWindow? = nil) {
        var sources = given ?? []
        if given == nil {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
            panel.message = "Choose the videos or audio files to convert"
            guard panel.runModal() == .OK else { return }
            sources = panel.urls
        }
        let files = sources.filter(\.isFileURL)
        guard let first = files.first else { return }
        present(mode: .convert, source: first, batch: files.count > 1 ? files : [], over: parent)
    }

    /// Closes the sheet without starting anything (used when the player window goes away, and by the snapshot run).
    static func dismiss() {
        guard let panel = active else { return }
        if let host = panel.sheetParent { host.endSheet(panel) } else { panel.close() }
        active = nil
    }

    static func chooseFile(over window: NSWindow? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the video or audio file to convert"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// The save panel: it asks before replacing a file; a name that would overwrite the original is refused here and again in the converter.
    static func askForDestination(model: ConvertSheetModel, plan: ConvertPlan, over window: NSWindow?) -> URL? {
        let panel = NSSavePanel()
        panel.title = model.mode.title
        panel.prompt = "Save"
        panel.nameFieldStringValue = model.suggestedName(for: plan)
        panel.directoryURL = model.startingFolder()
        panel.canCreateDirectories = true
        let type = UTType(filenameExtension: plan.container.fileExtension)
        if let type { panel.allowedContentTypes = [type] }
        while panel.runModal() == .OK {
            guard var url = panel.url else { return nil }
            if url.pathExtension.lowercased() != plan.container.fileExtension { url.deletePathExtension(); url.appendPathExtension(plan.container.fileExtension) }
            if ConvertNaming.sameFile(url, model.source) {
                let alert = ReelAlert()
                alert.messageText = "That would replace the original"
                alert.informativeText = "Choose another name or folder for the new file."
                _ = alert.runModal()
                continue
            }
            return url
        }
        return nil
    }
}
