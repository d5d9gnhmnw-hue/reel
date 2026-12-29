import Foundation

/// Decides what a decode or read error means for a damaged file. VLC's reputation is that it plays on through damage; this is
/// the same rule for Reel: a bad frame, a bad audio packet or a stretch of garbage costs that bit of picture or sound, not the
/// whole file. Only an out-of-memory error, or a long run with nothing decodable at all, ends playback.
struct DamageTolerance {
    enum Verdict: Equatable {
        /// Drop what was damaged and keep going.
        case skip
        /// Nothing more can be done: report the failure.
        case fatal
    }

    /// Consecutive failures (with no good frame or buffer between) after which the stream is declared hopeless.
    static let consecutiveLimit = 400

    /// Everything dropped so far (shown in Playback Statistics when above zero).
    private(set) var skipped = 0
    private var consecutive = 0

    init() {}

    /// A decode or read error with this libav code. Out of memory is never skipped.
    mutating func failure(_ code: Int32) -> Verdict {
        if code == Self.outOfMemory { return .fatal }
        skipped += 1
        consecutive += 1
        return consecutive >= Self.consecutiveLimit ? .fatal : .skip
    }

    /// A good frame or buffer came out: the run of failures is over.
    mutating func success() { consecutive = 0 }

    /// AVERROR(ENOMEM).
    static let outOfMemory: Int32 = -12
}

/// Thread-safe running total of what the decoders dropped, read by the statistics.
final class DamageCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var video = 0, audio = 0, read = 0, captions = 0
    private var note: String?
    private let log: LogStore
    private let gate: DamageLogGate

    /// `gate` is shared by every counter of one log (one counter per opened file), so a folder full of damaged files cannot fill the log either.
    init(log: LogStore = .shared, gate: DamageLogGate? = nil) {
        self.log = log
        self.gate = gate ?? (log === LogStore.shared ? .shared : DamageLogGate())
    }

    /// A repair made when the file was opened (a damaged index was left out).
    func setNote(_ text: String) {
        lock.lock(); note = text; lock.unlock()
        emit(text)
    }

    func addVideo(_ n: Int = 1) { lock.lock(); let before = video; video += n; let after = video; lock.unlock(); report(.picture, before, after) }
    func addAudio(_ n: Int = 1) { lock.lock(); let before = audio; audio += n; let after = audio; lock.unlock(); report(.sound, before, after) }
    func addRead(_ n: Int = 1) { lock.lock(); let before = read; read += n; let after = read; lock.unlock(); report(.stretch, before, after) }

    /// Closed-caption data that announced more bytes than its packet holds (found by the caption reader).
    func addCaptions(_ n: Int = 1) { lock.lock(); let before = captions; captions += n; let after = captions; lock.unlock(); report(.captions, before, after) }

    private enum Kind { case picture, sound, stretch, captions }

    /// Tells the log window about skipped damage as warnings, without ever flooding it: the first three of each kind are logged one by
    /// one, then only when the running total passes 10, 100, 1,000 and so on. A file with 100,000 bad pictures costs about eight lines.
    private func report(_ kind: Kind, _ before: Int, _ after: Int) {
        guard after > before else { return }
        var milestone: Int?
        if before < 3 { milestone = before + 1 }            // each of the first three
        else {
            var step = 10
            while step <= after { if step > before { milestone = step }; step *= 10 }
        }
        guard let shown = milestone, shown <= after else { return }
        let total = shown.formatted(.number.locale(Locale(identifier: "en_US")))
        let words: String
        switch (kind, shown <= 3) {
        case (.picture, true): words = "Skipped a damaged picture (\(total) so far)"
        case (.picture, false): words = "Skipped \(total) damaged pictures so far"
        case (.sound, true): words = "Skipped a damaged sound packet (\(total) so far)"
        case (.sound, false): words = "Skipped \(total) damaged sound packets so far"
        case (.stretch, true): words = "Skipped an unreadable stretch of the file (\(total) so far)"
        case (.stretch, false): words = "Skipped \(total) unreadable stretches of the file so far"
        case (.captions, true): words = "Skipped damaged closed-caption data (\(total) so far)"
        case (.captions, false): words = "Skipped \(total) damaged closed-caption packets so far"
        }
        emit(words)
    }

    private func emit(_ text: String) {
        switch gate.admit() {
        case .yes: log.record(.warning, "Damage", text)
        case .lastOne:
            log.record(.warning, "Damage", text)
            log.record(.warning, "Damage", "More damage notices are left out for a while to keep the log readable")
        case .no: break
        }
    }

    var snapshot: (video: Int, audio: Int, read: Int, captions: Int) { lock.lock(); defer { lock.unlock() }; return (video, audio, read, captions) }
    var total: Int { let s = snapshot; return s.video + s.audio + s.read + s.captions }

    /// "3 damaged pictures, 1 damaged sound packet and 2 read errors skipped"; nil when nothing was dropped.
    var summary: String? {
        let s = snapshot
        var parts: [String] = []
        if s.video > 0 { parts.append("\(s.video) damaged picture\(s.video == 1 ? "" : "s")") }
        if s.audio > 0 { parts.append("\(s.audio) damaged sound packet\(s.audio == 1 ? "" : "s")") }
        if s.read > 0 { parts.append("\(s.read) unreadable stretch\(s.read == 1 ? "" : "es")") }
        if s.captions > 0 { parts.append("\(s.captions) damaged caption packet\(s.captions == 1 ? "" : "s")") }
        lock.lock(); let noted = note; lock.unlock()
        let dropped = parts.isEmpty ? nil : parts.joined(separator: ", ") + " skipped"
        return [noted, dropped].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
    }
}

