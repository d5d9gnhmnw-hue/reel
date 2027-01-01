import CFFmpeg
import CoreVideo
import Foundation
import VideoToolbox

/// What the producer reports while it runs (the statistics panel and `--stream-test` read it).
struct StreamProductionStats: Equatable, Sendable {
    var mode = "starting"
    var segments = 0
    var bytes = 0
    /// Seconds of media produced so far (from the start position).
    var producedSeconds = 0.0
    /// Media seconds per wall-clock second since the start (1.0 = real time; copy runs far above it when not paced).
    var speed = 0.0
    var framesEncoded = 0
    var encoderName = ""
    var decoderName = ""
    var finished = false
    var failure: String?
}

/// Reads a file and feeds a `FragmentWriter`: packets pass straight through when the plan says copy, and go through the VideoToolbox
/// hardware encoder (and AAC for sound) when it says re-encode. Runs on its own thread; `stop()` interrupts a blocked read.
final class FileStreamProducer: @unchecked Sendable {
    /// Enough bits for the picture size and no more: about 0.07 bit per pixel per frame for HEVC, a third more for H.264, between 1.5 and 40 Mbit/s.
    static func targetBitRate(width: Int32, height: Int32, framesPerSecond fps: Double, hevc: Bool) -> Int64 {
        let bits = Double(width) * Double(height) * min(fps, 60) * (hevc ? 0.07 : 0.095)
        return Int64(max(1_500_000, min(bits, 40_000_000)))
    }

    let url: URL
    let plan: StreamPlan
    let store: StreamStore
    private let startAt: Double
    private let paced: Bool
    private let segmentTarget: Double
    private let interrupt = IOInterruptToken()
    private let lock = NSLock()
    private var _stats = StreamProductionStats()
    private var thread: Thread?
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    /// Tests: called by the producer thread before each packet, to imitate a read or an encoder that does not answer.
    var beforeEachPacket: (@Sendable () -> Void)?
    /// Tests: an encoder in software in place of the chip's.
    var videoEncoderName: String?
    /// Tests: a failed read of this code, instead of the next packet.
    var simulatedReadFailure: (@Sendable () -> Int32?)?
    /// What the pacing counts by: the time this Mac was awake. It stands still in sleep and is not moved by setting the clock.
    var clock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// While the receiver is paused nothing is read, so the pieces it is paused at stay in the store; the time held does not count for the pacing.
    /// A hold never stops the first `lead` seconds of a stream: a receiver needs pieces before it can be anything but loading.
    private var holdBegan: TimeInterval?
    private var heldTotal: TimeInterval = 0
    /// How far ahead of real time a paced stream may run (seconds of media beyond what a viewer could have played).
    static let lead = 12.0
    static let leapAhead = 60.0
    static let leapProof = 10.0
    /// The stream's zero sits this far before its first picture: room for the sound encoder's lead-in, so no time is ever negative.
    static let headRoom = 0.1

    init(url: URL, plan: StreamPlan, store: StreamStore, startAt: Double = 0, paced: Bool = true, segmentTarget: Double = 2) {
        self.url = url
        self.plan = plan
        self.store = store
        self.startAt = max(0, startAt)
        self.paced = paced
        self.segmentTarget = segmentTarget
    }

    var stats: StreamProductionStats { lock.withLock { _stats } }
    private func update(_ change: (inout StreamProductionStats) -> Void) { lock.withLock { change(&_stats) } }
    private var isStopped: Bool { lock.withLock { stopped } }

    func start() {
        let thread = Thread { [self] in
            do {
                do { try run(plan) } catch {
                    // A copied track that has nothing to say here (it ended before this spot) cannot be described: converted, silence stands in for it.
                    guard plan.audio == .copy, plan.videoStreamIndex != nil, store.segmentCount == 0, !isStopped else { throw error }
                    var other = plan
                    other.audio = .encode(reason: "it has no sound here")
                    try run(other, silenceAfter: 1)
                }
            } catch { update { $0.failure = error.localizedDescription } }
            store.finish()
            update { $0.finished = true }
            done.signal()
        }
        thread.name = "reel.stream.producer"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 4 << 20
        self.thread = thread
        thread.start()
    }

    /// Stops reading (or goes on). Only a paced stream can be held.
    func setHeld(_ on: Bool) {
        lock.withLock {
            if on { if holdBegan == nil { holdBegan = clock() } }
            else if let began = holdBegan { heldTotal += clock() - began; holdBegan = nil }
        }
    }
    var isHeld: Bool { lock.withLock { holdBegan != nil } }
    private var held: TimeInterval { lock.withLock { heldTotal + (holdBegan.map { clock() - $0 } ?? 0) } }

    /// Stops and waits a moment for the thread to leave. One that is stuck in a read or in the encoder ends by itself later (`StreamTeardown`).
    func stop() {
        lock.withLock { stopped = true }
        interrupt.cancel()
        guard thread != nil else { return }
        if done.wait(timeout: .now() + 0.5) == .success { done.signal(); return }
        StreamTeardown.group.enter()
        DispatchQueue.global().async { [self] in done.wait(); done.signal(); StreamTeardown.group.leave() }
    }

    func waitUntilFinished(timeout: TimeInterval) -> Bool { done.wait(timeout: .now() + timeout) == .success ? { done.signal(); return true }() : false }

    /// Whether the header of a copied sound track can only be written once the first packet has been seen: Dolby Digital (the muxer reads its
    /// layout from the sound itself) and AAC that carries no setup data of its own (transport streams).
    static func needsPacketForHeader(_ input: UnsafeMutablePointer<AVFormatContext>, _ audioIndex: Int?) -> Bool {
        guard let audioIndex, audioIndex >= 0, audioIndex < Int(input.pointee.nb_streams) else { return false }
        let par = input.pointee.streams[audioIndex]!.pointee.codecpar!
        if par.pointee.codec_id == AV_CODEC_ID_AC3 || par.pointee.codec_id == AV_CODEC_ID_EAC3 { return true }
        return par.pointee.codec_id == AV_CODEC_ID_AAC && par.pointee.extradata_size == 0
    }

    // MARK: Pipeline

