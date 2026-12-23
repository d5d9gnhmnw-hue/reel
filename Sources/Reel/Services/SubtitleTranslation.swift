import CryptoKit
import Foundation
import NaturalLanguage
import Translation

// MARK: - The translator behind a protocol

enum TranslationPairStatus: Equatable, Sendable {
    /// Both languages' models are on this Mac: translating needs nothing else.
    case installed
    /// Supported, but a model has to be downloaded first (through the system's own window).
    case needsDownload
    case unsupported
}

struct SubtitleTranslationError: Error, LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

/// What the subtitle translation needs from a translator. The system one runs Apple's Translation framework on this Mac; tests use a stand-in.
protocol SubtitleTranslating: Sendable {
    /// Language identifiers the translator offers ("en", "ja", "zh-TW", ...).
    func supportedLanguages() async -> [String]
    func status(from source: String, to target: String) async -> TranslationPairStatus
    /// Translates every item (an id and a text). The result holds an entry for every id it could translate.
    func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String]
    /// True when nothing leaves this Mac (the system translator has no server mode; a stand-in says so too).
    var runsOnDevice: Bool { get }
    /// Forgets any session the translator holds (a new call builds its own). Called when a call was given up on.
    func reset()
}

extension SubtitleTranslating {
    func reset() {}
}

/// Apple's Translation framework, created with `TranslationSession(installedSource:target:)`: a session that needs no window and never
/// downloads anything. When a model is missing it fails with `notInstalled`; downloads go through the system's own window (see
/// `TranslationDownloadHost`), only when the viewer presses the button.
final class SystemSubtitleTranslator: SubtitleTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var session: TranslationSession?
    private var sessionKey = ""
    let runsOnDevice = true

    init() {}

    private static func language(_ id: String) -> Locale.Language { Locale.Language(identifier: id) }

    func supportedLanguages() async -> [String] {
        await LanguageAvailability().supportedLanguages.map { $0.minimalIdentifier }
    }

    func status(from source: String, to target: String) async -> TranslationPairStatus {
        guard source != target else { return .unsupported }
        switch await LanguageAvailability().status(from: Self.language(source), to: Self.language(target)) {
        case .installed: return .installed
        case .supported: return .needsDownload
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    private func sessionFor(_ source: String, _ target: String) -> TranslationSession {
        lock.lock(); defer { lock.unlock() }
        if let session, sessionKey == source + ">" + target { return session }
        let made = TranslationSession(installedSource: Self.language(source), target: Self.language(target))
        session = made
        sessionKey = source + ">" + target
        return made
    }

    private func dropSession() { session = nil; sessionKey = "" }

    /// Hands the answer back at once when the task is cancelled, even if the framework is slow to wake its own waiter after `cancel()`.
    private static func cancellable(session: TranslationSession, requests: [TranslationSession.Request]) async throws -> [TranslationSession.Response] {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<[TranslationSession.Response], Error>?
            private var early: Result<[TranslationSession.Response], Error>?
            private var work: Task<Void, Never>?
            func install(_ c: CheckedContinuation<[TranslationSession.Response], Error>) {
                lock.lock()
                if let early { lock.unlock(); c.resume(with: early) } else { continuation = c; lock.unlock() }
            }
            func finish(_ result: Result<[TranslationSession.Response], Error>) {
                lock.lock()
                if let c = continuation { continuation = nil; lock.unlock(); c.resume(with: result) }
                else { if early == nil { early = result }; lock.unlock() }
            }
            func setWork(_ t: Task<Void, Never>) { lock.lock(); work = t; lock.unlock() }
            func cancelWork() { lock.lock(); let t = work; lock.unlock(); t?.cancel() }
        }
        let once = Once()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[TranslationSession.Response], Error>) in
                once.install(c)
                once.setWork(Task {
                    do { once.finish(.success(try await session.translations(from: requests))) }
                    catch { once.finish(.failure(error)) }
                })
            }
        } onCancel: {
            session.cancel()
            once.cancelWork()
            once.finish(.failure(CancellationError()))
        }
    }

    /// Runs `work`; when it fails because the session it picked up was cancelled by another run (this run was not), drops the session and starts
    /// over once on a fresh one.
    static func retryingOnce<T>(dropSession: () -> Void, _ work: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await work()
            } catch {
                // A session that was cancelled is not trusted again: the next run starts a fresh one.
                if Task.isCancelled { dropSession(); throw error }
                // This run was not cancelled, but the session it picked up was: another run on the same translator (a window that was
                // stopped a moment ago) cancelled it first. Start over once on a fresh session.
                if case TranslationError.alreadyCancelled = error {
                    if attempt == 0 { attempt += 1; dropSession(); continue }
                    dropSession()
                    throw SubtitleTranslationError(message: "Another translation was stopped at the same moment and this one was caught up in it. Try again.")
                }
                // The framework's own "internal error" has been seen once on a fresh session while another run was being stopped (a test of two
                // windows at once, under load). A new session answered every time after; one more try, then the error is shown.
                if case TranslationError.internalError = error, attempt == 0 { attempt += 1; dropSession(); continue }
                throw error
            }
        }
    }

    func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String] {
        guard !items.isEmpty else { return [:] }
        let requests = items.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id) }
        do {
            try Task.checkCancellation()
            let responses: [TranslationSession.Response]
            responses = try await Self.retryingOnce(dropSession: { self.dropSession() }) {
                try await Self.cancellable(session: self.sessionFor(source, target), requests: requests)
            }
            var out: [String: String] = [:]
            for response in responses {
                guard let id = response.clientIdentifier else { continue }
                out[id] = response.targetText
            }
            try Task.checkCancellation()
            return out
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            switch error {
            case TranslationError.notInstalled:
                throw SubtitleTranslationError(message: "The language models for this pair are not on this Mac yet. Open Translate Subtitles and download them first.")
            case TranslationError.unsupportedLanguagePairing, TranslationError.unsupportedSourceLanguage, TranslationError.unsupportedTargetLanguage:
                throw SubtitleTranslationError(message: "This Mac cannot translate between these two languages.")
            default:
                break
            }
            throw error
        }
    }

    /// Drops the session (a new run builds its own).
    func reset() { lock.lock(); session = nil; sessionKey = ""; lock.unlock() }
}

