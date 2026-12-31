import CFFmpeg
import Foundation

/// What Reel will not record.
enum ProtectionCheck {
    static let message = "This stream is copy-protected, so Reel cannot record it."

    /// Encryption that needs a license: FairPlay and common-encryption (CENC) tracks. Looks at the opened streams.
    static func protectedReason(in ctx: UnsafeMutablePointer<AVFormatContext>) -> String? {
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let s = ctx.pointee.streams[i] else { continue }
            let par = s.pointee.codecpar!
            if av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, AV_PKT_DATA_ENCRYPTION_INIT_INFO) != nil { return message }
            let tag = ConvertVerify.fourCC(par.pointee.codec_tag)
            if tag == "encv" || tag == "enca" || tag == "enct" { return message }
        }
        return nil
    }

    /// An HLS playlist that names FairPlay or sample-level encryption. Plain AES-128 with a downloadable key is ordinary encryption (the
    /// player itself needs the key), not copy protection.
    static func playlistIsProtected(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("com.apple.streamingkeydelivery") || t.contains("skd://") || t.contains("method=sample-aes") || t.contains("com.microsoft.playready")
            || t.contains("com.widevine") || t.contains("urn:uuid:edef8ba9")
    }

    /// Fetches a playlist (at most 1 MB, 10 s) from the same address the player already loaded and applies `playlistIsProtected`.
    /// Anything that is not an HLS address returns false without touching the network.
    static func remotePlaylistIsProtected(_ url: URL) async -> Bool {
        guard !url.isFileURL, url.pathExtension.lowercased().hasPrefix("m3u"), url.scheme?.hasPrefix("http") == true else { return false }
        // Read the first 1 MB only (a server may ignore the Range and send more, or never end) and with the saved login.
        func read(_ address: URL) async -> String? {
            guard let data = try? await StreamResolver.fetch(address, maxBytes: 1 << 20, timeout: 10, extraHeaders: ["Range": "bytes=0-1048575"], truncates: true) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        guard let text = await read(url) else { return false }
        if playlistIsProtected(text) { return true }
        // A master playlist points at media playlists: look at the first one too.
        if let line = text.split(separator: "\n").first(where: { !$0.hasPrefix("#") && !$0.isEmpty }), let child = URL(string: String(line), relativeTo: url)?.absoluteURL,
           child.pathExtension.lowercased().hasPrefix("m3u"), child != url {
            if let second = await read(child) { return playlistIsProtected(second) }
        }
        return false
    }
}

/// Copies what arrives from a live source into a file, packet for packet, from the moment it starts until it is stopped (or the stream
/// ends). Nothing is decoded or re-encoded. Timestamps are kept continuous across the jumps live sources make.
final class LiveRecorder: @unchecked Sendable {
    /// How often what FFmpeg holds back is handed to the drive.
    nonisolated(unsafe) static var flushEvery: TimeInterval = 2
    /// Tests only: called before that (a drive that needs long for a write is stood in for here).
    nonisolated(unsafe) static var beforeFlush: (@Sendable () -> Void)?

    struct Summary: Sendable {
        var url: URL
        var bytes: Int64
        var seconds: Double
        var reconnects: Int
        var discontinuities: Int
        /// Every file written (one unless the recording is cut into parts), and why it ended on its own (nil: stopped by the owner or the stream ended).
        var parts: [URL] = []
        var stoppedBecause: String?
    }

    let source: URL
    private let destinationFolder: URL
    private let baseName: String
    private let preferred: String
    private let interrupt = IOInterruptToken()
    private let lock = NSLock()
    private var stopRequested = false
    private var thread: Thread?
    private(set) var outputURL: URL?
    private let finished = DispatchSemaphore(value: 0)
    private var summary: Result<Summary, Error>?
    /// Packets written so far (for the indicator and tests).
    private(set) var packetsWritten = 0
    private(set) var discontinuities = 0
    private(set) var reconnects = 0
    private var startedAt = Date()
    /// The program or quality the window showed when Record was pressed; nil keeps the one a player starts in, or the best. The others are left out.
    var shownProgram: ShownProgram?
    var maximumReconnects = 5
    /// How long a live source that ended (which is how a lost HTTP connection looks) is tried again before the recording gives up on it.
    var endRetrySeconds: TimeInterval = 120
    /// How often a broadcast's list is asked again while it brings nothing new before FFmpeg calls it the end (its own figure is 1000).
    var holdReloads: Int64 = 60
    static let onlyOneReader = "This stream can be read only once on this Mac. Close its window, then use Record in Background."
    static let lostMessage = "The stream ended, or the connection to it was lost."
    static let missingMessage = "Parts of the stream could not be loaded."
    /// What a message about an early end says about the file: a recorder that only listened has written none.
    private var whatIsKept: String { packetsWritten > 0 ? "What arrived before is saved." : "Nothing was recorded." }
    /// How far behind the last recorded packet something sent again can be, and how long it is waited out.
    static let replayWindowMicro: Int64 = 120_000_000
    static let replayPatience: TimeInterval = 30
    /// Ends the recording on its own after this many seconds / bytes of what was written (nil: no limit).
    var stopAfterSeconds: Double?
    var stopAfterBytes: Int64?
    /// Starts a new file about every this many seconds, at the next picture that can start a file (nil: one file).
    var segmentSeconds: Double?
    /// Pre-roll: with a value above 0 the recorder reads the source but writes nothing until `beginRecording()`; it keeps the last `preRollSeconds` of packets
    /// in memory (at most `preRollMaxBytes`, 256 MB by default; the oldest go first) and writes them first. Nothing is decoded or re-encoded.
    var preRollSeconds: Double = 0
    var preRollMaxBytes: Int64 = 256 << 20
    /// Test and diagnostic hook: start writing once the source's own clock has run this many seconds (a file is read faster than real time).
    var beginAfterSourceSeconds: Double?
    /// Test hook: the read after this many packets (counted over all connections) fails once with an input error, as an RTSP, RTMP or UDP time-out
    /// does. Loopback HTTP cannot produce one: FFmpeg turns a lost HTTP connection into an ordinary end.
    var simulatedReadFailuresAfter: [Int] = []
    /// Test hook: the largest file the folder's disk holds (FAT32: 4 GB). A recording goes on in a new part shortly before it.
    var largestFileOverride: Int64?
    private var packetsRead = 0
    private(set) var keptAtCommit: Double = 0
    private var committed = false
    /// True while it only keeps the last stretch in memory and has written nothing.
    var isListening: Bool { lock.lock(); defer { lock.unlock() }; return preRollSeconds > 0 && !committed }
    private(set) var bufferedSeconds = 0.0
    private(set) var bufferedBytes: Int64 = 0
    private(set) var peakBufferedBytes: Int64 = 0
    private(set) var parts: [URL] = []
    private(set) var stoppedBecause: String?
    /// The source turned out not to be recordable: nothing of it is left behind.
    private var refused = false
    /// Called once on the thread that did the work, when the file is closed (or could not be made).
    var onFinished: (@Sendable (Result<Summary, Error>) -> Void)?
    /// Called once the source is open and the file is started (or with the failure).
    var onStarted: (@Sendable (Error?) -> Void)?

    init(source: URL, folder: URL, baseName: String, container: String = "auto") {
        self.source = source
        self.destinationFolder = folder
        self.baseName = baseName
        self.preferred = container
    }