    /// Sends the sound that was kept for the first picture and frees it. The list is emptied first, so that it is freed here and nowhere else,
    /// also when a write fails (the caller frees what is still on its list).
    static func handOver(_ held: inout [UnsafeMutablePointer<AVPacket>], to send: (UnsafeMutablePointer<AVPacket>) throws -> Void) rethrows {
        let waiting = held
        held = []
        defer { for p in waiting { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) } }
        for p in waiting { try send(p) }
    }

    /// - Parameter silenceAfter: how far the picture may run ahead of a sound track that has sent nothing before silence is put in.
    private func run(_ plan: StreamPlan, silenceAfter: Double = 10) throws {
        _ = FFmpeg.configure
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url) else { throw FFmpegError(-1, "Only a regular file on this Mac can be streamed") }
        // Made before the reader opens: it says at the end whether the end that was seen was the file's.
        let original = SourceGuard(url)
        // The same reader the player uses, so a disc title (a VIDEO_TS or BDMV folder, a disc image) streams like a file. A copy-protected disc is refused there.
        let demuxer = try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false)
        let input = demuxer.context
        let isDisc = DiscDetector.detect(url) != nil
        // The spot asked for is the player's: a recording whose clock jumps is read on the joined timeline once the player's own reader
        // uses it. Starting does not wait for a big file to be read through, except when subtitles are read from it anyway.
        demuxer.joinTimeline(readingThrough: !plan.burnStreams.isEmpty)

        let writer = try FragmentWriter(store: store, target: segmentTarget, exactTimes: true, delayHeader: plan.audio == .copy && Self.needsPacketForHeader(input, plan.audioStreamIndex))
        let videoIn = plan.videoStreamIndex, audioIn = plan.audioStreamIndex
        var videoOut: Int?, audioOut: Int?
        var videoPipe: VideoTranscoder?, audioPipe: AudioTranscoder?
        var adts: ADTSRewrapper?
        demuxer.setActiveStreams(Set([videoIn, audioIn].compactMap { $0 }))

        if let videoIn, plan.video != .none {
            let stream = input.pointee.streams[videoIn]!
            switch plan.video {
            case .copy:
                videoOut = try writer.addCopiedStream(parameters: stream.pointee.codecpar, timeBase: stream.pointee.time_base)
            case .encode(let codec, _):
                var burner: BurnInSource?
                if !plan.burnStreams.isEmpty {
                    var parts: [BurnInSource] = []
                    for (n, index) in plan.burnStreams.enumerated() {
                        let style = plan.burnStreams.count > 1 ? plan.subtitleStyle.ofTwo(second: n == 1) : plan.subtitleStyle
                        parts.append(try SubtitleBurner.load(url: url, streamIndex: index, style: style, interrupt: interrupt, joined: demuxer.usesTimeline))
                    }
                    burner = parts.count == 1 ? parts[0] : CompositeBurn(parts)
                }
                // Combed pictures are deinterlaced before they are encoded, by the rule Convert has (Automatic). A copy goes out as it is.
                let interlaced = demuxer.info.primaryVideo.flatMap { InterlaceDetector.detect(video: $0, url: url) }?.interlaced ?? false
                let pipe = try VideoTranscoder(stream: stream, codec: codec, source: url, look: plan.look, burn: burner, limit: plan.limit, deinterlace: interlaced,
                                               encoderName: videoEncoderName)
                videoPipe = pipe
                videoOut = try writer.addEncodedStream(encoder: pipe.encoder, orientationFrom: stream.pointee.codecpar)
                update { $0.encoderName = pipe.encoderName; $0.decoderName = pipe.decoderName }
            case .none: break
            }
        }
        if let audioIn, plan.audio != .none {
            let stream = input.pointee.streams[audioIn]!
            switch plan.audio {
            case .copy:
                // A broadcast's AAC has its setup in front of every packet; MP4 wants it once, so the packets are rewrapped (not converted).
                if stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AAC, stream.pointee.codecpar.pointee.extradata_size == 0 {
                    adts = try ADTSRewrapper(stream: stream)
                }
                audioOut = try writer.addCopiedStream(parameters: adts?.parameters ?? stream.pointee.codecpar, timeBase: stream.pointee.time_base)
            case .encode:
                let pipe = try AudioTranscoder(stream: stream)
                audioPipe = pipe
                pipe.isStopped = { [weak self] in self?.isStopped ?? true }
                pipe.hasOwnTimes = input.pointee.iformat.map { String(cString: $0.pointee.name) } != "avi"
                audioOut = try writer.addEncodedStream(encoder: pipe.encoder)
            case .none: break
            }
        }
        guard videoOut != nil || audioOut != nil else { throw FFmpegError(-1, "There is nothing to stream in this file") }
        update { $0.mode = plan.isCopy ? "copy" : "re-encode" }
        try writer.begin()

        func go(to seconds: Double) {
            if isDisc || (demuxer.usesTimeline && demuxer.joinedDuration != nil) { try? demuxer.seek(to: seconds) } else {
            let target = FFmpeg.clampedInt64(seconds * Double(AV_TIME_BASE) + demuxer.startOffsetSeconds * Double(AV_TIME_BASE))
            _ = avformat_seek_file(input, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD)
            }
        }
        if startAt > 0 { go(to: startAt) }
        let wallStart = clock()
        let startSource = startAt + demuxer.startOffsetSeconds
        let reencodes = videoPipe != nil
        var latest = 0.0
        /// Where a jump far ahead of everything read so far began (nil without one).
        var leap: Double?
        /// The latest picture given to the encoder, and where the ones hours before it began (nil without such).
        var farthest = -Double.infinity
        var fallback: Double?
        /// Source time of the first thing in the stream (nil until it is known), and the source time the stream calls zero.
        var origin: Double?
        var base = 0.0
        /// Copied or converted sound that ends before this belongs before the picture and is left out.
        var floor = -Double.infinity
        var lastSound = -Double.infinity
        var firstShown = -Double.infinity
        var inFirstGroup = true
        var skippedPictures = false
        var heldSound: [UnsafeMutablePointer<AVPacket>] = []
        defer { for p in heldSound { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) } }

        /// A transport or program stream has no index, so the seek lands between two key pictures. With none soon after the asked spot, or none before the
        /// end, the reading begins again a little further back (1, 2, 4... 64 s).
        var back = 0.0
        func startFurtherBack() -> Bool {
            guard origin == nil, videoOut != nil, startAt > back, back < 64 else { return false }
            back = max(1, back * 2)
            for p in heldSound { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
            heldSound = []
            if startAt > back { go(to: startAt - back) } else { try? demuxer.rewind() }   // a seek to the very start can land after the first key picture
            return true
        }
        /// A converted stream can begin without a key picture only in a file that marks none.
        let marksKeys = KeyPictureGap.cached(url, videoIndex: videoIn).map { $0.keyPictures > 0 } ?? false

        func emit(_ p: UnsafeMutablePointer<AVPacket>, _ index: Int, _ tb: AVRational) throws {
            // A disc's MPEG packets can carry only a decode time; the fragment writer needs a presentation time.
            if p.pointee.pts == REEL_AV_NOPTS_VALUE, p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.pts = p.pointee.dts }
            try writer.write(p, outputIndex: index, timeBase: tb)
        }
        var decodeTimes = DecodeTimes()
        /// A packet that goes out unchanged, moved onto the stream's clock.
        func copy(_ p: UnsafeMutablePointer<AVPacket>, _ index: Int, _ tb: AVRational) throws {
            let ticks = Int64((base * Double(tb.den) / Double(max(1, tb.num))).rounded())
            if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts -= ticks }
            if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts -= ticks }
            // A packet without any time gets the next free one from the writer, except where pictures are shown in another order than they are stored:
            // there the writer refuses it, and the stream would end. It is left out when its time was dropped; a file that has none is refused.
            if index == videoOut, let videoIn, !decodeTimes.order(p, delay: input.pointee.streams[videoIn]!.pointee.codecpar.pointee.video_delay, dropped: demuxer.droppedTimes) { return }
            try emit(p, index, tb)
        }
        func seconds(_ p: UnsafeMutablePointer<AVPacket>, _ tb: AVRational, preferring presentation: Bool = false) -> Double? {
            let first = presentation ? p.pointee.pts : p.pointee.dts, other = presentation ? p.pointee.dts : p.pointee.pts
            return FFmpeg.seconds(first != REEL_AV_NOPTS_VALUE ? first : other, tb)
        }
        /// No sound that belongs in the stream has come yet.
        var awaitsSound = true
        func sound(_ p: UnsafeMutablePointer<AVPacket>) throws {
            guard let audioOut, let audioIn else { return }
            let tb = input.pointee.streams[audioIn]!.pointee.time_base
            if awaitsSound {
                // Sound that lost its time may be from before the picture. In front of all other sound it would push that back, out of step with the picture.
                if let t = seconds(p, tb, preferring: true) { awaitsSound = t + (FFmpeg.seconds(p.pointee.duration, tb) ?? 0) <= floor }
                else if demuxer.droppedTimes, skippedPictures || startAt > 0 { return }
            }
            if let audioPipe {
                try audioPipe.send(p) { out in try emit(out, audioOut, audioPipe.encoder.pointee.time_base) }
                return
            }
            if let t = seconds(p, tb, preferring: true) {
                let length = FFmpeg.seconds(p.pointee.duration, tb) ?? 0
                if t + length <= floor + 0.001 || t <= lastSound - 0.05 { return }
                lastSound = t > lastSound ? t : lastSound + length / 2
                if t < lastSound {
                    // A program stream can give one packet the time of the next, so two have the same. Both are sound of their own: left out, all the
                    // sound after it would come a packet early on players that play it end to end. It goes halfway to the next.
                    guard length > 0 else { return }
                    p.pointee.pts = Int64((lastSound * Double(tb.den) / Double(max(1, tb.num))).rounded())
                    p.pointee.dts = p.pointee.pts
                }
            }
            guard let adts else { try copy(p, audioOut, tb); return }
            try adts.filter(p) { out in try copy(out, audioOut, tb) }
        }
        /// The stream begins: `first` is the source time of its first picture (or sound), `pictureAt` where that picture is shown.
        func open(at first: Double, pictureAt: Double) {
            origin = first
            base = first - Self.headRoom
            videoPipe?.origin = base
            videoPipe?.skipBefore = startAt > 0 ? first : nil
            audioPipe?.origin = base
            audioPipe?.padFrom = pictureAt
            audioPipe?.skipBefore = floor.isFinite ? floor : nil
        }

        /// A big recording is read through beside the stream. Once that is done, and while the reading is still in its first part (whose times stay as they
        /// are), the rest is read on the joined timeline: without it the times go back where the clock starts over, and the stream ends there. After a
        /// seek nothing says where the reading is until a packet has come.
        func joinOnTheWay() {
            guard !demuxer.usesTimeline, demuxer.joinedDuration != nil, startAt <= 0 || demuxer.lastPacketByte > 0,
                  let parts = demuxer.timeline?.all, parts.count > 1, demuxer.lastPacketByte < parts[1].byte else { return }
            demuxer.usesTimeline = true
        }

        /// Failed reads in a row.
        var failures = 0
        readLoop: while !isStopped {
            beforeEachPacket?()
            joinOnTheWay()
            let packet: Packet
            // readPacket skips a disc's placeholder packets and puts a disc title's times on one timeline.
            switch simulatedReadFailure?().map(Demuxer.ReadResult.failure) ?? demuxer.readPacket() {
            case .packet(let read):
                failures = 0
                packet = read
            case .failure(REEL_AVERROR_EAGAIN):
                Thread.sleep(forTimeInterval: 0.005)
                continue readLoop
            case .failure(let code):
                // A damaged spot is passed over, by the player's own rule; a drive that is gone is not the end of the film.
                failures += 1
                if failures <= 20 { continue readLoop }
                if isStopped { break readLoop }
                if ResilienceWording.isDriveGone(code: code) { throw PlainFailure(ResilienceWording.driveGone) }
                if startFurtherBack() { failures = 0; continue readLoop }
                break readLoop
            case .endOfStream:
                if startFurtherBack() { continue readLoop }
                break readLoop
            }
            let index = packet.streamIndex
            let stream = input.pointee.streams[index]!
            let tb = stream.pointee.time_base
            let readAt = seconds(packet.pointer, tb)   // before the packet is moved onto the stream's clock
            if index == videoIn, let readAt { audioPipe?.picture = readAt }
            if index == videoIn, let videoOut {
                if origin == nil {
                    // Copy: a stream must open on a keyframe.
                    let at = seconds(packet.pointer, tb) ?? .infinity
                    // A copy cannot begin with a picture whose time was dropped: the writer refuses it where pictures are stored in another order than
                    // they are shown, and at a spot that was asked for nothing says where it is, so the sound would not fit.
                    let untimed = !reencodes && demuxer.droppedTimes && at == .infinity && (startAt > 0 || stream.pointee.codecpar.pointee.video_delay > 0)
                    if untimed || !packet.isKeyframe && (!reencodes || marksKeys || at < startSource + 10) {
                        skippedPictures = true
                        if at > startSource + 2 { _ = startFurtherBack() }
                        continue readLoop
                    }
                    let decode = seconds(packet.pointer, tb) ?? startSource
                    let shown = seconds(packet.pointer, tb, preferring: true) ?? decode
                    // A converted picture starts where it was asked to; a copied one at the keyframe before. Sound from before the picture has
                    // nothing to go with (at the very start of a file, the sound encoder's lead-in is kept).
                    let first = reencodes ? (startAt > 0 ? max(startSource, shown) : shown) : shown
                    firstShown = shown
                    // The lead-in belongs to copied AAC at the start of the file only: anywhere else it would be sound with no picture to go with.
                    let hasLeadIn = audioPipe == nil && audioIn.map { input.pointee.streams[$0]!.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AAC } ?? false
                    floor = startAt > 0 || skippedPictures || !hasLeadIn ? first : first - 0.05
                    open(at: reencodes ? first : decode, pictureAt: first)
                }
                // Pictures shown before the first key picture (an open group of pictures) need the ones before it; a hardware decoder that is given one
                // makes no picture any more.
                if let shown = seconds(packet.pointer, tb, preferring: true), !reencodes || inFirstGroup {
                    if shown < firstShown - 0.0005 { continue readLoop }
                    if packet.isKeyframe, shown > firstShown + 0.0005 { inFirstGroup = false }
                }
                // Sound that has not begun long after the picture keeps pace with it as silence (10 s covers any interleaving of the file).
                if let audioPipe, let audioOut, let readAt { try audioPipe.silence(until: readAt - silenceAfter) { out in try emit(out, audioOut, audioPipe.encoder.pointee.time_base) } }
                if let videoPipe {
                    try videoPipe.send(packet.pointer, cutting: { writer.cutDue }) { out in try emit(out, videoOut, videoPipe.encoder.pointee.time_base) }
                } else {
                    try copy(packet.pointer, videoOut, tb)
                }
                try Self.handOver(&heldSound, to: sound)
            } else if index == audioIn, audioOut != nil {
                if origin == nil {
                    if videoOut != nil {
                        // Which sound belongs in the stream is known once the first picture is: keep it until then.
                        if let kept = av_packet_clone(packet.pointer) { heldSound.append(kept) }
                        if heldSound.count > 4000 { var q: UnsafeMutablePointer<AVPacket>? = heldSound.removeFirst(); av_packet_free(&q) }
                        continue readLoop
                    }
                    floor = startAt > 0 ? startSource : -.infinity
                    let first = startAt > 0 ? startSource : seconds(packet.pointer, tb) ?? 0
                    open(at: first, pictureAt: first)
                }
                try sound(packet.pointer)
            }
            // One part of a damaged film can lie hours ahead. Kept pace with, the stream would stand still there without a word, so a time far ahead
            // counts only once the reading has gone on from it for a while (a film with a true long gap does).
            if let origin, let readAt {
                let time = readAt - origin
                if reencodes, index == videoIn {
                    // The encoder takes rising times only: after a picture hours ahead nothing more is seen, and the rest of the film piles up in one piece.
                    // One picture with a time from long before is only that; the film is damaged when the ones after it go on from there.
                    if time >= farthest - SoundHoles.longest { farthest = max(farthest, time); fallback = nil }
                    else if let from = fallback, time - from >= Self.leapProof { throw PlainFailure("The video is damaged at this spot, so the stream cannot go on.") }
                    else if fallback.map({ time < $0 }) ?? true { fallback = time }
                }
                if time <= latest + Self.leapAhead { latest = max(latest, time); leap = nil }
                else if let from = leap, time - from >= Self.leapProof { latest = time; leap = nil }
                else if leap.map({ time < $0 }) ?? true { leap = time }
            }
            let wall = clock() - wallStart
            update {
                $0.segments = writer.segments
                $0.bytes = store.bytesProduced
                $0.producedSeconds = latest
                $0.speed = wall > 0.05 ? latest / wall : 0
                $0.framesEncoded = videoPipe?.framesEncoded ?? 0
            }
            if paced {
                // Stay a little ahead of real time, so a viewer is never starved and the buffer never runs far ahead.
                while !isStopped, (isHeld && latest >= Self.lead) || latest - (clock() - wallStart - held) > Self.lead { Thread.sleep(forTimeInterval: 0.05) }
            }
        }
        // A file cut short gives no error, only an end.
        if !isStopped, !original.isStillWhole { throw PlainFailure(SourceGuard.message) }
        if !isStopped {
            // A track that never sent anything is silent to the end: a player that is promised sound stops where it ends.
            if let audioPipe, let audioOut, let origin { try audioPipe.silence(until: origin + latest) { out in try emit(out, audioOut, audioPipe.encoder.pointee.time_base) } }
            try videoPipe?.drain { out in if let videoOut { try emit(out, videoOut, videoPipe!.encoder.pointee.time_base) } }
            try audioPipe?.drain { out in if let audioOut { try emit(out, audioOut, audioPipe!.encoder.pointee.time_base) } }
            writer.finish()
            if let error = writer.failure { throw error }
        }
        let wall = clock() - wallStart
        update {
            $0.segments = writer.segments
            $0.bytes = store.bytesProduced
            $0.producedSeconds = latest
            $0.speed = wall > 0.05 ? latest / wall : 0
            $0.framesEncoded = videoPipe?.framesEncoded ?? 0
        }
    }
}

