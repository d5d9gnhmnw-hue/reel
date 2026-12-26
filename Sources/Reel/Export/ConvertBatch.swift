import Foundation
import Observation

/// Lets a running conversion wait: the converter checks it between packets, so a paused job stops reading and writing and keeps its place.
final class PauseGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var since: Date?
    private var total = 0.0

    var isPaused: Bool { condition.lock(); defer { condition.unlock() }; return paused }

    /// Seconds spent paused so far (so a speed in x real time leaves them out).
    var pausedSeconds: Double {
        condition.lock(); defer { condition.unlock() }
        return total + (since.map { Date().timeIntervalSince($0) } ?? 0)
    }

    func pause() {
        condition.lock(); defer { condition.unlock() }
        guard !paused else { return }
        paused = true
        since = Date()
    }

    func resume() {
        condition.lock(); defer { condition.unlock() }
        guard paused else { return }
        if let since { total += Date().timeIntervalSince(since) }
        since = nil
        paused = false
        condition.broadcast()
    }

    /// Returns at once when not paused; otherwise waits for Resume, or for `cancelled` to turn true (checked every 0.2 s).
    func waitWhilePaused(cancelled: () -> Bool) {
        condition.lock(); defer { condition.unlock() }
        while paused, !cancelled() { _ = condition.wait(until: Date().addingTimeInterval(0.2)) }
    }
}

/// Several files converted with one set of choices: each becomes its own job in the queue, with its own progress, pause and cancel; a job that fails
/// does not stop the ones behind it; when the last one ends a summary says what was converted, what failed and why, and what was never started.
@MainActor
@Observable
final class ConversionBatch: Identifiable {
    let id = UUID()
    private(set) var jobs: [ConversionJob] = []
    /// Files that were not started, and why (the planner said no).
    let skipped: [(name: String, reason: String)]
    let total: Int

    init(jobs: [ConversionJob], skipped: [(name: String, reason: String)]) {
        self.jobs = jobs
        self.skipped = skipped
        total = jobs.count + skipped.count
    }

    var isFinished: Bool { jobs.allSatisfy { $0.state.isFinal } }
    var finishedCount: Int { jobs.filter { $0.state == .finished }.count }
    var failures: [(name: String, reason: String)] {
        jobs.compactMap { if case .failed(let why) = $0.state { return ($0.title, why) } else { return nil } }
    }
    var cancelledCount: Int { jobs.filter { $0.state == .cancelled }.count }

    /// "3 of 4 converted · 1 failed (Holiday: the disk was full) · 1 not started (Clip: this file has no sound)".
    var summaryText: String {
        var parts = ["\(finishedCount) of \(total) converted"]
        if !failures.isEmpty { parts.append("\(failures.count) failed (" + failures.map { "\($0.name): \($0.reason)" }.joined(separator: "; ") + ")") }
        if cancelledCount > 0 { parts.append("\(cancelledCount) canceled") }
        if !skipped.isEmpty { parts.append("\(skipped.count) not started (" + skipped.map { "\($0.name): \($0.reason)" }.joined(separator: "; ") + ")") }
        return parts.joined(separator: " · ")
    }

    var progressFraction: Double {
        guard total > 0 else { return 1 }
        let done = jobs.reduce(0.0) { $0 + ($1.state.isFinal ? 1 : ($1.state == .running ? $1.progress.fraction : 0)) } + Double(skipped.count)
        return min(1, done / Double(total))
    }
}

enum ConvertBatchPlanner {
    /// One request per source, from the choices of the sheet: the preset, container, quality, size and picture-rate limits, HDR handling, deinterlacing and
    /// the sound language apply to every file. What belongs to one file (a cut, the picture turns and sliders of the playing video, a subtitle drawn in,
    /// the numbers of its tracks) does not carry over; every text subtitle track that can go in is kept. Names are the original's, in `folder`.
    static func requests(template: ConvertRequest, sources: [URL], folder: URL, interrupt: IOInterruptToken? = nil, progress: ((Int) -> Void)? = nil) -> (items: [(request: ConvertRequest, title: String)], skipped: [(name: String, reason: String)]) {
        var items: [(ConvertRequest, String)] = []
        var skipped: [(String, String)] = []
        var reserved = Set<String>()
        for (index, source) in sources.enumerated() {
            if interrupt?.isCancelled == true { break }
            progress?(index)
            let name = source.deletingPathExtension().lastPathComponent
            var request = template
            request.source = source
            request.program = nil
            request.audioStreams = nil
            request.subtitleStreams = nil
            request.burnSubtitle = nil
            request.picture = .neutral
            request.adjustments = nil
            request.from = nil
            request.to = nil
            request.isClip = false
            // The sheet may only ask what has been looked at already; this runs in the background and looks at every file.
            request.interlaceFromCacheOnly = false
            guard let info = try? MediaProbe.open(source, interrupt: interrupt, sharesNetworkSession: false).info else {
                skipped.append((name, "Reel cannot read this file"))
                continue
            }
            request.destination = folder.appendingPathComponent("x")
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init))
            if let why = plan.blocker { skipped.append((name, why)); continue }
            let ext = plan.container.fileExtension
            var base = name
            if folder.standardizedFileURL.path == source.deletingLastPathComponent().standardizedFileURL.path, ext == source.pathExtension.lowercased() { base += " converted" }
            var destination = ConvertNaming.uniqueURL(in: folder, base: base, ext: ext)
            var n = 2
            while reserved.contains(destination.path) {
                destination = ConvertNaming.uniqueURL(in: folder, base: "\(base) \(n)", ext: ext)
                n += 1
            }
            reserved.insert(destination.path)
            request.destination = destination
            request.replaceable = .nothing      // a free name was chosen: nothing there was agreed to
            items.append((request, name))
        }
        return (items.map { (request: $0.0, title: $0.1) }, skipped.map { (name: $0.0, reason: $0.1) })
    }
}
