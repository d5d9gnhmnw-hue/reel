import CFFmpeg
import Foundation

/// What a finished job reports.
struct ConvertResult: Sendable {
    var url: URL
    var wallSeconds: Double
    var mediaSeconds: Double
    var bytes: Int64
    var videoFrames = 0
    /// nil when there was no picture to decode / encode.
    var hardwareDecode: Bool?
    var hardwareEncode: Bool?
    /// Decoded pictures went to the encoder without being copied to memory.
    var zeroCopy = false
    /// Pictures that could not be decoded are missing from the new file.
    var leftOutPictures = false
    /// Parts of a film from a web server could not be loaded and are missing from the new file.
    var missesParts = false
    /// Sound that was to be copied had a hole, so it was written anew with silence in it.
    var rewroteSound = false
    /// How many seconds before the chosen start a copied cut begins (0: at the start asked for).
    var beganEarlier = 0.0
    /// The original is not whole: seconds that could be read and seconds its header promises.
    var endsEarly: (read: Double, promised: Double)?
    /// The sentence for `endsEarly`; nil for a whole original.
    var endsEarlyNote: String? {
        endsEarly.map { "The original ends early: only \(TimeFormatting.clock($0.read, forceHours: $0.promised >= 3600)) of its \(TimeFormatting.clock($0.promised, forceHours: $0.promised >= 3600)) could be read." }
    }
    /// The sentence for `beganEarlier`; nil when the file begins where it was asked to (to a tenth of a second).
    var beganEarlierNote: String? { beganEarlier >= 0.1 ? ConvertResult.earlierText(beganEarlier) : nil }
    static func earlierText(_ seconds: Double) -> String { String(format: "Begins %.1f seconds earlier, at the nearest complete picture.", seconds) }
    var pathDescription = ""
    var cpuPercent: Double?
    var speed: Double { wallSeconds > 0 ? mediaSeconds / wallSeconds : 0 }
}

struct ConvertProgress: Sendable {
    var seconds: Double
    var total: Double
    var wall: Double
    var fraction: Double { total > 0 ? min(1, max(0, seconds / total)) : 0 }
    /// Seconds of video handled per second of waiting ("× real time").
    var speed: Double { wall > 0.2 ? seconds / wall : 0 }
    var secondsLeft: Double? {
        guard speed > 0.01, total > seconds else { return nil }
        return (total - seconds) / speed
    }
}

/// An output track under construction.
final class OutTrack {
    let inIndex: Int
    let kind: StreamInfo.Kind
    let stream: UnsafeMutablePointer<AVStream>
    let action: TrackAction
    /// Last decode timestamp written, in the output stream's base (for copy tracks that need it monotonic).
    var lastDTS = Int64.min
    /// The trim end passed (copy tracks).
    var finished = false
    var pipe: ConvertPipe?
    /// The latest times pictures of a copied track are shown at, the lowest first: one more than can be stored ahead of their turn.
    private var shown: [Int64] = []

    /// The decode time of a copied picture that came without one (Matroska stores none, and FFmpeg leaves those of the first pictures open): counted back
    /// from the shown times, as FFmpeg's own writer does. nil: none is missing, or the one worked out does not fit between its neighbors.
    func missingDecodeTime(_ packet: UnsafeMutablePointer<AVPacket>) -> Int64? {
        let delay = Int(stream.pointee.codecpar.pointee.video_delay), pts = packet.pointee.pts
        guard kind == .video, pipe == nil, 1...16 ~= delay, pts != REEL_AV_NOPTS_VALUE else { return nil }
        if shown.isEmpty {
            let rate = stream.pointee.avg_frame_rate
            let length = packet.pointee.duration > 0 ? min(packet.pointee.duration, 1 << 40) : rate.num > 0 ? max(1, av_rescale_q(1, av_inv_q(rate), stream.pointee.time_base)) : 1
            shown = (0...delay).map { pts - Int64(delay - $0) * length }
        } else {
            shown[0] = pts
            shown.sort()
        }
        guard packet.pointee.dts == REEL_AV_NOPTS_VALUE, shown[0] > lastDTS else { return nil }
        return shown[0]
    }

    init(inIndex: Int, kind: StreamInfo.Kind, stream: UnsafeMutablePointer<AVStream>, action: TrackAction) {
        self.inIndex = inIndex
        self.kind = kind
        self.stream = stream
        self.action = action
    }
}

protocol ConvertPipe: AnyObject {
    /// A source packet (nil: the source is finished).
    func send(_ packet: UnsafeMutablePointer<AVPacket>?) throws
    /// Drains everything still inside.
    func finish() throws
}

/// Converts one file into another in process: stream copy through libavformat, or decode → (filter, Core Image) → encode with the
/// hardware encoders. Runs on the calling thread until it ends; `cancel()` may come from any thread.
final class MediaConverter: @unchecked Sendable {
    let request: ConvertRequest
    private(set) var plan: ConvertPlan
    let info: MediaInfo
    let interrupt: IOInterruptToken
    /// Set by the queue: a paused job waits here between packets.
    var pauseGate: PauseGate?
    /// Keeps the Mac awake while the job runs; given up while it is paused.
    private var awake: KeepAwake.Token?

    var onProgress: (@Sendable (ConvertProgress) -> Void)?
    /// Test hook: a packet count at which a read error is simulated (for the "source went away" path).
    var simulatedReadFailureAfter: Int?
    /// Test hook: the largest file the destination's disk holds (FAT32: 4 GB).
    var largestFileOverride: Int64?
    /// Test hook: a test that puts a software encoder into the plan makes it store pictures in the order shown, as the chip's encoder does.
    var storesInShownOrderForTests = false
    /// Test hook: where the run stops with a cancel, for "cancel at every stage".
    enum Stage: String, CaseIterable { case opened, headerWritten, firstPacket, midway, beforeTrailer }
    var stageHook: (@Sendable (Stage) -> Void)?

    private(set) var demuxer: Demuxer!
    private(set) var oc: UnsafeMutablePointer<AVFormatContext>?
    private var tracks: [Int: OutTrack] = [:]
    private var order: [OutTrack] = []
    private(set) var headerWritten = false
    private var queued: [(packet: UnsafeMutablePointer<AVPacket>, base: AVRational, track: OutTrack)] = []
    private var tempURL: URL?
    private var started = Date()
    /// When this round of the work began, and how long the job had been paused by then.
    private var roundStarted = Date(), pausedBefore = 0.0
    private var lastProgress = Date.distantPast
    private(set) var processedSeconds = 0.0
    /// How far the first picture's presentation time lies after its decode time (the frame reordering delay). A file's stated length
    /// does not count it (it becomes the start of the picture's edit), so the length that was really written is the last packet's end minus this.
    private var videoReorderDelay: Double?
    private var leftOutPictures = false
    private var missesParts = false
    private var rewroteSound = false
    private var beganEarlier = 0.0
    private var endsEarly: (read: Double, promised: Double)?
    /// Seconds of the source timeline (absolute stream time) where the output begins.
    private(set) var cutStart = 0.0
    private var cutEnd: Double?
    var cutEndSeconds: Double? { cutEnd }
    /// Where the last thing read from the source ends, in its own times.
    private(set) var readTo: Double?
    /// The newest picture read, in the same times (nil without one).
    private(set) var pictureReadTo: Double?
    /// A picture track that is read for its times only.
    private var guide: Int?
    /// An AVI stores no times, only counts: what looks like a hole in its sound is variable MP3 described as even.
    var soundHasTimes: Bool { !info.container.split(separator: ",").contains("avi") }
    private var videoFrames = 0
    /// Some picture or sound that plays was written (not only an encoder's lead-in).
    private var wroteContent = false
    private(set) var hardwareDecode: Bool?
    private(set) var hardwareEncode: Bool?
    private(set) var zeroCopy = false
    private(set) var pathDescription = ""
    private var colorStage: ColorStage?
    func noteStage(_ stage: ColorStage?) { colorStage = stage }
    /// What the Video Adjustments stage did over the whole job ("" when none was asked for).
    var adjustmentSummary: String { colorStage?.adjustmentSummary ?? "" }

