import SwiftUI

extension MenuReasons {
    static let noRecordFile = "Open a video or a stream first"
}

/// File ▸ Convert… and File ▸ Export (clip, audio, GIF, several files, the playlist).
struct ExportFileMenuItems: View {
    let model: PlayerModel?
    @Bindable private var queue = ConversionQueue.shared

    private var hasMedia: Bool { model?.hasMedia ?? false }
    private var keysFree: Bool { !(model?.isPresentingSheet ?? false) }
    /// The film comes from a source that is played and not copied. (A film that could not be played can still be converted: these read the file themselves.)
    var sourceReason: String? { hasMedia ? model?.fromSourceReason : nil }
    private var gifReason: String? { model.map { $0.gifExportReason } ?? MenuReasons.noVideo }

    var body: some View {
        Button("Convert…") { open(.convert) }
            .keyboardShortcut("e", modifiers: [.command, .control])
            .disabled(!keysFree || sourceReason != nil)
            .help(sourceReason ?? "")
        Menu("Export") {
            Button("Export Clip…") { model?.showConvertSheet(.clip) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!hasMedia || !keysFree || sourceReason != nil)
                .help(sourceReason ?? MenuReasons.when(!hasMedia, MenuReasons.noVideo))
            Button("Extract Audio…") { model?.showConvertSheet(.extractAudio) }
                .disabled(!hasMedia || !keysFree || (model?.audioTracks.isEmpty ?? true) || sourceReason != nil)
                .help(sourceReason ?? MenuReasons.when(!hasMedia || (model?.audioTracks.isEmpty ?? true), hasMedia ? "This video has no sound" : MenuReasons.noVideo))
            Button("Animated GIF…") { if let model { GifExportPresenter.present(model: model) } }
                .disabled(gifReason != nil || !keysFree)
                .help(gifReason ?? "")
            Divider()
            Button("Convert Several Files…") { ConvertSheetPresenter.presentBatch() }
                .disabled(!keysFree)
            Button("Convert Playlist…") { ConvertSheetPresenter.presentBatch(sources: ConvertSheetPresenter.batchSources(model?.playlist.items ?? [])) }
                .disabled(!keysFree || (model?.playlist.items.filter(\.isFileURL).count ?? 0) < 2)
                .help(MenuReasons.when((model?.playlist.items.filter(\.isFileURL).count ?? 0) < 2, "The playlist needs two or more files on this Mac"))
        }
    }

    private func open(_ mode: ConvertSheetModel.Mode) {
        if let model, model.hasMedia { model.showConvertSheet(mode) } else { ConvertSheetPresenter.present(mode: mode, source: nil) }
    }
}

/// Window ▸ Conversions.
struct ConversionsMenuItem: View {
    var body: some View {
        Button("Conversions") { ConversionsWindow.show() }
    }
}

/// Playback ▸ Recording: record what plays, keep the last half minute of a stream, and stop the background ones.
struct RecordingMenu: View {
    let model: PlayerModel?
    let keysFree: Bool
    @Bindable private var background = BackgroundRecordings.shared

    var body: some View {
        Menu("Recording") {
            RecordMenuItems(model: model, keysFree: keysFree)
            Divider()
            LastSecondsMenuItems(model: model)
            Divider()
            Button("Stop Background Recordings") { background.stopAll() }
                .disabled(!background.isActive)
                .help(background.isActive ? (background.statusText ?? "") : "No network stream is being recorded in the background")
        }
    }
}

/// Start Recording / Stop Recording (⇧R), and Show Last Recording.
struct RecordMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool
    @Bindable private var registry = RecordingRegistry.shared

    private var recording: Bool { model.map { registry.isRecording($0) } ?? false }
    /// Why Record is off (a live source says to wait for it to start; a closed window says to open a video), nil when it can start or stop.
    private var recordReason: String? {
        guard let model else { return MenuReasons.noVideo }
        return recording ? nil : registry.unavailableReason(for: model)
    }

    var body: some View {
        Button(MenuTitles.title(MenuTitles.record, isOn: recording)) { if let model { registry.toggle(model) } }
            .keyboardShortcut("r", modifiers: [.shift])
            .disabled(recordReason != nil || !keysFree)
            .help(MenuReasons.when(recordReason != nil, recordReason ?? ""))
        Button("Show Last Recording") { registry.showLastRecordingInFinder() }
            .disabled(registry.lastRecording == nil)
            .help(MenuReasons.when(registry.lastRecording == nil, "Nothing has been recorded yet"))
    }
}

/// Keeps the last half minute of a network stream in memory and records from there (the other way to record a stream without playing it).
struct LastSecondsMenuItems: View {
    let model: PlayerModel?
    @Bindable private var background = BackgroundRecordings.shared
    var canKeep: Bool { model?.url.map { !$0.isFileURL && !$0.isSourceItem } ?? false }
    private var keysFree: Bool { !(model?.isPresentingSheet ?? false) }

    var body: some View {
        Button(background.isListening ? "Stop Keeping the Last 30 Seconds" : "Keep the Last 30 Seconds of This Stream") {
            if background.isListening { background.stopAll() } else if let model, model.url != nil { Task { if let why = await background.keepLastSeconds(of: model) { background.tell("Cannot record", why) } } }
        }
        .disabled(!(background.isListening || canKeep) || !keysFree)
        .help(background.isListening ? (background.listeningText ?? "") : model?.fromSourceReason ?? MenuReasons.when(!canKeep, "Only a network stream can be kept this way"))
        Button("Record from 30 Seconds Ago") { background.recordKept() }
            .disabled(!background.isListening || !keysFree)
            .help(MenuReasons.when(!background.isListening, "Choose Keep the Last 30 Seconds of This Stream first"))
    }
}
