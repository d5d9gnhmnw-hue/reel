import AVFoundation
import CoreMedia
import Foundation
import Speech

/// What the subtitle generator needs from a speech-to-text engine. The real one is `SystemSpeechTranscriber` (Apple's on-device
/// SpeechAnalyzer); the tests use a stub so everything around it can be proven without a language model.
protocol SpeechTranscribing: Sendable {
    /// Every language the engine can transcribe on this Mac (installed or installable).
    func supportedLocales() async -> [Locale]
    /// The subset whose language model is already on this Mac.
    func installedLocales() async -> [Locale]
    /// Downloads and installs a language model through the system's own mechanism; `progress` is called with 0...1.
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws
    /// The sample rate (Hz) of the mono audio the engine wants for this language.
    func preferredSampleRate(for locale: Locale) async -> Double
    /// Transcribes the chunks the source hands out, calling `onWords` with each batch of finished words (timeline seconds, the chunks' own
    /// start times). Returns when the source is empty and everything is final. Honors task cancellation.
    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws
    /// Both language lists, or nil when the service did not answer in time. An empty list is a real answer ("no model"); a silence is not,
    /// and must never be told to the viewer as a missing model.
    func languageLists() async -> SpeechLanguageLists?
}

struct SpeechLanguageLists: Sendable {
    var supported: [Locale]
    var installed: [Locale]
}

extension SpeechTranscribing {
    func languageLists() async -> SpeechLanguageLists? {
        let supported = await supportedLocales()
        return SpeechLanguageLists(supported: supported, installed: await installedLocales())
    }
}

enum SpeechWording {
    static let notAnswering = "Speech recognition is not answering. Try again."
    /// The same for a menu item's short reason (it asks again by itself).
    static let notAnsweringShort = "Speech service not answering"
}

/// A producer of audio the engine pulls from at its own pace (so decoding never runs ahead of recognition).
protocol SpeechChunkSource: Sendable {
    func nextChunk() async -> SpeechAudioChunk?
}

/// Why a transcription could not start or stopped, in words a person can act on.
struct SpeechGenerationError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

/// Speech-recognition permission as far as the system says. SpeechAnalyzer asks for none on this Mac (proven by running it from a bare
/// command-line binary with the status "not determined"); this only turns a denial in System Settings into a plain message.
enum SpeechPermission {
    static var isDenied: Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        return status == .denied || status == .restricted
    }
}

// MARK: - Choosing the language

enum SpeechLocalePicker {
    /// The locale to start from: the language of the audio track when the engine knows it, otherwise the Mac's own language(s), otherwise nil.
    /// Within a language the region of the Mac's settings wins, then a locale whose model is installed, then the first in name order.
    static func defaultLocale(trackLanguage: String?, supported: [Locale], installed: [Locale], preferredLanguages: [String] = Locale.preferredLanguages,
                              region: String? = Locale.current.region?.identifier) -> Locale? {
        var candidates: [String] = []
        if let code = LanguageCodes.normalize(trackLanguage), code != "und" { candidates.append(code) }
        for tag in preferredLanguages {
            if let code = LanguageCodes.normalize(Locale(identifier: tag).language.languageCode?.identifier ?? tag), !candidates.contains(code) { candidates.append(code) }
        }
        for code in candidates {
            let matches = supported.filter { $0.language.languageCode?.identifier == code }
            guard !matches.isEmpty else { continue }
            let installedIDs = Set(installed.map(key))
            let ordered = matches.sorted { $0.identifier < $1.identifier }
            if let region, let exact = ordered.first(where: { $0.region?.identifier == region }) { return exact }
            if let ready = ordered.first(where: { installedIDs.contains(key($0)) }) { return ready }
            if let home = homeRegions[code], let main = ordered.first(where: { $0.region?.identifier == home }) { return main }
            return ordered[0]
        }
        return nil
    }

    /// The region most people mean by the bare language, when nothing else decides.
    private static let homeRegions = ["en": "US", "de": "DE", "fr": "FR", "es": "ES", "it": "IT", "pt": "BR", "ja": "JP", "ko": "KR", "zh": "CN", "hi": "IN"]

    /// A comparison key that ignores "en-US" versus "en_US".
    static func key(_ locale: Locale) -> String { locale.identifier.replacingOccurrences(of: "-", with: "_").lowercased() }

    static func isInstalled(_ locale: Locale, in installed: [Locale]) -> Bool {
        let wanted = key(locale)
        return installed.contains { key($0) == wanted }
    }

    /// "English (United States)".
    static func displayName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// The menu entry for generated subtitles: "Generated (English)".
    static func trackTitle(language: String?) -> String {
        guard let language, !language.isEmpty else { return "Generated" }
        let locale = Locale(identifier: language)
        let name = locale.language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) } ?? displayName(locale)
        return "Generated (\(name))"
    }
}

// MARK: - Splitting a result into timed words