// MARK: - Copied broadcast AAC

/// Takes the ADTS header off each AAC packet and hands its setup to the MP4 writer. The sound itself is untouched.
final class ADTSRewrapper {
    private var context: UnsafeMutablePointer<AVBSFContext>?
    private let output = Packet()!
    var parameters: UnsafeMutablePointer<AVCodecParameters> { context!.pointee.par_out }

    init(stream: UnsafeMutablePointer<AVStream>) throws {
        guard let filter = av_bsf_get_by_name("aac_adtstoasc") else { throw FFmpegError(-1, "Could not prepare the sound") }
        try FFmpeg.check(av_bsf_alloc(filter, &context), "Could not prepare the sound")
        try FFmpeg.check(avcodec_parameters_copy(context!.pointee.par_in, stream.pointee.codecpar), "Could not prepare the sound")
        context!.pointee.time_base_in = stream.pointee.time_base
        try FFmpeg.check(av_bsf_init(context), "Could not prepare the sound")
    }

    deinit { av_bsf_free(&context) }

    /// The packet is consumed.
    func filter(_ packet: UnsafeMutablePointer<AVPacket>, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard av_bsf_send_packet(context, packet) >= 0 else { return }   // a damaged packet is skipped
        while av_bsf_receive_packet(context, output.pointer) >= 0 {
            defer { av_packet_unref(output.pointer) }
            try sink(output.pointer)
        }
    }
}