    func start() {
        let t = Thread { [self] in run() }
        t.name = "reel.record"
        t.qualityOfService = QualityOfService.userInitiated
        t.stackSize = 8 << 20
        thread = t
        t.start()
    }

    /// Ends the listening: the kept stretch is written, then everything that arrives.
    func beginRecording() { lock.lock(); committed = true; lock.unlock() }

    /// Asks the recording to end without waiting; `onFinished` fires when the file is closed.
    func requestStop() {
        lock.lock(); stopRequested = true; lock.unlock()
        interrupt.cancel()
    }

    /// Waits for a recording that ends by itself (a file, or a stream that stops).
    func waitUntilFinished(timeout: TimeInterval = 15) -> Result<Summary, Error>? {
        _ = finished.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return summary
    }

    /// Stops and waits (at most `timeout` s) for the file to be closed.
    @discardableResult
    func stop(timeout: TimeInterval = 15) -> Result<Summary, Error>? {
        lock.lock(); stopRequested = true; lock.unlock()
        interrupt.cancel()
        _ = finished.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return summary
    }

    private var stopping: Bool { lock.lock(); defer { lock.unlock() }; return stopRequested }

    // MARK: Work

    private func run() {
        let awake = KeepAwake.shared.hold()
        defer { awake.release() }
        startedAt = Date()
        var written: URL?
        let result: Result<Summary, Error>
        do {
            written = try record()
            let bytes = (try? written!.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let total = parts.isEmpty ? bytes : parts.reduce(Int64(0)) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0) }
            result = .success(Summary(url: parts.first ?? written!, bytes: total, seconds: Date().timeIntervalSince(startedAt), reconnects: reconnects, discontinuities: discontinuities,
                                      parts: parts.isEmpty ? [written!] : parts, stoppedBecause: stoppedBecause))
        } catch {
            // A recording that never got going leaves nothing behind; one that stopped on an error keeps what it has.
            if packetsWritten == 0 || refused, let written = outputURL ?? written { try? FileManager.default.removeItem(at: written) }
            result = .failure(error)
        }
        lock.lock(); summary = result; lock.unlock()
        awake.release()
        onFinished?(result)
        finished.signal()
    }

    /// A reconnected stream may be written into the same file only when every recorded track is still the same kind of track with the same
    /// codec (and, for sound, the same layout); anything else would put pictures or sound into a track whose header describes something else.
    static func tracksMatch(_ old: UnsafeMutablePointer<AVFormatContext>, _ new: UnsafeMutablePointer<AVFormatContext>, inputs: [Int]) -> Bool {
        guard old.pointee.nb_streams == new.pointee.nb_streams else { return false }
        for i in inputs {
            guard let a = old.pointee.streams[i]?.pointee.codecpar, let b = new.pointee.streams[i]?.pointee.codecpar else { return false }
            if a.pointee.codec_type != b.pointee.codec_type || a.pointee.codec_id != b.pointee.codec_id { return false }
            if a.pointee.codec_type == AVMEDIA_TYPE_AUDIO, a.pointee.sample_rate != b.pointee.sample_rate || a.pointee.ch_layout.nb_channels != b.pointee.ch_layout.nb_channels { return false }
        }
        return true
    }

    static let formatChanged = "The stream changed its format, so the recording went on in a new part."

    /// The codec a track is written as. MPEG audio's three layers are told apart late by the reader and share one.
    private static func formatKey(_ par: UnsafeMutablePointer<AVCodecParameters>) -> UInt32 {
        let id = par.pointee.codec_id
        return id == AV_CODEC_ID_MP1 || id == AV_CODEC_ID_MP3 ? AV_CODEC_ID_MP2.rawValue : id.rawValue
    }

    /// How long one packet of sound plays. An ADTS (AAC) header says it itself; the settings may not know the rate yet.
    private static func soundSeconds(of p: UnsafeMutablePointer<AVPacket>, _ par: UnsafeMutablePointer<AVCodecParameters>) -> Double {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        if par.pointee.codec_id == AV_CODEC_ID_AAC, p.pointee.size >= 7, let d = p.pointee.data, d[0] == 0xFF, d[1] & 0xF6 == 0xF0, Int((d[2] >> 2) & 0x0F) < rates.count {
            return 1024 * Double(Int(d[6] & 3) + 1) / rates[Int((d[2] >> 2) & 0x0F)]
        }
        let rate = par.pointee.sample_rate > 0 ? Double(par.pointee.sample_rate) : 48000
        return Double(par.pointee.frame_size > 0 ? par.pointee.frame_size : 1024) / rate
    }

    /// The numbers of the programs that name stream `index` at this moment (a transport stream).
    private static func programs(naming index: Int, in ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        guard let list = ctx.pointee.programs else { return [] }
        var out: [Int] = []
        for i in 0..<Int(ctx.pointee.nb_programs) {
            guard let p = list[i], let members = p.pointee.stream_index else { continue }
            if (0..<Int(p.pointee.nb_stream_indexes)).contains(where: { Int(members[$0]) == index }) { out.append(Int(p.pointee.program_num)) }
        }
        return out
    }

    private func openSource() throws -> Demuxer {
        let demuxer: Demuxer
        do { demuxer = try Demuxer(url: source, interrupt: interrupt, sharesNetworkSession: false) } catch {
            // Sent straight to this Mac (not multicast), such a stream has room for one reader, and the window that plays it is that one.
            if ["udp", "rtp"].contains(source.scheme?.lowercased() ?? ""), error.localizedDescription.contains(String(cString: strerror(EADDRINUSE))) {
                throw ConvertError.failed(Self.onlyOneReader)
            }
            throw error
        }
        // A list left standing by a broadcast that stopped is opened again to see whether it goes on; that must not take FFmpeg's 1000 asks.
        if let priv = demuxer.context.pointee.priv_data, demuxer.context.pointee.iformat.map({ String(cString: $0.pointee.name) }) == "hls" {
            av_opt_set_int(priv, "m3u8_hold_counters", holdReloads, 0)
        }
        if let why = ProtectionCheck.protectedReason(in: demuxer.context) { throw ConvertError.cannot(why) }
        return demuxer
    }

    private func record() throws -> URL {
        let connectionGovernor = ReconnectGovernor()
        var demuxer: Demuxer
        do { demuxer = try openSource() } catch {
            onStarted?(error)
            if stopping { throw ConvertError.cancelled }
            throw error
        }
        let ic = demuxer.context
        // Streams worth keeping: picture, sound, subtitles (data tracks and attachments are left).
        var map: [Int: Int] = [:]
        var inputs: [Int] = []
        // Only one program of a broadcast, or one quality of a list: chosen here, so that a change in the window does not change this recording.
        // A broadcast goes by its program number: which streams that program has is asked for each time, for it can change at any moment.
        let opening = MediaProbe.info(from: ic, url: source)
        var elsewhere = opening.streamsOfOtherPrograms(shownProgram)
        let chosenNumber = opening.program(shownProgram)?.number
        /// Whether stream `index` belongs only to something else.
        func isElsewhere(_ index: Int) -> Bool {
            guard let chosenNumber else { return elsewhere.contains(index) }
            let named = Self.programs(naming: index, in: demuxer.context)
            if named.contains(chosenNumber) { return false }
            return !named.isEmpty || elsewhere.contains(index)
        }
        /// Fetches only what is recorded: the other qualities of a list are not downloaded. A broadcast arrives whole anyway, and every stream is
        /// read, or a program that goes over to another one's streams would not be heard from again.
        func leaveOutOthers(_ source: Demuxer) {
            guard chosenNumber == nil, !elsewhere.isEmpty else { return }
            source.setActiveStreams(Set((0..<Int(source.context.pointee.nb_streams)).filter { !elsewhere.contains($0) }))
        }
        for i in 0..<Int(ic.pointee.nb_streams) {
            guard !elsewhere.contains(i), let s = ic.pointee.streams[i] else { continue }
            let type = s.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO || type == AVMEDIA_TYPE_SUBTITLE {
                if s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { continue }
                map[i] = inputs.count
                inputs.append(i)
            }
        }
        guard !inputs.isEmpty else { onStarted?(ConvertError.failed("There is nothing to record in this stream.")); throw ConvertError.failed("There is nothing to record in this stream.") }

        // File type: transport streams stay transport streams (what broadcast tools and VLC write); everything else goes into Matroska.
        let formatName = ic.pointee.iformat.map { String(cString: $0.pointee.name) } ?? ""
        var container = preferred
        let transportSource = formatName.contains("mpegts") || formatName.contains("hls")
        if container == "auto" { container = transportSource || formatName.contains("rtp") ? "ts" : "mkv" }
        // Codecs a transport stream cannot carry: use Matroska instead.
        let unsuitable: Set<AVCodecID> = [AV_CODEC_ID_VP9, AV_CODEC_ID_VP8, AV_CODEC_ID_OPUS, AV_CODEC_ID_VORBIS, AV_CODEC_ID_FLAC, AV_CODEC_ID_AV1]
        /// Every track's settings as its packets were read, and which of them the next file's header gets.
        var formats: [TrackFormat] = []
        var latest: [Int: Int] = [:]
        var current: [Int: Int] = [:]
        var written: [Int: Int] = [:]
        /// Times the recording went on in a new part because the program changed tracks or codec.
        var changes = 0
        /// The number of the current settings of stream `index` (a new one when the server has changed its codec in place).
        func format(of index: Int) -> Int? {
            guard index >= 0, index < Int(demuxer.context.pointee.nb_streams), let s = demuxer.context.pointee.streams[index] else { return nil }
            let key = Self.formatKey(s.pointee.codecpar)
            if let known = latest[index], formats[known].key == key { return known }
            guard let made = TrackFormat(s, key: key, changed: latest[index] != nil) else { return nil }
            formats.append(made)
            latest[index] = formats.count - 1
            return formats.count - 1
        }
        for i in inputs { current[i] = format(of: i) }
        let segmented = (segmentSeconds ?? 0) > 0
        // (A disk that states 0 states no limit.)
        let largestFile = (largestFileOverride ?? (try? destinationFolder.resourceValues(forKeys: [.volumeMaximumFileSizeKey]))?.volumeMaximumFileSize.map(Int64.init)).flatMap { $0 > 0 ? $0 : nil }
        /// Where the next part starts on such a disk: 256 MB before the limit, to leave room for the wait for a key picture and the file's end.
        let fullAt = largestFile.map { $0 - min(256 << 20, $0 / 8) }
        var partNumber = 0
        var oc: UnsafeMutablePointer<AVFormatContext>!
        /// A trailer is written only into a file that got its header (writing one without crashes FFmpeg).
        var headerWritten = false
        var closedBytes: Int64 = 0
        defer {
            if let oc {
                if let pb = oc.pointee.pb { _ = pb; avio_closep(&oc.pointee.pb) }
                avformat_free_context(oc)
            }
        }
        var startingInputs = inputs
        /// Opens the next file (the only one, or the next part), with the same tracks, and writes its header.
        func openOutput() throws {
            partNumber += 1
            // Written under its own name from the start (a recording is useful even when the app stops mid-way); the name is final.
            var tracks = try inputs.map { i -> TrackFormat in
                guard let id = current[i] else { throw ConvertError.failed("Could not create the recording.") }
                return formats[id]
            }
            // A part made after a change stays a transport stream when the source is one (its new tracks do not say their sizes up front).
            var kind = container
            if changes > 0, transportSource { kind = "ts" }
            if kind == "ts", tracks.contains(where: { unsuitable.contains($0.parameters.pointee.codec_id) }) { kind = "mkv" }
            // Subtitles Matroska has no place for (teletext, closed captions as a track) are left out: they must not stop the recording.
            func isRefused(_ track: TrackFormat) -> Bool {
                kind != "ts" && track.parameters.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE && !ContainerFit.matroskaHolds(track.parameters.pointee.codec_id)
            }
            let refused = Set(zip(inputs, tracks).filter { isRefused($1) }.map(\.0))
            if !refused.isEmpty, refused.count < inputs.count {
                tracks.removeAll(where: isRefused)
                inputs.removeAll(where: refused.contains)
                startingInputs.removeAll(where: refused.contains)
                map = Dictionary(uniqueKeysWithValues: inputs.enumerated().map { ($1, $0) })
            }
            let name = segmented ? String(format: "%@ part %02d", baseName, partNumber) : partNumber > 1 ? String(format: "%@ part %02d", baseName, partNumber) : baseName
            let final = ConvertNaming.uniqueURL(in: destinationFolder, base: name, ext: kind == "ts" ? "ts" : "mkv")
            outputURL = final
            var out: UnsafeMutablePointer<AVFormatContext>?
            try FFmpeg.check(avformat_alloc_output_context2(&out, nil, kind == "ts" ? "mpegts" : "matroska", final.path), "Could not create the recording")
            guard let next = out else { throw ConvertError.failed("Could not create the recording.") }
            oc = next
            headerWritten = false
            var created = false
            do {
            for track in tracks {
                guard let dst = avformat_new_stream(next, nil) else { throw ConvertError.failed("Out of memory.") }
                try FFmpeg.check(avcodec_parameters_copy(dst.pointee.codecpar, track.parameters), "Could not copy a track's settings")
                dst.pointee.codecpar.pointee.codec_tag = 0
                if dst.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                    if dst.pointee.codecpar.pointee.sample_rate <= 0 { dst.pointee.codecpar.pointee.sample_rate = 48000 }
                    if dst.pointee.codecpar.pointee.ch_layout.nb_channels <= 0 { av_channel_layout_default(&dst.pointee.codecpar.pointee.ch_layout, 2) }
                }
                dst.pointee.time_base = track.timeBase
                _ = av_dict_copy(&dst.pointee.metadata, track.metadata, 0)
                dst.pointee.disposition = track.disposition
            }
            written = current
            try FFmpeg.check(avio_open(&next.pointee.pb, final.path, AVIO_FLAG_WRITE), "Reel cannot write into \(destinationFolder.lastPathComponent)")
            created = true
            try FFmpeg.check(avformat_write_header(next, nil), "Could not start the recording")
            headerWritten = true
            parts.append(final)
            } catch {
                if next.pointee.pb != nil { avio_closep(&next.pointee.pb) }
                avformat_free_context(next)
                oc = nil
                if created { try? FileManager.default.removeItem(at: final) }
                guard let last = parts.last else { throw error }
                outputURL = last
                let why = error.localizedDescription
                throw ConvertError.failed("Could not start a new part of the recording. \(why)\(why.hasSuffix(".") ? "" : ".") What arrived before is saved.")
            }
        }
        /// Closes the current file: the trailer, the bytes counted, the handle released.
        func closeOutput() throws {
            guard let current = oc else { return }
            closedBytes += current.pointee.pb.map { avio_tell($0) } ?? 0
            let t = headerWritten ? av_write_trailer(current) : 0
            if let pb = current.pointee.pb { _ = pb; avio_closep(&current.pointee.pb) }
            avformat_free_context(current)
            oc = nil
            if t < 0 { throw ConvertError.failed("Could not finish the recording: \(MediaConverter.plainMessage(t))") }
        }
        var opened = false
        func ensureOpen() throws { if !opened { opened = true; try openOutput() } }
        var segmentStartMicro: Int64 = 0
        /// Set when a part starts after a change, so that its clock starts at its first packet.
        var restartClock = false
        /// Packets of picture or sound tracks that are not being written, kept until it is clear whether the program moved to them.
        var held: [UnsafeMutablePointer<AVPacket>] = []
        defer { for h in held { var p: UnsafeMutablePointer<AVPacket>? = h; av_packet_free(&p) } }
        /// Recorded packets in a row, per kind: a few of them mean the other tracks were only extra ones.
        var calm: [Int32: Int] = [:]
        let recordedKinds = Set(inputs.map { ic.pointee.streams[$0]!.pointee.codecpar.pointee.codec_type.rawValue })
        onStarted?(nil)
        if chosenNumber == nil { demuxer.setActiveStreams(Set(inputs)) }

        var state = Continuity(streamCount: inputs.count)
        var failures = 0
        var wroteTrailer = false
        var flushed = ProcessInfo.processInfo.systemUptime
        defer { if !wroteTrailer, headerWritten, let oc { av_write_trailer(oc) } }
        let hasVideo = inputs.contains { ic.pointee.streams[$0]?.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO }
        /// Writes one packet (the source's timestamps onto the continuous timeline, parts, limits). True when the recording should end.
        func write(_ p0: UnsafeMutablePointer<AVPacket>) throws -> Bool {
        let index = Int(p0.pointee.stream_index)
        let id = Int(bitPattern: p0.pointee.opaque) - 1
        guard let outIndex = map[index], id >= 0, id < formats.count else { return false }
        let p = p0
        let inBase = formats[id].timeBase
        // Timestamps: onto one continuous timeline starting at 0 across all tracks.
        let noPts = REEL_AV_NOPTS_VALUE
        let basis = p.pointee.dts != noPts ? p.pointee.dts : p.pointee.pts
        guard basis != noPts else { return false }
        let micro = av_rescale_q(basis, inBase, AVRational(num: 1, den: 1_000_000))
        let shift = state.shift(forMicroseconds: micro, stream: outIndex)
        if state.jumped { discontinuities += 1 }
        if restartClock {
            restartClock = false
            segmentStartMicro = micro - shift
        }
        // A new part starts on a picture that can start a file (any packet when there is no picture), once the part is long enough.
        let full = fullAt.map { limit in (oc.pointee.pb.map { avio_tell($0) } ?? 0) >= limit } ?? false
        if segmented || full {
            let isStart = hasVideo ? (formats[id].parameters.pointee.codec_type == AVMEDIA_TYPE_VIDEO && p0.pointee.flags & AV_PKT_FLAG_KEY != 0) : true
            let longEnough = segmented && micro - shift - segmentStartMicro >= Int64((segmentSeconds ?? 0) * 1_000_000)
            if isStart, longEnough || full, packetsWritten > 0 {
                try closeOutput()
                try openOutput()
                segmentStartMicro = micro - shift
                for n in 0..<state.lastDTS.count { state.lastDTS[n] = Int64.min }
            }
        }
        let dst = oc.pointee.streams[outIndex]!
        let shiftTicks = av_rescale_q(shift, AVRational(num: 1, den: 1_000_000), inBase)
        if p.pointee.pts != noPts { p.pointee.pts -= shiftTicks }
        if p.pointee.dts != noPts { p.pointee.dts -= shiftTicks }
        // Some sources (a DVD's MPEG-2 video) stamp only the decode time on some pictures; Matroska refuses a packet without a presentation time.
        if p.pointee.pts == noPts, p.pointee.dts != noPts { p.pointee.pts = p.pointee.dts }
        p.pointee.pos = -1
        p.pointee.stream_index = Int32(outIndex)
        av_packet_rescale_ts(p, inBase, dst.pointee.time_base)
        if segmentStartMicro > 0 {
            let back = av_rescale_q(segmentStartMicro, AVRational(num: 1, den: 1_000_000), dst.pointee.time_base)
            if p.pointee.pts != noPts { p.pointee.pts -= back }
            if p.pointee.dts != noPts { p.pointee.dts -= back }
        }
        if p.pointee.dts != noPts, state.lastDTS[outIndex] != Int64.min, p.pointee.dts <= state.lastDTS[outIndex] {
            let fixed = state.lastDTS[outIndex] + 1
            if p.pointee.pts != noPts, p.pointee.pts < fixed { p.pointee.pts = fixed }
            p.pointee.dts = fixed
        }
        if p.pointee.dts != noPts { state.lastDTS[outIndex] = p.pointee.dts }
        var w = av_interleaved_write_frame(oc, p)
        // What FFmpeg holds back (256 KB, or a Matroska block of 5 s: 16 s of a radio station) is lost when the app ends unexpectedly.
        if w >= 0, ProcessInfo.processInfo.systemUptime - flushed >= Self.flushEvery {
            flushed = ProcessInfo.processInfo.systemUptime
            w = av_write_frame(oc, nil)
            if w >= 0, let pb = oc.pointee.pb {
                Self.beforeFlush?()
                avio_flush(pb)
                w = min(0, pb.pointee.error)
            }
        }
        if w < 0 {
            let why = MediaConverter.plainMessage(w)
            throw ConvertError.failed("Could not write the recording: \(why)\(why.hasSuffix(".") ? "" : ".") \(whatIsKept)")
        }
        packetsWritten += 1
        // Limits set before the recording started: the time written so far (the stream's own clock), and the bytes written to every part.
        if let limit = stopAfterSeconds, limit > 0, micro - shift >= Int64(limit * 1_000_000) {
            stoppedBecause = String(format: "It reached the time limit you set (%@).", TimeFormatting.clock(limit))
            return true
        }
        if let limit = stopAfterBytes, limit > 0, closedBytes + (oc.pointee.pb.map { avio_tell($0) } ?? 0) >= limit {
            stoppedBecause = "It reached the size limit you set (\(ConvertEstimate.describe(bytes: limit)))."
            return true
        }
    
            return false
        }
        func free(_ packet: UnsafeMutablePointer<AVPacket>) { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }
        /// Closes the file and goes on in a new part with the tracks and settings now in `inputs` and `current`.
        func startPart() throws {
            map = Dictionary(uniqueKeysWithValues: inputs.enumerated().map { ($1, $0) })
            state.lastDTS = Array(repeating: Int64.min, count: inputs.count)
            guard opened else { return }
            changes += 1
            try closeOutput()
            try openOutput()
            restartClock = true
        }
        /// FFmpeg hands over the last picture or two from before an ad only when the program returns: left in, the new part would begin with them
        /// and then a hole as long as the ad.
        func dropStalePictures() {
            var first: [Int32: [(at: Int, micro: Int64)]] = [:]
            var settled: Set<Int32> = []
            var stale: [Int] = []
            for (at, h) in held.enumerated() {
                let format = formats[Int(bitPattern: h.pointee.opaque) - 1]
                let index = h.pointee.stream_index
                let basis = h.pointee.dts != REEL_AV_NOPTS_VALUE ? h.pointee.dts : h.pointee.pts
                guard format.parameters.pointee.codec_type == AVMEDIA_TYPE_VIDEO, !settled.contains(index), basis != REEL_AV_NOPTS_VALUE else { continue }
                let micro = av_rescale_q(basis, format.timeBase, AVRational(num: 1, den: 1_000_000))
                if let before = first[index]?.last, abs(micro - before.micro) > 1_000_000 {
                    stale += first[index]!.map(\.at)
                    settled.insert(index)
                }
                first[index, default: []].append((at, micro))
                if first[index]!.count > 4 { settled.insert(index) }
            }
            for at in stale.sorted(by: >) { free(held.remove(at: at)) }
        }
        /// The last few packets of a second language or picture that ended just before the program moved: that track does not come along.
        func dropEndedTracks() {
            var first: [Int32: Int] = [:], last: [Int32: Int] = [:], count: [Int32: Int] = [:], kind: [Int32: AVMediaType] = [:]
            for (at, h) in held.enumerated() {
                let index = h.pointee.stream_index
                if first[index] == nil { first[index] = at }
                last[index] = at
                count[index, default: 0] += 1
                kind[index] = formats[Int(bitPattern: h.pointee.opaque) - 1].parameters.pointee.codec_type
            }
            let ended = Set(last.keys.filter { i in
                count[i]! <= (kind[i] == AVMEDIA_TYPE_VIDEO ? 5 : 40) && first.contains { $0.key != i && kind[$0.key] == kind[i] && $0.value > last[i]! }
            })
            guard !ended.isEmpty else { return }
            held.removeAll { h in
                guard ended.contains(h.pointee.stream_index) else { return false }
                free(h)
                return true
            }
        }
        /// The program moved to tracks with other numbers (an ad, a regional stretch, and back): the kinds that arrived there are recorded from
        /// there, beginning with everything kept from them.
        func moveToHeldTracks() throws -> Bool {
            dropEndedTracks()
            let moved = Set(held.map { formats[Int(bitPattern: $0.pointee.opaque) - 1].parameters.pointee.codec_type.rawValue })
            var next = inputs.filter { i in current[i].map { !moved.contains(formats[$0].parameters.pointee.codec_type.rawValue) } ?? false }
            for h in held {
                let index = Int(h.pointee.stream_index)
                if !next.contains(index) { next.append(index); current[index] = Int(bitPattern: h.pointee.opaque) - 1 }
            }
            inputs = next.sorted()
            dropStalePictures()
            try startPart()
            try ensureOpen()
            var stop = false
            for h in held where !stop { stop = try write(h) }
            for h in held { free(h) }
            held.removeAll()
            return stop
        }
        /// When the last recorded packet of each kind was, on the source's clock.
        var lastRecorded: [Int32: Int64] = [:]
        func time(of p: UnsafeMutablePointer<AVPacket>) -> Int64? {
            let basis = p.pointee.dts != REEL_AV_NOPTS_VALUE ? p.pointee.dts : p.pointee.pts
            let id = Int(bitPattern: p.pointee.opaque) - 1
            guard basis != REEL_AV_NOPTS_VALUE, id >= 0, id < formats.count else { return nil }
            return av_rescale_q(basis, formats[id].timeBase, AVRational(num: 1, den: 1_000_000))
        }
        /// At the end: whether the strangers still held are where the program went. The tail of a second track runs only a moment past the
        /// last recorded packet; a program that moved has left the recorded tracks a second or more behind.
        func programMoved() -> Bool {
            held.contains { h in
                let kind = formats[Int(bitPattern: h.pointee.opaque) - 1].parameters.pointee.codec_type.rawValue
                guard let at = time(of: h), let last = lastRecorded[kind] else { return false }
                return abs(at - last) > 1_000_000
            }
        }
        /// One packet, stamped with its settings: written, or kept aside, or the reason for a new part. True when the recording should end.
        func take(_ packet: UnsafeMutablePointer<AVPacket>) throws -> Bool {
            let index = Int(packet.pointee.stream_index)
            let id = Int(bitPattern: packet.pointee.opaque) - 1
            guard id >= 0, id < formats.count, map[index] != nil || !isElsewhere(index) else { return false }
            let kind = formats[id].parameters.pointee.codec_type
            let pictureOrSound = kind == AVMEDIA_TYPE_VIDEO || kind == AVMEDIA_TYPE_AUDIO
            if map[index] != nil {
                if pictureOrSound {
                    if let at = time(of: packet) { lastRecorded[kind.rawValue] = at }
                    calm[kind.rawValue, default: 0] += 1
                    if calm[kind.rawValue]! >= 3, !held.isEmpty {
                        held.removeAll { h in
                            guard formats[Int(bitPattern: h.pointee.opaque) - 1].parameters.pointee.codec_type == kind else { return false }
                            free(h)
                            return true
                        }
                    }
                }
                if opened, let before = written[index], formats[before].key != formats[id].key {
                    // The same track in another codec: its header cannot follow.
                    current[index] = id
                    try startPart()
                } else if !opened {
                    current[index] = id
                }
                try ensureOpen()
                return try write(packet)
            }
            guard pictureOrSound, recordedKinds.contains(kind.rawValue), let copy = av_packet_clone(packet) else { return false }
            // Only the first stranger restarts the count: a second language that joins alternates with the track being recorded.
            if !held.contains(where: { formats[Int(bitPattern: $0.pointee.opaque) - 1].parameters.pointee.codec_type == kind }) { calm[kind.rawValue] = 0 }
            held.append(copy)
            let count = held.filter { formats[Int(bitPattern: $0.pointee.opaque) - 1].parameters.pointee.codec_type == kind }.count
            return count > 100 ? try moveToHeldTracks() : false
        }
        /// Where each sound track's next frame belongs, in its own ticks. FFmpeg times only the first AAC frame of each group for a track it
        /// did not know at the opening; the others follow it one frame apart.
        var soundClock: [Int: Double] = [:]
        func stampSound(_ p: UnsafeMutablePointer<AVPacket>, stream index: Int) {
            guard let s = demuxer.context.pointee.streams[index], s.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
                  s.pointee.time_base.num > 0 else { return }
            let ticksPerSecond = Double(s.pointee.time_base.den) / Double(s.pointee.time_base.num)
            let length = Self.soundSeconds(of: p, s.pointee.codecpar) * ticksPerSecond
            let basis = p.pointee.dts != REEL_AV_NOPTS_VALUE ? p.pointee.dts : p.pointee.pts
            if basis != REEL_AV_NOPTS_VALUE { soundClock[index] = Double(basis) + length; return }
            guard let next = soundClock[index] else { return }
            p.pointee.dts = Int64(next.rounded())
            p.pointee.pts = p.pointee.dts
            if p.pointee.duration <= 0 { p.pointee.duration = Int64(length.rounded()) }
            soundClock[index] = next + length
        }
        var firstListenMicro: Int64?
        var lastListenMicro: Int64?
        // A source with no length on the network does not end like a file: its end is usually a lost connection.
        let endless = !source.isFileURL && demuxer.context.pointee.duration <= 0
        /// The source's clock at the first and the latest packet of each track, to tell a broadcast that goes on from one sent again.
        var firstRaw: [Int: Int64] = [:]
        var lastRaw: [Int: Int64] = [:]
        var endedAt: Date?
        var endTries = 0
        /// Since when reads of a live source have been failing (uptime), with no packet in between.
        var brokenAt: TimeInterval?
        /// Tracks that have not yet sent anything later than what was recorded since the address was opened again, and when that was.
        var behind = Set<Int>()
        var reopenedAt = Date()
        var newConnection = false
        /// A broadcast that comes in pieces (HLS) begins some pieces back every time it is opened.
        let inPieces = formatName.contains("hls")
        /// Internet radio counts from zero on every connection, so its times say nothing about what was sent before.
        let station = ["icy-name", "icy-br", "icy-genre"].contains { FFmpeg.dictionaryValue(ic.pointee.metadata, $0) != nil }
        // So does an RTSP camera.
        let countsFromZero = station || formatName == "rtsp"
        // An RTSP address may also play something with an end (a recorder's playback), over and over if it is asked again. It says so by nothing but
        // sending the very same pictures; a camera that started again never does. Compared are the first ones up to the third whole (key) picture that is unlike
        // the others: an encoder makes the same bytes of a still card again and again, and a relay can send its last pictures twice.
        var firstPictures: [Int] = []
        var keyPictures: Set<Int> = [], firstAreNoted = false
        /// How many pictures of the connection opened last were the first ones once more; nil once one was not.
        var sameAsFirst: Int?
        /// The last error of a connection that is not to be read again: the try to open a new one failed, and a read could wait out its whole time limit.
        var deadError: Int32?
        func openedAgain() {
            guard !countsFromZero else { return }
            behind = Set(lastRaw.keys)
            reopenedAt = Date()
        }
        /// Copied pictures that say only when they are decoded (old AVI, a DVD) get their presentation times here.
        let times = PresentationTimes { index in
            index < Int(demuxer.context.pointee.nb_streams) ? PresentationTimes.video(demuxer.context.pointee.streams[index]) : nil
        }
        var decodeTimes: [Int: DecodeTimes] = [:], droppedTimes = false
        func rawMicro(_ p: UnsafeMutablePointer<AVPacket>) -> Int64? {
            let index = Int(p.pointee.stream_index)
            let basis = p.pointee.dts != REEL_AV_NOPTS_VALUE ? p.pointee.dts : p.pointee.pts
            guard basis != REEL_AV_NOPTS_VALUE, index >= 0, index < Int(demuxer.context.pointee.nb_streams), let s = demuxer.context.pointee.streams[index] else { return nil }
            return av_rescale_q(basis, s.pointee.time_base, AVRational(num: 1, den: 1_000_000))
        }
        let pre = PreRoll(seconds: preRollSeconds, maxBytes: preRollMaxBytes)
        var listening: Bool { isListening }
        /// After a new connection a broadcast's streams are numbered in the order its programs announced themselves this time: the recorded ones
        /// are found again in the chosen program. True: they are recorded on from the new numbers; false: they are not there any more; nil: the
        /// recording does not go by a program number, or the connection lists no programs.
        func findAgain(in again: Demuxer) -> Bool? {
            guard let chosenNumber else { return nil }
            let count = Int(again.context.pointee.nb_streams)
            let programs = ProgramInfo.read(from: again.context, streamCount: count)
            guard !programs.isEmpty else { return nil }
            guard let mine = programs.first(where: { $0.number == chosenNumber }) else { return false }
            let others = Set(programs.flatMap(\.streamIndexes)).subtracting(mine.streamIndexes)
            let moved = inputs != startingInputs
            var numbers: [Int: Int] = [:]
            var taken = Set<Int>()
            for (place, old) in inputs.enumerated() {
                guard let id = current[old] else { return false }
                let wanted = formats[id]
                let par = wanted.parameters.pointee
                let fitting = (0..<count).filter { i in
                    guard !others.contains(i), !taken.contains(i), let s = again.context.pointee.streams[i] else { return false }
                    let found = s.pointee.codecpar.pointee
                    guard found.codec_type == par.codec_type, Self.formatKey(s.pointee.codecpar) == wanted.key else { return false }
                    guard found.codec_type == AVMEDIA_TYPE_AUDIO, found.sample_rate > 0, par.sample_rate > 0 else { return true }
                    return found.sample_rate == par.sample_rate && found.ch_layout.nb_channels == par.ch_layout.nb_channels
                }
                let language = FFmpeg.dictionaryValue(wanted.metadata, "language")
                if let new = fitting.first(where: { FFmpeg.dictionaryValue(again.context.pointee.streams[$0]!.pointee.metadata, "language") == language }) ?? fitting.first {
                    numbers[old] = new
                    taken.insert(new)
                } else if moved {
                    // The program had gone to other tracks: what arrives now is taken up like any such move.
                    numbers[old] = -1 - place
                } else {
                    return false
                }
            }
            elsewhere = others
            guard numbers.contains(where: { $0.key != $0.value }) else { return true }
            func renumbered<T>(_ d: [Int: T]) -> [Int: T] { Dictionary(uniqueKeysWithValues: d.compactMap { key, value in numbers[key].map { ($0, value) } }) }
            let same = inputs == startingInputs
            inputs = inputs.map { numbers[$0]! }
            if same { startingInputs = inputs }
            map = Dictionary(uniqueKeysWithValues: inputs.enumerated().map { ($1, $0) })
            current = renumbered(current)
            written = renumbered(written)
            latest = renumbered(latest)
            firstRaw = renumbered(firstRaw)
            lastRaw = renumbered(lastRaw)
            soundClock = [:]
            for h in held { free(h) }
            held.removeAll()
            pre.renumber(numbers)
            return true
        }
        func publish(_ pre: PreRoll) { lock.lock(); bufferedSeconds = pre.seconds; bufferedBytes = pre.bytes; peakBufferedBytes = max(peakBufferedBytes, pre.bytes); lock.unlock() }
        /// The owner pressed record: what was kept goes in first, from the first picture that can start a file. It does not wait for another
        /// packet: the stream may end, stall or be stopped before one arrives.
        func writeKept() throws -> Bool {
            guard !listening, !pre.isEmpty else { return false }
            var stop = false
            for old in pre.drain(hasVideo: hasVideo) {
                if !stop { stop = try take(old) }
                free(old)
            }
            publish(pre)
            return stop
        }
        readLoop: while true {
            if stopping { break }
            if try writeKept() { break }
            let unread: (Packet, Int32)? = deadError.flatMap { code in Packet().map { ($0, code) } }
            deadError = nil
            guard let (pkt, r) = unread ?? times.next({
                guard let packet = Packet() else { return nil }
                var code = av_read_frame(demuxer.context, packet.pointer)
                if let network = demuxer.network { code = network.settled(code) }
                // (The picture still comes when only the sound's pieces are missing.)
                if code >= 0, !endless, demuxer.pieces?.hasStopped == true { av_packet_unref(packet.pointer); code = Demuxer.connectionGaveUp }
                if code >= 0, let stream = demuxer.context.pointee.streams[packet.streamIndex] {
                    if Demuxer.dropImpossibleTimes(packet.pointer, stream.pointee.time_base) { droppedTimes = true }
                    // Out of place, the pictures of the whole rest would be recorded in the wrong order. One without any time is left out later.
                    _ = decodeTimes[packet.streamIndex, default: DecodeTimes()].order(packet.pointer, delay: stream.pointee.codecpar.pointee.video_delay, dropped: droppedTimes)
                }
                if code >= 0, !simulatedReadFailuresAfter.isEmpty {
                    packetsRead += 1
                    if packetsRead > simulatedReadFailuresAfter[0] { simulatedReadFailuresAfter.removeFirst(); av_packet_unref(packet.pointer); code = -EIO }
                }
                return (packet, code)
            }) else { break }
            // FFmpeg's own in-place reconnects: a server that hangs up on every connection must be waited for, then given up on (the player's reader does the same).
            let quickReconnects = ReconnectLog.take()
            if quickReconnects > 0 {
                demuxer.network?.noteReconnects(quickReconnects)
                switch inPieces ? .proceed : connectionGovernor.note(reconnects: quickReconnects) {   // (pieces bring their own waits)
                case .proceed: break
                case .giveUp: throw ConvertError.failed("The connection kept dropping. \(whatIsKept)")
                case .wait(let seconds):
                    let end = Date().addingTimeInterval(seconds)
                    while Date() < end, !stopping { Thread.sleep(forTimeInterval: 0.02) }
                }
            }
            // A film in pieces whose server is gone has ended for libavformat. It is not opened again: that would record it from its beginning.
            if r < 0, !endless, !stopping, let pieces = demuxer.pieces, pieces.isLost || r == REEL_AVERROR_EOF && pieces.holes > 0 {
                stoppedBecause = pieces.isLost ? Self.lostMessage : Self.missingMessage
                break
            }
            if r == REEL_AVERROR_EOF {
                guard endless, !stopping else { break }
                // A server that said how much it would send, and sent all of it, was not cut off. (A list of pieces says so about itself only.)
                if !inPieces, let pb = demuxer.context.pointee.pb, case let size = avio_size(pb), size > 0, avio_seek(pb, 0, SEEK_CUR) >= size { break }
                let since = endedAt ?? Date()
                endedAt = since
                if Date().timeIntervalSince(since) >= endRetrySeconds { stoppedBecause = Self.lostMessage; break }
                let pause = Date().addingTimeInterval(min(8, 0.5 * pow(2, Double(min(endTries, 5)))))
                endTries += 1
                while Date() < pause, !stopping { Thread.sleep(forTimeInterval: 0.02) }
                if stopping { break }
                guard let again = try? openSource() else { continue }
                if again.context.pointee.duration > 0 { break }   // what is there now is a finished file: the broadcast is over
                if let found = findAgain(in: again) {
                    if !found { stoppedBecause = Self.lostMessage; break }
                } else if inputs == startingInputs {
                    if !Self.tracksMatch(demuxer.context, again.context, inputs: inputs) { stoppedBecause = Self.lostMessage; break }
                    if chosenNumber == nil { again.setActiveStreams(Set(inputs)) }
                } else { leaveOutOthers(again) }
                demuxer = again
                times.restartClock()
                decodeTimes = [:]
                if formatName == "rtsp" { sameAsFirst = 0 }
                newConnection = true
                openedAgain()
                continue
            }
            if r < 0 {
                if stopping { break }
                // A dropped connection: reopen the same address and carry on. A live source is given as long as one that "ended", a file a few tries.
                failures += 1
                let now = ProcessInfo.processInfo.systemUptime
                let since = brokenAt ?? now
                brokenAt = since
                if maximumReconnects == 0 || (endless ? now - since >= endRetrySeconds : failures > maximumReconnects) {
                    throw ConvertError.failed("The stream stopped (\(FFmpeg.message(for: r))). \(whatIsKept)")
                }
                let wait = now + (endless ? min(8, 0.5 * pow(2, Double(min(failures - 1, 5)))) : min(2, 0.4 * Double(failures)))
                while ProcessInfo.processInfo.systemUptime < wait, !stopping { Thread.sleep(forTimeInterval: 0.02) }
                if stopping { break }
                guard let again = try? openSource() else {
                    if endless { deadError = r }
                    continue
                }
                // The new connection must carry the same tracks.
                let ac = again.context
                let found = findAgain(in: again)
                let sameShape = found ?? (inputs != startingInputs || Self.tracksMatch(demuxer.context, ac, inputs: inputs))
                if !sameShape { throw ConvertError.failed("The stream changed its tracks after reconnecting. \(whatIsKept)") }
                if found == nil, inputs == startingInputs, chosenNumber == nil { again.setActiveStreams(Set(inputs)) } else { leaveOutOthers(again) }
                demuxer = again
                times.restartClock()
                decodeTimes = [:]
                if formatName == "rtsp" { sameAsFirst = 0 }
                if inPieces, endless { openedAgain() }
                reconnects += 1
                if case .giveUp = connectionGovernor.note(reconnects: 1) { throw ConvertError.failed("The connection kept dropping. \(whatIsKept)") }
                state.markDiscontinuity()
                continue
            }
            failures = 0
            brokenAt = nil
            // A file (not a broadcast) that does not say when its pictures are shown would be recorded with them out of order.
            if times.cannotTime, !endless {
                refused = true
                throw ConvertError.cannot("This file does not say when its pictures are shown, so it cannot be recorded.")
            }
            let rawIndex = Int(pkt.pointer.pointee.stream_index)
            // Another program's packets are not the broadcast going on, and are not kept for later.
            if map[rawIndex] == nil, isElsewhere(rawIndex) { continue }
            let micro = rawMicro(pkt.pointer)
            if behind.contains(rawIndex) {
                // Served again from its start: the broadcast is over, or the server cannot say where it was.
                if !inPieces, let micro, let first = firstRaw[rawIndex], micro <= first { stoppedBecause = Self.lostMessage; break }
                // Sent before and recorded already. Far behind, or still behind long after the opening, is a clock that started over.
                if Date().timeIntervalSince(reopenedAt) < Self.replayPatience {
                    guard let micro else { continue }
                    if let last = lastRaw[rawIndex], micro <= last, last - micro < Self.replayWindowMicro { continue }
                }
                behind.remove(rawIndex)
            }
            // Something new: the trouble is over, however it began and whichever connection brought it. The next outage gets all its time.
            endedAt = nil
            endTries = 0
            if formatName == "rtsp", map[rawIndex] != nil, pkt.pointer.pointee.size > 0, let data = pkt.pointer.pointee.data,
               demuxer.context.pointee.streams[rawIndex]?.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                var hasher = Hasher()
                hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: Int(pkt.pointer.pointee.size)))
                let picture = hasher.finalize()
                if let n = sameAsFirst {
                    sameAsFirst = firstAreNoted && firstPictures[n] == picture ? n + 1 : nil
                    // It was played to its end, and this is its beginning: the recording is complete.
                    if sameAsFirst == firstPictures.count { break }
                } else if !newConnection, reconnects == 0, !firstAreNoted, firstPictures.count < 1500 {
                    firstPictures.append(picture)
                    if pkt.pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 { keyPictures.insert(picture) }
                    firstAreNoted = keyPictures.count >= 3
                }
            }
            // Only something new counts as the broadcast going on.
            if newConnection {
                newConnection = false
                reconnects += 1
                if case .giveUp = connectionGovernor.note(reconnects: 1) { throw ConvertError.failed("The connection kept dropping. \(whatIsKept)") }
                state.markDiscontinuity()
            }
            if let micro {
                if firstRaw[rawIndex] == nil { firstRaw[rawIndex] = micro }
                lastRaw[rawIndex] = micro
            }
            let index0 = Int(pkt.pointer.pointee.stream_index)
            guard let id = format(of: index0) else { continue }
            stampSound(pkt.pointer, stream: index0)
            pkt.pointer.pointee.opaque = UnsafeMutableRawPointer(bitPattern: id + 1)
            if listening {
                // Waiting for the owner: keep the last stretch in memory (a copy of each packet, nothing written yet).
                if let copy = av_packet_clone(pkt.pointer), let src = demuxer.context.pointee.streams[index0] {
                    let basis = copy.pointee.dts != REEL_AV_NOPTS_VALUE ? copy.pointee.dts : copy.pointee.pts
                    if basis != REEL_AV_NOPTS_VALUE {
                        let micro = av_rescale_q(basis, src.pointee.time_base, AVRational(num: 1, den: 1_000_000))
                        let isVideo = src.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO
                        if firstListenMicro == nil { firstListenMicro = micro }
                        lastListenMicro = micro
                        pre.add(copy, micro: micro, keyVideo: isVideo && copy.pointee.flags & AV_PKT_FLAG_KEY != 0, hasVideo: hasVideo)
                    } else { var c: UnsafeMutablePointer<AVPacket>? = copy; av_packet_free(&c) }
                }
                publish(pre)
                if let after = beginAfterSourceSeconds, firstListenMicro != nil, let last = lastListenMicro, Double(last - firstListenMicro!) / 1_000_000 >= after {
                    lock.lock(); committed = true; keptAtCommit = pre.seconds; lock.unlock()
                }
                continue
            }
            if try take(pkt.pointer) { break readLoop }
        }
        _ = try writeKept()
        // Stopped during a stretch on other tracks, before it was long enough to move to: it was asked for too.
        if stoppedBecause == nil, held.count > 10, programMoved() { _ = try moveToHeldTracks() }
        if changes > 0 { stoppedBecause = [Self.formatChanged, stoppedBecause].compactMap { $0 }.joined(separator: " ") }
        wroteTrailer = true
        pre.clear()
        if !opened { throw stoppedBecause?.contains(Self.lostMessage) == true ? ConvertError.failed("The stream was lost. \(whatIsKept)") : ConvertError.cancelled }
        try closeOutput()
        return parts.first ?? outputURL!
    }

    /// Keeps the written timeline continuous: finds the shift that maps the source's timestamps onto it, and a new one when the source jumps.
    struct Continuity {
        private(set) var firstMicro: Int64?
        private(set) var shiftMicro: Int64 = 0
        private(set) var lastOutMicro: Int64 = 0
        var lastDTS: [Int64]
        private(set) var jumped = false
        private var forceNext = false
        /// A jump bigger than this (either way) is a discontinuity.
        static let jumpLimit: Int64 = 3_000_000

        init(streamCount: Int) { lastDTS = Array(repeating: Int64.min, count: streamCount) }

        mutating func markDiscontinuity() { forceNext = true }

        mutating func shift(forMicroseconds micro: Int64, stream: Int) -> Int64 {
            jumped = false
            if firstMicro == nil { firstMicro = micro; shiftMicro = micro; lastOutMicro = 0; return shiftMicro }
            let out = micro - shiftMicro
            if forceNext || out < lastOutMicro - Self.jumpLimit || out > lastOutMicro + Self.jumpLimit * 3 {
                // Continue 20 ms after the last thing written.
                shiftMicro = micro - (lastOutMicro + 20_000)
                jumped = true
                forceNext = false
                lastOutMicro = lastOutMicro + 20_000
                return shiftMicro
            }
            lastOutMicro = max(lastOutMicro, out)
            return shiftMicro
        }
    }
}