/// At most `limit` damage lines per `window` seconds for a log, whatever the number of files being read.
final class DamageLogGate: @unchecked Sendable {
    enum Answer { case yes, lastOne, no }
    static let shared = DamageLogGate()
    private let lock = NSLock()
    private let limit: Int
    private let window: TimeInterval
    private var windowStart = Date.distantPast
    private var used = 0

    init(limit: Int = 40, window: TimeInterval = 60) { self.limit = limit; self.window = window }

    func admit(now: Date = Date()) -> Answer {
        lock.lock(); defer { lock.unlock() }
        if now.timeIntervalSince(windowStart) >= window { windowStart = now; used = 0 }
        used += 1
        if used < limit { return .yes }
        return used == limit ? .lastOne : .no
    }
}

/// Sentences for the failure card that only this lane's cases need (the card's own wording is `FailureWording` in PlayerRootView).
enum ResilienceWording {
    static let nothingToPlay = "This file has no picture or sound that can be played. It may be cut short or damaged."
    /// A drive that let `DriveQuestions.limit` pass: the reason, and the sentence on the card.
    static let noAnswer = "The drive did not answer."
    static let driveSilent = "The drive or network share with this file is not answering. Check that it is connected, then open the file again."
    static let driveGone = "This file can no longer be read. Its drive or network share may have been disconnected."
    static let waitingForDrive = "Waiting for the drive…"

    static let soundOutputFailed = "The sound output stopped working, so this file cannot be played. Choose another output and open it again."
    static let soundStopped = "Sound stopped: the output is not working. Choose the audio track again to retry."

    /// Read errors that mean the drive or share went away: no device, no network, no server, no answer in time, no login any more. Damage in a file never gives these.
    static func isDriveGone(code: Int32) -> Bool { goneCodes.contains(-code) }
    private static let goneCodes: Set<Int32> = [EIO, ENXIO, ENODEV, ENETDOWN, ENETUNREACH, ENETRESET, ECONNABORTED, ECONNRESET, ENOTCONN, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ESTALE, EAUTH]
    static func isDriveGone(_ error: Error) -> Bool { (error as? PlainFailure)?.message == driveGone || error is PartialSubtitleTrack }
}

/// Part of a subtitle track inside a film could not be read: the lines that could. Whoever keeps lines must not take these for the whole track.
struct PartialSubtitleTrack: LocalizedError {
    let cues: [SubtitleCue]
    /// The reader came to the end of the film and only some lines on the way are missing; else the track breaks off.
    var reachesEnd = false
    var errorDescription: String? { ResilienceWording.driveGone }
}

/// A failure whose message is already one plain sentence.
struct PlainFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