    init(request: ConvertRequest, info: MediaInfo, plan: ConvertPlan, interrupt: IOInterruptToken = IOInterruptToken()) {
        self.interrupt = interrupt
        self.request = request
        self.info = info
        self.plan = plan
    }

    func cancel() { interrupt.cancel() }

    /// A short note for the report ("videotoolbox decode → videotoolbox encode, no copy").
    func notePath(decode: Bool, encode: Bool, zeroCopy: Bool, text: String) {
        hardwareDecode = decode
        hardwareEncode = encode
        self.zeroCopy = zeroCopy
        pathDescription = text
    }

    func countFrame() { videoFrames += 1 }

    // MARK: Running

    func run() throws -> ConvertResult {
        _ = FFmpeg.configure
        if let why = plan.blocker { throw ConvertError.cannot(why) }
        let dest = request.destination
        if ConvertNaming.sameFile(request.source, dest) { throw ConvertError.wouldOverwriteSource }
        try ExportTarget.refuseFolder(dest)
        let folder = dest.deletingLastPathComponent()
        if request.makesFolder { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ConvertError.failed("The folder \(folder.lastPathComponent) does not exist.")
        }
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw ConvertError.failed("Reel cannot save into \(folder.lastPathComponent). Choose another folder.")
        }
        // A hidden file an earlier job could not take away here (its drive was pulled): the disk answers again, and the room is wanted.
        PartialFiles.sweepLeft(in: folder)
        // Only a copy's size is known well enough to refuse before the start; an encode that grows past the limit says so when it gets there.
        // (A disk that states 0 states no limit.)
        if plan.isPureCopy, let limit = largestFileOverride ?? (try? folder.resourceValues(forKeys: [.volumeMaximumFileSizeKey]))?.volumeMaximumFileSize.map(Int64.init),
           limit > 0, leastBytesOfCopy > limit {
            throw ConvertError.failed(Self.tooLargeForDisk.prefix(1).uppercased() + Self.tooLargeForDisk.dropFirst())
        }
        // "Important usage" counts space the system could free, but reads 0 on small or removable volumes; the plain figure is what is really free.
        if let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]),
           let free = [values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init)].compactMap({ $0 }).max() {
            let needed = plan.isPureCopy ? plan.estimatedBytes : min(plan.estimatedBytes, free + 1)
            if free < 20_000_000 || (plan.isPureCopy && free < needed) {
                throw ConvertError.failed("There is not enough free space on the disk (\(ConvertEstimate.describe(bytes: free)) free, about \(ConvertEstimate.describe(bytes: plan.estimatedBytes)) needed).")
            }
        }
        // Held from here on: the folder may get a new name while the work goes on.
        let target = TargetFolder(folder)
        awake = KeepAwake.shared.hold()
        defer { awake?.release(); awake = nil }
        started = Date()
        roundStarted = started
        let temp = folder.appendingPathComponent(".\(dest.lastPathComponent).reel-partial-\(UUID().uuidString.prefix(8))")
        tempURL = temp
        // Listed while it exists, so that the next start can remove it if this process never gets to.
        PartialFiles.add(temp)
        defer { PartialFiles.remove(temp, now: target.file(temp)) }
        // Only the file that was there when the job was agreed to may be replaced.
        let replaceable = request.replaceable ?? .now(dest)
        let original = SourceGuard(request.source)
        let saved: URL
        do {
            // (Each round takes one or more tracks off the copied ones, so it ends.)
            try lookForHoles()
            while true {
                do { try execute(to: temp); break } catch let holes as HolesInCopiedSound {
                    // An MP4 cannot hold a hole in copied sound (Apple's players go on at once with what follows): the file is made again with that track
                    // written anew, silence where nothing came.
                    teardown()
                    (tracks, order, headerWritten, processedSeconds, videoReorderDelay, readTo, pictureReadTo, videoFrames, wroteContent) = ([:], [], false, 0, nil, nil, nil, 0, false)
                    writeAnew(holes.tracks)
                    // The first round says nothing about how fast this one is.
                    (roundStarted, pausedBefore) = (Date(), pauseGate?.pausedSeconds ?? 0)
                }
            }
            if !original.isStillWhole { throw ConvertError.failed(SourceGuard.message) }
            if interrupt.isCancelled { throw ConvertError.cancelled }
            saved = try target.moveIntoPlace(temp, as: dest, replaceable: replaceable)
        } catch {
            teardown()
            try? FileManager.default.removeItem(at: target.file(temp))
            if interrupt.isCancelled { throw ConvertError.cancelled }
            throw error
        }
        teardown()
        let bytes = (try? saved.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return ConvertResult(url: saved, wallSeconds: Date().timeIntervalSince(started), mediaSeconds: max(0, processedSeconds - (videoReorderDelay ?? 0)), bytes: bytes,
                             videoFrames: videoFrames, hardwareDecode: hardwareDecode, hardwareEncode: hardwareEncode, zeroCopy: zeroCopy, leftOutPictures: leftOutPictures, missesParts: missesParts, rewroteSound: rewroteSound,
                             beganEarlier: beganEarlier, endsEarly: endsEarly,
                             pathDescription: pathDescription + (adjustmentSummary.isEmpty ? "" : " · " + adjustmentSummary))
    }

    private struct HolesInCopiedSound: Error { let tracks: Set<Int> }

    private func writeAnew(_ holed: Set<Int>) {
        for i in plan.tracks.indices where plan.tracks[i].action == .copy && holed.contains(plan.tracks[i].sourceIndex) {
            guard let stream = info.streams.first(where: { $0.index == plan.tracks[i].sourceIndex }) else { continue }
            plan.tracks[i].action = .encodeAudio(ConvertPlanner.writtenAnew(stream, container: plan.container))
            rewroteSound = true
        }
    }

    /// Reads a recorded broadcast once before its picture is written anew: a hole in the copied sound found on the way would throw away what may be hours of work.
    /// (Only there: a copy is quick to make again, and other films have no such holes.)
    private func lookForHoles() throws {
        let copied = plan.keptTracks.filter { $0.kind == .audio && $0.action == .copy }.map(\.sourceIndex)
        guard info.container == "mpegts", request.source.isFileURL, plan.reencodesVideo, plan.container.isAppleBox, !copied.isEmpty, let picture = info.primaryVideo?.index else { return }
        demuxer = try Demuxer.forConverting(request.source, interrupt: interrupt)
        defer { demuxer = nil }
        demuxer.joinTimeline(readingThrough: true)
        demuxer.setActiveStreams(Set(copied + [picture]))
        let ic = demuxer.context, start = demuxer.startOffsetSeconds + (plan.trimStart ?? 0), end = plan.trimEnd.map { $0 + demuxer.startOffsetSeconds } ?? .infinity
        if let trim = plan.trimStart { try demuxer.seek(to: trim) }
        var holes: [Int: SoundHoles] = [:], holed = Set<Int>(), shown: Double?
        while holed.count < copied.count, !interrupt.isCancelled, let (packet, code) = readSource(ic), code >= 0 {
            let p = packet.pointer.pointee, index = packet.streamIndex
            guard let stream = ic.pointee.streams[index], let par = stream.pointee.codecpar else { continue }
            let time = FFmpeg.seconds(p.pts != REEL_AV_NOPTS_VALUE ? p.pts : p.dts, stream.pointee.time_base)
            if index == picture {
                shown = max(shown ?? time ?? 0, time ?? 0)
                if let time, time > end + 2 { break }
            } else if copied.contains(index), !holed.contains(index), time.map({ $0 >= start && $0 < end }) ?? true,
                      Self.hasHole(&holes[index, default: SoundHoles()], packet.pointer, par, time: time, picture: shown) { holed.insert(index) }
        }
        writeAnew(holed)
    }

    /// Whether sound is missing in front of this packet of copied sound (or of the one before it).
    private static func hasHole(_ holes: inout SoundHoles, _ packet: UnsafeMutablePointer<AVPacket>, _ par: UnsafeMutablePointer<AVCodecParameters>, time: Double?, picture: Double?) -> Bool {
        // (Not the stated length: Matroska rounds it to a millisecond, which adds up. HE-AAC's own count can be half of what is played.)
        let samples = samples(packet, par)
        guard samples > 0, par.pointee.sample_rate > 0, par.pointee.codec_id != AV_CODEC_ID_AAC || par.pointee.profile == 1 else { return false }
        let settled = holes.settle(next: time, picture: picture)
        return holes.place(time: time, length: Double(samples) / Double(par.pointee.sample_rate)).silence > 0 || settled > 0
    }

    /// How many samples a packet of copied sound holds (0: not known). libavcodec does not say it for E-AC-3: the frame does (1, 2, 3 or 6 blocks of 256).
    private static func samples(_ packet: UnsafeMutablePointer<AVPacket>, _ par: UnsafeMutablePointer<AVCodecParameters>) -> Int32 {
        guard par.pointee.codec_id == AV_CODEC_ID_EAC3 else { return av_get_audio_frame_duration2(par, packet.pointee.size) }
        guard packet.pointee.size > 4, let data = packet.pointee.data, data[0] == 0x0B, data[1] == 0x77 else { return 0 }
        return data[4] >> 6 == 3 ? 1536 : [256, 512, 768, 1536][Int(data[4] >> 4 & 3)]
    }

    private func teardown() {
        for item in queued { var p: UnsafeMutablePointer<AVPacket>? = item.packet; av_packet_free(&p) }
        queued.removeAll()
        for t in order { t.pipe = nil }
        if let oc {
            if let pb = oc.pointee.pb, oc.pointee.oformat.pointee.flags & AVFMT_NOFILE == 0 {
                avio_closep(&oc.pointee.pb)
                _ = pb
            }
            avformat_free_context(oc)
            self.oc = nil
        }
        demuxer = nil
    }

    // MARK: Setup

    private func execute(to temp: URL) throws {
        demuxer = try Demuxer.forConverting(request.source, interrupt: interrupt)
        demuxer.joinTimeline(readingThrough: true)
        demuxer.dropsLeadingPictures = true
        // A file of several songs in a row is jumped in by opening it again, which frees what was open: done before anything points into it.
        let chained = demuxer.isChainedAudioOgg
        if chained, let trim = plan.trimStart { try demuxer.seek(to: trim) }
        let ic = demuxer.context
        stageHook?(.opened)
        if interrupt.isCancelled { throw ConvertError.cancelled }

        var out: UnsafeMutablePointer<AVFormatContext>?
        try FFmpeg.check(avformat_alloc_output_context2(&out, nil, plan.container.formatName, temp.path), "Could not create the \(plan.container.title) file")
        guard let oc = out else { throw ConvertError.failed("Could not create the \(plan.container.title) file.") }
        self.oc = oc
        oc.pointee.interrupt_callback.callback = reel_interrupt_callback
        oc.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(interrupt.flag)

        // Times count from the file's start, or, for one program of several, from where that program's kept picture and sound begin.
        let fileStart = demuxer.startOffsetSeconds
        let startOffset = max(fileStart, info.programStart(of: plan.keptTracks.map(\.sourceIndex)) ?? fileStart)
        // Jumps are asked for in the file's own times.
        let programOffset = startOffset - fileStart
        cutStart = startOffset + (plan.trimStart ?? 0)
        cutEnd = plan.trimEnd.map { $0 + startOffset }
        // Cutting without re-encoding starts at the key frame at or before the chosen time: find it first so every track and the
        // chapters share one start.
        if let trim = plan.trimStart, let copyVideo = plan.keptTracks.first(where: { $0.kind == .video && ($0.action == .copy || { if case .copyRetagged = $0.action { true } else { false } }($0)) && !isAttachedPicture($0.sourceIndex) }) {
            demuxer.setActiveStreams([copyVideo.sourceIndex])
            try demuxer.seek(to: trim + programOffset)
            if let k = firstPacketSeconds(of: copyVideo.sourceIndex) { cutStart = min(cutStart, k) }
            beganEarlier = max(0, startOffset + trim - cutStart)
        }

        // Streams, in source order.
        for track in plan.keptTracks { try addTrack(track, ic: ic) }
        guard !order.isEmpty else { throw ConvertError.failed("Nothing is left to write with these choices.") }
        copyContainerMetadata(ic: ic, oc: oc)
        copyChapters(ic: ic, oc: oc)

        try FFmpeg.check(avio_open2(&oc.pointee.pb, temp.path, AVIO_FLAG_WRITE, &oc.pointee.interrupt_callback, nil), "Could not write \(request.destination.lastPathComponent)")
        // Everything read must come from what was chosen.
        // (Of a broadcast the picture too, when only the sound is written: it tells a wrong time from sound that is missing.)
        guide = info.container == "mpegts" && plan.trimStart == nil && !order.contains { $0.kind == .video } ? info.primaryVideo?.index : nil
        demuxer.setActiveStreams(Set(order.map(\.inIndex) + [guide].compactMap { $0 }))
        if !chained, let trim = plan.trimStart { try demuxer.seek(to: trim + programOffset) }
        let needsEncoderFirst = order.contains { $0.pipe is VideoPipe }
        if !needsEncoderFirst { try writeHeader() }

        try mainLoop(ic: ic)
        missesParts = (demuxer.pieces?.holes ?? 0) > 0
        if interrupt.isCancelled { throw ConvertError.cancelled }
        endsEarly = missingEnd(ic: ic, startOffset: startOffset)
        for t in order { try t.pipe?.send(nil) }
        for t in order { try t.pipe?.finish() }
        leftOutPictures = order.contains { ($0.pipe as? VideoPipe)?.leftOutPictures == true }
        if !headerWritten {
            throw ConvertError.failed("No picture could be decoded from this video, so there is nothing to write.")
        }
        if !wroteContent, order.contains(where: { ($0.kind == .video || $0.kind == .audio) && $0.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 }) {
            throw ConvertError.failed("There is nothing in that part of the file to save.")
        }
        stageHook?(.beforeTrailer)
        if interrupt.isCancelled { throw ConvertError.cancelled }
        let trailer = av_write_trailer(oc)
        try check(trailer, "Could not finish the file")
        if let pb = oc.pointee.pb, oc.pointee.oformat.pointee.flags & AVFMT_NOFILE == 0 {
            _ = pb
            let closed = avio_closep(&oc.pointee.pb)
            try check(closed, "Could not finish the file")
        }
        reportProgress(force: true)
    }

    /// A file that stops before its header says it does (a download that broke off, a disk that filled up). Only for the kinds of file whose header
    /// states a length of its own; a broadcast or an MP3 has none to hold it to.
    private func missingEnd(ic: UnsafeMutablePointer<AVFormatContext>, startOffset: Double) -> (read: Double, promised: Double)? {
        let kinds = info.container.split(separator: ",")
        guard kinds.contains(where: { ["mov", "matroska", "avi", "flac", "wav"].contains($0) }), demuxer.disc == nil, info.duration > 0, let readTo else { return nil }
        // What the tracks that were read promise, where each says so itself (MP4's table, Matroska's DURATION tag); else the file as a whole.
        let stated = order.compactMap { track -> Double? in
            guard track.kind == .video || track.kind == .audio, track.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0,
                  let stream = ic.pointee.streams[track.inIndex] else { return nil }
            // (As it was when the file was opened: with slow pictures FFmpeg finds no start then, and a wrong one while it reads.)
            let start = info.streams.first { $0.index == track.inIndex }?.startTime ?? startOffset
            if stream.pointee.duration != REEL_AV_NOPTS_VALUE, stream.pointee.duration > 0, let length = FFmpeg.seconds(stream.pointee.duration, stream.pointee.time_base) { return start + length }
            let tags = FFmpeg.dictionary(stream.pointee.metadata)
            // (FFmpeg's own tag first: a file cut by it still carries the old one of MKVToolNix, "DURATION-eng", with the length of the whole film.)
            guard let text = tags["duration"] ?? tags.first(where: { $0.key.hasPrefix("duration-") })?.value else { return nil }
            let parts = text.split(separator: ":").compactMap { Double($0) }
            // (The tag is where the track ends in FFmpeg's files and how long it is in MKVToolNix's: taken as the end it can only be too little.)
            return parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : nil
        }
        var promised = stated.max() ?? demuxer.startOffsetSeconds + info.duration
        if let cutEnd { promised = min(promised, cutEnd) }
        let length = promised - startOffset, read = readTo - startOffset
        guard length - read > max(2, length * 0.02) else { return nil }
        return (max(0, read), length)
    }

    private func isAttachedPicture(_ index: Int) -> Bool {
        guard let s = demuxer.context.pointee.streams[index] else { return false }
        return s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0
    }

    /// Time of the first packet of a stream from the current read position (the time it is shown, when it has one).
    private func firstPacketSeconds(of index: Int) -> Double? {
        for _ in 0..<4000 {
            guard case .packet(let p) = demuxer.readPacket() else { return nil }
            guard p.streamIndex == index else { continue }
            let tb = demuxer.timeBase(index)
            let t = p.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointer.pointee.pts : p.pointer.pointee.dts
            return FFmpeg.seconds(t, tb)
        }
        return nil
    }

    /// How many seconds before `trim` a copy of this picture track would begin, asked for the sheet. Only of a local file with an index
    /// (MP4, MOV, Matroska), where it costs one jump and one packet; nil otherwise.
    nonisolated static func earlierStart(of url: URL, videoIndex: Int, trim: Double) -> Double? {
        guard url.isFileURL, url.fragment == nil, let demuxer = try? Demuxer(url: url, sharesNetworkSession: false),
              demuxer.info.container.split(separator: ",").contains(where: { $0 == "mov" || $0 == "matroska" }) else { return nil }
        demuxer.dropsLeadingPictures = true
        demuxer.setActiveStreams([videoIndex])
        guard (try? demuxer.seek(to: trim)) != nil else { return nil }
        for _ in 0..<4000 {
            guard case .packet(let p) = demuxer.readPacket() else { return nil }
            guard p.streamIndex == videoIndex else { continue }
            let t = p.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointer.pointee.pts : p.pointer.pointee.dts
            guard let at = FFmpeg.seconds(t, demuxer.timeBase(videoIndex)) else { return nil }
            return max(0, demuxer.startOffsetSeconds + trim - at)
        }
        return nil
    }

    private func addTrack(_ plan: TrackPlan, ic: UnsafeMutablePointer<AVFormatContext>) throws {
        guard let oc, plan.sourceIndex < Int(ic.pointee.nb_streams), let src = ic.pointee.streams[plan.sourceIndex],
              let out = avformat_new_stream(oc, nil) else { throw ConvertError.failed("Could not add a track to the new file.") }
        let kind = plan.kind
        let track = OutTrack(inIndex: plan.sourceIndex, kind: kind, stream: out, action: plan.action)
        _ = av_dict_copy(&out.pointee.metadata, src.pointee.metadata, 0)
        Self.tidy(&out.pointee.metadata)
        out.pointee.disposition = src.pointee.disposition
        if !self.plan.keepsDefaultMark(plan, of: demuxer.info) { out.pointee.disposition &= ~AV_DISPOSITION_DEFAULT }
        out.pointee.sample_aspect_ratio = src.pointee.sample_aspect_ratio

        switch plan.action {
        case .copy, .copyRetagged:
            try FFmpeg.check(avcodec_parameters_copy(out.pointee.codecpar, src.pointee.codecpar), "Could not copy a track's settings")
            out.pointee.codecpar.pointee.codec_tag = 0
            if case .copyRetagged(let tag) = plan.action {
                out.pointee.codecpar.pointee.codec_tag = tag == "dvh1" ? 0x3168_7664 : 0x3163_7668
            }
            out.pointee.time_base = src.pointee.time_base
            out.pointee.avg_frame_rate = src.pointee.avg_frame_rate
            out.pointee.r_frame_rate = src.pointee.r_frame_rate
            if self.plan.container.isMatroska, src.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, src.pointee.attached_pic.size > 0,
               let data = av_mallocz(Int(src.pointee.attached_pic.size) + Int(AV_INPUT_BUFFER_PADDING_SIZE)) {
                // Matroska holds its cover as an attached file: as a track it would be a second film.
                let png = src.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_PNG
                memcpy(data, src.pointee.attached_pic.data, Int(src.pointee.attached_pic.size))
                av_freep(&out.pointee.codecpar.pointee.extradata)
                out.pointee.codecpar.pointee.extradata = data.assumingMemoryBound(to: UInt8.self)
                out.pointee.codecpar.pointee.extradata_size = src.pointee.attached_pic.size
                out.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT
                out.pointee.disposition = 0
                // (From another Matroska file it brings its own name, which tells players a small or a wide one.)
                av_dict_set(&out.pointee.metadata, "filename", png ? "cover.png" : "cover.jpg", AV_DICT_DONT_OVERWRITE)
                av_dict_set(&out.pointee.metadata, "mimetype", png ? "image/png" : "image/jpeg", 0)
                return
            }
            if src.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 {
                av_packet_unref(&out.pointee.attached_pic)
                if src.pointee.attached_pic.size > 0 { av_packet_ref(&out.pointee.attached_pic, &src.pointee.attached_pic) }
            }
            // Packets of a stream whose first packets precede the others keep their place: nothing to do here.
        case .encodeVideo(let encode):
            track.pipe = try VideoPipe(owner: self, track: track, source: src, encode: encode, request: request)
        case .encodeAudio(let encode):
            track.pipe = try AudioPipe(owner: self, track: track, source: src, encode: encode)
        case .convertSubtitle(let name):
            track.pipe = try SubtitlePipe(owner: self, track: track, source: src, encoderName: name)
        case .burnIn, .drop:
            return
        }
        tracks[plan.sourceIndex] = track
        order.append(track)
    }

    private func copyContainerMetadata(ic: UnsafeMutablePointer<AVFormatContext>, oc: UnsafeMutablePointer<AVFormatContext>) {
        _ = av_dict_copy(&oc.pointee.metadata, ic.pointee.metadata, 0)
        for key in ["major_brand", "minor_version", "compatible_brands", "encoder", "ENCODER"] { av_dict_set(&oc.pointee.metadata, key, nil, 0) }
        Self.tidy(&oc.pointee.metadata)
    }

    static func isSpherical(_ stream: UnsafePointer<AVStream>) -> Bool {
        av_packet_side_data_get(stream.pointee.codecpar.pointee.coded_side_data, stream.pointee.codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_SPHERICAL) != nil
    }

    /// How a 3D track is marked: both eyes in one picture, two views (spatial video), or both eyes in one picture with the right one first, which the
    /// MP4 writer can only mark wrongly (as two views).
    enum Stereo { case packed, views, otherOrder }
    static func stereo(of stream: UnsafePointer<AVStream>) -> Stereo? {
        var type: Int32 = 0, invert: Int32 = 0
        guard reel_stream_stereo3d(stream, &type, &invert) != 0 else { return nil }
        guard type == REEL_STEREO3D_SIDEBYSIDE || type == REEL_STEREO3D_TOPBOTTOM else { return .views }
        return invert == 0 ? .packed : .otherOrder
    }

    /// A tag that says where the film was made (a phone's, a camera's, a drone's).
    static func isPlaceTag(_ key: String) -> Bool {
        let key = key.lowercased()
        return key.contains("location") || key.contains("iso6709") || key.hasPrefix("gps") || key == "loci" || key == "xyz"
    }

    /// Takes the place of filming out of a set of tags (it is not carried into new files), and hands on the name of a track that MP4 keeps in a
    /// box called "name" under the key the writers ask for.
    private static func tidy(_ metadata: inout OpaquePointer?) {
        let tags = FFmpeg.dictionary(metadata)
        var entry: UnsafeMutablePointer<AVDictionaryEntry>?
        var places: [String] = []
        while let next = av_dict_get(metadata, "", entry, AV_DICT_IGNORE_SUFFIX) {
            let key = String(cString: next.pointee.key)
            if isPlaceTag(key) { places.append(key) }
            entry = next
        }
        for key in places { av_dict_set(&metadata, key, nil, 0) }
        // A film that has the time twice (in the header and in Apple's keys) is read as "time;time", which no writer understands.
        if let time = tags["creation_time"], let first = time.split(separator: ";").first, first.count < time.count { av_dict_set(&metadata, "creation_time", String(first), 0) }
        if tags["title"] == nil, let name = tags["name"], !name.isEmpty {
            av_dict_set(&metadata, "title", name, 0)
            av_dict_set(&metadata, "name", nil, 0)
        }
    }

    private func copyChapters(ic: UnsafeMutablePointer<AVFormatContext>, oc: UnsafeMutablePointer<AVFormatContext>) {
        guard plan.container.isAppleBox || plan.container.isMatroska else { return }
        let start = cutStart
        let end = cutEnd
        var made: [UnsafeMutablePointer<AVChapter>] = []
        // The chapters FFmpeg found in the file; a disc keeps its own table, which the disc reader hands over with the stream info.
        var listed: [(start: Double, end: Double, title: String?)] = []
        for i in 0..<Int(ic.pointee.nb_chapters) {
            guard let c = ic.pointee.chapters[i], let a = FFmpeg.seconds(c.pointee.start, c.pointee.time_base), let b = FFmpeg.seconds(c.pointee.end, c.pointee.time_base) else { continue }
            listed.append((a, b, FFmpeg.dictionaryValue(c.pointee.metadata, "title")))
        }
        if listed.isEmpty { listed = demuxer.info.chapters.map { ($0.start, $0.end, $0.title) } }
        for entry in listed {
            var a = entry.start, b = entry.end
            if b <= start { continue }
            if let end, a >= end { continue }
            a = max(a, start)
            if let end { b = min(b, end) }
            if b <= a { continue }
            guard let raw = av_mallocz(MemoryLayout<AVChapter>.size) else { continue }
            let chapter = raw.assumingMemoryBound(to: AVChapter.self)
            chapter.pointee.id = Int64(made.count)
            chapter.pointee.time_base = AVRational(num: 1, den: 1000)
            chapter.pointee.start = Int64(((a - start) * 1000).rounded())
            chapter.pointee.end = Int64(((b - start) * 1000).rounded())
            if let title = entry.title { av_dict_set(&chapter.pointee.metadata, "title", title, 0) }
            made.append(chapter)
        }
        guard !made.isEmpty, let list = av_malloc_array(made.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.stride) else { return }
        let typed = list.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
        for (i, c) in made.enumerated() { typed[i] = c }
        oc.pointee.chapters = typed
        oc.pointee.nb_chapters = UInt32(made.count)
    }

    // MARK: Header and writing

    /// Called once every encoder is open (or at the start when none needs the first picture).
    func writeHeader() throws {
        guard let oc, !headerWritten else { return }
        // Dolby Vision boxes in MP4 / MOV count as unofficial extensions to FFmpeg's muxer.
        if plan.container.isAppleBox, info.videoStreams.contains(where: { $0.hdr.dolbyVisionProfile != nil }) {
            oc.pointee.strict_std_compliance = FF_COMPLIANCE_UNOFFICIAL
        }
        if plan.container == .mp4 || plan.container == .mov {
            // A phone's film keeps its day and time (with the time zone) under Apple's own key. FFmpeg writes that key only in a form no Apple program
            // reads, and then leaves out the cover and hides the title; the ordinary box for the date is read by all.
            if let day = FFmpeg.dictionaryValue(oc.pointee.metadata, "com.apple.quicktime.creationdate") { av_dict_set(&oc.pointee.metadata, "date", day, AV_DICT_DONT_OVERWRITE) }
            // The 360-degree (and 3D) boxes count as unofficial too.
            if (0..<Int(oc.pointee.nb_streams)).contains(where: { i in
                guard let stream = oc.pointee.streams[i] else { return false }
                return Self.isSpherical(stream) || Self.stereo(of: stream).map { $0 != .otherOrder } == true
            }) { oc.pointee.strict_std_compliance = FF_COMPLIANCE_UNOFFICIAL }
        }
        let r = avformat_write_header(oc, nil)
        try check(r, "Could not start the new file")
        headerWritten = true
        stageHook?(.headerWritten)
        let backlog = queued
        queued.removeAll()
        // The muxer takes the data; the packets themselves are freed here, also the ones left when a write fails.
        defer { for item in backlog { var p: UnsafeMutablePointer<AVPacket>? = item.packet; av_packet_free(&p) } }
        for item in backlog { try write(item.packet, base: item.base, track: item.track) }
    }

    /// An encoder opened for this track (called by pipes); writes the header when none is outstanding.
    func pipeOpened() throws {
        if order.allSatisfy({ !($0.pipe is VideoPipe) || ($0.pipe as! VideoPipe).isOpen }) { try writeHeader() }
    }

    /// Queues the packet until the header is written, then hands it to the muxer. Takes ownership of `packet`.
    func emit(_ packet: UnsafeMutablePointer<AVPacket>, base: AVRational, track: OutTrack) throws {
        if !headerWritten {
            guard let copy = av_packet_clone(packet) else { throw ConvertError.failed("Out of memory.") }
            av_packet_unref(packet)
            queued.append((copy, base, track))
            return
        }
        try write(packet, base: base, track: track)
    }

    private func write(_ packet: UnsafeMutablePointer<AVPacket>, base: AVRational, track: OutTrack) throws {
        if interrupt.isCancelled { throw ConvertError.cancelled }
        guard let oc else { throw ConvertError.cancelled }
        packet.pointee.stream_index = track.stream.pointee.index
        av_packet_rescale_ts(packet, base, track.stream.pointee.time_base)
        // Timestamps a muxer will accept: decode times strictly increasing within a track.
        if track.kind != .subtitle {
            // Pictures shown in another order than they are stored, with no time that says which: a copy would play them jumping back and forth.
            if track.kind == .video, track.pipe == nil, packet.pointee.pts == REEL_AV_NOPTS_VALUE, track.stream.pointee.codecpar.pointee.video_delay > 0,
               [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC].contains(track.stream.pointee.codecpar.pointee.codec_id) {
                throw ConvertError.cannot("This file does not say when its pictures are shown, so it cannot be copied. Use Apple Devices (HEVC).")
            }
            if let dts = track.missingDecodeTime(packet) {
                packet.pointee.dts = dts
                if videoReorderDelay == nil { videoReorderDelay = 0 }   // a time made up here says nothing about the source
            }
            if packet.pointee.dts == REEL_AV_NOPTS_VALUE { packet.pointee.dts = packet.pointee.pts }
            if packet.pointee.pts == REEL_AV_NOPTS_VALUE { packet.pointee.pts = packet.pointee.dts }
            if packet.pointee.dts != REEL_AV_NOPTS_VALUE, track.lastDTS != Int64.min,
               packet.pointee.dts < track.lastDTS || (packet.pointee.dts == track.lastDTS && oc.pointee.oformat.pointee.flags & AVFMT_TS_NONSTRICT == 0) {
                // (Matroska takes equal times, and TrueHD needs them there: its pieces are shorter than a millisecond.)
                let fixed = track.lastDTS + 1
                if packet.pointee.pts != REEL_AV_NOPTS_VALUE, packet.pointee.pts < fixed { packet.pointee.pts = fixed }
                packet.pointee.dts = fixed
            }
            if packet.pointee.dts != REEL_AV_NOPTS_VALUE { track.lastDTS = packet.pointee.dts }
        } else {
            // A line stored after a later one, which no writer takes: it comes as soon as it can and ends when it should.
            let time = packet.pointee.dts != REEL_AV_NOPTS_VALUE ? packet.pointee.dts : packet.pointee.pts
            if time != REEL_AV_NOPTS_VALUE, time < track.lastDTS {
                if packet.pointee.pts != REEL_AV_NOPTS_VALUE, packet.pointee.pts < track.lastDTS {
                    if packet.pointee.duration > 0 { packet.pointee.duration = max(1, packet.pointee.pts + packet.pointee.duration - track.lastDTS) }
                    packet.pointee.pts = track.lastDTS
                }
                packet.pointee.dts = track.lastDTS
            }
            track.lastDTS = max(track.lastDTS, time)
        }
        if track.kind == .video, videoReorderDelay == nil, track.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0,
           packet.pointee.pts != REEL_AV_NOPTS_VALUE, packet.pointee.dts != REEL_AV_NOPTS_VALUE {
            videoReorderDelay = max(0, FFmpeg.seconds(packet.pointee.pts - packet.pointee.dts, track.stream.pointee.time_base) ?? 0)
        }
        let end = packet.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointee.pts + max(0, packet.pointee.duration) : REEL_AV_NOPTS_VALUE
        let seconds = FFmpeg.seconds(end, track.stream.pointee.time_base)
        let starts = packet.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointee.pts >= 0 || end > 0 : true
        let r = av_interleaved_write_frame(oc, packet)
        try check(r, "Could not write to the new file")
        if starts, track.kind == .video || track.kind == .audio, track.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 { wroteContent = true }
        if track.kind == .video || track.kind == .audio, let seconds, track.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 {
            processedSeconds = max(processedSeconds, min(seconds, plan.duration > 0 ? plan.duration : seconds))
            reportProgress(force: false)
        }
    }

    func reportProgress(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastProgress) > 0.2 else { return }
        lastProgress = now
        onProgress?(ConvertProgress(seconds: processedSeconds, total: plan.duration, wall: max(0.001, now.timeIntervalSince(roundStarted) - (pauseGate?.pausedSeconds ?? 0) + pausedBefore)))
    }

    func check(_ code: Int32, _ context: String) throws {
        guard code < 0 else { return }
        if interrupt.isCancelled || code == REEL_AVERROR_EXIT { throw ConvertError.cancelled }
        throw ConvertError.failed("\(context): \(Self.plainMessage(code))")
    }

    /// What a pure copy will need at least. Matroska and transport streams often state no rate for the picture, so the plan's estimate can be the
    /// sound alone: a copy that keeps the picture and every sound track is then as large as its share of the source. A copy that would fit must not be
    /// refused, so an eighth is taken off (a transport stream shrinks in another container), and half for a part of a video (some parts need far
    /// less than the average).
    private var leastBytesOfCopy: Int64 {
        // The file of a disc holds all its titles, menus and languages: how much of it this title is, is not known.
        if ["DVD-Video", "Blu-ray"].contains(where: info.containerLongName.hasPrefix) { return 0 }
        var bytes = plan.estimatedBytes
        let dropsSome = plan.tracks.contains { track in
            guard track.kind == .video || track.kind == .audio, case .drop = track.action else { return false }
            return true
        }
        if !dropsSome, info.duration > 0, let size = (try? request.source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            bytes = max(bytes, Int64(Double(size) * min(1, plan.duration / info.duration)))
        }
        return bytes - bytes / (plan.trimStart != nil || plan.trimEnd != nil ? 2 : 8)
    }

    static let tooLargeForDisk = "this disk holds files up to 4 GB. Choose another disk, or format it as exFAT."

    static func plainMessage(_ code: Int32) -> String {
        switch -code {
        case EFBIG: return tooLargeForDisk
        case ENOSPC: return "the disk is full."
        case EDQUOT: return "the disk quota is used up."
        case EACCES, EPERM: return "Reel is not allowed to write there."
        case EROFS: return "the disk is read-only."
        case ENOENT: return "a file or folder is missing."
        case EIO: return "the disk reported an error."
        case ENODEV, ENXIO: return "the disk is no longer there."
        default: return FFmpeg.message(for: code)
        }
    }

    // MARK: Main loop

    private func mainLoop(ic: UnsafeMutablePointer<AVFormatContext>) throws {
        var count = 0
        var announcedFirst = false
        var passed = Set<Int>()
        let trimmedCopyOnly = plan.trimStart != nil || plan.trimEnd != nil
        /// Copied pictures: the time of the key picture each track starts with, and the pictures past the end that are still waiting to be needed.
        var firstKey: [Int: Double] = [:]
        var held: [Int: [Packet]] = [:]
        var farPast: [Int: Int] = [:]
        var holes: [Int: SoundHoles] = [:]
        // The copied sound tracks in which a hole was found, and where the first was: what took one track's sound took the others' too, a moment later in the file.
        var holed = Set<Int>(), holedAt = 0.0
        // (Sound alone has no picture to stay with.)
        let looksForHoles = plan.container.isAppleBox && soundHasTimes && order.contains { $0.kind == .video && $0.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 }
        // A copy cut at the end: the newest picture waits for the one after it, so that the last one can be told how long it stands.
        var waiting: [Int: (packet: Packet, time: Double)] = [:]
        var shownUntil: [Int: Double] = [:]
        var sawPastEnd = Set<Int>()
        // Pictures are shown up to 16 frames out of file order: more than a second when there are very few of them.
        let heldSeconds = max(1, 16 / max(info.primaryVideo?.frameRate ?? 25, 1))
        /// Shifts a copied packet onto the new file's clock and writes it.
        func copy(_ pkt: Packet, track: OutTrack, tb: AVRational, time: Double?) throws {
            let pktPtr = pkt.pointer
            let shift = av_rescale_q(Int64((cutStart * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), tb)
            if pktPtr.pointee.pts != REEL_AV_NOPTS_VALUE { pktPtr.pointee.pts -= shift }
            if pktPtr.pointee.dts != REEL_AV_NOPTS_VALUE { pktPtr.pointee.dts -= shift }
            pktPtr.pointee.pos = -1
            // A subtitle that would show past the end of the cut stops at the end.
            if track.kind == .subtitle, let end = cutEnd, let time, time + (FFmpeg.seconds(pktPtr.pointee.duration, tb) ?? 0) > end {
                pktPtr.pointee.duration = max(1, av_rescale_q(Int64(((end - time) * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), tb))
            }
            try emit(pktPtr, base: tb, track: track)
        }
        /// A copied picture of a cut with an end. One that would be shown past it stops there (a still screen's last picture is stored with its whole length).
        func copyPicture(_ pkt: Packet, track: OutTrack, tb: AVRational, end: Double) throws {
            let p = pkt.pointer
            let stamp = p.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointee.pts : p.pointee.dts
            let time = FFmpeg.seconds(stamp, tb) ?? end
            var until = time + (FFmpeg.seconds(p.pointee.duration, tb) ?? 0)
            // (More than a tenth of a second: a film's last picture may end a picture's length after the cut, as before. One past the cut, kept because others
            // are built on it, does not stand there either.)
            let most = max(end, time)
            if until > most + 0.105 {
                p.pointee.duration = max(1, av_rescale_q(Int64(((most - time) * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), tb))
                until = most
            }
            shownUntil[track.inIndex] = max(shownUntil[track.inIndex] ?? 0, until)
            let previous = waiting.updateValue((pkt, time), forKey: track.inIndex)
            if let previous { try copy(previous.packet, track: track, tb: tb, time: nil) }
        }
        // Some files (AVI, some DVDs) give pictures only a decode time: for copied pictures the presentation times are worked out from
        // what follows. Re-encoded ones have the decoder's own.
        let times = PresentationTimes { [tracks] index in
            guard let track = tracks[index], track.kind == .video, track.pipe == nil, index < Int(ic.pointee.nb_streams) else { return nil }
            return PresentationTimes.video(ic.pointee.streams[index])
        }
        while true {
            if interrupt.isCancelled { throw ConvertError.cancelled }
            if let gate = pauseGate, gate.isPaused {
                awake?.release()
                gate.waitWhilePaused { interrupt.isCancelled }
                awake = KeepAwake.shared.hold()
            }
            if interrupt.isCancelled { throw ConvertError.cancelled }
            guard let (pkt, r) = times.next({ readSource(ic) }) else { throw ConvertError.failed("Out of memory.") }
            // libavformat also says "end" when the server of a film in pieces is gone.
            if r < 0, demuxer.pieces?.isLost == true {
                if interrupt.isCancelled { throw ConvertError.cancelled }
                throw ConvertError.failed("The original could not be read any more. The connection to the server was lost.")
            }
            if r == REEL_AVERROR_EOF { break }
            count += 1
            if let fail = simulatedReadFailureAfter, count > fail { throw ConvertError.failed("The original could not be read any more. Is its disk still connected?") }
            if r < 0 {
                if interrupt.isCancelled { throw ConvertError.cancelled }
                throw ConvertError.failed("The original could not be read any more (\(FFmpeg.message(for: r))). Is its disk still connected?")
            }
            if !announcedFirst { announcedFirst = true; stageHook?(.firstPacket) }
            if count == 200 { stageHook?(.midway) }
            let index = Int(pkt.pointer.pointee.stream_index)
            guard tracks[index] != nil || index == guide, !demuxer.leavesOut(pkt) else { continue }
            let tb = ic.pointee.streams[index]!.pointee.time_base
            let time = FFmpeg.seconds(pkt.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? pkt.pointer.pointee.pts : pkt.pointer.pointee.dts, tb)
            if let time, index == guide || tracks[index]?.kind == .video { pictureReadTo = max(pictureReadTo ?? time, time) }
            guard let track = tracks[index] else { continue }
            if !holed.isEmpty, let time, time > holedAt + 5 { throw HolesInCopiedSound(tracks: holed) }
            if let time { readTo = max(readTo ?? time, time + (FFmpeg.seconds(pkt.pointer.pointee.duration, tb) ?? 0)) }
            // Matroska keeps the order in which packets come, and its writer sorts no more than 10 s of them: a picture that waited longer would lie behind
            // the sound it goes with, and a jump to it would lose that sound. (An MP4 has a table for the order.)
            if plan.container.isMatroska, let time {
                for (other, picture) in waiting where other != index && time > picture.time + 5 {
                    waiting[other] = nil
                    if let track = tracks[other] { try copy(picture.packet, track: track, tb: ic.pointee.streams[other]!.pointee.time_base, time: nil) }
                }
            }
            if let pipe = track.pipe {
                // Re-encoded tracks are cut exactly by their filters; stop reading once a track is past the end.
                if let end = cutEnd, let time, time > end + 2, track.kind != .subtitle {
                    passed.insert(index)
                    if allPassed(passed) { break }
                    continue
                }
                try pipe.send(pkt.pointer)
                continue
            }
            // Copied track.
            if trimmedCopyOnly, track.kind == .video, track.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 {
                guard let time else { continue }
                // Pictures of an open group that are shown before the key picture the cut starts with are built on pictures the cut does not have.
                if plan.trimStart != nil {
                    if let key = firstKey[index] { if time < key - 0.0005 { continue } }
                    else if pkt.pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 { firstKey[index] = time }
                }
                if let end = cutEnd {
                    // A picture past the end is kept back: it is written only if a picture before the end follows it in the file, which is then
                    // built on it (B-pictures).
                    if time >= end {
                        sawPastEnd.insert(index)
                        if time < end + heldSeconds, (held[index]?.count ?? 0) < 64 { held[index, default: []].append(pkt); continue }
                        // One wild time does not end the picture: only a run of them far past the end does.
                        farPast[index, default: 0] += 1
                        if farPast[index, default: 0] >= 8 {
                            held[index] = nil
                            passed.insert(index)
                            if allPassed(passed) { break }
                        }
                        continue
                    }
                    farPast[index] = nil
                    passed.remove(index)
                    for earlier in held[index] ?? [] { try copyPicture(earlier, track: track, tb: tb, end: end) }
                    held[index] = nil
                    try copyPicture(pkt, track: track, tb: tb, end: end)
                    continue
                }
                try copy(pkt, track: track, tb: tb, time: time)
                continue
            }
            if trimmedCopyOnly, let time {
                if let end = cutEnd, time >= end {
                    if !track.finished { track.finished = true; passed.insert(index) }
                    if allPassed(passed) { break }
                    continue
                }
                if time < cutStart - 0.0005, track.kind != .video {
                    // Sound and subtitles before the first kept key frame. A line of text that is still on screen there is kept from there on.
                    guard keepRest(of: pkt.pointer, startingAt: time, track: track, tb: tb) else { continue }
                    try copy(pkt, track: track, tb: tb, time: cutStart)
                    continue
                }
            }
            if looksForHoles, track.kind == .audio, !holed.contains(index), let par = track.stream.pointee.codecpar,
               Self.hasHole(&holes[index, default: SoundHoles()], pkt.pointer, par, time: time, picture: pictureReadTo) {
                if holed.isEmpty { holedAt = time ?? 0 }
                holed.insert(index)
            }
            try copy(pkt, track: track, tb: tb, time: time)
        }
        if !holed.isEmpty { throw HolesInCopiedSound(tracks: holed) }
        // The last picture of each copied track. Where a later one was read, it stood on screen until then, so it stays up to the cut (a Matroska file
        // states no such length).
        for (index, last) in waiting.sorted(by: { $0.key < $1.key }) {
            guard let track = tracks[index], let end = cutEnd else { continue }
            let tb = ic.pointee.streams[index]!.pointee.time_base
            if sawPastEnd.contains(index), (shownUntil[index] ?? end) < end - 0.105 {
                last.packet.pointer.pointee.duration = max(1, av_rescale_q(Int64(((end - last.time) * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), tb))
            }
            try copy(last.packet, track: track, tb: tb, time: nil)
        }
    }

    /// A copied line of text that begins before the cut and ends in it: it now begins with the cut. False when nothing of it is left (or it is no text).
    private func keepRest(of packet: UnsafeMutablePointer<AVPacket>, startingAt time: Double, track: OutTrack, tb: AVRational) -> Bool {
        guard track.kind == .subtitle, let codec = avcodec_descriptor_get(track.stream.pointee.codecpar.pointee.codec_id), codec.pointee.props & AV_CODEC_PROP_TEXT_SUB != 0,
              let length = FFmpeg.seconds(packet.pointee.duration, tb), time + length > cutStart + 0.0005 else { return false }
        let start = av_rescale_q(Int64((cutStart * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), tb)
        packet.pointee.duration -= start - (packet.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointee.pts : packet.pointee.dts)
        packet.pointee.pts = start
        packet.pointee.dts = start
        return packet.pointee.duration > 0
    }

    /// The next packet of the source and FFmpeg's result code. A disc title is read through the disc reader, which puts its clips and
    /// VOBs on one timeline and drops the placeholder packets; a file is read as it is.
    private func readSource(_ ic: UnsafeMutablePointer<AVFormatContext>) -> (Packet, Int32)? {
        // (A chain of songs goes through the reader too: it carries each song's clock on from the one before.)
        if demuxer.disc != nil || demuxer.isChainedAudioOgg {
            switch demuxer.readPacket() {
            case .packet(let packet): return (packet, 0)
            case .endOfStream: return Packet().map { ($0, REEL_AVERROR_EOF) }
            case .failure(let code): return Packet().map { ($0, code) }
            }
        }
        guard let packet = Packet() else { return nil }
        var code = av_read_frame(ic, packet.pointer)
        // (The picture still comes when only the sound's pieces are missing.)
        if code >= 0, demuxer.pieces?.hasStopped == true { av_packet_unref(packet.pointer); code = Demuxer.connectionGaveUp }
        // Here, not later: with the clock jumps gone, the times worked out from the packets that follow are right across a join too.
        if code >= 0 {
            Demuxer.limitTimes(packet.pointer, demuxer.timeBase(packet.streamIndex))
            demuxer.moveOntoTimeline(packet)
        }
        return (packet, code)
    }

    private func allPassed(_ passed: Set<Int>) -> Bool {
        order.allSatisfy { $0.kind == .subtitle || $0.kind == .attachment || $0.stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 || passed.contains($0.inIndex) }
    }
}

let REEL_AVERROR_EXIT: Int32 = -0x5449_5845 // AVERROR_EXIT: FFERRTAG('E','X','I','T')