// MARK: - Video re-encode

/// Decode (VideoToolbox hardware when the Mac has the codec) then encode with the VideoToolbox hardware encoder.
final class VideoTranscoder {
    let decoder: UnsafeMutablePointer<AVCodecContext>
    let encoder: UnsafeMutablePointer<AVCodecContext>
    let decoderName: String
    let encoderName: String
    private let frame = Frame()!
    private let swFrame = Frame()!
    private let converted = Frame()!
    private let encodedPacket = Packet()!
    private let scaler = RangeScaler()
    private let targetFormat: AVPixelFormat
    /// The window's picture changes (nil when there are none: the untouched path costs nothing more).
    private let stage: OutputPictureStage?
    var pictureSummary: String { stage?.adjustmentSummary ?? "" }
    private let inputTimeBase: AVRational
    /// What the container says, for pictures that leave their colors open.
    private let parameters: UnsafeMutablePointer<AVCodecParameters>
    private(set) var framesEncoded = 0
    private var frameIndex: Int64 = 0
    private var lastPTS: Int64 = -1
    private let fallbackStep: Int64
    /// bwdif, for an interlaced source (nil for every other one).
    private let combing: StreamDeinterlacer?
    /// Pictures a second the receiver takes, when the source has more: the others are left out.
    private var rateCap: Double?
    private var rateSlot = Int64.min
    static let hdrSideDataTypes: [AVPacketSideDataType] = [AV_PKT_DATA_MASTERING_DISPLAY_METADATA, AV_PKT_DATA_CONTENT_LIGHT_LEVEL, AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT]

    /// The brightness data HDR10 files often carry only inside the pictures: decodes the first one (in software, no hardware needed) and returns
    /// what it carries, as the bytes the encoder and the container want.
    static func firstPictureSideData(of url: URL, streamIndex: Int) -> [AVPacketSideDataType: Data] { firstPicture(of: url, streamIndex: streamIndex).sideData }

