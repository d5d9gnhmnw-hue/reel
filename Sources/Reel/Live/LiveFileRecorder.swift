import AVFoundation
import CoreMedia
import Foundation

/// Playback ▸ Record for a live source (camera, capture card, microphone, screen). It is a `LiveFrameSink`: the same pictures and sound the window
/// shows go to the video chip's encoder (H.264, or HEVC for a picture too large for it, see `videoSettings`) and an AAC encoder and into one movie file.
/// Nothing is shown or decoded twice.
/// The movie is written in fragments, so what is on disk can be opened even when it was never finished.
/// A source with sound records the sound; a screen records its system sound when that is on. The file is written under its final name from the start
/// and finished when recording stops.
final class LiveFileRecorder: LiveFrameSink, @unchecked Sendable {
    struct Summary: Sendable {
        var url: URL; var bytes: Int64; var seconds: Double; var videoFrames: Int; var hasSound: Bool
        /// Why writing ended on its own (nil: it was stopped as usual).
        var stoppedBecause: String?
    }
    /// The file is written in pieces of this length: a full disk, a crash or a power cut loses at most the last one.
    static let fragmentSeconds = 5.0

    let outputURL: URL
    let audioOnly: Bool
    private let queue = DispatchQueue(label: "reel.record.live", qos: .userInitiated)
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    /// Held from the start until the file is closed or nothing more can be written.
    private let awake = KeepAwake.shared.hold()
    private var video: AVAssetWriterInput.SampleBufferReceiver?
    private var audio: AVAssetWriterInput.SampleBufferReceiver?
    private var sessionStarted = false
    private var firstTime = CMTime.invalid
    private var lastTime = CMTime.zero
    private var _frames = 0
    private var _audioBuffers = 0
    private var _dropped = 0
    private var _failure: String?
    private var stopped = false
    private struct Box: @unchecked Sendable { let sample: CMSampleBuffer }
    private var videoFeed: AsyncStream<Box>.Continuation?
    private var audioFeed: AsyncStream<Box>.Continuation?
    private var videoPump: Task<Void, Never>?
    private var audioPump: Task<Void, Never>?
    private var pending = 0
    /// Since when the oldest picture (or sound) handed to the writer has been waiting for it (system uptime, which stands still while the Mac sleeps).
    private var videoWaiting: TimeInterval?
    private var audioWaiting: TimeInterval?
    /// Writing that takes nothing for this long has stopped: the recording is ended and said to be.
    var stallLimit: TimeInterval = 10
    /// How long Stop waits for the last of the file before reporting what is on disk.
    var finishLimit: TimeInterval = 15
    /// Test hook, awaited before every append: stands in for an encoder that does not answer.
    var appendHook: (@Sendable () async -> Void)?
    static let stalledMessage = "The recording could not be written any more (the Mac's video encoder or the disk is not answering), so it stopped there."
    /// A screen or window: it sends a picture only when something on it changed. The picture that is there when recording starts is handed over
    /// (`handOver`), the newest one is written again once a second while nothing changes (`repeatStill`) and when recording stops, so that the film is as long as
    /// the recording was.
    var sourceStandsStill = false
    /// The newest picture of such a source, and the last time a picture was written with (both on the recorder's queue).
    private var newest: StillPicture?
    private var lastPicture = CMTime.invalid
    /// This recorder's writer started, so the file under `outputURL` is its own (on the recorder's queue).
    private var madeTheFile = false
    /// Frames waiting for the encoder beyond this are dropped, never queued: a recording must not make the live window lag.
    private let maximumPending = 12
    /// The picture written at Stop has a length: one that lies exactly on the end of the film is not in it for whoever reads the file next (Convert, FFmpeg), and without
    /// one of its own it gets the length of the picture before it, which may be minutes.
    private static let lastPictureLasts = CMTime(value: 1, timescale: 30)
    /// A still screen gets a key picture at least this often. More of them would cost much: on a 4K page full of small text a key picture is about 3 MB and a repeated
    /// one 0.1 MB (measured), so every 5 s would nearly double the file.
    static let stillKeySeconds = 10.0

    init(folder: URL, baseName: String, audioOnly: Bool) {
        self.audioOnly = audioOnly
        outputURL = Self.reserve(folder: folder, base: baseName, ext: audioOnly ? "m4a" : "mov")
    }

    deinit { _ = Self.reservedLock.withLock { Self.reserved.remove(outputURL.path) } }

