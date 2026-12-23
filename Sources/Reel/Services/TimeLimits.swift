import Foundation

/// Time limits for calls into system services (Translation, Speech) that may never answer. A call that is over its limit is cancelled and the
/// caller gets an error at once; the caller never waits for a service that ignores the cancel.
struct TimeLimitExpired: Error, Equatable, Sendable {
    var what: String
    var seconds: Double
}

/// Counts the beats of a long job (a chunk handed over, a word heard). `TimeLimit.whileActive` ends the job when the beats stop.
final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    func beat() { lock.lock(); last = Date(); lock.unlock() }
    var idle: Double { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(last) }
}

/// What a guarded service gave up on, in order (for the diagnostic flags and for tests that must name a stall).
final class StallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

enum TimeLimit {
    /// Hands the first of three things back at once: the work's own answer, the limit, or the caller's cancel. The work runs in a task of its
    /// own that is cancelled when it loses.
    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var early: Result<T, Error>?
        private var tasks: [Task<Void, Never>] = []
        private var done = false
        func install(_ c: CheckedContinuation<T, Error>) {
            lock.lock()
            if let early { lock.unlock(); c.resume(with: early) } else { continuation = c; lock.unlock() }
        }
        func add(_ t: Task<Void, Never>) {
            lock.lock()
            if done { lock.unlock(); t.cancel() } else { tasks.append(t); lock.unlock() }
        }
        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let c = continuation; continuation = nil
            let all = tasks; tasks = []
            if c == nil { early = result }
            lock.unlock()
            all.forEach { $0.cancel() }
            c?.resume(with: result)
        }
    }

    /// Runs `work`; throws `TimeLimitExpired` when it has not answered after `seconds`.
    static func run<T: Sendable>(_ what: String, seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await race(what, seconds: seconds, idle: nil, work)
    }

    /// Runs `work`; throws `TimeLimitExpired` when `clock` has not beaten for `idle` seconds (a long job may take as long as it likes while it moves).
    static func whileActive<T: Sendable>(_ what: String, idle: Double, clock: ActivityClock, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        clock.beat()
        return try await race(what, seconds: idle, idle: clock, work)
    }

    private static func race<T: Sendable>(_ what: String, seconds: Double, idle: ActivityClock?, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                race.install(c)
                race.add(Task { do { race.finish(.success(try await work())) } catch { race.finish(.failure(error)) } })
                race.add(Task {
                    let step = idle == nil ? seconds : max(0.02, min(1, seconds / 4))
                    let started = Date()
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
                        if Task.isCancelled { return }
                        let waited = idle?.idle ?? Date().timeIntervalSince(started)
                        if waited >= seconds { race.finish(.failure(TimeLimitExpired(what: what, seconds: seconds))); return }
                    }
                })
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

// MARK: - The translator with limits

/// Wraps a translator so no call to it can hang a window: every call has a limit, and a call that hits it fails with a plain message, drops
/// the translator's session and leaves no task behind.
final class GuardedSubtitleTranslator: SubtitleTranslating, @unchecked Sendable {
    struct Limits: Sendable {
        var listing = 20.0
        var status = 20.0
        /// One batch of sentences. The first one may wake a language model, so it is generous.
        var batch = 90.0
    }
    let inner: SubtitleTranslating
    let limits: Limits
    let stalls = StallLog()
    init(_ inner: SubtitleTranslating, limits: Limits = Limits()) { self.inner = inner; self.limits = limits }
    var runsOnDevice: Bool { inner.runsOnDevice }

    func supportedLanguages() async -> [String] {
        let inner = inner
        do { return try await TimeLimit.run("listing the languages", seconds: limits.listing) { await inner.supportedLanguages() } } catch {
            if error is TimeLimitExpired { stalls.add("translation: listing the languages did not answer in \(Int(limits.listing)) s"); inner.reset() }
            return []
        }
    }

    func status(from source: String, to target: String) async -> TranslationPairStatus {
        let inner = inner
        do { return try await TimeLimit.run("checking the language models", seconds: limits.status) { await inner.status(from: source, to: target) } } catch {
            if error is TimeLimitExpired { stalls.add("translation: checking the language models did not answer in \(Int(limits.status)) s") }
            return .unsupported
        }
    }