/// One track's settings as they were when its packets were read: a server can change them under the same stream, and a kept packet must go into
/// a header that describes it.
private final class TrackFormat {
    let key: UInt32
    let parameters: UnsafeMutablePointer<AVCodecParameters>
    let timeBase: AVRational
    let disposition: Int32
    private(set) var metadata: OpaquePointer?

    init?(_ stream: UnsafeMutablePointer<AVStream>, key: UInt32, changed: Bool) {
        guard let parameters = avcodec_parameters_alloc() else { return nil }
        self.parameters = parameters
        self.key = key
        timeBase = stream.pointee.time_base
        disposition = stream.pointee.disposition
        _ = av_dict_copy(&metadata, stream.pointee.metadata, 0)
        _ = avcodec_parameters_copy(parameters, stream.pointee.codecpar)
        // Setup data left over from the codec before would describe the wrong thing.
        if changed, parameters.pointee.extradata != nil {
            av_freep(&parameters.pointee.extradata)
            parameters.pointee.extradata_size = 0
        }
    }

    deinit {
        av_dict_free(&metadata)
        var p: UnsafeMutablePointer<AVCodecParameters>? = parameters
        avcodec_parameters_free(&p)
    }
}

/// The packets kept for a pre-roll: a queue of copies, trimmed from the front. The bound is explicit: the span stays near the asked seconds (a little over,
/// up to the next picture that can start a file) and the bytes never pass `maxBytes`.
final class PreRoll {
    private struct Entry { var packet: UnsafeMutablePointer<AVPacket>; var micro: Int64; var keyVideo: Bool; var size: Int }
    private var entries: [Entry] = []
    private var head = 0
    private let spanMicro: Int64
    private let maxBytes: Int64
    private(set) var bytes: Int64 = 0