// MARK: - Languages

enum TranslationLanguages {
    /// "English", "Japanese", "Chinese (Traditional)": the viewer's own language names.
    static func name(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    /// The identifier of the supported list that best matches a track's tag ("jpn", "ja-JP", "en"): the exact tag, then the bare language.
    /// Chinese goes by script and region (Traditional lands on zh-TW or zh-HK, never on the Simplified "zh"), Norwegian ("no", "nob", "nor")
    /// finds the framework's "nb", and a bare language that is listed only by regions ("ar") always takes the first region in alphabetical order,
    /// whatever order the framework listed them in.
    static func match(_ tag: String?, in supported: [String]) -> String? {
        guard let tag, !tag.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let lower = tag.lowercased().replacingOccurrences(of: "_", with: "-")
        if let exact = supported.first(where: { $0.lowercased() == lower }) { return exact }
        guard let code = LanguageCodes.normalize(tag) else { return nil }
        let wanted = code == "no" ? "nb" : code
        if wanted == "zh", chineseFamily(lower) == .traditional {
            let hongKong = lower.hasSuffix("-hk") || lower.hasSuffix("-mo")
            for candidate in hongKong ? ["zh-hk", "zh-tw"] : ["zh-tw", "zh-hk"] {
                if let found = supported.first(where: { $0.lowercased() == candidate }) { return found }
            }
        }
        if let bare = supported.first(where: { $0.lowercased() == wanted }) { return bare }
        // A region of the language is supported but the bare one is not (it happens for Arabic and, on some Macs, Chinese and Portuguese).
        return supported.filter { $0.lowercased().hasPrefix(wanted + "-") }.sorted { $0.lowercased() < $1.lowercased() }.first
    }

    enum ChineseFamily { case simplified, traditional }

    /// Traditional characters (script Hant, or the region Taiwan, Hong Kong, Macau) or Simplified (everything else, including a bare "zh").
    static func chineseFamily(_ tag: String) -> ChineseFamily {
        let parts = tag.lowercased().replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        if parts.contains("hant") { return .traditional }
        if parts.contains("hans") { return .simplified }
        return parts.contains { ["tw", "hk", "mo"].contains($0) } ? .traditional : .simplified
    }

    /// The language the lines are written in, found from the text itself. Nil when it cannot tell.
    static func detect(_ texts: [String], limit: Int = 200) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(texts.prefix(limit).joined(separator: "\n"))
        guard let top = recognizer.languageHypotheses(withMaximum: 1).first, top.value >= 0.5 else { return nil }
        return top.key.rawValue
    }