    /// The file appears only with the first picture or sound, so two recordings begun in the same second would be given one name. Each keeps its name
    /// to itself from the start.
    private static func reserve(folder: URL, base: String, ext: String) -> URL {
        reservedLock.withLock {
            var url = ConvertNaming.uniqueURL(in: folder, base: base, ext: ext)
            var number = 2
            while reserved.contains(url.path) {
                url = ConvertNaming.uniqueURL(in: folder, base: "\(base) \(number)", ext: ext)
                number += 1
            }
            reserved.insert(url.path)
            return url
        }
    }
    private static let reservedLock = NSLock()
    private nonisolated(unsafe) static var reserved: Set<String> = []

    var videoFrames: Int { lock.withLock { _frames } }
    var audioBuffers: Int { lock.withLock { _audioBuffers } }
    var droppedFrames: Int { lock.withLock { _dropped } }
    var failure: String? { lock.withLock { _failure } }

    /// Ends a recording whose writer has taken nothing for `stallLimit` seconds (seen by the registry's once-a-second look).
    func checkStalled(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let stalled = lock.withLock { () -> Bool in
            guard !stopped, let since = audioOnly ? audioWaiting : videoWaiting else { return false }
            return now - since > stallLimit
        }
        if stalled { fail(Self.stalledMessage) }
    }

    // MARK: LiveFrameSink (called on the capture queue: quick, never on the main actor)

    func liveSource(didOutputVideo sample: CMSampleBuffer) {
        guard !audioOnly else { return }
        let admitted = lock.withLock { () -> Bool in
            if stopped || _failure != nil { return false }
            if pending >= maximumPending { _dropped += 1; return false }
            pending += 1; return true
        }
        guard admitted else { return }
        let arrived = sourceStandsStill ? StillPicture(sample) : nil
        queue.async { [self] in
            defer { lock.withLock { pending -= 1 } }
            if let arrived { newest = arrived }
            write(video: sample)
        }
    }

    /// The picture a still source shows when recording starts. One that arrived in the meantime is newer and counts instead.
    func handOver(_ picture: StillPicture) {
        guard sourceStandsStill, !audioOnly, let sample = picture.now() else { return }
        queue.async { [self] in
            guard newest == nil, !lock.withLock({ stopped }) else { return }
            newest = StillPicture(sample)
            write(video: sample)
        }
    }

    func liveSource(didOutputAudio sample: CMSampleBuffer) {
        let admitted = lock.withLock { () -> Bool in
            if stopped || _failure != nil { return false }
            if pending >= maximumPending * 4 { return false }
            pending += 1; return true
        }
        guard admitted else { return }
        queue.async { [self] in
            defer { lock.withLock { pending -= 1 } }
            write(audio: sample)
        }
    }

    // MARK: Writing (on the recorder's own queue)

    private func fail(_ message: String) {
        lock.withLock { if _failure == nil { _failure = message } }
        awake.release()
    }

    private func fail(_ error: Error?) {
        let e = error as NSError?
        let under = e?.userInfo[NSUnderlyingErrorKey] as? NSError
        let full = e?.code == AVError.Code.diskFull.rawValue && e?.domain == AVFoundationErrorDomain || under?.domain == NSPOSIXErrorDomain && under?.code == Int(ENOSPC)
        fail(full ? "The disk is full, so the recording stopped there." : "The recording stopped: \(e?.localizedDescription ?? "it could not be written.")")
    }

    private func openWriter() -> AVAssetWriter? {
        if let writer { return writer }
        do {
            let w = try AVAssetWriter(outputURL: outputURL, fileType: audioOnly ? .m4a : .mov)
            w.shouldOptimizeForNetworkUse = false
            w.movieFragmentInterval = CMTime(seconds: Self.fragmentSeconds, preferredTimescale: 600)
            writer = w
            return w
        } catch { fail("Could not start the recording: \(error.localizedDescription)"); return nil }
    }

    /// A camera does not wait, so its encoder must not either. Without this the hardware encoder serves conversions first (Reel's own or another app's): the
    /// recording loses pictures and cannot be finished when Reel quits, and is lost. Measured with three to six conversions running (Dec 22 2026): 0 of 46 lost with it,
    /// 27 of 30 without. Set by name because Swift calls it deprecated and names `appendImmediately` instead, which does not give the encoder this priority
    /// (11 of 22 lost), nor does kVTCompressionPropertyKey_RealTime in the settings (22 of 22 lost).
    static func expectRealTime(_ input: AVAssetWriterInput) {
        let name = "expectsMediaDataInRealTime"
        if input.responds(to: NSSelectorFromString("setExpectsMediaDataInRealTime:")) { input.setValue(true, forKey: name) }
    }

