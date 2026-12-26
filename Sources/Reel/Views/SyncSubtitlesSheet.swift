import SwiftUI

/// Subtitles ▸ Sync Subtitles to Sound…: pick the spoken language, press Sync, watch it listen, read what it found (already applied), then Keep or
/// Undo. One sheet of the Generate sheet's size for all three steps; every control keeps its size whatever the step.
struct SyncSubtitlesSheet: View {
    let model: PlayerModel
    @State private var choices: GenerateSubtitlesChoices
    @Environment(\.dismiss) private var dismiss

    init(model: PlayerModel) {
        self.model = model
        _choices = State(initialValue: GenerateSubtitlesChoices(transcriber: model.speechTranscriber))
    }

    private var sync: SubtitleSyncState { model.subtitleSync }

    /// The paragraph under the title: what this does, then what it is doing, then what it found.
    private var lead: String { Self.lead(for: sync) }

    static func lead(for sync: SubtitleSyncState) -> String {
        if sync.isRunning { return "Listening to a few stretches of the sound on this Mac. You can keep watching; nothing leaves the Mac and your subtitle file is not changed." }
        if sync.phase == .finished, let message = sync.message {
            guard let result = sync.result, !sync.wasUndone else { return message }
            // A file with several sound tracks says which one was listened to (the one playing).
            let heard = sync.audioName.map { " It listened to the sound track \"\($0)\"." } ?? ""
            switch result.verdict {
            case .apply: return message + " Fixed." + heard
            case .alreadyInSync: return message + heard
            case .refused: return message + " Nothing was changed." + heard
            }
        }
        return "Reel listens to a few stretches of this video's sound on this Mac and lines the subtitles up with what is said, fixing a shift or a speed that is off. The sound and the text never leave the Mac, and your subtitle file is not changed."
    }

    /// The line under the picker: the language status, the progress, or how sure the finding is.
    private var detail: String { Self.detail(for: sync, statusText: choices.statusText) }

    static func detail(for sync: SubtitleSyncState, statusText: String) -> String {
        if sync.isRunning { return "Listening… \(min(sync.heard + 1, max(sync.total, 1))) of \(max(sync.total, 1))" + (sync.audioName.map { " (\($0))" } ?? "") }
        if sync.phase == .finished, let result = sync.result, !sync.wasUndone { return detail(for: result) }
        return statusText
    }

    /// Whether this run changed anything that Undo can take back: a sync that found nothing to fix, or was refused, leaves an earlier correction
    /// alone, so the sheet offers Close and not Undo for it.
    static func appliedThisRun(_ sync: SubtitleSyncState) -> Bool {
        sync.result?.verdict == .apply && sync.applied != nil && sync.applied?.isRemembered != true && !sync.wasUndone
    }

    static func detail(for result: SubtitleSyncResult) -> String {
        if !result.verdict.isApplyOrSync {
            return result.method == .words
                ? "Listened to \(result.windowsHeard) stretches; only \(result.inliers) of \(result.anchors) places lined up, too few to be sure."
                : "Listened to \(result.windowsHeard) stretches; the timing of the subtitles did not follow the speech closely enough to be sure."
        }
        switch result.method {
        case .words:
            var text = "Found by \(result.method.plainName): \(result.inliers) of \(result.anchors) places agree"
            if result.inliers > 0 { text += ", typically \(String(format: "%.2f", result.medianResidual)) s apart" }
            text += result.piecewise ? " (part of the file fits elsewhere)." : "."
            if result.verdict.isApplyOrSync { text += " Confidence: \(result.confidence.rawValue)." }
            return text
        case .speechActivity:
            return "Matched by when speech starts and stops, as the words differ: \(Int(((result.overlap ?? 0) * 100).rounded()))% of the subtitles' time is on speech."
                + (result.verdict.isApplyOrSync ? " Confidence: \(result.confidence.rawValue)." : "")
        }
    }

    static func offersDownload(canDownload: Bool, sync: SubtitleSyncState) -> Bool { canDownload && !sync.isRunning && sync.phase != .finished }

    private var finished: Bool { sync.phase == .finished }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sync Subtitles to Sound")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Text(lead)
                .font(.callout)
                .foregroundStyle(finished ? .hdrWhite : .hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 62, alignment: .topLeading)
                .accessibilityLabel(finished ? "Result" : "About syncing")
                .accessibilityValue(lead)
            HStack(spacing: 10) {
                Text("Language spoken")
                    .foregroundStyle(.hdrWhite)
                    .frame(width: 120, alignment: .leading)
                Picker("Language spoken", selection: $choices.selectedID) {
                    ForEach(choices.choices) { choice in
                        Text(choice.isInstalled ? choice.name : choice.name + " (download needed)").tag(choice.id)
                    }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 280)
                .disabled(choices.isLoading || choices.isDownloading || sync.isRunning || finished)
                .accessibilityLabel("Language spoken in this video")
            }
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: sync.isRunning ? Double(sync.heard) : 0, total: Double(max(sync.total, 1)))
                    .hdrControl()
                    .progressViewStyle(.linear)
                    .tint(HDRForeground(.accentColor))
                    .opacity(sync.isRunning ? 1 : 0)
                    .accessibilityHidden(!sync.isRunning)
                    .accessibilityLabel("Listening progress")
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.hdrWhite(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: 40, alignment: .topLeading)
                    .accessibilityLabel("Status")
                    .accessibilityValue(detail)
            }
            .frame(height: 50, alignment: .top)
            HStack(spacing: 10) {
                if finished {
                    Button("Undo") { model.undoSubtitleSync() }
                        .frame(width: 90)
                        .disabled(!Self.appliedThisRun(sync))
                        .accessibilityHint("Puts the subtitle timing back as it was")
                } else {
                    Button("Cancel") { if sync.isRunning { model.cancelSubtitleSync() }; dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .frame(width: 90)
                }
                Spacer(minLength: 0)
                if !finished {
                    Button("Download Language") { Task { await choices.download() } }
                        .frame(width: 160)
                        .disabled(!Self.offersDownload(canDownload: choices.canDownload, sync: sync))
                        .accessibilityHint("Downloads the speech model for the chosen language through macOS")
                }
                if finished {
                    Button(Self.appliedThisRun(sync) ? "Keep" : "Close") { model.keepSubtitleSync(); dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .frame(width: 110)
                        .accessibilityHint("Closes this window and keeps the synced timing")
                } else {
                    Button("Sync") {
                        if let locale = choices.selected?.locale { model.syncSubtitles(locale: locale) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .frame(width: 110)
                    .disabled(!choices.canGenerate || sync.isRunning)
                }
            }
        }
        .padding(20)
        .frame(width: 460, height: 262)
        .task {
            // A finding from an earlier visit is not this visit's: the sheet starts at the first step again.
            if !model.subtitleSync.isRunning, model.subtitleSync.phase == .finished { model.subtitleSync.phase = .idle; model.subtitleSync.result = nil; model.subtitleSync.message = nil; model.subtitleSync.wasUndone = false }
            await choices.load(trackLanguage: model.selectedAudioStream?.language)
        }
        .onDisappear { if model.subtitleSync.isRunning { model.cancelSubtitleSync() } }
    }
}

extension SubtitleSyncResult.Verdict {
    /// A finding that is believed (applied, or nothing to apply).
    var isApplyOrSync: Bool { self == .apply || self == .alreadyInSync }
}
