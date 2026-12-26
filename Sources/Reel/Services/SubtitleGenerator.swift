import Foundation

/// Feeds a file's audio to a speech engine from a background queue at low priority, one chunk at a time, as the engine asks for them.
/// The reader is only ever touched from this queue.
final class SpeechAudioPump: SpeechChunkSource, @unchecked Sendable {
    private let reader: SpeechAudioReader
    private let queue = DispatchQueue(label: "reel.speech-audio", qos: .utility)
    private let lock = NSLock()
    private var produced = 0.0
    private var lastEnd = 0.0

    init(reader: SpeechAudioReader) { self.reader = reader }

    /// Audio seconds handed out so far in this pass.
    var producedSeconds: Double { lock.lock(); defer { lock.unlock() }; return produced }
    /// Where on the file's timeline the last chunk handed out ends.
    var reachedSeconds: Double { lock.lock(); defer { lock.unlock() }; return lastEnd }
    /// Set when this pass stopped because the file could no longer be read.
    var failure: PlainFailure? { queue.sync { reader.failure } }

    func begin(at start: Double, until end: Double?) throws {
        try queue.sync { try reader.begin(at: start, until: end) }
        lock.lock(); produced = 0; lock.unlock()
    }

    func nextChunk() async -> SpeechAudioChunk? {
        if reader.isCancelled { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<SpeechAudioChunk?, Never>) in
            queue.async {
                let chunk = self.reader.next()
                if let chunk { self.lock.lock(); self.produced += chunk.duration; self.lastEnd = max(self.lastEnd, chunk.start + chunk.duration); self.lock.unlock() }
                continuation.resume(returning: chunk)
            }
        }
    }

    /// Makes a blocked read return and every later one report the end.
    func cancel() { reader.cancel() }
}

/// Transcribes one audio track of a file into subtitle cues, entirely on this Mac, and reports as it goes.
///
/// Two passes so the viewer gets text where they are watching: first from the playing position to the end of the file, then from the start up to
/// the position (a few seconds beyond it, so the sentence that straddles it is whole). Each pass is its own recognition session. The words of
/// both are merged and cut into cues by `CueSegmenter` every time something new arrives.
final class SubtitleGenerator: @unchecked Sendable {
    struct Request: Sendable {
        var url: URL
        var audioStreamIndex: Int?
        var locale: Locale
        /// Where the viewer is: transcribed first.
        var startPosition: Double
        /// Seconds of the first part transcribed again after the position, so a sentence that crosses it is complete.
        var overlap: Double = 4
    }

    struct Progress: Equatable, Sendable {
        /// 0...1 of the audio handed to the recognizer (both passes).
        var fraction: Double
        /// Audio seconds handed over and wall-clock seconds since the first of them.
        var audioSeconds: Double
        var elapsed: Double
        var cueCount: Int
        var wordCount: Int
        var pass: Int

        /// How many times faster than playing the file this runs.
        var speed: Double { elapsed > 0.001 ? audioSeconds / elapsed : 0 }
    }

    enum Event: Sendable {
        /// The complete list of cues so far (replaces the previous list).
        case cues([GeneratedCue], version: Int)
        case progress(Progress)
    }

    struct Outcome: Sendable {
        var cues: [GeneratedCue]
        var progress: Progress
        var sourceDuration: Double
        var audioStreamIndex: Int
        var audioCodec: String
        /// Where the sound the first pass listened to stops on the file's timeline.
        var audioEnd: Double = 0

        /// A sentence when the sound stops long before the video does (a cut-off or damaged file), else nil.
        var endsEarlyMessage: String? {
            guard sourceDuration > 0, sourceDuration - audioEnd > max(10, sourceDuration * 0.02) else { return nil }
            return "The sound of this file stops at \(SubtitleGenerator.clock(audioEnd)), before the video ends (\(SubtitleGenerator.clock(sourceDuration)))."
        }
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(min(max(0, seconds.isFinite ? seconds : 0), 359_999).rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }

    let transcriber: SpeechTranscribing
    var segmentation = CueSegmenter.Options()

    /// How often cue lists and progress go out at the most.
    var minimumEventInterval = 0.2

    init(transcriber: SpeechTranscribing) { self.transcriber = transcriber }

    // MARK: Merging the two passes

    /// The words of both passes as one transcript: the later part of the file from the first pass, everything before `boundary` from the second.
    static func merge(first: [TimedWord], second: [TimedWord], boundary: Double) -> [TimedWord] {
        guard boundary > 0 else { return first }
        return second.filter { $0.start < boundary } + first.filter { $0.start >= boundary - 0.001 }
    }

