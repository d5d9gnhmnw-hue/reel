import Foundation

/// Listens to a few stretches of a file's sound on this Mac (the same on-device engine and audio reader as Generate Subtitles) and hands the
/// words it recognized to `SubtitleSync`. Three or more stretches spread over the file first; when the finding is not sure, more in between, up to
/// three rounds. A film of three minutes or less is listened to whole; a longer one never is. One recognition session per stretch, at low priority,
/// pulling audio only as fast as the recognizer asks for it, so playback is not disturbed.
final class SubtitleSyncRunner: @unchecked Sendable {
    struct Request: Sendable {
        var url: URL
        var audioStreamIndex: Int?
        var locale: Locale
        var cues: [SyncCue]
    }

    struct Outcome: Sendable {
        var result: SubtitleSyncResult
        var windows: [SyncWindow]
        /// Seconds of sound listened to, and the wall-clock seconds it took.
        var audioSeconds: Double
        var elapsed: Double
        var rounds: Int
        var audioStreamIndex: Int
        var audioCodec: String
    }

    let transcriber: SpeechTranscribing
    init(transcriber: SpeechTranscribing) { self.transcriber = transcriber }

    /// `onProgress(done, total)` after each stretch. `total` grows when a later round is added.
    func run(_ request: Request, onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> Outcome {
        let rate = await transcriber.preferredSampleRate(for: request.locale)
        let interrupt = IOInterruptToken()
        let reader = try await Task.detached(priority: .utility) { try SpeechAudioReader(url: request.url, streamIndex: request.audioStreamIndex, sampleRate: rate, interrupt: interrupt) }.value
        let pump = SpeechAudioPump(reader: reader)
        let duration = max(reader.duration, 0)
        let started = Date()
        var windows: [SyncWindow] = []
        var listened = 0.0
        var round = 0
        var result = SubtitleSync.analyze(cues: request.cues, windows: [])

        try await withTaskCancellationHandler {
            while round <= SubtitleSync.maximumRound {
                let ranges = SubtitleSync.plan(duration: duration, round: round)
                if ranges.isEmpty { break }
                let total = windows.count + ranges.count
                onProgress(windows.count, total)
                for range in ranges {
                    try Task.checkCancellation()
                    let heard = WordBox()
                    try pump.begin(at: range.lowerBound, until: range.upperBound)
                    try await transcriber.transcribe(locale: request.locale, source: pump) { batch in heard.add(batch) }
                    try Task.checkCancellation()
                    if let failure = pump.failure { throw failure }
                    listened += pump.producedSeconds
                    windows.append(SyncWindow(start: range.lowerBound, end: range.upperBound, words: heard.all))
                    onProgress(windows.count, total)
                }
                result = SubtitleSync.analyze(cues: request.cues, windows: windows)
                // Sure enough, or nothing more to listen to: done. A result that is not sure listens to more stretches in between.
                if result.confidence == .high, result.verdict == .apply || result.verdict == .alreadyInSync { break }
                round += 1
            }
        } onCancel: {
            pump.cancel()
        }
        try Task.checkCancellation()
        return Outcome(result: result, windows: windows, audioSeconds: listened, elapsed: Date().timeIntervalSince(started), rounds: min(round, SubtitleSync.maximumRound) + 1,
                       audioStreamIndex: reader.stream.index, audioCodec: reader.stream.codecName)
    }
}

/// The words of one stretch, collected from the recognizer's thread.
private final class WordBox: @unchecked Sendable {
    private var words: [TimedWord] = []
    private let lock = NSLock()
    func add(_ batch: [TimedWord]) { lock.withLock { words += batch } }
    var all: [TimedWord] { lock.withLock { words } }
}