    /// The target to start from: the first preferred subtitle language of Settings, else the Mac's own language; never the source itself.
    static func defaultTarget(preferred: String, systemLanguages: [String] = Locale.preferredLanguages, supported: [String], source: String?) -> String? {
        var candidates: [String] = []
        if !preferred.isEmpty, preferred != "off" { candidates.append(preferred) }
        candidates += systemLanguages
        for tag in candidates {
            guard let found = match(tag, in: supported) else { continue }
            if let source, sameLanguage(found, source) { continue }
            return found
        }
        // The Mac speaks the source language: offer English, or the first other language.
        return supported.first { !sameLanguage($0, source ?? "") && $0 == "en" } ?? supported.first { !sameLanguage($0, source ?? "") }
    }

    static func sameLanguage(_ a: String, _ b: String) -> Bool {
        let first = LanguageCodes.normalize(a), second = LanguageCodes.normalize(b)
        guard first == second else { return false }
        // Simplified and Traditional Chinese are two targets, not one language.
        if first == "zh", chineseFamily(a) != chineseFamily(b) { return false }
        return a.lowercased() == b.lowercased() || !a.contains("-") || !b.contains("-")
    }

    /// "German (translated from Japanese)".
    static func trackTitle(target: String, source: String) -> String {
        "\(name(target)) (translated from \(name(source)))"
    }
}

// MARK: - Running a translation

/// Translates a list of cues: the sentences from the playhead to the end first, then the ones before it, in batches, telling the caller after
/// every batch which cues are done. Cue count, times and order never change.
final class SubtitleTranslationRunner: @unchecked Sendable {
    struct Progress: Equatable, Sendable {
        var fraction: Double
        var unitsDone: Int
        var unitsTotal: Int
        var elapsed: Double
        var cuesDone: Int
        /// Sentences translated per second.
        var speed: Double { unitsDone > 0 ? Double(unitsDone) / max(elapsed, 0.001) : 0 }
    }

    enum Event: Sendable {
        /// Every cue translated so far, in order (replaces the previous list).
        case cues([GeneratedCue], version: Int)
        case progress(Progress)
    }

    struct Outcome: Sendable {
        /// All the cues, same times as the source; the few the translator gave nothing for keep their source text.
        var cues: [GeneratedCue]
        var untranslated: Int
        var progress: Progress
        var source: String
        var target: String
        var onDevice: Bool
        var requests: Int
    }

    let translator: SubtitleTranslating
    var batchSize = 16
    /// The first batch is small, so translated lines show within seconds.
    var firstBatchSize = 6
    var minimumEventInterval = 0.2
    var options = SubtitleTranslationPlan.Options()

    init(translator: SubtitleTranslating) { self.translator = translator }