    /// The same, with the color tags the first picture carries (unspecified when nothing was decoded).
    static func firstPicture(of url: URL, streamIndex: Int) -> FirstPicture {
        var result = FirstPicture()
        guard let demuxer = try? Demuxer(url: url, sharesNetworkSession: false) else { return result }
        demuxer.setActiveStreams([streamIndex])
        let stream = demuxer.stream(streamIndex)
        guard let codec = avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id), let ctx = avcodec_alloc_context3(codec) else { return result }
        var context: UnsafeMutablePointer<AVCodecContext>? = ctx
        defer { avcodec_free_context(&context) }
        guard avcodec_parameters_to_context(ctx, stream.pointee.codecpar) >= 0, avcodec_open2(ctx, codec, nil) >= 0, let frame = Frame() else { return result }
        let pairs: [(AVPacketSideDataType, AVFrameSideDataType)] = [(AV_PKT_DATA_MASTERING_DISPLAY_METADATA, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA),
                                                                     (AV_PKT_DATA_CONTENT_LIGHT_LEVEL, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL),
                                                                     (AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT, AV_FRAME_DATA_AMBIENT_VIEWING_ENVIRONMENT)]
        for _ in 0..<400 {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == streamIndex, avcodec_send_packet(ctx, packet.pointer) >= 0 else { continue }
            if avcodec_receive_frame(ctx, frame.pointer) >= 0 {
                for (packetType, frameType) in pairs {
                    if let sd = av_frame_get_side_data(frame.pointer, frameType) { result.sideData[packetType] = Data(bytes: sd.pointee.data, count: sd.pointee.size) }
                }
                result.transfer = frame.pointer.pointee.color_trc
                result.primaries = frame.pointer.pointee.color_primaries
                result.matrix = frame.pointer.pointee.colorspace
                break
            }
        }
        return result
    }

    struct FirstPicture {
        var sideData: [AVPacketSideDataType: Data] = [:]
        var transfer = AVCOL_TRC_UNSPECIFIED
        var primaries = AVCOL_PRI_UNSPECIFIED
        var matrix = AVCOL_SPC_UNSPECIFIED
    }

    /// The source time the stream calls zero: both pipes count from it so sound and picture stay together.
    var origin: Double?
    /// Pictures before this (a start between two keyframes) are decoded and not sent.
    var skipBefore: Double?
    /// The newest of those: what is on screen there when the next picture comes later (a screen that stands still).
    private var standing: UnsafeMutablePointer<AVFrame>?

    init(stream: UnsafeMutablePointer<AVStream>, codec: StreamPlan.EncodedVideo, source: URL? = nil, look: OutputPictureStage.Look = .init(), burn: BurnInSource? = nil,
         limit: CastReceiverProfile.Limit? = nil, deinterlace: Bool = false, encoderName chosen: String? = nil) throws {
        combing = deinterlace ? StreamDeinterlacer(timeBase: stream.pointee.time_base) : nil
        let par = stream.pointee.codecpar!
        guard let dec = avcodec_find_decoder(par.pointee.codec_id), let ctx = avcodec_alloc_context3(dec) else { throw FFmpegError(-1, "No decoder for this video") }
        decoder = ctx
        try FFmpeg.check(avcodec_parameters_to_context(ctx, par), "Could not configure the decoder")
        ctx.pointee.pkt_timebase = stream.pointee.time_base
        ctx.pointee.thread_count = 0
        var device: UnsafeMutablePointer<AVBufferRef>?
        if av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 {
            ctx.pointee.hw_device_ctx = device
            ctx.pointee.get_format = reel_get_format_videotoolbox
        }
        try FFmpeg.check(avcodec_open2(ctx, dec, nil), "Could not open the decoder")
        decoderName = String(cString: dec.pointee.name) + (device != nil ? " (VideoToolbox)" : "")
        inputTimeBase = stream.pointee.time_base
        parameters = par

        // The colors are what the pictures name, and the container for what they leave open (a Matroska file may name only the matrix, or something else).
        // Asked only when the container does not simply say BT.709: it takes a second look at the file (up to 0.2 s for 4K).
        let plain = par.pointee.color_trc == AVCOL_TRC_BT709 && par.pointee.color_primaries != AVCOL_PRI_UNSPECIFIED && par.pointee.color_space != AVCOL_SPC_UNSPECIFIED
        let first = plain ? nil : source.map { Self.firstPicture(of: $0, streamIndex: Int(stream.pointee.index)) }
        var transfer = first.map { $0.transfer != AVCOL_TRC_UNSPECIFIED ? $0.transfer : par.pointee.color_trc } ?? par.pointee.color_trc
        var primaries = first.map { $0.primaries != AVCOL_PRI_UNSPECIFIED ? $0.primaries : par.pointee.color_primaries } ?? par.pointee.color_primaries
        var matrix = first.map { $0.matrix != AVCOL_SPC_UNSPECIFIED ? $0.matrix : par.pointee.color_space } ?? par.pointee.color_space
        // RGB has no matrix to name ("gbr" is read like nothing at all): the one the pictures are converted with is named (`RangeScaler`).
        if ColorTags.isRGB(par.pointee.format) {
            let hd = par.pointee.height >= 720 || par.pointee.width >= 1280
            if matrix == AVCOL_SPC_RGB || matrix == AVCOL_SPC_UNSPECIFIED { matrix = hd ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M }
            if primaries == AVCOL_PRI_UNSPECIFIED { primaries = hd ? AVCOL_PRI_BT709 : AVCOL_PRI_SMPTE170M }
            if transfer == AVCOL_TRC_UNSPECIFIED { transfer = AVCOL_TRC_BT709 }
        }
        // H.264 goes to receivers that show no HDR: it is converted, not relabeled.
        let toneMap = codec == .h264 && ColorTags.isHDR(transfer)

        let name = chosen ?? (codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox")
        guard let enc = avcodec_find_encoder_by_name(name), let ectx = avcodec_alloc_context3(enc) else { throw FFmpegError(-1, "The \(codec.rawValue) hardware encoder is not available") }
        encoder = ectx
        encoderName = name
        let tenBit = par.pointee.bits_per_raw_sample > 8 || codec == .hevc && FFmpeg.pixelFormatName(AVPixelFormat(rawValue: par.pointee.format))?.contains("10") == true
        targetFormat = tenBit && codec == .hevc ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12
        // With a turn or a crop in the picture the stream has the new shape, at the source's own scale.
        // Anamorphic video (pixels that are not square): untouched, the encoder carries the pixel shape; with the picture changed the new one has square pixels.
        let sar = PixelShape.stated(by: stream) ?? (par.pointee.sample_aspect_ratio.num > 0 && par.pointee.sample_aspect_ratio.den > 0 ? par.pointee.sample_aspect_ratio : AVRational(num: 1, den: 1))
        var changed = !(look.isNeutral && burn == nil) || toneMap
        func shownSize() -> (Int, Int) {
            OutputPictureStage.shownSize(sourceWidth: Int(par.pointee.width), sourceHeight: Int(par.pointee.height),
                                         sampleAspect: changed ? Double(sar.num) / Double(sar.den) : 1, picture: look.picture)
        }
        var shown = shownSize()
        // Larger than the receiver takes: made smaller by the picture stage when it has other work too, else by the scaler in front of the encoder (faster).
        if let limit, !limit.takesSize(width: shown.0, height: shown.1) {
            changed = true
            shown = limit.fitted(width: shownSize().0, height: shownSize().1)
        }
        let width = Int32(shown.0), height = Int32(shown.1)
        stage = changed ? OutputPictureStage(look: look, burn: burn, fixedSize: (shown.0, shown.1), tenBit: targetFormat == AV_PIX_FMT_P010LE, toneMap: toneMap) : nil
        ectx.pointee.sample_aspect_ratio = changed ? AVRational(num: 1, den: 1) : sar
        ectx.pointee.width = width
        ectx.pointee.height = height
        ectx.pointee.pix_fmt = targetFormat
        // A browser's recording does not say (nil): the encoder is told 30, and what the receiver takes at most holds whatever it turns out to have.
        let told = FFmpeg.pictureRateFraction(nil, stream)
        var rate = told ?? AVRational(num: 30, den: 1)
        if let most = limit?.rate(width: shown.0, height: shown.1), told == nil || FFmpeg.rationalDouble(rate) > most + 0.5 {
            rateCap = most
            rate = av_d2q(most, 1000)
        }
        ectx.pointee.framerate = rate
        fallbackStep = Int64((90_000 * Double(rate.den) / Double(rate.num)).rounded())
        ectx.pointee.time_base = AVRational(num: 1, den: 90_000)   // real timestamps: a variable-rate source keeps its timing
        ectx.pointee.gop_size = Int32(max(1, (Double(rate.num) / Double(rate.den) * 2).rounded()))
        ectx.pointee.max_b_frames = 0
        if toneMap {
            (transfer, primaries, matrix) = (AVCOL_TRC_BT709, AVCOL_PRI_BT709, AVCOL_SPC_BT709)
        } else if changed {
            // The picture stage reads an untagged picture by its size, as the player does; a turned or cropped one must say which that was.
            // An HDR one is BT.2020 whatever its size.
            if ColorTags.isHDR(transfer) {
                if matrix == AVCOL_SPC_UNSPECIFIED { matrix = AVCOL_SPC_BT2020_NCL }
                if primaries == AVCOL_PRI_UNSPECIFIED { primaries = AVCOL_PRI_BT2020 }
            }
            let hd = par.pointee.height >= 720 || par.pointee.width >= 1280
            if matrix == AVCOL_SPC_UNSPECIFIED { matrix = hd ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M }
            if primaries == AVCOL_PRI_UNSPECIFIED { primaries = hd ? AVCOL_PRI_BT709 : AVCOL_PRI_SMPTE170M }
            if transfer == AVCOL_TRC_UNSPECIFIED { transfer = AVCOL_TRC_BT709 }
        }
        ectx.pointee.color_primaries = primaries
        ectx.pointee.color_trc = transfer
        ectx.pointee.colorspace = matrix
        // What is encoded is always video range: full-range pictures are converted on the way (`encodeFrame`), and TVs expect it.
        ectx.pointee.color_range = AVCOL_RANGE_MPEG
        // Enough bits for the picture size and no more: about 0.07 bit per pixel per frame for HEVC, a third more for H.264.
        let fps = Double(rate.num) / Double(rate.den)
        ectx.pointee.bit_rate = FileStreamProducer.targetBitRate(width: width, height: height, framesPerSecond: fps, hevc: codec == .hevc)
        // HDR10's mastering display and content light level go with the picture (the stream's header, or failing that the first picture's own).
        if transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67 {
            var fromFrame = first?.sideData
            for type in Self.hdrSideDataTypes {
                VideoPipe.copySideData(type, from: par, toContext: ectx)
                if av_packet_side_data_get(ectx.pointee.coded_side_data, ectx.pointee.nb_coded_side_data, type) == nil {
                    if fromFrame == nil, let source { fromFrame = Self.firstPictureSideData(of: source, streamIndex: Int(stream.pointee.index)) }
                    if let data = fromFrame?[type], let copy = av_malloc(data.count) {
                        data.withUnsafeBytes { _ = memcpy(copy, $0.baseAddress!, data.count) }
                        if av_packet_side_data_add(&ectx.pointee.coded_side_data, &ectx.pointee.nb_coded_side_data, type, copy, data.count, 0) == nil { av_free(copy) }
                    }
                }
            }
        }
        if codec == .hevc { av_opt_set(ectx.pointee.priv_data, "profile", tenBit ? "main10" : "main", 0) }
        av_opt_set(ectx.pointee.priv_data, "allow_sw", "0", 0)        // hardware only: no silent CPU encode
        av_opt_set(ectx.pointee.priv_data, "realtime", "0", 0)
        ectx.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        try FFmpeg.check(avcodec_open2(ectx, enc, nil), "The \(codec.rawValue) hardware encoder could not start")
    }

    deinit {
        av_frame_free(&standing)
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
    }

    func send(_ packet: UnsafeMutablePointer<AVPacket>, cutting: () -> Bool, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var r = avcodec_send_packet(decoder, packet)
        if r < 0 && r != REEL_AVERROR_EAGAIN { return }   // a damaged packet is skipped
        while true {
            r = avcodec_receive_frame(decoder, frame.pointer)
            if r < 0 { break }
            defer { frame.unref() }
            ColorTags.fill(frame.pointer, from: parameters)
            try take(frame.pointer, cutting: cutting, sink: sink)
        }
    }

    /// A decoded picture on its way to the encoder: through bwdif first when the source is interlaced.
    private func take(_ f: UnsafeMutablePointer<AVFrame>, cutting: () -> Bool, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard let combing else { try offer(f, cutting: cutting, sink: sink); return }
        try combing.send(f) { try offer($0, cutting: cutting, sink: sink) }
    }

    private func offer(_ f: UnsafeMutablePointer<AVFrame>, cutting: () -> Bool, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        if tooEarly(f) {
            av_frame_free(&standing)
            standing = av_frame_clone(f)
            return
        }
        try showStanding(before: f, sink: sink)
        if overRate(f) { return }
        try encode(f, forceKey: cutting(), sink: sink)
    }

    /// The stream starts between two pictures: the one before is sent first, at the start, unless the one that follows is there already.
    private func showStanding(before next: UnsafeMutablePointer<AVFrame>?, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard let picture = standing, let skipBefore else { return }
        defer { av_frame_free(&standing) }
        if let next, reel_frame_timestamp(next) != REEL_AV_NOPTS_VALUE, let at = FFmpeg.seconds(reel_frame_timestamp(next), inputTimeBase),
           at <= skipBefore + Double(fallbackStep) / 180_000 { return }
        let ticks = Int64((skipBefore * Double(inputTimeBase.den) / Double(max(1, inputTimeBase.num))).rounded())
        picture.pointee.pts = ticks
        picture.pointee.best_effort_timestamp = ticks
        if overRate(picture) { return }
        try encode(picture, forceKey: true, sink: sink)
    }

    /// One picture for each of the receiver's ticks: a second one inside the same tick is left out.
    private func overRate(_ f: UnsafeMutablePointer<AVFrame>) -> Bool {
        let ts = reel_frame_timestamp(f)
        guard let rateCap, ts != REEL_AV_NOPTS_VALUE, let seconds = FFmpeg.seconds(ts, inputTimeBase) else { return false }
        let slot = Int64(((seconds - (origin ?? 0)) * rateCap + 0.1).rounded(.down))
        if slot <= rateSlot { return true }
        rateSlot = slot
        return false
    }

    private func tooEarly(_ f: UnsafeMutablePointer<AVFrame>) -> Bool {
        let ts = reel_frame_timestamp(f)
        guard let skipBefore, ts != REEL_AV_NOPTS_VALUE, let seconds = FFmpeg.seconds(ts, inputTimeBase) else { return false }
        // Half a picture of slack, so rounding does not drop the one asked for.
        return seconds < skipBefore - Double(fallbackStep) / 180_000
    }

    private func encode(_ f: UnsafeMutablePointer<AVFrame>, forceKey: Bool, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard let stage else { try encodeFrame(f, timing: f, forceKey: forceKey, sink: sink); return }
        let seconds = FFmpeg.seconds(reel_frame_timestamp(f) == REEL_AV_NOPTS_VALUE ? 0 : reel_frame_timestamp(f), inputTimeBase) ?? 0
        try stage.run(f, timeBase: inputTimeBase, fileSeconds: seconds) { changed in
            try encodeFrame(changed, timing: f, forceKey: forceKey, sink: sink)
        }
    }

    /// `timing` is the decoded picture whose time the encoded one carries (the stage's output has the same pts, but not the decoder's other fields).
    private func encodeFrame(_ f: UnsafeMutablePointer<AVFrame>, timing: UnsafeMutablePointer<AVFrame>, forceKey: Bool, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var source = f
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            swFrame.unref()
            try FFmpeg.check(av_hwframe_transfer_data(swFrame.pointer, f, 0), "Could not read a decoded picture")
            swFrame.pointer.pointee.pts = f.pointee.pts
            source = swFrame.pointer
        }
        var out = source
        // The stage's pictures are video range already; a full-range picture that did not go through it is converted here.
        let full = ColorTags.isFullRange(f)
        if full || source.pointee.format != targetFormat.rawValue || source.pointee.width != encoder.pointee.width || source.pointee.height != encoder.pointee.height {
            converted.unref()
            converted.pointer.pointee.format = targetFormat.rawValue
            converted.pointer.pointee.width = encoder.pointee.width
            converted.pointer.pointee.height = encoder.pointee.height
            try FFmpeg.check(av_frame_get_buffer(converted.pointer, 0), "Out of memory")
            if ColorTags.isRGB(source.pointee.format) {
                converted.pointer.pointee.color_primaries = encoder.pointee.color_primaries
                converted.pointer.pointee.color_trc = encoder.pointee.color_trc
            }
            guard scaler.scale(source, full: full, to: converted.pointer, toFull: false) else { throw FFmpegError(-1, "Reel cannot convert this picture format") }
            out = converted.pointer
        }
        out.pointee.pts = nextPTS(for: timing)
        out.pointee.pict_type = forceKey || frameIndex == 0 ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE
        frameIndex += 1
        let r = avcodec_send_frame(encoder, out)
        if r < 0 && r != REEL_AVERROR_EAGAIN { throw FFmpegError(r, "The hardware encoder refused a picture") }
        try drainEncoder(sink)
    }

    /// The picture's own time in 90 kHz ticks from the start of the stream; strictly increasing, and a frame without a time follows the last by one frame.
    private func nextPTS(for f: UnsafeMutablePointer<AVFrame>) -> Int64 {
        var pts = lastPTS < 0 ? 0 : lastPTS + fallbackStep
        let ts = reel_frame_timestamp(f)
        if ts != REEL_AV_NOPTS_VALUE, let seconds = FFmpeg.seconds(ts, inputTimeBase) {
            pts = Int64(max(0, (seconds - (origin ?? seconds)) * 90_000).rounded())
        }
        if pts <= lastPTS { pts = lastPTS + 1 }
        lastPTS = pts
        return pts
    }

    private func drainEncoder(_ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        while avcodec_receive_packet(encoder, encodedPacket.pointer) >= 0 {
            framesEncoded += 1
            defer { av_packet_unref(encodedPacket.pointer) }
            try sink(encodedPacket.pointer)
        }
    }

    func drain(_ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        _ = avcodec_send_packet(decoder, nil)
        while avcodec_receive_frame(decoder, frame.pointer) >= 0 {
            defer { frame.unref() }
            ColorTags.fill(frame.pointer, from: parameters)
            try take(frame.pointer, cutting: { false }, sink: sink)
        }
        try combing?.finish { try offer($0, cutting: { false }, sink: sink) }
        try showStanding(before: nil, sink: sink)
        _ = avcodec_send_frame(encoder, nil)
        try drainEncoder(sink)
    }
}

