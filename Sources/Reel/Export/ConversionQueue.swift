import AppKit
import Foundation
import Observation
import UserNotifications

/// One entry in the Conversions window.
@MainActor
@Observable
final class ConversionJob: Identifiable {
    enum State: Equatable {
        case waiting
        case running
        case finished
        case failed(String)
        case cancelled

        var isActive: Bool { self == .waiting || self == .running }
        var isFinal: Bool { !isActive }
    }

    let id = UUID()
    var title: String
    let request: ConvertRequest
    private(set) var plan: ConvertPlan?
    private(set) var state = State.waiting
    private(set) var progress = ConvertProgress(seconds: 0, total: 0, wall: 0)
    private(set) var result: ConvertResult?
    private(set) var checks: [ConvertVerify.Check] = []
    let created = Date()
    /// Set by the converting thread once the new file is in its place; the state says so only when the main thread gets to it.
    let written = Flag()
    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }
    /// Raised by Cancel; the running converter and the probe both watch it.
    let interrupt = IOInterruptToken()
    /// Pause and Resume: a waiting job is held back (the ones behind it go first); the running one stops between packets and keeps its place.
    let pauseGate = PauseGate()
    private(set) var isPaused = false
    fileprivate func set(paused: Bool) { isPaused = paused }

    init(title: String, request: ConvertRequest) {
        self.title = title
        self.request = request
    }

    /// Where the new file is: the chosen name, or the next free one when a file turned up there while the job waited.
    var outputURL: URL { result?.url ?? request.destination }
    /// "Saved as Movie 2.mp4" when the new file did not get the name asked for (the old file stayed): without it the old one passes for the new.
    var savedAs: String? {
        let name = outputURL.lastPathComponent
        guard name != request.destination.lastPathComponent else { return nil }
        // The end tells the two files apart, and a failed check needs the row's second line.
        return "Saved as " + (name.count > 40 ? name.prefix(24) + "…" + name.suffix(12) : name)
    }
    var failedChecks: [ConvertVerify.Check] { checks.filter { !$0.passed } }

    fileprivate func set(state: State) { self.state = state }
    fileprivate func set(progress: ConvertProgress) { self.progress = progress }
    fileprivate func set(plan: ConvertPlan) { self.plan = plan }
    fileprivate func finish(result: ConvertResult, checks: [ConvertVerify.Check]) { self.result = result; self.checks = checks; state = .finished }
}

/// The list of conversions: one runs at a time, the rest wait their turn. Work happens on a background thread named `reel.convert`; the
/// window and the menus watch this object.
@MainActor
@Observable
final class ConversionQueue {
    static let shared = ConversionQueue()

    private(set) var jobs: [ConversionJob] = []
    /// What actually runs a job. Tests replace it with a stub; the app uses `ConversionQueue.convert`.
    /// Looks at the source before converting it (the job's Cancel reaches it). Tests replace it with one that does not answer.
    @ObservationIgnored var prober: @Sendable (URL, IOInterruptToken) throws -> MediaInfo = { try MediaProbe.forConverting($0, interrupt: $1) }
    @ObservationIgnored var runner: @Sendable (ConversionJob.Snapshot, MediaConverter) throws -> ConvertResult = { _, converter in try converter.run() }
    @ObservationIgnored var onFinished: ((ConversionJob) -> Void)?
    @ObservationIgnored private var notifiedPermission = false
    @ObservationIgnored private var running: ConversionJob?
    /// Signaled by the converting thread the moment its run (and the clean-up of its partial file) is over; Quit waits on it.
    @ObservationIgnored private var runningDone: DispatchSemaphore?

    /// How long a canceled job may take to end before the queue goes on without it. Its thread is never killed: nothing in the process can do that safely.
    @ObservationIgnored var stuckAfter: TimeInterval = 10
    /// Canceled jobs whose thread is still inside a call that does not return (the video encoder, a disk that stopped answering).
    @ObservationIgnored private var stuck: [(job: ConversionJob, encoding: Bool)] = []
    /// Set by the converting thread when the converter itself has returned (what follows, the checks, is not a hang).
    @ObservationIgnored private var converterReturned = Returned()
    var encoderNotAnswering: Bool { stuck.contains { $0.encoding } }

    nonisolated static let encoderStuckMessage = "The Mac's video encoder is not answering. Restart the Mac before converting video again."
    nonisolated static let readStuckMessage = "The conversion does not answer (is its disk still connected?). Restart the Mac if this stays."

