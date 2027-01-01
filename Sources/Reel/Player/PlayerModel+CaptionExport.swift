import AppKit
import Foundation
import UniformTypeIdentifiers

/// What a Subtitles ▸ Export Captions… run is doing in a window.
struct CaptionExportState: Equatable {
    var isRunning = false
    var fraction = 0.0
    var lastError: String?

    /// "Exporting captions… 42%": its own disabled menu line.
    var menuLine: String? {
        guard isRunning else { return nil }
        return "Exporting captions… \(min(99, max(0, Int((fraction * 100).rounded(.down)))))%"
    }
}

/// A flag the background read polls.
final class CaptionExportCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    /// Ends a read that is waiting on a share; the flag alone is only looked at between packets.
    let interrupt = IOInterruptToken()
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; lock.unlock(); interrupt.cancel() }
}

extension PlayerModel {
    enum CaptionExportReason {
        static let notCaptions = "Choose closed captions or load an SCC or MCC file"
        static let running = "Already exporting captions"
    }

    /// What Export Captions would write: the selected caption channel, or the active SCC/MCC file.
    var captionExportSource: CaptionExport.Source? {
        if let id = selectedSubtitleTrackID, let channel = CaptionChannel(id: id) { return .channel(channel) }
        if let id = activeExternalSubtitleID, let file = externalSubtitles.first(where: { $0.id == id }), CaptionFile.isCaptionFile(file.url) { return .file(file.url) }
        return nil
    }

    var captionExportUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return MenuReasons.noVideo }
        if captionExportState.isRunning { return CaptionExportReason.running }
        guard let source = captionExportSource else { return CaptionExportReason.notCaptions }
        if case .channel = source, url?.isFileURL != true { return SubtitleMenuReason.notAFile }
        return nil
    }

    /// Subtitles ▸ Export Captions…: asks where to save (.srt or .vtt), then reads the whole channel off the main thread.
    func exportCaptions() {
        guard captionExportUnavailableReason == nil, let source = captionExportSource, let video = url else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["vtt", "srt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = video.fileStem + ".vtt"
        panel.message = "Choose where to save the captions. Use .srt or .vtt at the end of the name."
        isPresentingSheet = true
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.isPresentingSheet = false
                guard response == .OK, let target = panel.url else { return }
                self?.runCaptionExport(video: video, source: source, to: target)
            }
        }
    }

    func runCaptionExport(video: URL, source: CaptionExport.Source, to target: URL) {
        guard !captionExportState.isRunning else { return }
        let cancel = CaptionExportCancel()
        captionExportCancel = cancel
        captionExportState = CaptionExportState(isRunning: true)
        let styled = Preferences.shared.captionOwnStyle
        let interrupt = cancel.interrupt
        Task.detached(priority: .utility) { [weak self] in
            let outcome: Result<Int, Error> = await withTaskCancellationHandler {
                Result {
                    try CaptionExport.export(url: video, source: source, to: target, styled: styled, interrupt: interrupt,
                                             progress: { fraction in Task { @MainActor [weak self] in self?.captionExportState.fraction = fraction } },
                                             isCancelled: { cancel.isCancelled })
                }
            } onCancel: { cancel.cancel() }
            await MainActor.run { [weak self] in self?.finishCaptionExport(outcome, cancelled: cancel.isCancelled) }
        }
    }

    /// The reason an export failed, in a sentence (the generic subtitle wording talks about speech and sound, which is wrong here).
    nonisolated static func captionExportWords(for error: Error) -> String {
        if let ffmpeg = error as? FFmpegError { return ffmpeg.context }
        let text = error.localizedDescription
        return text.isEmpty ? "the file could not be written." : text
    }

    func cancelCaptionExport() { captionExportCancel?.cancel() }

    private func finishCaptionExport(_ outcome: Result<Int, Error>, cancelled: Bool) {
        captionExportState = CaptionExportState()
        captionExportCancel = nil
        switch outcome {
        case .success(let count): flash(symbol: "captions.bubble", text: "Captions saved (\(count) lines)", duration: 2.5)
        case .failure:
            if cancelled { flash(symbol: "captions.bubble", text: "Stopped exporting captions", duration: 2) }
            else if case .failure(let error) = outcome {
                let sentence = "Could not export captions: " + Self.captionExportWords(for: error)
                captionExportState.lastError = sentence
                flash(symbol: "exclamationmark.triangle", text: sentence, duration: 4)
            }
        }
    }
}