// MARK: - Audio re-encode

/// Decode, convert to planar float and encode to AAC (up to 6 channels).
final class AudioTranscoder {
    let decoder: UnsafeMutablePointer<AVCodecContext>
    let encoder: UnsafeMutablePointer<AVCodecContext>
    private let frame = Frame()!
    private let packet = Packet()!
    private var resampler: OpaquePointer?
    private var fifo: OpaquePointer?
    private var nextPts: Int64 = 0
    private var started = false
    private let inputTimeBase: AVRational
    var origin: Double?
    /// Sound that begins before this (a start between two keyframes, or before the first picture) is left out.
    var skipBefore: Double?
    /// Where the sound of the stream begins (source time): silence fills the way from there to the file's first sound.
    var padFrom: Double?
    private var silent = 0
    private var holes = SoundHoles()
    /// A decoded piece whose time is in doubt until the next one is there.
    private var doubted: UnsafeMutablePointer<AVFrame>?
    /// False for an AVI: it stores no times, only counts. Of variable sound described as even, the counts say nothing about where it belongs.
    var hasOwnTimes = true
    /// The newest picture read from the file (source time).
    var picture: Double?
    /// Seconds of silence put into holes so far.
    private(set) var filled = 0.0
    /// Asked while silence is made: up to a damaged time far away that takes hours.
    var isStopped: () -> Bool = { false }