    private final class Returned: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func set() { lock.lock(); done = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return done }
    }

    struct Preparation: Identifiable {
        let id = UUID()
        let total: Int
        var read = 0
        let interrupt = IOInterruptToken()
    }
    private(set) var preparing: [Preparation] = []

    func beginPreparing(_ total: Int) -> Preparation {
        let preparation = Preparation(total: total)
        preparing.append(preparation)
        return preparation
    }

    func prepared(_ id: UUID, read: Int) {
        if let i = preparing.firstIndex(where: { $0.id == id }) { preparing[i].read = read }
    }

    /// False: it was canceled, and nothing of it is to be queued.
    func endPreparing(_ id: UUID) -> Bool {
        guard let i = preparing.firstIndex(where: { $0.id == id }) else { return false }
        preparing.remove(at: i)
        return true
    }

    /// Gone at once, even when a read on a dead share takes its time to end.
    func cancelPreparing(_ id: UUID? = nil) {
        for preparation in preparing where id == nil || preparation.id == id { preparation.interrupt.cancel() }
        preparing.removeAll { id == nil || $0.id == id }
    }

    var active: [ConversionJob] { jobs.filter { $0.state.isActive } }
    var hasActive: Bool { !active.isEmpty || !preparing.isEmpty }
    var runningJob: ConversionJob? { running }

    /// Batches in this run, and the one that ended last (its summary stays in the Conversions window until the next batch or Clear).
    private(set) var batches: [ConversionBatch] = []
    private(set) var lastBatch: ConversionBatch?

    /// A name another waiting or running job is about to write is taken: the owner agreed to replace a file that exists, not one that is still being made.
    /// Used by `enqueue` and by every item of a batch (items already queued count, so two files of one batch never share a destination).
    private func withFreeDestination(_ request: ConvertRequest) -> ConvertRequest {
        var request = request
        // A disc menu has no end (a held picture or a loop): without an end time the disc's film is converted instead.
        if request.to == nil { request.source = ConvertSheetModel.withoutDiscMenu(request.source) }
        let taken = jobs.filter { $0.state.isActive }.flatMap { [$0.request.destination, $0.request.source] }   // names being written, and files still to be read
        if taken.contains(where: { ConvertNaming.sameFile($0, request.destination) }) {
            let folder = request.destination.deletingLastPathComponent()
            let base = request.destination.deletingPathExtension().lastPathComponent, ext = request.destination.pathExtension
            var n = 2
            var candidate = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            while FileManager.default.fileExists(atPath: candidate.path) || taken.contains(where: { ConvertNaming.sameFile($0, candidate) }) {
                n += 1
                candidate = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            }
            request.destination = candidate
            // A yes given for the other name does not come along.
            request.replaceable = .nothing
        }
        // What the owner agreed to replace is what was there when the job was queued.
        if request.replaceable == nil { request.replaceable = .now(request.destination) }
        return request
    }

    /// Queues one job per request, as one batch with a summary at the end.
    @discardableResult
    func enqueueBatch(_ items: [(request: ConvertRequest, title: String)], skipped: [(name: String, reason: String)] = []) -> ConversionBatch {
        let jobs = items.map { item -> ConversionJob in
            let job = ConversionJob(title: item.title, request: withFreeDestination(item.request))
            jobs.insert(job, at: 0)
            return job
        }
        let batch = ConversionBatch(jobs: jobs, skipped: skipped)
        batches.append(batch)
        if batches.count > 20 { batches.removeFirst(batches.count - 20) }
        lastBatch = batch.isFinished ? batch : nil
        askForNotificationsOnce()
        startNext()
        return batch
    }

    @discardableResult
    func enqueue(_ request: ConvertRequest, title: String? = nil) -> ConversionJob {
        let request = withFreeDestination(request)
        let job = ConversionJob(title: title ?? request.title ?? request.destination.deletingPathExtension().lastPathComponent, request: request)
        jobs.insert(job, at: 0)
        askForNotificationsOnce()
        startNext()
        return job
    }

    func cancel(_ job: ConversionJob) {
        switch job.state {
        case .waiting: job.interrupt.cancel(); job.pauseGate.resume(); job.set(paused: false); job.set(state: .cancelled)
        case .running: job.interrupt.cancel(); watchForNoAnswer(job)
        default: break
        }
    }

    private func watchForNoAnswer(_ job: ConversionJob) {
        let returned = converterReturned
        let timer = Timer(timeInterval: stuckAfter, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.giveUpWaiting(job, returned: returned.value) }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The canceled job still has not ended: it is marked failed and the jobs behind it go on (those that need the encoder, only if it was not the encoder).
    private func giveUpWaiting(_ job: ConversionJob, returned: Bool) {
        guard running === job, job.state == .running, !returned else { return }
        // No plan yet: the source is still being looked at, so no encoder exists for this job.
        let encoding = job.plan?.reencodesVideo ?? false
        stuck.append((job, encoding))
        running = nil
        runningDone = nil
        ConversionActivity.shared.end(id: job.id)
        job.set(paused: false)
        job.set(state: .failed(encoding ? Self.encoderStuckMessage : Self.readStuckMessage))
        closeUp(job)
    }

    /// Quit: cancels every job and waits (at most `timeout` s) for the running one to end, so its half-written hidden file is removed
    /// before the process exits. Returns true when nothing is left running.
    @discardableResult
    func cancelAllAndWait(timeout: TimeInterval = 8) -> Bool {
        let done = runningDone
        let wasRunning = running != nil
        cancelAll()
        guard wasRunning, let done else { return true }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Quit: takes these jobs out of the queue, waiting (at most `timeout` s) for a running one to remove its partial file, and returns what they were
    /// going to make. A job that has written its file meanwhile is not among them.
    func withdraw(_ wanted: [ConversionJob], timeout: TimeInterval = 8) -> [ConvertRequest] {
        let active = wanted.filter { $0.state.isActive }
        let current = running, ended = runningDone
        for job in active { cancel(job) }
        // The signal is put back for `cancelAllAndWait`, which follows.
        if let current, let ended, active.contains(where: { $0.id == current.id }), ended.wait(timeout: .now() + timeout) == .success { ended.signal() }
        return active.filter { !$0.written.value }.map(\.request)
    }

    /// Holds a job. A running one waits where it is (the queue stays on it until Resume or Cancel); a waiting one is skipped until Resume.
    func pause(_ job: ConversionJob) {
        guard job.state.isActive, !job.isPaused, !job.interrupt.isCancelled else { return }
        job.set(paused: true)
        job.pauseGate.pause()
    }

    func resume(_ job: ConversionJob) {
        guard job.isPaused else { return }
        job.set(paused: false)
        job.pauseGate.resume()
        startNext()
    }

    func cancelAll() {
        cancelPreparing()
        for job in jobs where job.state.isActive { cancel(job) }
    }

    func remove(_ job: ConversionJob) {
        guard job.state.isFinal else { return }
        jobs.removeAll { $0.id == job.id }
    }

    func clearFinished() {
        jobs.removeAll { $0.state.isFinal }
        batches.removeAll { $0.isFinished }
        lastBatch = nil
    }

    func retry(_ job: ConversionJob) {
        guard job.state.isFinal, job.state != .finished else { return }
        remove(job)
        enqueue(job.request, title: job.title)
    }

    private func startNext() {
        guard running == nil, let job = jobs.last(where: { $0.state == .waiting && !$0.isPaused }) else { return }
        running = job
        job.set(state: .running)
        ConversionActivity.shared.begin(id: job.id, title: job.title)
        var asked = job.request
        // The sheet's own request reads the interlace memory only, which may have forgotten this file: here there is time to look.
        asked.interlaceFromCacheOnly = false
        let request = asked
        let interrupt = job.interrupt
        let snapshot = ConversionJob.Snapshot(id: job.id, request: request)
        let runner = self.runner
        let prober = self.prober
        let done = DispatchSemaphore(value: 0)
        runningDone = done
        let returned = Returned()
        converterReturned = returned
        let noEncoder = encoderNotAnswering
        let thread = Thread { [weak self] in
            var outcome: Result<(ConvertResult, [ConvertVerify.Check], ConvertPlan), Error>
            do {
                let stampBefore = ConvertVerify.SourceStamp(request.source)
                let info = try prober(request.source, interrupt)
                let size = (try? request.source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: size)
                let converter = MediaConverter(request: request, info: info, plan: plan, interrupt: interrupt)
                converter.pauseGate = job.pauseGate
                let activityID = job.id
                converter.onProgress = { progress in
                    // Read here, on the converting thread that sets them.
                    let hardware = converter.hardwareEncode ?? converter.hardwareDecode
                    Task { @MainActor in
                        job.set(progress: progress)
                        ConversionActivity.shared.update(id: activityID, speed: progress.speed, hardware: hardware, fraction: progress.fraction)
                    }
                }
                let encoderText = EncoderReport.forConvert(plan)
                Task { @MainActor [plan] in job.set(plan: plan); ConversionActivity.shared.setEncoder(id: activityID, encoderText) }
                // A copy needs no encoder; a job that does would only queue up behind the one that never came back.
                if noEncoder, plan.reencodesVideo { throw ConvertError.failed(ConversionQueue.encoderStuckMessage) }
                let result = try runner(snapshot, converter)
                returned.set()
                job.written.set()
                plan = converter.plan   // (sound with a hole was written anew)
                var checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
                if let missing = ConvertVerify.missingPartsCheck(result) { checks.append(missing) }
                // Closed captions inside the picture: checked when they stay, saved beside the file as a .srt when this conversion cannot keep them.
                if let changed = ConvertVerify.sourceChangedCheck(before: stampBefore, source: request.source) { checks.append(changed) }
                if let captions = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url, interrupt: interrupt).check { checks.append(captions) }
                outcome = .success((result, checks, plan))
            } catch {
                outcome = .failure(error)
            }
            let final = outcome
            done.signal()
            Task { @MainActor in self?.finished(job, outcome: final) }
        }
        thread.name = "reel.convert"
        thread.qualityOfService = QualityOfService.userInitiated
        thread.stackSize = 8 << 20
        thread.start()
    }

    private func finished(_ job: ConversionJob, outcome: Result<(ConvertResult, [ConvertVerify.Check], ConvertPlan), Error>) {
        if let index = stuck.firstIndex(where: { $0.job === job }) {
            // It came back after all. A file that was saved is reported; otherwise the failure already said stands. Another job may be running now.
            stuck.remove(at: index)
            guard case .success(let (result, checks, plan)) = outcome else {
                if case .failure(let error) = outcome, job.interrupt.isCancelled, (error as? ConvertError) == .cancelled { job.set(state: .cancelled) }
                startNext()
                return
            }
            job.set(plan: plan)
            job.finish(result: result, checks: checks)
            closeUp(job)
            return
        }
        running = nil
        ConversionActivity.shared.end(id: job.id)
        switch outcome {
        case .success(let (result, checks, plan)):
            job.set(plan: plan)
            job.finish(result: result, checks: checks)
        case .failure(let error):
            // A canceled look at the source ends with whatever the reader says.
            if job.interrupt.isCancelled || (error as? ConvertError) == .cancelled { job.set(state: .cancelled) }
            else { job.set(state: .failed(error.localizedDescription)) }
        }
        job.set(paused: false)
        closeUp(job)
    }

    private func closeUp(_ job: ConversionJob) {
        notify(job)
        onFinished?(job)
        for batch in batches where batch.jobs.contains(where: { $0.id == job.id }) && batch.isFinished && lastBatch?.id != batch.id {
            lastBatch = batch
            notifyBatch(batch)
        }
        startNext()
    }

    // MARK: Notifications

    private var canNotify: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" && !StateIsolation.isActive
    }

    /// Asks the standard way, the first time a job is queued (never at launch).
    private func askForNotificationsOnce() {
        guard canNotify, ExportPreferences.shared.notifyWhenDone, !notifiedPermission else { return }
        notifiedPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyBatch(_ batch: ConversionBatch) {
        guard canNotify, ExportPreferences.shared.notifyWhenDone else { return }
        let content = UNMutableNotificationContent()
        content.title = batch.failures.isEmpty ? "Conversions finished" : "Conversions finished with problems"
        content.body = batch.summaryText
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: batch.id.uuidString, content: content, trigger: nil))
    }

    private func notify(_ job: ConversionJob) {
        guard canNotify, ExportPreferences.shared.notifyWhenDone else { return }
        let content = UNMutableNotificationContent()
        switch job.state {
        case .finished:
            content.title = "Conversion finished"
            content.body = [job.savedAs ?? job.title, job.result?.endsEarlyNote, job.result?.beganEarlierNote].compactMap { $0 }.joined(separator: "\n")
        case .failed(let why):
            content.title = "Conversion failed"
            content.body = "\(job.title): \(why)"
        default: return
        }
        let request = UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

extension ConversionJob {
    /// What the background thread may read.
    struct Snapshot: Sendable {
        let id: UUID
        let request: ConvertRequest
    }
}