enum SpeechWordSplitting {
    /// A run of text covering `start...end` as words: one word when the run holds one, otherwise the words share the time by their length
    /// (the engine normally gives one run per word, so this is a safety net).
    static func words(text: String, start: Double, end: Double) -> [TimedWord] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let pieces = pieces(of: text)
        guard pieces.count > 1 else { return [TimedWord(text: text, start: start, end: max(start, end))] }
        let total = Double(pieces.reduce(0) { $0 + $1.trimmingCharacters(in: .whitespaces).count })
        var cursor = start
        var out: [TimedWord] = []
        for piece in pieces {
            let weight = Double(piece.trimmingCharacters(in: .whitespaces).count) / max(1, total)
            let span = (end - start) * weight
            out.append(TimedWord(text: piece, start: cursor, end: cursor + span))
            cursor += span
        }
        return out
    }

    /// Splits at spaces, keeping each space with the word after it (" quick", " brown").
    private static func pieces(of text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var sawLetter = false
        for ch in text {
            if ch == " ", sawLetter {
                out.append(current)
                current = " "
                sawLetter = false
            } else {
                current.append(ch)
                if ch != " " { sawLetter = true }
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

// MARK: - Apple's on-device engine

/// SpeechAnalyzer with SpeechTranscriber. Everything runs on this Mac: the API has no server mode, the language models are installed on disk,
/// and the audio goes to the analyzer in memory (no file is written, no name is given to it).
struct SystemSpeechTranscriber: SpeechTranscribing {
    func supportedLocales() async -> [Locale] { await SpeechTranscriber.supportedLocales }
    func installedLocales() async -> [Locale] { await SpeechTranscriber.installedLocales }

    private func module(for locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        let transcriber = module(for: locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        let watcher = Task {
            while !Task.isCancelled {
                progress(request.progress.fractionCompleted)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        defer { watcher.cancel() }
        try await request.downloadAndInstall()
        progress(1)
    }

    func preferredSampleRate(for locale: Locale) async -> Double {
        let transcriber = module(for: locale)
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])?.sampleRate ?? 16_000
    }

    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        let transcriber = module(for: locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechGenerationError(message: "This Mac cannot transcribe \(SpeechLocalePicker.displayName(locale)) yet.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))
        let results = Task {
            for try await result in transcriber.results {
                var words: [TimedWord] = []
                for run in result.text.runs {
                    let text = String(result.text[run.range].characters)
                    let range = run.audioTimeRange ?? result.range
                    words += SpeechWordSplitting.words(text: text, start: range.start.seconds, end: range.end.seconds)
                }
                if !words.isEmpty { onWords(words) }
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await analyzer.start(inputSequence: AnalyzerChunks(source: source, format: format))
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await results.value
            } onCancel: {
                results.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw error
        }
    }

    /// The chunks as `AnalyzerInput`: pulled one at a time by the analyzer, converted to its format, stamped with their place on the timeline.
    struct AnalyzerChunks: AsyncSequence, Sendable {
        typealias Element = AnalyzerInput
        let source: SpeechChunkSource
        let format: AVAudioFormat

        struct Iterator: AsyncIteratorProtocol {
            let source: SpeechChunkSource
            let format: AVAudioFormat
            /// Where the last chunk handed over ends on the timeline; nil before the first.
            var expectedStart: Double?
            mutating func next() async -> AnalyzerInput? {
                guard !Task.isCancelled, let chunk = await source.nextChunk(), let buffer = Self.buffer(from: chunk, format: format) else { return nil }
                defer { expectedStart = chunk.start + chunk.duration }
                // Only the first chunk and the first after a hole in the track say where they are: the analyzer places a chunk that follows the last
                // one by itself, while a time repeated for every chunk is rejected as "overlapping" when it differs from the analyzer's own count by
                // a rounding step (it did for files whose first chunk started at 0.046 s, 50.016 s or 100.032 s).
                if let expectedStart, abs(chunk.start - expectedStart) < 0.002 { return AnalyzerInput(buffer: buffer) }
                return AnalyzerInput(buffer: buffer, bufferStartTime: CMTime(seconds: chunk.start, preferredTimescale: 48_000))
            }

            static func buffer(from chunk: SpeechAudioChunk, format: AVAudioFormat) -> AVAudioPCMBuffer? {
                let frames = AVAudioFrameCount(chunk.samples.count)
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
                buffer.frameLength = frames
                switch format.commonFormat {
                case .pcmFormatInt16:
                    guard let target = buffer.int16ChannelData?[0] else { return nil }
                    for i in 0..<chunk.samples.count { target[i] = Int16(Swift.max(-1, Swift.min(1, chunk.samples[i])) * 32767) }
                case .pcmFormatFloat32:
                    guard let target = buffer.floatChannelData?[0] else { return nil }
                    chunk.samples.withUnsafeBufferPointer { target.update(from: $0.baseAddress!, count: chunk.samples.count) }
                default:
                    return nil
                }
                return buffer
            }
        }

        func makeAsyncIterator() -> Iterator { Iterator(source: source, format: format) }
    }
}