    init(stream: UnsafeMutablePointer<AVStream>) throws {
        inputTimeBase = stream.pointee.time_base
        let par = stream.pointee.codecpar!
        guard let dec = avcodec_find_decoder(par.pointee.codec_id), let ctx = avcodec_alloc_context3(dec) else { throw FFmpegError(-1, "No decoder for this sound") }
        decoder = ctx
        try FFmpeg.check(avcodec_parameters_to_context(ctx, par), "Could not configure the sound decoder")
        ctx.pointee.pkt_timebase = stream.pointee.time_base
        try FFmpeg.check(avcodec_open2(ctx, dec, nil), "Could not open the sound decoder")
        guard let enc = avcodec_find_encoder_by_name("aac"), let e = avcodec_alloc_context3(enc) else { throw FFmpegError(-1, "The AAC encoder is not available") }
        encoder = e
        // Sound recorded as a field around the listener has no rule in libswresample: it is folded to stereo, as the player does.
        let ambisonic = par.pointee.ch_layout.order == AV_CHANNEL_ORDER_AMBISONIC
        let channels = ambisonic ? 2 : min(Int32(6), max(1, par.pointee.ch_layout.nb_channels))
        av_channel_layout_default(&e.pointee.ch_layout, channels)
        e.pointee.sample_rate = par.pointee.sample_rate > 0 ? par.pointee.sample_rate : 48_000
        e.pointee.sample_fmt = AV_SAMPLE_FMT_FLTP
        e.pointee.bit_rate = Int64(channels) * 96_000
        e.pointee.time_base = AVRational(num: 1, den: e.pointee.sample_rate)
        e.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        try FFmpeg.check(avcodec_open2(e, enc, nil), "The AAC encoder could not start")
        fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLTP, channels, 4096)
        var swr: OpaquePointer?
        var outLayout = e.pointee.ch_layout
        try FFmpeg.check(swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLTP, e.pointee.sample_rate,
                                             &ctx.pointee.ch_layout, ctx.pointee.sample_fmt, ctx.pointee.sample_rate, 0, nil), "Could not set up the sound converter")
        if ambisonic, let swr { AmbisonicSound.setMatrix(swr, channels: Int(par.pointee.ch_layout.nb_channels)) }
        try FFmpeg.check(swr_init(swr), "Could not set up the sound converter")
        resampler = swr
    }

    deinit {
        av_frame_free(&doubted)
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
        swr_free(&resampler)
        if let fifo { av_audio_fifo_free(fifo) }
    }

    func send(_ pkt: UnsafeMutablePointer<AVPacket>, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        if avcodec_send_packet(decoder, pkt) < 0 { return }
        while avcodec_receive_frame(decoder, frame.pointer) >= 0 {
            defer { frame.unref() }
            if !started {
                let at = FFmpeg.seconds(reel_frame_timestamp(frame.pointer), inputTimeBase)
                if let skipBefore, let at, at < skipBefore - 0.05 { continue }
                if silent > 0, let at, let padFrom, at < padFrom + Double(silent) / Double(encoder.pointee.sample_rate) - 0.05 { continue }
                if let at, padFrom != nil { try silence(until: at, sink) }
                started = true
                // Without a place to fill from, sound that starts a little after the picture starts a little later in the stream.
                if silent == 0, let at, let origin {
                    nextPts = max(Int64(encoder.pointee.initial_padding), Int64(((at - origin) * Double(encoder.pointee.sample_rate)).rounded()))
                }
                started = true
            }
            try take(frame.pointer, sink)
        }
    }

    /// Converts a decoded piece, with silence in front of it where its time says some is missing.
    private func take(_ f: UnsafeMutablePointer<AVFrame>, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        let time = hasOwnTimes ? FFmpeg.seconds(reel_frame_timestamp(f), inputTimeBase) : nil
        let rate = f.pointee.sample_rate > 0 ? f.pointee.sample_rate : decoder.pointee.sample_rate
        if let held = doubted {
            try fill(holes.settle(next: time, picture: picture), sink)
            try convert(held)
            av_frame_free(&doubted)
        }
        let place = holes.place(time: time, length: Double(f.pointee.nb_samples) / Double(max(1, rate)))
        if place.hold { doubted = av_frame_clone(f); return }
        try fill(place.silence, sink)
        try convert(f)
        try encodeAvailable(flush: false, sink)
    }

    private func fill(_ seconds: Double, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard seconds > 0 else { return }
        filled += seconds
        try writeSilence(Int((seconds * Double(encoder.pointee.sample_rate)).rounded()), sink)
    }

    private func writeSilence(_ samples: Int, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var wanted = samples
        let channels = encoder.pointee.ch_layout.nb_channels
        while wanted > 0, !isStopped() {
            let count = Int32(min(wanted, 8192))
            var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: Int(channels))
            var linesize: Int32 = 0
            try FFmpeg.check(av_samples_alloc(&planes, &linesize, channels, count, AV_SAMPLE_FMT_FLTP, 0), "Out of memory")
            defer { av_freep(&planes[0]) }
            av_samples_set_silence(&planes, 0, count, channels, AV_SAMPLE_FMT_FLTP)
            planes.withUnsafeMutableBufferPointer { out in
                _ = av_audio_fifo_write(fifo, UnsafeMutableRawPointer(out.baseAddress!).assumingMemoryBound(to: UnsafeMutableRawPointer?.self), count)
            }
            wanted -= Int(count)
            try encodeAvailable(flush: false, sink)
        }
    }

    /// Puts silence in front of the first sound, up to `until` (source time). Does nothing once the file's own sound has begun.
    func silence(until: Double, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        guard let padFrom, let origin, !started else { return }
        let rate = Double(encoder.pointee.sample_rate)
        let wanted = Int(((until - padFrom) * rate).rounded()) - silent
        guard wanted > 0 else { return }
        if silent == 0 { nextPts = max(Int64(encoder.pointee.initial_padding), Int64(((padFrom - origin) * rate).rounded())) }
        silent += wanted
        try writeSilence(wanted, sink)
    }

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) throws {
        let channels = encoder.pointee.ch_layout.nb_channels
        let maxOut = swr_get_out_samples(resampler, f.pointee.nb_samples)
        guard maxOut > 0 else { return }
        var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: Int(channels))
        var linesize: Int32 = 0
        try FFmpeg.check(av_samples_alloc(&planes, &linesize, channels, maxOut, AV_SAMPLE_FMT_FLTP, 0), "Out of memory")
        defer { av_freep(&planes[0]) }
        let produced: Int32 = planes.withUnsafeMutableBufferPointer { out in
            let input = UnsafeMutableRawPointer(f.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
            return swr_convert(resampler, out.baseAddress, maxOut, input, f.pointee.nb_samples)
        }
        if produced > 0 {
            planes.withUnsafeMutableBufferPointer { out in
                let raw = UnsafeMutableRawPointer(out.baseAddress!).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                _ = av_audio_fifo_write(fifo, raw, produced)
            }
        }
    }

    private func encodeAvailable(flush: Bool, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        let size = encoder.pointee.frame_size > 0 ? encoder.pointee.frame_size : 1024
        while av_audio_fifo_size(fifo) >= size || (flush && av_audio_fifo_size(fifo) > 0) {
            guard let out = av_frame_alloc() else { return }
            defer { var o: UnsafeMutablePointer<AVFrame>? = out; av_frame_free(&o) }
            let count = min(size, av_audio_fifo_size(fifo))
            out.pointee.nb_samples = count
            out.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
            out.pointee.sample_rate = encoder.pointee.sample_rate
            av_channel_layout_copy(&out.pointee.ch_layout, &encoder.pointee.ch_layout)
            try FFmpeg.check(av_frame_get_buffer(out, 0), "Out of memory")
            let data = UnsafeMutableRawPointer(out.pointee.extended_data).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            _ = av_audio_fifo_read(fifo, data, count)
            out.pointee.pts = nextPts
            nextPts += Int64(count)
            if avcodec_send_frame(encoder, out) < 0 { return }
            while avcodec_receive_packet(encoder, packet.pointer) >= 0 {
                defer { av_packet_unref(packet.pointer) }
                try sink(packet.pointer)
            }
        }
    }

    func drain(_ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        if let held = doubted { try convert(held); av_frame_free(&doubted) }
        try encodeAvailable(flush: true, sink)
        _ = avcodec_send_frame(encoder, nil)
        while avcodec_receive_packet(encoder, packet.pointer) >= 0 {
            defer { av_packet_unref(packet.pointer) }
            try sink(packet.pointer)
        }
    }
}