    private func beginIfReady(at time: CMTime) {
        // A start that failed is not tried again: the writer ends the app when asked twice, and samples already in line still come here.
        guard let writer, !sessionStarted, writer.status == .unknown else { return }
        // Wait for the first picture before starting, unless there is no picture to wait for.
        if !audioOnly, video == nil { return }
        do { try writer.start() } catch { fail("Could not start the recording: \(error.localizedDescription)"); return }
        madeTheFile = true
        writer.startSession(atSourceTime: time)
        firstTime = time
        sessionStarted = true
    }

    /// The video chip encodes H.264 up to 4096 pixels across (measured on an M5 Max; the height is a precaution for other chips). Above that the system would take its
    /// own software encoder, which hardly keeps up with a large screen. The chip encodes HEVC at every screen size.
    /// `standsStill`: a screen, whose pictures may be a second apart. None is stored before one that is shown earlier: stored that far out of place it could not be copied
    /// into another file (Keep Quality, Export Clip). And a key picture comes after `stillKeySeconds` at the latest: a copied clip can only begin at one, and 60 pictures may
    /// be a minute.
    static func videoSettings(width: Int, height: Int, standsStill: Bool = false) -> [String: Any] {
        let large = width > 4096 || height > 2304
        var encoder: [String: Any] = [AVVideoAverageBitRateKey: min(20_000_000, max(2_000_000, width * height * 3)),
                                      AVVideoExpectedSourceFrameRateKey: 30, AVVideoMaxKeyFrameIntervalKey: 60]
        if !large { encoder[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        if standsStill {
            encoder[AVVideoAllowFrameReorderingKey] = false
            encoder[AVVideoMaxKeyFrameIntervalDurationKey] = stillKeySeconds
        }
        return [AVVideoCodecKey: large ? AVVideoCodecType.hevc : AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: encoder]
    }

    private func write(video picture: CMSampleBuffer) {
        var sample = picture
        guard let w = openWriter(), let image = CMSampleBufferGetImageBuffer(sample) else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard time.isValid else { return }
        // Taken a moment before the picture handed over at the start, but newer: the writer ends at a time that goes back, so it follows right after.
        if sourceStandsStill, lastPicture.isValid, time <= lastPicture {
            guard (lastPicture - time).seconds < 1, let later = StillPicture.copy(sample, at: lastPicture + CMTime(value: 1, timescale: 1000)) else { return }
            sample = later
            time = CMSampleBufferGetPresentationTimeStamp(later)
        }
        // A source with sound waits (up to a second and a half) for its first sound buffer, which says the sound's rate and channels; a track cannot be
        // added after writing has started.
        if expectsSound, audio == nil, !sessionStarted {
            let now = Date()
            if waitingSince == nil {
                waitingSince = now
                // No other picture may come from a still screen: the one that waits is kept, and written when the sound starts or the wait is over.
                if sourceStandsStill { queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.startWithoutSound() } }
            }
            if now.timeIntervalSince(waitingSince!) < 1.5 { return }
            expectsSound = false
        }
        if video == nil {
            let width = CVPixelBufferGetWidth(image) & ~1, height = CVPixelBufferGetHeight(image) & ~1
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(width: width, height: height, standsStill: sourceStandsStill), sourceFormatHint: CMSampleBufferGetFormatDescription(sample))
            Self.expectRealTime(input)
            guard w.canAdd(input) else { fail("Could not record this source's pictures"); return }
            let receiver = w.inputReceiver(for: input)
            video = receiver
            // Pictures wait for the encoder in a short line (the newest eight); an older one is dropped, never a long queue.
            let (stream, feed) = AsyncStream<Box>.makeStream(bufferingPolicy: .bufferingNewest(maximumPending))
            videoFeed = feed
            videoPump = Task { [weak self] in
                for await box in stream {
                    do {
                        await self?.appendHook?()
                        try await receiver.append(CMReadySampleBuffer(unsafeBuffer: box.sample)); self?.counted(video: box.sample)
                    }
                    catch { self?.fail(error) }
                }
                receiver.finish()   // nothing more is coming: the writer must not wait for this track any longer
            }
        }
        beginIfReady(at: time)
        if sourceStandsStill, sessionStarted, !repeating { repeating = true; repeatStill() }
        guard sessionStarted, let video, w.status == .writing else { if w.status == .failed { fail(w.error) }; return }
        _ = video
        lastPicture = time
        lock.withLock { if videoWaiting == nil { videoWaiting = ProcessInfo.processInfo.systemUptime } }
        if case .dropped = videoFeed?.yield(Box(sample: sample)) { lock.withLock { _dropped += 1 } }
    }