    func run(cues source: [GeneratedCue], from: String, to: String, playhead: Double, onEvent: @escaping @Sendable (Event) -> Void) async throws -> Outcome {
        let plan = SubtitleTranslationPlan(cues: source.map { TranslatableCue(start: $0.start, end: $0.end, text: $0.text) }, options: options)
        let started = Date()
        var texts: [Int: String] = [:]
        var pieces: [String: String] = [:]
        var version = 0
        var lastEvent = 0.0
        var requests = 0
        let order = plan.order(from: playhead)
        let pieceBudget = max(1, plan.units.count)
        var done = 0

        func snapshot(force: Bool, finished: Bool = false) {
            let now = Date().timeIntervalSinceReferenceDate
            guard force || now - lastEvent >= minimumEventInterval else { return }
            lastEvent = now
            let assembled = plan.assemble(texts: texts, pieces: pieces)
            let list = assembled.cues.keys.sorted().map { i -> GeneratedCue in let c = assembled.cues[i]!; return GeneratedCue(start: c.start, end: c.end, text: c.text) }
            version += 1
            onEvent(.cues(list, version: version))
            let total = max(1, plan.units.count)
            onEvent(.progress(Progress(fraction: finished ? 1 : min(0.99, Double(done) / Double(total)), unitsDone: done, unitsTotal: plan.units.count,
                                       elapsed: Date().timeIntervalSince(started), cuesDone: list.count)))
        }

        var index = 0
        var first = true
        while index < order.count {
            try Task.checkCancellation()
            let size = first ? firstBatchSize : batchSize
            first = false
            let batch = order[index..<min(order.count, index + size)].map { plan.units[$0] }
            index += batch.count
            let result = try await translator.translate(batch.map { (id: String($0.id), text: $0.text) }, from: from, to: to)
            requests += 1
            for unit in batch {
                if let text = result[String(unit.id)]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { texts[unit.id] = text }
            }
            done += batch.count
            snapshot(force: false)
        }
        // Sentences spread over several cues whose translation was too short to share: translate each part on its own.
        let missingParts = plan.assemble(texts: texts, pieces: pieces).needsPieces
        if !missingParts.isEmpty {
            let requestsForPieces = plan.pieceRequests(for: missingParts)
            var start = 0
            while start < requestsForPieces.count {
                try Task.checkCancellation()
                let chunk = Array(requestsForPieces[start..<min(requestsForPieces.count, start + batchSize)])
                start += chunk.count
                let result = try await translator.translate(chunk.map { (id: "\($0.unit).\($0.member)", text: $0.text) }, from: from, to: to)
                requests += 1
                for item in chunk {
                    let key = "\(item.unit).\(item.member)"
                    if let text = result[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { pieces[key] = text }
                }
                snapshot(force: false)
            }
            _ = pieceBudget
        }
        try Task.checkCancellation()
        // A translator that answered with nothing for every sentence has not translated anything: say so rather than hand back the source text.
        if !plan.units.isEmpty, texts.isEmpty, pieces.isEmpty {
            throw SubtitleTranslationError(message: "Reel could not translate any of the lines. Check the language of the subtitles and try again.")
        }
        let assembled = plan.assemble(texts: texts, pieces: pieces)
        var final: [GeneratedCue] = []
        var untranslated = 0
        for (i, cue) in source.enumerated() {
            if let done = assembled.cues[i] { final.append(GeneratedCue(start: done.start, end: done.end, text: done.text)) } else { final.append(cue); untranslated += 1 }
        }
        done = plan.units.count
        let progress = Progress(fraction: 1, unitsDone: plan.units.count, unitsTotal: plan.units.count, elapsed: Date().timeIntervalSince(started), cuesDone: final.count)
        version += 1
        onEvent(.cues(final, version: version))
        onEvent(.progress(progress))
        return Outcome(cues: final, untranslated: untranslated, progress: progress, source: from, target: to, onDevice: translator.runsOnDevice, requests: requests)
    }
}

// MARK: - Saved copies

/// Keys and header lines for translated lists in the same store as the generated ones. A video's translated lists share the start of their
/// names, so every one of them can be found again from the video alone.
enum TranslatedSubtitleKeys {
    /// The start of every translated list's key for one video (from its identity hash).
    static func prefix(fileKey: String) -> String { "tr-" + fileKey.prefix(24) }

    /// The key of the list made from the source track with this fingerprint into `target`.
    static func key(fileKey: String, sourceFingerprint: String, target: String) -> String {
        let tail = sourceFingerprint + "-" + target.lowercased().filter { $0.isLetter || $0.isNumber }
        return prefix(fileKey: fileKey) + "-" + tail
    }

    struct Header: Equatable {
        var target: String
        var source: String
        var fingerprint: String
        /// "track", "external" or "generated": what kind of track it was made from (for the series memory).
        var sourceKind: String
        /// For a track made from a subtitle file: a short code for the file's name (never the name), so an edited file is told from its old translation.
        var sourceName: String? = nil
    }

    /// A short code for a subtitle file's name, kept instead of the name itself.
    static func nameCode(_ fileName: String) -> String {
        SHA256.hash(data: Data(fileName.lowercased().utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func webVTT(_ cues: [GeneratedCue], header: Header) -> String {
        let first = "WEBVTT - Reel translated \(header.target) from \(header.source) of \(header.sourceKind) #\(header.fingerprint)" + (header.sourceName.map { " @\($0)" } ?? "")
        let body = SubtitleExport.webVTT(cues)
        return first + body.dropFirst("WEBVTT".count)
    }

    static func header(inVTT text: String) -> Header? {
        guard let line = text.prefix(300).components(separatedBy: "\n").first, line.hasPrefix("WEBVTT - Reel translated ") else { return nil }
        let rest = line.dropFirst("WEBVTT - Reel translated ".count)
        let words = rest.split(separator: " ").map(String.init)
        // "<target> from <source> of <kind> #<fingerprint> [@<name code>]"
        guard words.count >= 6, words[1] == "from", words[3] == "of", words[5].hasPrefix("#") else { return nil }
        let name = words.count > 6 && words[6].hasPrefix("@") ? String(words[6].dropFirst()) : nil
        return Header(target: words[0], source: words[2], fingerprint: String(words[5].dropFirst()), sourceKind: words[4], sourceName: name)
    }
}