    // MARK: Running

    func run(_ request: Request, onEvent: @escaping @Sendable (Event) -> Void) async throws -> Outcome {
        let rate = await transcriber.preferredSampleRate(for: request.locale)
        let interrupt = IOInterruptToken()
        // Opening a file can block; do it away from the caller's thread (the first pass starts where the viewer is).
        let reader = try await Task.detached(priority: .utility) { try SpeechAudioReader(url: request.url, streamIndex: request.audioStreamIndex, sampleRate: rate, interrupt: interrupt) }.value
        let pump = SpeechAudioPump(reader: reader)
        let duration = max(reader.duration, 0)
        let boundary = min(max(0, request.startPosition), duration > 0 ? max(0, duration - 1) : request.startPosition)
        let secondPassEnd = boundary > 0 ? (duration > 0 ? min(duration, boundary + request.overlap) : boundary + request.overlap) : 0
        let expected = (duration > 0 ? duration - boundary : 0) + secondPassEnd
        let state = RunState()
        let started = Date()
        let options = segmentation
        let interval = minimumEventInterval

        @Sendable func progress(pass: Int, handed: Double) -> Progress {
            let total = state.withLock { $0.finishedSeconds } + handed
            let snapshot = state.withLock { ($0.first.count + $0.second.count, $0.cues.count) }
            return Progress(fraction: expected > 0 ? min(1, total / expected) : 0, audioSeconds: total, elapsed: Date().timeIntervalSince(started),
                            cueCount: snapshot.1, wordCount: snapshot.0, pass: pass)
        }
        @Sendable func publish(pass: Int, force: Bool) {
            let now = Date().timeIntervalSinceReferenceDate
            let due = state.withLock { s -> Bool in
                // Cutting the whole transcript into cues takes longer as the file goes on; it never takes more than a fifth of the time.
                if !force, now - s.lastEvent < max(interval, s.segmentationSeconds * 5) { return false }
                s.lastEvent = now
                return true
            }
            guard due else { return }
            let words = state.withLock { SubtitleGenerator.merge(first: $0.first, second: $0.second, boundary: boundary) }
            let began = Date()
            let cues = CueSegmenter.segment(words, options: options)
            state.withLock { $0.segmentationSeconds = Date().timeIntervalSince(began) }
            let version = state.withLock { s -> Int in s.cues = cues; s.version += 1; return s.version }
            onEvent(.cues(cues, version: version))
            onEvent(.progress(progress(pass: pass, handed: pump.producedSeconds)))
        }

        try await withTaskCancellationHandler {
            // Pass 1: from the viewer's position to the end.
            try pump.begin(at: boundary, until: nil)
            try await transcriber.transcribe(locale: request.locale, source: pump) { words in
                state.withLock { $0.first += words }
                publish(pass: 1, force: false)
            }
            if let failure = pump.failure { throw failure }
            state.withLock { $0.finishedSeconds += pump.producedSeconds; $0.audioEnd = pump.reachedSeconds }
            try Task.checkCancellation()
            // Pass 2: the part before it.
            if secondPassEnd > 0 {
                try pump.begin(at: 0, until: secondPassEnd)
                publish(pass: 2, force: true)
                try await transcriber.transcribe(locale: request.locale, source: pump) { words in
                    state.withLock { $0.second += words }
                    publish(pass: 2, force: false)
                }
                if let failure = pump.failure { throw failure }
                state.withLock { $0.finishedSeconds += pump.producedSeconds }
            }
        } onCancel: {
            pump.cancel()
        }
        try Task.checkCancellation()
        publish(pass: secondPassEnd > 0 ? 2 : 1, force: true)
        let finalCues = state.withLock { $0.cues }
        var final = progress(pass: secondPassEnd > 0 ? 2 : 1, handed: 0)
        final.fraction = 1
        onEvent(.progress(final))
        return Outcome(cues: finalCues, progress: final, sourceDuration: duration, audioStreamIndex: reader.stream.index, audioCodec: reader.stream.codecName,
                       audioEnd: state.withLock { $0.audioEnd })
    }

    /// What the two passes have collected so far, behind one lock.
    private final class RunState: @unchecked Sendable {
        struct Value {
            var first: [TimedWord] = []
            var second: [TimedWord] = []
            var cues: [GeneratedCue] = []
            var finishedSeconds = 0.0
            var lastEvent = 0.0
            var version = 0
            var audioEnd = 0.0
            var segmentationSeconds = 0.0
        }
        private var value = Value()
        private let lock = NSLock()
        func withLock<T>(_ body: (inout Value) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&value) }
    }
}