    func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String] {
        let inner = inner
        let list = items
        do {
            return try await TimeLimit.run("translating", seconds: limits.batch) { try await inner.translate(list, from: source, to: target) }
        } catch let expired as TimeLimitExpired {
            stalls.add("translation: a batch did not answer in \(Int(expired.seconds)) s")
            inner.reset()
            throw SubtitleTranslationError(message: "The translation service did not answer in \(Int(expired.seconds)) seconds, so Reel stopped. Try again in a moment.")
        }
    }

    func reset() { inner.reset() }
}

// MARK: - The speech engine with limits

/// Wraps a speech engine the same way: listings and format questions have a limit, a model download may not stand still, and a transcription
/// that neither asks for audio nor hears a word for a long time is stopped with a plain message.
struct GuardedSpeechTranscriber: SpeechTranscribing {
    struct Limits: Sendable {
        var listing = 20.0
        var format = 20.0
        /// A download that shows no progress for this long.
        var downloadIdle = 180.0
        /// A transcription that neither pulls audio nor hears a word for this long.
        var transcribeIdle = 90.0
    }
    let inner: SpeechTranscribing
    let limits: Limits
    let stalls = StallLog()
    init(_ inner: SpeechTranscribing, limits: Limits = Limits()) { self.inner = inner; self.limits = limits }

    func supportedLocales() async -> [Locale] {
        let inner = inner
        do { return try await TimeLimit.run("listing the languages", seconds: limits.listing) { await inner.supportedLocales() } } catch {
            if error is TimeLimitExpired { stalls.add("speech: listing the languages did not answer in \(Int(limits.listing)) s") }
            return []
        }
    }

    func languageLists() async -> SpeechLanguageLists? {
        let inner = inner
        do {
            return try await TimeLimit.run("listing the languages", seconds: limits.listing) { await inner.languageLists() }
        } catch {
            if error is TimeLimitExpired { stalls.add("speech: listing the languages did not answer in \(Int(limits.listing)) s") }
            return nil
        }
    }

    func installedLocales() async -> [Locale] {
        let inner = inner
        do { return try await TimeLimit.run("listing the installed languages", seconds: limits.listing) { await inner.installedLocales() } } catch {
            if error is TimeLimitExpired { stalls.add("speech: listing the installed languages did not answer in \(Int(limits.listing)) s") }
            return []
        }
    }

    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        let inner = inner
        let clock = ActivityClock()
        final class Last: @unchecked Sendable { let lock = NSLock(); var value = -1.0 }
        let last = Last()
        do {
            try await TimeLimit.whileActive("downloading the language", idle: limits.downloadIdle, clock: clock) {
                try await inner.installModel(for: locale) { value in
                    last.lock.lock(); let moved = value != last.value; last.value = value; last.lock.unlock()
                    if moved { clock.beat() }
                    progress(value)
                }
            }
        } catch is TimeLimitExpired {
            stalls.add("speech: the language download stopped moving for \(Int(limits.downloadIdle)) s")
            throw SpeechGenerationError(message: "The language download stopped moving, so Reel stopped it. Try again in a moment.")
        }
    }

    func preferredSampleRate(for locale: Locale) async -> Double {
        let inner = inner
        do { return try await TimeLimit.run("asking for the audio format", seconds: limits.format) { await inner.preferredSampleRate(for: locale) } } catch {
            if error is TimeLimitExpired { stalls.add("speech: the audio format question did not answer in \(Int(limits.format)) s") }
            return 16_000
        }
    }

    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        let inner = inner
        let clock = ActivityClock()
        let watched = BeatingSource(source: source, clock: clock)
        do {
            try await TimeLimit.whileActive("transcribing", idle: limits.transcribeIdle, clock: clock) {
                try await inner.transcribe(locale: locale, source: watched) { words in clock.beat(); onWords(words) }
            }
        } catch let expired as TimeLimitExpired {
            stalls.add("speech: transcribing was silent for \(Int(expired.seconds)) s")
            throw SpeechGenerationError(message: "Speech recognition did not answer in \(Int(expired.seconds)) seconds, so Reel stopped. Try again in a moment.")
        }
    }

    private struct BeatingSource: SpeechChunkSource {
        let source: SpeechChunkSource
        let clock: ActivityClock
        func nextChunk() async -> SpeechAudioChunk? {
            // Asking for audio and getting it both count as moving; a source that never answers is a stall like any other.
            clock.beat()
            let chunk = await source.nextChunk()
            clock.beat()
            return chunk
        }
    }
}