    init(seconds: Double, maxBytes: Int64) {
        spanMicro = Int64(max(0, seconds) * 1_000_000)
        self.maxBytes = maxBytes
    }

    deinit { clear() }

    var isEmpty: Bool { head >= entries.count }
    var seconds: Double { isEmpty ? 0 : Double(entries[entries.count - 1].micro - entries[head].micro) / 1_000_000 }

    func add(_ packet: UnsafeMutablePointer<AVPacket>, micro: Int64, keyVideo: Bool, hasVideo: Bool) {
        let size = Int(packet.pointee.size)
        entries.append(Entry(packet: packet, micro: micro, keyVideo: keyVideo, size: size))
        bytes += Int64(size)
        // Time: drop everything before the newest picture start that is still at least the asked span back (without a picture, before the span).
        while entries.count - head > 1 {
            let newest = entries[entries.count - 1].micro
            if hasVideo {
                guard let cut = (head + 1..<entries.count).last(where: { entries[$0].keyVideo && newest - entries[$0].micro >= spanMicro }) else { break }
                dropFront(to: cut)
            } else {
                guard newest - entries[head].micro > spanMicro else { break }
                dropFront(to: head + 1)
            }
        }
        // Bytes: a hard cap, whatever the picture structure.
        while bytes > maxBytes, entries.count - head > 1 { dropFront(to: head + 1) }
        if head > 4096 && head * 2 > entries.count { entries.removeFirst(head); head = 0 }
    }

    private func dropFront(to index: Int) {
        while head < index {
            bytes -= Int64(entries[head].size)
            var p: UnsafeMutablePointer<AVPacket>? = entries[head].packet
            av_packet_free(&p)
            head += 1
        }
    }

    /// Hands over what is kept, from the first picture that can start a file (every packet when there is no picture); the caller frees each packet.
    func drain(hasVideo: Bool) -> [UnsafeMutablePointer<AVPacket>] {
        var start = head
        if hasVideo { start = (head..<entries.count).first { entries[$0].keyVideo } ?? entries.count }
        dropFront(to: start)
        let out = entries[head...].map(\.packet)
        entries.removeAll()
        head = 0
        bytes = 0
        return out
    }

    /// The streams have new numbers (a new connection): what is kept goes by them.
    func renumber(_ numbers: [Int: Int]) {
        for entry in entries[head...] { if let new = numbers[Int(entry.packet.pointee.stream_index)] { entry.packet.pointee.stream_index = Int32(new) } }
    }

    func clear() { dropFront(to: entries.count); entries.removeAll(); head = 0; bytes = 0 }
}