    /// Set by the owner when the source has sound (its start info says so): the sound input is made up front so the movie has the track from the start.
    var expectsSound = false
    private var pendingAudioHint: CMFormatDescription?
    private var waitingSince: Date?

    private var repeating = false
    /// While nothing changes, the picture is written again once a second: what is on disk after a crash or a power cut is then whole up to its last seconds, and a clip can
    /// begin anywhere in the film.
    private func repeatStill() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !lock.withLock({ self.stopped || self._failure != nil }) else { return }
            if let still = newest?.now(), (CMSampleBufferGetPresentationTimeStamp(still) - lastPicture).seconds >= 0.9 { write(video: still) }
            repeatStill()
        }
    }

    /// The sound did not come (or recording stops before it could): the picture that waited for it is written.
    private func startWithoutSound() {
        guard !sessionStarted, let newest, !lock.withLock({ stopped || _failure != nil }) else { return }
        expectsSound = false
        write(video: newest.sample)
    }

    private func addAudioInput(to w: AVAssetWriter, hint: CMFormatDescription?) {
        var channels = 1
        var rate = 48_000.0
        if let hint, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(hint)?.pointee {
            channels = max(1, min(2, Int(asbd.mChannelsPerFrame)))
            // AAC ends at 48 kHz (and a rate it does not have ends the app, not just the recording): the writer converts the sound.
            if asbd.mSampleRate > 0 { rate = [44_100, 48_000].contains(asbd.mSampleRate) ? asbd.mSampleRate : 48_000 }
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 128_000 * channels / 2 + 32_000]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: hint)
        Self.expectRealTime(input)
        guard w.canAdd(input) else { return }
        let receiver = w.inputReceiver(for: input)
        audio = receiver
        let (stream, feed) = AsyncStream<Box>.makeStream(bufferingPolicy: .bufferingNewest(maximumPending * 4))
        audioFeed = feed
        audioPump = Task { [weak self] in
            for await box in stream {
                do {
                    await self?.appendHook?()
                    try await receiver.append(CMReadySampleBuffer(unsafeBuffer: box.sample)); self?.counted(audio: box.sample)
                }
                catch { self?.fail(error) }
            }
            receiver.finish()
        }
    }

    private func write(audio sample: CMSampleBuffer) {
        guard let w = openWriter() else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard time.isValid else { return }
        if audio == nil {
            // Sound that arrives before the first picture decides the track; after the writer started it is too late to add one.
            if w.status == .unknown {
                if let hint = CMSampleBufferGetFormatDescription(sample) { pendingAudioHint = hint }
                addAudioInput(to: w, hint: pendingAudioHint)
                if sourceStandsStill, !sessionStarted, let newest { write(video: newest.sample) }
            } else { return }
        }
        beginIfReady(at: audioOnly ? time : time)
        guard sessionStarted, let audio, w.status == .writing else { if w.status == .failed { fail(w.error) }; return }
        // Sound from before the session start cannot be placed in the movie.
        if CMTimeCompare(time, firstTime) < 0 { return }
        _ = audio
        lock.withLock { if audioWaiting == nil { audioWaiting = ProcessInfo.processInfo.systemUptime } }
        audioFeed?.yield(Box(sample: sample))
    }

    private func counted(video sample: CMSampleBuffer) {
        // (A screen's pictures have no length of their own.)
        let length = CMSampleBufferGetDuration(sample)
        let end = CMSampleBufferGetPresentationTimeStamp(sample) + (length.isNumeric ? length : .zero)
        lock.withLock { videoWaiting = nil; _frames += 1; if end > lastTime { lastTime = end } }
    }

    private func counted(audio sample: CMSampleBuffer) {
        let end = CMSampleBufferGetPresentationTimeStamp(sample) + CMSampleBufferGetDuration(sample)
        lock.withLock { audioWaiting = nil; _audioBuffers += 1; if audioOnly, end > lastTime { lastTime = end } }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var used = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return used }
    }

    // MARK: Stop

    /// Finishes the file. Calls `completion` once, on a background queue. What was captured is kept whenever it can be opened, also after writing failed.
    func stop(completion report: @escaping @Sendable (Result<Summary, Error>) -> Void) {
        lock.withLock { stopped = true }
        let once = Once()
        let completion: @Sendable (Result<Summary, Error>) -> Void = { [awake] result in if once.first() { awake.release(); report(result) } }
        let limit = finishLimit
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) { [self] in
            guard !once.done else { return }
            // The writer did not finish. It is left alone (cancelling it would delete the file); the file is written in pieces, so what is there opens.
            Task {
                let kept = (try? await AVURLAsset(url: outputURL).load(.duration).seconds) ?? 0
                let bytes = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
                let why = failure ?? Self.stalledMessage
                if kept > 0 {
                    completion(.success(Summary(url: outputURL, bytes: bytes, seconds: kept, videoFrames: videoFrames, hasSound: audioBuffers > 0, stoppedBecause: why)))
                } else {
                    completion(.failure(ConvertError.failed(bytes > 0 ? "\(why) What there is of it was left as \(outputURL.lastPathComponent)." : why)))
                }
            }
        }
        let asked = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { [self] in
            // What a still screen shows stays until now: the last picture is written once more, with the time it is now.
            var end: CMTime?
            if sourceStandsStill, let newest, failure == nil {
                if !sessionStarted { expectsSound = false; write(video: newest.sample) }
                if sessionStarted, writer?.status == .writing {
                    if let last = newest.now(asked, lasting: Self.lastPictureLasts), case let time = CMSampleBufferGetPresentationTimeStamp(last), time > lastPicture {
                        write(video: last)
                        // Twice: a page that never changed would otherwise be a film of two pictures minutes apart. Convert takes that for its picture rate and
                        // shows the last one as long again.
                        if let again = StillPicture.copy(last, at: time + Self.lastPictureLasts, lasting: Self.lastPictureLasts) { write(video: again) }
                    }
                    end = lastPicture + Self.lastPictureLasts
                }
            }
            guard let w = writer, sessionStarted else {
                writer?.cancelWriting()
                // Only a file this recorder began: a writer that could not start may have found another one under the name.
                if madeTheFile { try? FileManager.default.removeItem(at: outputURL) }
                completion(.failure(ConvertError.failed(failure ?? "Nothing was recorded.")))
                return
            }
            videoFeed?.finish(); audioFeed?.finish()
            let pumps = [videoPump, audioPump]
            let first = firstTime
            Task {
                // What is already in the line is written; then the file is closed. A writer that has failed takes nothing more, and must not be
                // cancelled (that deletes the file).
                if w.status == .writing {
                    for pump in pumps { await pump?.value }
                }
                if w.status == .writing, let end { w.endSession(atSourceTime: end) }
                if w.status == .writing { await w.finishWriting() }
                let seconds = max(0, (self.lock.withLock { self.lastTime } - first).seconds)
                let bytes = (try? FileManager.default.attributesOfItem(atPath: self.outputURL.path)[.size] as? Int64) ?? 0
                if w.status == .completed {
                    completion(.success(Summary(url: self.outputURL, bytes: bytes, seconds: seconds, videoFrames: self.videoFrames, hasSound: self.audioBuffers > 0, stoppedBecause: self.failure)))
                    return
                }
                self.fail(w.error)
                let why = self.failure ?? "The recording could not be finished."
                let kept = (try? await AVURLAsset(url: self.outputURL).load(.duration).seconds) ?? 0
                if kept > 0 {
                    completion(.success(Summary(url: self.outputURL, bytes: bytes, seconds: kept, videoFrames: self.videoFrames, hasSound: self.audioBuffers > 0, stoppedBecause: why)))
                } else {
                    try? FileManager.default.removeItem(at: self.outputURL)
                    completion(.failure(ConvertError.failed(why)))
                }
            }
        }
    }
}

/// The newest picture of a source that sends one only when something changed, and when it arrived: it can be written later with the time it is then.
struct StillPicture: @unchecked Sendable {
    let sample: CMSampleBuffer
    private let arrived = CMClockGetTime(CMClockGetHostTimeClock())

    init(_ sample: CMSampleBuffer) { self.sample = sample }

    /// The same picture with the time it is now on the source's own clock (the time it came with, and what has passed since).
    func now(_ host: CMTime = CMClockGetTime(CMClockGetHostTimeClock()), lasting length: CMTime = .invalid) -> CMSampleBuffer? {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        return time.isNumeric ? Self.copy(sample, at: time + max(.zero, host - arrived), lasting: length) : nil
    }

    /// Made new around the same picture: the attachments of the sample itself may be written to on the capture queue at this moment.
    static func copy(_ sample: CMSampleBuffer, at time: CMTime, lasting length: CMTime = .invalid) -> CMSampleBuffer? {
        guard let image = CMSampleBufferGetImageBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        var timing = CMSampleTimingInfo(duration: length, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &made)
        return made
    }
}
