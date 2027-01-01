import CFFmpeg
import Foundation

/// libavformat wrapper: opens a file, describes its streams, hands out packets
/// and seeks. Not thread-safe: one reader thread at a time owns it, and seeks
/// happen while no reader runs.
final class Demuxer {
    let url: URL
    private(set) var context: UnsafeMutablePointer<AVFormatContext>
    private(set) var info: MediaInfo
    /// Timeline offset: the first timestamp of the file, so playback starts at 0.
    let startOffsetSeconds: Double

    enum ReadResult {
        case packet(Packet)
        case endOfStream
        case failure(Int32)
    }

    /// What the decoders and the reader dropped on this file because it was damaged (statistics).
    let damage = DamageCounter()

    /// Cancels blocking I/O (network connects, stalled reads) from any thread.
    let interrupt: IOInterruptToken

    /// The disc this demuxer reads (a DVD title or a Blu-ray playlist); nil for ordinary files. See Engine/Disc.
    private(set) var disc: DiscStream?
    private var discBox: DiscAVIOBox?
    private var discContext: UnsafeMutablePointer<AVIOContext>?
    /// Where in the disc's byte stream each stream's last packet with a position began (see `adjustForDisc`).
    private var discPositions: [Int32: Int64] = [:]

    /// Protocols a local file may pull in. No network: a playlist on disk cannot phone home.
    static let localProtocols = "file,crypto,data"
    /// Protocols a stream may pull in. No `file`: a remote playlist cannot read the disk
    /// (the classic HLS/concat local-file disclosure), and no `concat`/`subfile` tricks.
    static let remoteProtocols = "http,https,tls,tcp,udp,rtp,rtsp,rtmp,rtmps,srtp,crypto,data,ftp,mmsh,mmst"
    /// A local `.sdp` file describes an RTP stream to receive, so it (and only it) may open `udp` and `rtp` sockets.
    static let sdpProtocols = "file,crypto,data,udp,rtp"
    /// Give up on a silent server after this long (microseconds); the Network cache setting overrides it per stream.
    static let networkTimeout = "20000000"

    /// A local transport or program stream's clock jumps (TimelineMap.swift); nil until `joinTimeline()` and for other files.
    var timeline: TimelineMap?
    /// The same for a live stream, from the packets as they come.
    var continuity: TimelineContinuity?
    /// Where in the file the latest packet that said so began, and how much longer a seek may wait for the file to be read through.
    var lastPacketByte: Int64 = 0
    /// Packets are moved onto the joined timeline. Settled where a run starts, so labels never change in the middle of one.
    var usesTimeline = false
    /// How many parts of the file the packets of this run may belong to; nil until the first of them is read. A join found later, in what was not read
    /// through yet when the run began, counts from the next jump on.
    var runParts: Int? { didSet { if runParts == nil { runStart = -1; streamBytes = [:] } } }
    /// Where in the file the latest packet of each stream began, in this run.
    var streamBytes: [Int: Int64] = [:]
    /// Where in the file the first packet of this run began; -1 until it is read.
    var runStart: Int64 = -1

    /// Telemetry of a network source (Network/NetworkTelemetry.swift); nil for local files.
    let network: NetworkSession?
    /// Fetches the pieces of an HLS stream and knows which of them are missing; nil for everything that is not read from a web server.
    private(set) var pieces: PieceOpener?
    /// The player opened this address again because its connection was lost.
    private var isRetry = false

    /// True when `url` is not a local file that can be read from start to end without waiting on anyone: a named pipe,
    /// socket or device file in a folder (a "Movie.srt" or "Episode 2.mkv" that is a pipe nobody writes to) would block
    /// open(2) for good, and the interrupt token cannot reach a call that has not started reading yet.
    static func isUnreadableSpecialFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var status = stat()
        guard stat(url.path, &status) == 0 else { return false }   // missing files fail in the normal way
        return (status.st_mode & S_IFMT) != S_IFREG && (status.st_mode & S_IFMT) != S_IFDIR
    }

    /// For converting. A broadcast with two programs on clocks of their own can hide the second picture's size from the usual look at its start, and nothing
    /// can be written without it: such a file is opened once more with a longer look (the limits are FFmpeg's `probesize` and `analyzeduration`).
    static func forConverting(_ url: URL, interrupt: IOInterruptToken?) throws -> Demuxer {
        let demuxer = try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false)
        guard url.isFileURL, demuxer.info.container == "mpegts",
              demuxer.info.videoStreams.contains(where: { $0.width == 0 && !$0.isAttachedPicture }) || demuxer.info.audioStreams.contains(where: { $0.sampleRate == 0 }) else { return demuxer }
        return try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false, looksLonger: true)
    }

    /// Opens a file, a stream URL, or a disc (a VIDEO_TS or BDMV folder, a disc image, a mounted disc; see DiscRouter).
    /// `sharesNetworkSession: false` is for a second reader of an address that is playing (Record, Convert): its reconnects are counted apart and it
    /// never takes over the session the player window and its stall watcher read.
    /// `keeps`: of a film on a server, what came last stays in memory (`reel_kept_open`). Only the player's own reader asks for it.
    /// `shift` asks for a pause-and-rewind buffer (Shift/): it applies only to a live network stream, and the player's own open is the only caller that passes it.
    convenience init(url: URL, interrupt: IOInterruptToken? = nil, sharesNetworkSession: Bool = true, shift: ShiftPolicy? = nil, follow: Bool = false, looksLonger: Bool = false, keeps: Bool = false, ignoresEditList: Bool = false) throws {
        let token = interrupt ?? IOInterruptToken()
        if let stream = try DiscRouter.openStream(for: url, interrupt: token) {
            try self.init(disc: stream, url: url, token: token)
        } else if VCDSectorSource.mightBeSectorFile(url), let sectors = VCDSectorSource(url: url, interrupt: token) {
            try self.init(sectors: sectors, url: url, token: token)
        } else {
            if follow, GrowthFollower.looksActive(url), GrowthFollower.confirmsGrowth(url), let follower = GrowthFollower(url: url, interrupt: token) {
                try self.init(growing: follower, url: url, token: token)
            } else {
                try self.init(file: url, token: token, registered: sharesNetworkSession, shift: shift, looksLonger: looksLonger, keeps: keeps, ignoresEditList: ignoresEditList)
            }
        }
    }

    /// The pause-and-rewind buffer of a live stream, nil for everything else (files, discs, finished streams, Settings Off).
    private(set) var shift: TimeShiftBuffer?
    private var shiftGate: ShiftInterruptGate?
    /// Subtitle tracks of a buffered stream that come in lists of their own: the buffer's thread does not fetch them (ListedSubtitleReader does).
    /// By their number here, with what the broadcast calls them.
    private(set) var listedSubtitles: [Int: String] = [:]
    /// Those of any stream in pieces: FFmpeg's list reader has switched them off. Only right after the opening, while nothing reads yet.
    func subtitlesWithLists() -> [Int: String] {
        Dictionary(uniqueKeysWithValues: (0..<streamCount).compactMap { i in
            let s = stream(i).pointee
            guard s.discard == AVDISCARD_ALL, s.codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else { return nil }
            return (i, ["language", "comment"].map { FFmpeg.dictionaryValue(s.metadata, $0) ?? "" }.joined(separator: "\n") + "\n\(s.disposition)")
        })
    }
    /// A file that is still being written (Growth/): the demuxer waits at its end while the file grows.
    private(set) var growth: GrowthFollower?

    private init(file url: URL, token: IOInterruptToken, registered: Bool = true, shift policy: ShiftPolicy? = nil, looksLonger: Bool = false, keeps: Bool = false, ignoresEditList: Bool = false) throws {
        _ = FFmpeg.configure
        if Self.isUnreadableSpecialFile(url) { throw FFmpegError(-1, "\(url.lastPathComponent) is not a regular file") }
        self.url = url
        self.interrupt = token
        let isSDP = url.isFileURL && url.pathExtension.lowercased() == "sdp"
        var networkEntry: NetworkSource.Entry?
        if !url.isFileURL {
            switch NetworkSource.decisionToOpen(url) {
            case .allowed(let entry): networkEntry = entry
            case .unavailable(let why), .refused(let why): throw FFmpegError(NetworkError.protocolNotFound, why)
            }
        }
        let path = url.isFileURL ? url.path : NetworkSource.address(for: url)
        guard let allocated = avformat_alloc_context() else { throw FFmpegError(-1, "Could not allocate the demuxer") }
        let wantsShift = policy != nil && networkEntry != nil && !isSDP
        let gate = wantsShift ? ShiftInterruptGate(opener: token) : nil
        if let gate {
            allocated.pointee.interrupt_callback.callback = ShiftInterruptGate.callback
            allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(gate.flags)
        } else {
            allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
            allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(token.flag)
        }
        var options: OpaquePointer? = nil
        if let networkEntry {
            NetworkOptions.apply(to: &options, url: url, entry: networkEntry)
            let again = NetworkRetry.isRetrying(url)
            let session = NetworkRegistry.shared.begin(url: url, protocolLabel: networkEntry.id == "web" ? NetworkSource.scheme(of: SourceItems.addressForSystem(url)).uppercased() : networkEntry.label,
                                                       mode: NetworkSettings.shared.cacheMode, keepCounts: again, registered: registered)
            network = session
            isRetry = again && registered
            if networkEntry.id == "web" { pieces = PieceOpener(allocated, session: session, mode: session.cacheMode, isPlayer: registered, isRetry: again && registered, refusesParts: url.isSourceItem, keeps: keeps) }
        } else {
            network = nil
            av_dict_set(&options, "protocol_whitelist", isSDP ? Self.sdpProtocols : Self.localProtocols, 0)
        }
        // Every track at its own times (MovieEdits).
        if ignoresEditList { av_dict_set(&options, "ignore_editlist", "1", 0) }
        // The connection calls it to its last moment, also when the opening fails.
        let opener = pieces
        defer { withExtendedLifetime(opener) {} }
        // An AVI whose index points at the wrong bytes is opened as if it ended where the index starts (see AVIIndexCheck).
        var repairedIO: UnsafeMutablePointer<AVIOContext>?
        var repairedHandle: OpaquePointer?
        if url.isFileURL, let cut = AVIIndexCheck.check(url, interrupt: token).cutAt, let io = reel_limited_file_open(path, cut, &repairedHandle) {
            allocated.pointee.pb = io
            allocated.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
            repairedIO = io
            damage.setNote("The AVI index is damaged; playing without it (seeking is approximate)")
        }
        func releaseRepair() { if repairedIO != nil { reel_limited_file_close(&repairedIO, repairedHandle) } }
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        // On failure libavformat frees the context it was handed.
        let openResult = avformat_open_input(&ctx, path, nil, &options)
        av_dict_free(&options)
        _ = ReconnectLog.take()
        if openResult < 0 { releaseRepair() }
        if opener?.refusedParts == true {
            if openResult >= 0 { avformat_close_input(&ctx) }
            releaseRepair()
            throw FFmpegError(NetworkError.protocolNotFound, "The server sent a list of parts in place of the film")
        }
        if openResult < 0, opener?.hasStopped == true { throw FFmpegError(Self.connectionGaveUp, "Could not open \(url.shownName)") }
        try FFmpeg.check(openResult, "Could not open \(url.shownName)")
        guard let opened = ctx else { releaseRepair(); throw FFmpegError(-1, "Could not open \(url.shownName)") }
        if looksLonger {
            opened.pointee.probesize = 32 << 20
            opened.pointee.max_analyze_duration = Int64(AV_TIME_BASE) * 60
        }
        let infoResult = avformat_find_stream_info(opened, nil)
        // (Also when it opened: without its first pieces, or without its sound.)
        let isGone = opener?.hasStopped == true
        if infoResult < 0 || isGone {
            var c: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&c)
            releaseRepair()
            throw FFmpegError(isGone ? Self.connectionGaveUp : infoResult, isGone ? "Could not open \(url.shownName)" : "Could not read stream information")
        }
        self.repairedIO = repairedIO
        self.repairedHandle = repairedHandle
        context = opened
        network?.noteReconnects(ReconnectLog.take())
        network?.noteOpened()
        Self.limitReconnectForFiniteUnseekable(opened, session: network)
        Self.readStationHeaders(opened, into: network)
        Self.keepBroadcastConnected(opened, session: network)
        opener?.noteOpened(isFilm: opened.pointee.duration > 0)
        if opener != nil, opened.pointee.iformat?.pointee.name.map({ String(cString: $0) }) == "hls" { network?.markInPieces(hasLength: opened.pointee.duration > 0) }
        if let mode = network?.cacheMode, let pb = opened.pointee.pb {
            serverFilmSize = avio_size(pb)
            reel_kept_limit(pb, mode.keptBytes(size: serverFilmSize, duration: Double(opened.pointee.duration) / Double(AV_TIME_BASE)))
        }
        info = MediaProbe.info(from: opened, url: url)
        activeStreams = Set(0..<Int(opened.pointee.nb_streams))
        startOffsetSeconds = Self.startOffset(of: opened, local: url.isFileURL)
        opener?.clockStart = startOffsetSeconds
        opener?.isKnownGap = { [weak self] in self?.isMissingAgain() ?? false }
        if let gate, let policy, let session = network, Self.isShiftCandidate(opened, session: session) {
            gate.releaseOpener()
            shiftGate = gate
            let offset = startOffsetSeconds
            listedSubtitles = subtitlesWithLists()   // (now: the buffer's thread is not running yet)
            let buffer = TimeShiftBuffer(context: opened, startOffset: offset, policy: policy, gate: gate) { result, packet in
                // (The list that does not come any more is no end, whatever libavformat calls it.)
                Self.noteRead(session, context: opened, startOffset: offset, result: result, packet: packet, cancelled: { [gate] in gate.pumpCancelled })
                    || result < 0 && result != REEL_AVERROR_EAGAIN && opener?.isLost == true
            }
            shift = buffer
            buffer.start()
        } else if let gate {
            // No buffer after all (a finished file, a stream with a length): the player's token goes on governing every read
            // (the gate still passes the player's token on to every read; it only has to outlive the connection)
            shiftGate = gate
        }
        readsOnlyForward = shift == nil && Self.cannotGoBack(opened)
    }

    /// What was read once cannot be read again (a broadcast without the rewind buffer, a server that cannot resume): a new run would begin where the reading is by now.
    private(set) var readsOnlyForward = false

    private static func cannotGoBack(_ context: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        let format = context.pointee.iformat?.pointee.name.map { String(cString: $0) } ?? ""
        // (A film in pieces is judged by its length: the connection is only that of its list.)
        guard !["hls", "dash"].contains(format), let pb = context.pointee.pb else { return context.pointee.duration <= 0 }
        return pb.pointee.seekable & AVIO_SEEKABLE_NORMAL == 0
    }

    /// A file somebody is still writing: read through `GrowthFollower`'s byte source, which does not report the end while the file grows.
    private init(growing follower: GrowthFollower, url: URL, token: IOInterruptToken) throws {
        _ = FFmpeg.configure
        self.url = url
        self.interrupt = token
        network = nil
        guard let io = follower.avio, let allocated = avformat_alloc_context() else { follower.releaseAVIO(); throw FFmpegError(-1, "Could not allocate the demuxer") }
        allocated.pointee.pb = io
        allocated.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        // An MP4 or MOV being recorded comes in fragments. Their reader would look for all of them at once, and so open only when the recording is over:
        // with this it opens with the first one and takes each of the others when it gets there.
        if follower.source.hidesSize { allocated.pointee.flags |= AVFMT_FLAG_IGNIDX }
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(token.flag)
        // The same as for a finished file: what is on disk cannot reach the network.
        var options: OpaquePointer? = nil
        av_dict_set(&options, "protocol_whitelist", url.pathExtension.lowercased() == "sdp" ? Self.sdpProtocols : Self.localProtocols, 0)
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        let openResult = avformat_open_input(&ctx, url.path, nil, &options)
        av_dict_free(&options)
        if openResult < 0 { follower.releaseAVIO() }
        try FFmpeg.check(openResult, "Could not open \(url.lastPathComponent)")
        guard let opened = ctx else { follower.releaseAVIO(); throw FFmpegError(-1, "Could not open \(url.lastPathComponent)") }
        let infoResult = avformat_find_stream_info(opened, nil)
        if infoResult < 0 {
            var c: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&c)
            follower.releaseAVIO()
            throw FFmpegError(infoResult, "Could not read stream information")
        }
        context = opened
        growth = follower
        follower.openFinished()
        if follower.source.reviveIfGrown() { Self.clearGrowthEOF(opened) }
        info = MediaProbe.info(from: opened, url: url)
        activeStreams = Set(0..<Int(opened.pointee.nb_streams))
        startOffsetSeconds = Self.startOffset(of: opened, local: true)
        if follower.source.hidesSize { learnLength(follower) }
    }

    /// How long the look through a recording's fragments at the opening may take (a slow drive): what was seen by then says how long the rest is.
    nonisolated(unsafe) static var fragmentLookSeconds = 3.0

    /// An MP4 or MOV that is being written says nothing of its length: a recording opens with the length of its first fragment, a download with that of the
    /// whole film. A saved place has to know how much there really is.
    private func learnLength(_ follower: GrowthFollower) {
        guard let video = readVideoStream ?? readSoundStream, let last = lastIndexed(video) else { return }
        if last.position > follower.source.size {
            follower.indexed = (0..<avformat_index_get_entries_count(stream(video))).compactMap { i in
                guard let entry = avformat_index_get_entry(stream(video), i), let time = FFmpeg.seconds(entry.pointee.timestamp, timeBase(video)) else { return nil }
                return (entry.pointee.pos, time - startOffsetSeconds)
            }
            follower.indexedLength = info.duration
            return
        }
        readFragments(to: Int64(AV_TIME_BASE) << 32, until: Date().addingTimeInterval(Self.fragmentLookSeconds))
        if let last = lastIndexed(video) { follower.note(end: Double(last.time) / Double(AV_TIME_BASE) - startOffsetSeconds, start: nil, bytePosition: last.position) }
        info.duration = max(info.duration, follower.writtenLength)
        try? rewind()
    }

    /// The last picture (or sound packet) of a stream that the reader knows the place of: where it is in the file, and its time in AV_TIME_BASE units.
    private func lastIndexed(_ index: Int) -> (position: Int64, time: Int64)? {
        guard let entry = avformat_index_get_entry(stream(index), avformat_index_get_entries_count(stream(index)) - 1) else { return nil }
        return (entry.pointee.pos, av_rescale_q(entry.pointee.timestamp, timeBase(index), AVRational(num: 1, den: Int32(AV_TIME_BASE))))
    }

    /// The reader of an MP4 that is being recorded only knows the fragments it has read. A jump past them would land on the last of these and everything from
    /// there on would be decoded, minutes of work for an hour of film. So the fragments up to `target` are gone through first: their heads and a little
    /// sound, no pictures. Never past the last one that is written in full, so nobody waits for the writer here.
    private func readFragments(to target: Int64, until limit: Date = .distantFuture) {
        guard let growth, growth.source.hidesSize, growth.indexed.isEmpty, let main = readVideoStream ?? readSoundStream, let known = lastIndexed(main), known.time <= target else { return }
        let size = growth.source.refresh(), guide = readSoundStream ?? main
        guard growth.hasWholeFragment(behind: known.position, within: size), (try? seekAt(target)) != nil else { return }
        for i in 0..<streamCount { stream(i).pointee.discard = i == guide ? AVDISCARD_DEFAULT : AVDISCARD_ALL }
        while Date() < limit, let known = lastIndexed(main), known.time <= target, growth.hasWholeFragment(behind: known.position, within: size), case .packet = readRaw() {}
        setActiveStreams(activeStreams)
    }

    /// The file's first timestamp. Negative ones are dropped, except in a transport or program stream, where they are what libavformat
    /// makes of a clock that wraps early in the file: the file starts there.
    private static func startOffset(of context: UnsafeMutablePointer<AVFormatContext>, local: Bool) -> Double {
        guard context.pointee.start_time != REEL_AV_NOPTS_VALUE else { return 0 }
        let start = Double(context.pointee.start_time) / Double(AV_TIME_BASE)
        if start >= 0 { return start }
        let name = context.pointee.iformat?.pointee.name.map { String(cString: $0) } ?? ""
        return local && ["mpegts", "mpeg"].contains(name) ? start : 0
    }

    /// A Video CD track (AVSEQ01.DAT in CD-XA sectors): the MPEG stream is cut out of the sectors and handed to FFmpeg's MPEG demuxer.
    private(set) var sectorSource: VCDSectorSource?
    private var sectorContext: UnsafeMutablePointer<AVIOContext>?

    private init(sectors source: VCDSectorSource, url: URL, token: IOInterruptToken) throws {
        _ = FFmpeg.configure
        self.url = url
        self.interrupt = token
        network = nil
        guard let io = source.makeContext(), let allocated = avformat_alloc_context() else { throw FFmpegError(-1, "Could not allocate the disc reader") }
        allocated.pointee.pb = io
        allocated.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(token.flag)
        guard let format = av_find_input_format("mpeg") else { DiscAVIO.free(io); avformat_free_context(allocated); throw FFmpegError(-1, "FFmpeg has no MPEG demuxer") }
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        let openResult = avformat_open_input(&ctx, nil, format, nil)
        if openResult < 0 { DiscAVIO.free(io) }
        try FFmpeg.check(openResult, "Could not open \(url.lastPathComponent)")
        guard let opened = ctx else { DiscAVIO.free(io); throw FFmpegError(-1, "Could not open \(url.lastPathComponent)") }
        let infoResult = avformat_find_stream_info(opened, nil)
        if infoResult < 0 {
            var c: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&c)
            DiscAVIO.free(io)
            throw FFmpegError(infoResult, "Could not read stream information")
        }
        context = opened
        sectorSource = source
        sectorContext = io
        info = MediaProbe.info(from: opened, url: url)
        activeStreams = Set(0..<Int(opened.pointee.nb_streams))
        startOffsetSeconds = opened.pointee.start_time != REEL_AV_NOPTS_VALUE ? max(0, Double(opened.pointee.start_time) / Double(AV_TIME_BASE)) : 0
    }

    /// A disc title: FFmpeg demuxes the byte stream the disc layer hands out (a DVD program stream, a BDAV transport stream)
    /// through a custom AVIO context. Timestamps are moved onto the title's own timeline as packets are read, and seeks go
    /// through the disc (libdvdnav and libbluray know where a time is; the byte stream has no index).
    private init(disc stream: DiscStream, url: URL, token: IOInterruptToken) throws {
        _ = FFmpeg.configure
        self.url = url
        self.interrupt = token
        self.disc = stream
        network = nil
        let box = DiscAVIOBox(stream: stream, interrupt: token)
        discBox = box
        guard let allocated = avformat_alloc_context() else { throw FFmpegError(-1, "Could not allocate the demuxer") }
        guard let io = DiscAVIO.makeContext(box: box, bufferSize: 32 * 1024) else {
            avformat_free_context(allocated)
            throw FFmpegError(-1, "Could not allocate the disc reader")
        }
        discContext = io
        allocated.pointee.pb = io
        allocated.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(token.flag)
        guard let format = av_find_input_format(stream.kind.containerName) else {
            avformat_free_context(allocated)
            throw FFmpegError(-1, "FFmpeg has no \(stream.kind.containerName) demuxer")
        }
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        // A disc is read from the start and never needs to probe a long way: the structure is known.
        let openResult = avformat_open_input(&ctx, nil, format, nil)
        // On failure libavformat frees the context it was handed (the custom AVIO context stays ours).
        try FFmpeg.check(openResult, "Could not open the disc")
        guard let opened = ctx else { throw FFmpegError(-1, "Could not open the disc") }
        opened.pointee.probesize = 4 * 1024 * 1024
        opened.pointee.max_analyze_duration = Int64(AV_TIME_BASE) * 3
        let infoResult = avformat_find_stream_info(opened, nil)
        if infoResult < 0 {
            var c: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&c)
            throw FFmpegError(infoResult, "Could not read the disc's streams")
        }
        context = opened
        // A held still (a menu) ended the data for the probe above; the disc goes on from here.
        io.pointee.eof_reached = 0
        io.pointee.error = 0
        (stream as? DVDStream)?.openingFinished()
        DiscStreamBuilder.patch(opened, with: stream.layout.streams, palette: stream.layout.subpicturePalette)
        var described = MediaProbe.info(from: opened, url: url)
        described = DiscInfoBuilder.apply(stream, to: described, context: opened)
        info = described
        activeStreams = Set(0..<Int(opened.pointee.nb_streams))
        // Timestamps are rewritten onto the title's timeline as they are read.
        startOffsetSeconds = 0
    }

    /// The cut-off file behind an AVI opened without its damaged index (nil for every other file).
    private var repairedIO: UnsafeMutablePointer<AVIOContext>?
    private var repairedHandle: OpaquePointer?

    deinit {
        shift?.stop()
        timeline?.release()
        // The rewind buffer's thread may still be inside a read of this connection: then it closes it, when it is back.
        let connection = context, gate = shiftGate, opener = pieces
        let close = {
            var c: UnsafeMutablePointer<AVFormatContext>? = connection
            withExtendedLifetime((gate, opener)) { avformat_close_input(&c) }
        }
        if let shift { shift.whenPumpEnded(close) } else { close() }
        growth?.releaseAVIO()
        if sectorContext != nil { DiscAVIO.free(sectorContext) }
        if discContext != nil { DiscAVIO.free(discContext) }
        disc?.close()
        if repairedIO != nil { reel_limited_file_close(&repairedIO, repairedHandle) }
    }

    var streamCount: Int { Int(context.pointee.nb_streams) }

    func stream(_ index: Int) -> UnsafeMutablePointer<AVStream> {
        context.pointee.streams[index]!
    }

    func codecParameters(_ index: Int) -> UnsafeMutablePointer<AVCodecParameters> {
        stream(index).pointee.codecpar
    }

    func timeBase(_ index: Int) -> AVRational {
        stream(index).pointee.time_base
    }

    func averageFrameRate(_ index: Int) -> Double {
        let s = stream(index)
        let rate = FFmpeg.pictureRate(context, s)
        return rate > 0 ? rate : FFmpeg.rationalDouble(s.pointee.avg_frame_rate)
    }

    /// How many packets a sound track has a second (at most 2,000). DTS does not say; it has 94, so 100 stand for what is not known.
    func packetsPerSecond(_ index: Int) -> Double {
        guard let p = stream(index).pointee.codecpar, p.pointee.frame_size > 0, p.pointee.sample_rate > 0 else { return 100 }
        return min(2_000, Double(p.pointee.sample_rate) / Double(p.pointee.frame_size))
    }

    private(set) var activeStreams: Set<Int> = []

    /// Tells libavformat which streams to bother with; others are skipped cheaply.
    func setActiveStreams(_ indices: Set<Int>) {
        activeStreams = indices
        if shift != nil { return }   // a buffered stream is read whole, so a track chosen later has its past too
        for i in 0..<streamCount {
            stream(i).pointee.discard = indices.contains(i) ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
    }

    func readPacket() -> ReadResult {
        if let packet = pushedBack { pushedBack = nil; return .packet(packet) }
        if let shift {
            let result = shift.next(interrupt: interrupt)
            if case .failure(let code) = result, network?.settled(code) == REEL_AVERROR_EOF { return .endOfStream }
            return result
        }
        if relabel != nil { return readRelabeled() }
        while true {
            let result = readRaw()
            if case .packet(let packet) = result, leavesOut(packet) { continue }
            return result
        }
    }

    /// Whether a packet read after a jump is a picture nothing can be made of; the sound beside it can be used. That is one before the key picture the jump
    /// chose, and one that follows the key picture in the file but is shown before it (an open group of pictures): it is built on pictures from before the
    /// jump, and after such a one a new hardware decoder gives no picture for seconds. Callers that read the packets themselves must ask too.
    func leavesOut(_ packet: Packet) -> Bool {
        // A jump through an index lands on a key picture: what follows it in the file but is shown before it is left out as well.
        if let video = awaitsLanding, packet.streamIndex == video {
            awaitsLanding = nil
            if let key = Self.keyPictureStamp(packet) { landedOn = (video, key) }
            return false
        }
        if let video = heldUntilKey {
            guard packet.streamIndex == video else { return false }
            guard let key = Self.keyPictureStamp(packet) else { return true }
            heldUntilKey = nil
            landedOn = (video, key)
            return false
        }
        guard let landed = landedOn, packet.streamIndex == landed.stream else { return false }
        if packet.isKeyframe { landedOn = nil; return false }
        return packet.pts != REEL_AV_NOPTS_VALUE && packet.pts < landed.key
    }

    /// Tests only: called before every read (a drive that does not answer is stood in for here).
    nonisolated(unsafe) static var beforeRead: (@Sendable () -> Void)?
    /// Tests only: the same, with the demuxer that reads (for one that its reader keeps to itself).
    nonisolated(unsafe) static var beforeReadOf: ((Demuxer) -> Void)?
    /// Tests only: called before every jump, on the thread that makes it.
    nonisolated(unsafe) static var beforeSeek: (@Sendable () -> Void)?
    /// The jump in hand and the run after it stay on the file's own clock, although its true length became known since: the place was asked for by that clock.
    private var staysOnFileClock = false

    private func readRaw() -> ReadResult {
        guard let packet = Packet() else { return .failure(-1) }
        Self.beforeRead?()
        Self.beforeReadOf?(self)
        if serverCheck.lost || (serverCheck.jumpFailed && !jumpsAgain()) { return .failure(Self.connectionGaveUp) }
        var r = breakable { av_read_frame(context, packet.pointer) }
        if serverCheck.lost { network?.noteReconnects(ReconnectLog.take()); return .failure(Self.connectionGaveUp) }
        if r == REEL_AVERROR_EOF, let growth, growth.source.reviveIfGrown() {
            // The writer was only slow: the "end" was not final.
            Self.clearGrowthEOF(context)
            r = av_read_frame(context, packet.pointer)
        }
        if let network {
            r = network.settled(r)
            if noteNetworkRead(network, result: r, packet: packet) { serverCheck.lost = isFilmFromServer; return .failure(Self.connectionGaveUp) }
            if isLostInPieces(r) { serverCheck.lost = true; return .failure(Self.connectionGaveUp) }
            switch judge(r, packet) {
            case .stands: break
            case .lost: return .failure(Self.connectionGaveUp)
            case .again:
                r = network.settled(breakable { av_read_frame(context, packet.pointer) })
                // The server may have failed once more in between, so it is asked once more; the jump is not made a third time.
                serverCheck.asked = false
                if serverCheck.lost || judge(r, packet) == .lost { return .failure(Self.connectionGaveUp) }
            }
        }
        // The disc's synthetic one-byte packets (see DiscStreamBuilder) only exist to make FFmpeg list a stream.
        while r == 0, disc != nil, packet.pointer.pointee.size <= Int32(DiscStreamBuilder.syntheticPayloadSize) {
            av_packet_unref(packet.pointer)
            r = av_read_frame(context, packet.pointer)
        }
        // A drive or share that goes away must not read as the end of the file. libavformat's Matroska reader reports the read
        // error once at most and "end of file" from then on; what the reads failed with stays on the I/O context.
        if url.isFileURL, disc == nil, let pb = context.pointee.pb, pb.pointee.error != 0 {
            if r != 0, r != REEL_AVERROR_EAGAIN, ResilienceWording.isDriveGone(code: pb.pointee.error) { return .failure(pb.pointee.error) }
            // A read that went through again (after a seek) clears an earlier, passing error.
            if r == 0, pb.pointee.eof_reached == 0 { passedOverRead = passedOverRead || ResilienceWording.isDriveGone(code: pb.pointee.error); pb.pointee.error = 0 }
        }
        if r == 0 {
            if Self.dropImpossibleTimes(packet.pointer, timeBase(packet.streamIndex), ogg: isOggFile) { droppedTimes = true }
            if disc != nil { adjustForDisc(packet) }
            if dropsLeapingTimes { dropLeapingTime(packet.pointer) }
            if timeline != nil || continuity != nil { moveOntoTimeline(packet) }
            if isChainedAudioOgg { continueLabels(of: packet) }
            if let growth { noteGrowth(growth, packet) }
            return .packet(packet)
        }
        if r == REEL_AVERROR_EOF { return .endOfStream }
        return .failure(r)
    }

    // MARK: The end of a film from a server

    /// What is known since the last jump about a film that a server sends.
    private struct ServerCheck {
        /// The server does not answer any more: nothing is read until the next jump.
        var lost = false
        /// The jump itself said that it failed; what is read now would come from the place before it.
        var jumpFailed = false
        /// Where the jump went, for doing it once more.
        var target: Int64?
        var hasRead = false
        /// The newest time read, in seconds on the file's clock.
        var newest = -Double.infinity
        /// The reads since the last packet failed, and the server was asked about it.
        var brokeOff = false, asked = false
        /// A read since the jump met an error, although packets came after it: FFmpeg has forgotten the film's length by then and calls its own trouble "end of file".
        var hadError = false
        var questions = 0
        mutating func noteRead(_ time: Double?) { hasRead = true; brokeOff = false; asked = false; if let time { newest = max(newest, time) } }
    }
    private var serverCheck = ServerCheck()
    /// The length of the film in bytes as the server said when it was opened: FFmpeg forgets it when a later request fails.
    private var serverFilmSize: Int64 = 0
    private enum Verdict { case stands, lost, again }

    /// A film of known length that a server sends in pieces as asked for; nil for stations, broadcasts, stream lists and everything local.
    private var filmFromServer: UnsafeMutablePointer<AVIOContext>? { isFilmFromServer ? context.pointee.pb : nil }
    private(set) lazy var isFilmFromServer: Bool = {
        guard let network, disc == nil, shift == nil, growth == nil, !network.isLive, let pb = context.pointee.pb, pb.pointee.seekable & AVIO_SEEKABLE_NORMAL != 0,
              context.pointee.duration > 0, serverFilmSize > 1 else { return false }
        return !["hls", "dash"].contains(context.pointee.iformat?.pointee.name.map { String(cString: $0) } ?? "")
    }()

    /// A read or jump of a film from a server, which counts as lost when it had to connect again too often. Then the player opens the film once more, with waits.
    private func breakable<T>(_ body: () -> T) -> T {
        guard isFilmFromServer else { return body() }
        let result = ReconnectLog.breakingOff(interrupt, body)
        if interrupt.takeBreak() { serverCheck.lost = true }
        return result
    }

    /// A stream in pieces (HLS) also ends for libavformat when what comes next could not be loaded. That is a lost connection, and the player opens the film again at
    /// its place. Its last pieces can be missing for good, though: when they are missing at the same place again after that, it is the end. (Pieces in its middle: `isKnownGap`.)
    private func isLostInPieces(_ result: Int32) -> Bool {
        guard let pieces, !interrupt.isCancelled else { return false }
        if pieces.hasStopped { return true }
        guard result != 0, result != REEL_AVERROR_EAGAIN else { return false }
        if pieces.isLost { return true }
        return result == REEL_AVERROR_EOF && pieces.missesTheLast && !isMissingAgain()
    }

    /// Pieces are missing behind what was read last, and the player opened the film again because they were: they are not there. Else the place is noted.
    private func isMissingAgain() -> Bool {
        let place = serverCheck.newest > -.infinity ? serverCheck.newest : jumpedTo ?? startOffsetSeconds
        return NetworkRegistry.shared.isLossAgain(of: url, at: place) && isRetry
    }

    /// libavformat says "end of file" or "damaged" when a jump could not be made because the server hung up or answered with an error, and keeps no trace of it.
    /// Taken for the end of the film, that erases the viewer's place and opens the next file. So an end before the film's last second is only
    /// believed when the server still answers.
    private func judge(_ result: Int32, _ packet: Packet) -> Verdict {
        if result == 0 {
            let stamp = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
            serverCheck.noteRead(stamp != REEL_AV_NOPTS_VALUE ? FFmpeg.seconds(stamp, timeBase(packet.streamIndex)) : nil)
            // An error that passed inside a read which went through must not make the film's real end a lost connection, but it is remembered for an end before that.
            if let pb = filmFromServer, pb.pointee.eof_reached == 0, pb.pointee.error != 0 { pb.pointee.error = 0; serverCheck.hadError = true }
            return .stands
        }
        guard result != REEL_AVERROR_EAGAIN, let pb = filmFromServer, !interrupt.isCancelled else { return .stands }
        let ended = result == REEL_AVERROR_EOF
        if pb.pointee.error != 0, pb.pointee.error != REEL_AVERROR_EOF { serverCheck.brokeOff = true }
        if ended, serverCheck.hasRead, !serverCheck.brokeOff {
            let length = Double(context.pointee.duration) / Double(AV_TIME_BASE) + startOffsetSeconds
            if serverCheck.newest >= length - 1.5 || avio_tell(pb) >= serverFilmSize { return .stands }
        }
        // Once for a row of failed reads: a damaged film is not asked about at every packet.
        if !ended, serverCheck.asked { return .stands }
        serverCheck.asked = true
        guard serverAnswers(pb) else {
            if interrupt.isCancelled { return .stands }
            serverCheck.lost = true
            return .lost
        }
        // It answers again. What was missed while it did not is fetched by the player, which opens the film once more at its place.
        if ended, serverCheck.brokeOff || serverCheck.hadError { serverCheck.lost = true; return .lost }
        guard !serverCheck.hasRead, let target = serverCheck.target else { return .stands }
        serverCheck.target = nil
        do { try seekAt(target) } catch {
            guard !interrupt.isCancelled else { return .stands }
            // The same jump had gone through a moment ago, so it is the server and not the film.
            serverCheck.lost = true
            return .lost
        }
        return (try? landOnKeyframe(target)) != nil ? .again : .stands
    }

    /// The jump of before failed: makes it once more when the server answers; false when it does not.
    private func jumpsAgain() -> Bool {
        serverCheck.jumpFailed = false
        guard let pb = filmFromServer, let target = serverCheck.target else { return true }
        serverCheck.target = nil
        guard serverAnswers(pb) || interrupt.isCancelled else { serverCheck.lost = true; return false }
        if (try? seekAt(target)) != nil { try? landOnKeyframe(target) }
        return true
    }

    /// Asks the server for one byte far from the place that was read last (nearer ones may still be in the buffer), then goes back there.
    private func serverAnswers(_ pb: UnsafeMutablePointer<AVIOContext>) -> Bool {
        let size = serverFilmSize, place = avio_tell(pb)
        guard serverCheck.questions < 50 else { return true }
        serverCheck.questions += 1
        clearStickyReadError()
        // (With a keeper the question goes past it: what is here says nothing of the server, and the reading does not move.)
        if reel_kept_is(pb) != 0 { return breakable { reel_kept_answers(pb) } == 1 && !serverCheck.lost }
        guard avio_seek(pb, place > size / 2 ? 0 : size - 1, SEEK_SET) >= 0 else { return false }
        _ = breakable { avio_r8(pb) }
        guard !serverCheck.lost, pb.pointee.error == 0, pb.pointee.eof_reached == 0 else { return false }
        // Without the way back the film would go on from the byte that was asked for: from its beginning. A place behind the end of a film that was cut short needs none.
        return avio_seek(pb, place, SEEK_SET) >= 0 || place >= size
    }

    // MARK: Ogg seek labels

    /// An Ogg seek lands on the start of the page that holds the target, but libavformat labels the packets of that first page from
    /// an index entry or the seek target, up to a page too late; the page after it carries the true time (its granule position), so the
    /// labels jump backwards there. Until that jump (a page is at most 64 KB), packets are held back, then the held packets of the
    /// stream are shifted by the size of the jump. Other containers are untouched.
    private final class Relabel {
        var held: [Packet] = []
        var terminal: ReadResult?
        var bytes = 0
        var settled: Set<Int> = []
        var perStream: [Int: (lastEnd: Int64?, bytes: Int, indices: [Int], lastDuration: Int64)] = [:]
        var finished = false
        var endChecked = false
    }
    private var relabel: Relabel?
    private static let oggPageLimit = 70_000
    private static let relabelTotalLimit = 1_500_000

    private var isOgg: Bool {
        guard let name = context.pointee.iformat?.pointee.name else { return false }
        return String(cString: name) == "ogg"
    }

    private lazy var isOggFile = isOgg
    // MARK: A time that leaps out of the film

    /// Set by the player for its own reader (not for converting or saving, which copy what the file says).
    var dropsLeapingTimes = false
    /// Where each picture and sound track has come to, in seconds on the file's clock; and after a jump, where it went.
    private var lastTimes: [Int32: (seconds: Double, dropped: Int)] = [:]
    private var jumpedTo: Double?
    private static let leap = 60.0, pastLength = 10.0, leapsThatStay = 900

    /// One damaged byte can put a picture or a sound hours ahead: a time that can be, so `dropImpossibleTimes` keeps it, and the film then never
    /// ends. One that leaps far ahead of its track AND lies past the film's length is given no time. Only in a plain file on a drive: a file still
    /// being written, a disc, a stream and a joined recording have leaps of their own.
    private func dropLeapingTime(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard url.isFileURL, disc == nil, growth == nil, shift == nil, info.duration > 0, timeline.map({ $0.wasReadThrough && !$0.isJoined }) ?? true else { return }
        let index = packet.pointee.stream_index
        guard index >= 0, index < streamCount else { return }
        let kind = codecParameters(Int(index)).pointee.codec_type
        guard kind == AVMEDIA_TYPE_VIDEO || kind == AVMEDIA_TYPE_AUDIO else { return }
        let stamp = packet.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointee.pts : packet.pointee.dts
        guard stamp != REEL_AV_NOPTS_VALUE, let seconds = FFmpeg.seconds(stamp, timeBase(Int(index))) else { return }
        let before = lastTimes[index]?.seconds ?? jumpedTo
        if let before, seconds > before + Self.leap, seconds - startOffsetSeconds > info.duration + Self.pastLength {
            // One that goes on like that for long is where the film really is.
            let dropped = (lastTimes[index]?.dropped ?? 0) + 1
            if dropped < Self.leapsThatStay {
                lastTimes[index] = (before, dropped)
                packet.pointee.pts = REEL_AV_NOPTS_VALUE
                packet.pointee.dts = REEL_AV_NOPTS_VALUE
                return
            }
        }
        lastTimes[index] = (seconds, 0)
    }

    /// A packet of this file had a time that cannot be.
    private(set) var droppedTimes = false

    private func beginRelabel() { relabel = isOgg ? Relabel() : nil }

    // MARK: Chained Ogg files

    /// A packet read ahead by a chained seek, returned by the next read.
    private var pushedBack: Packet?
    private var chainedState: Bool?

    /// An audio-only Ogg file made of several files one after the other (a chain). libavformat's Ogg seek only works inside the link it is
    /// reading: after a play-through, or a seek into a later link, a seek to an earlier time lands in the wrong link and the labels restart
    /// from that link's own start. Found by one pass over the page headers, once.
    var isChainedAudioOgg: Bool {
        if let known = chainedState { return known }
        guard isOgg, url.isFileURL else { chainedState = false; return false }
        var audioOnly = true
        for i in 0..<streamCount where stream(i).pointee.codecpar.pointee.codec_type != AVMEDIA_TYPE_AUDIO { audioOnly = false }
        let chained = audioOnly && OggPages.isChained(url, cancelled: { [interrupt] in interrupt.isCancelled })
        // A look that was stopped has no answer.
        guard chained || !interrupt.isCancelled else { return false }
        chainedState = chained
        return chained
    }

    /// Where each stream's labels end so far, and what is added to the labels of the link being read (in the stream's time base).
    private var chainEnd: [Int: Int64] = [:]
    private var chainShift: [Int: Int64] = [:]

    /// libavformat labels each link of a chain from its own start. The packets of a later link get the end of the link before added, so the
    /// labels run on from one link to the next as they do in one file (a drop of more than a second marks a new link).
    private func continueLabels(of packet: Packet) {
        let stream = packet.streamIndex
        let p = packet.pointer
        let raw = p.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointee.pts : p.pointee.dts
        guard raw != REEL_AV_NOPTS_VALUE else { return }
        let tb = timeBase(stream)
        let second = Int64(max(1, tb.den)) / Int64(max(1, tb.num))
        var shift = chainShift[stream] ?? 0
        if let end = chainEnd[stream], raw &+ shift < end &- second {
            shift = end &- raw
            chainShift[stream] = shift
        }
        if shift != 0 {
            if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts &+= shift }
            if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts &+= shift }
        }
        chainEnd[stream] = max(chainEnd[stream] ?? Int64.min, raw &+ shift &+ max(0, p.pointee.duration))
    }

    /// Opens the file again, at its first packet, with libavformat's Ogg state fresh (the old context is closed). The streams keep their numbers.
    private func reopenForChain() throws {
        pushedBack = nil
        relabel = nil
        chainEnd = [:]
        chainShift = [:]
        guard let allocated = avformat_alloc_context() else { throw FFmpegError(-1, "Could not allocate the demuxer") }
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(interrupt.flag)
        var options: OpaquePointer? = nil
        av_dict_set(&options, "protocol_whitelist", Self.localProtocols, 0)
        var ctx: UnsafeMutablePointer<AVFormatContext>? = allocated
        let result = avformat_open_input(&ctx, url.path, nil, &options)
        av_dict_free(&options)
        try FFmpeg.check(result, "Could not open \(url.shownName) again")
        guard let opened = ctx else { throw FFmpegError(-1, "Could not open \(url.shownName) again") }
        guard Int(opened.pointee.nb_streams) >= streamCount else {
            var c: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&c)
            throw FFmpegError(-1, "The file changed while it was playing")
        }
        var old: UnsafeMutablePointer<AVFormatContext>? = context
        context = opened
        avformat_close_input(&old)
        for i in 0..<Int(opened.pointee.nb_streams) { stream(i).pointee.discard = activeStreams.contains(i) ? AVDISCARD_DEFAULT : AVDISCARD_ALL }
    }

    /// The seek of a chained file: start again from the first link and read ahead, without decoding, to a little before the time (the decoders
    /// need a run-up). The labels come out exactly as a straight read gives them. Costs the read of the file up to the time (no decoding).
    private func chainedSeek(to fileSeconds: Double) throws {
        try reopenForChain()
        let runUp = 0.25
        while true {
            switch readRaw() {
            case .packet(let packet):
                let raw = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
                guard raw != REEL_AV_NOPTS_VALUE else { continue }
                let tb = timeBase(packet.streamIndex)
                if Double(raw) * Double(tb.num) / Double(max(1, tb.den)) >= fileSeconds - runUp { pushedBack = packet; return }
            case .endOfStream: return
            case .failure(let code): throw FFmpegError(code, "Seek failed")
            }
        }
    }

    private func readRelabeled() -> ReadResult {
        guard let state = relabel else { return readRaw() }
        while !state.finished {
            let result = readRaw()
            guard case .packet(let packet) = result else { state.terminal = result; state.finished = true; break }
            state.held.append(packet)
            state.bytes += Int(packet.pointer.pointee.size)
            let stream = packet.streamIndex
            guard !state.settled.contains(stream) else { continue }
            var entry = state.perStream[stream] ?? (nil, 0, [], 0)
            let raw = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
            let index = state.held.count - 1
            if let end = entry.lastEnd, raw != REEL_AV_NOPTS_VALUE {
                let slack = max(1, packet.duration / 8)
                if abs(raw - end) > slack {
                    fixLabels(of: stream, indices: entry.indices, anchor: raw, expectedNext: end, in: state)
                    state.settled.insert(stream)
                    state.perStream[stream] = nil
                    if state.settled.count >= activeStreams.count { state.finished = true }
                    continue
                }
            }
            entry.indices.append(index)
            entry.bytes += Int(packet.pointer.pointee.size)
            // The last packet of an Ogg stream can carry a nonsense duration (a wrapped value); trust it only when it is near the one before.
            var duration = packet.duration
            if entry.lastDuration > 0, duration <= 0 || duration > entry.lastDuration * 8 { duration = entry.lastDuration }
            entry.lastDuration = duration
            entry.lastEnd = raw != REEL_AV_NOPTS_VALUE && duration > 0 ? raw + duration : nil
            state.perStream[stream] = entry
            if entry.bytes > Self.oggPageLimit { state.settled.insert(stream); state.perStream[stream] = nil }
            if state.settled.count >= activeStreams.count || state.bytes > Self.relabelTotalLimit { state.finished = true }
        }
        if case .endOfStream? = state.terminal, !state.endChecked {
            state.endChecked = true
            // The whole tail came from one page and no later page revealed the true time: the end of the stream (its last granule position)
            // is the reference, and the last packet must end there.
            for (stream, entry) in state.perStream where !state.settled.contains(stream) {
                guard entry.indices.last != nil, let end = entry.lastEnd else { continue }
                let st = context.pointee.streams[stream]!.pointee
                guard st.duration != REEL_AV_NOPTS_VALUE, st.duration > 0 else { continue }
                let target = st.duration &+ (st.start_time != REEL_AV_NOPTS_VALUE ? st.start_time : 0)
                guard target.magnitude <= 1 << 55 else { continue }
                let slack = max(1, entry.lastDuration)
                if end - target > slack { fixLabels(of: stream, indices: entry.indices, anchor: target, expectedNext: end, in: state) }
            }
        }
        if !state.held.isEmpty { return .packet(state.held.removeFirst()) }
        relabel = nil
        return state.terminal ?? readRaw()
    }

    private func fixLabels(of stream: Int, indices: [Int], anchor: Int64, expectedNext: Int64, in state: Relabel) {
        let shift = anchor - expectedNext
        guard shift != 0, let first = indices.first else { return }
        let packet = state.held[first]
        let start = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
        let tb = timeBase(stream)
        // A first label that would land before the start of the file is a new chained stream, not a late label: leave it.
        guard start != REEL_AV_NOPTS_VALUE, Double(start + shift) * Double(tb.num) / Double(max(1, tb.den)) > -1 else { return }
        for i in indices {
            let p = state.held[i].pointer
            if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts += shift }
            if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts += shift }
        }
    }

    /// When the first video picture of the file is due, in AV_TIME_BASE units (nil when the container does not say).
    private var firstVideoStart: Int64? {
        var earliest: Int64?
        for i in 0..<streamCount {
            let s = stream(i)
            guard s.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                  s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0,
                  s.pointee.start_time != REEL_AV_NOPTS_VALUE else { continue }
            let t = av_rescale_q(s.pointee.start_time, s.pointee.time_base, AVRational(num: 1, den: Int32(AV_TIME_BASE)))
            earliest = min(earliest ?? t, t)
        }
        return earliest
    }

    /// MPEG-TS, program streams and FLV: no dependable index (an FLV from ffmpeg has none, and a seek by time then lands on a
    /// later keyframe or fails), timestamps may start anywhere.
    private var isUnindexedStream: Bool {
        guard let name = context.pointee.iformat?.pointee.name else { return false }
        return ["mpegts", "mpeg", "flv"].contains(String(cString: name))
    }

    /// Bare H.264 and HEVC. Their packets carry no times, so a jump by time reads to the end of the file and fails.
    static let rawPictureFormats: Set<String> = ["h264", "hevc"]
    private var isRawPictures: Bool {
        guard let name = context.pointee.iformat?.pointee.name else { return false }
        return Self.rawPictureFormats.contains(String(cString: name))
    }

    /// What was read was only looked at, not read ahead for playing. (The system player reads for itself: Reel would take the film for stalled.)
    func forgetReadAhead() { network?.forgetReadAhead() }

    /// Back to the first packet of the file. Byte position 0 for transport streams (exact, and independent of
    /// timestamps that start anywhere, such as 1.4 s or 10 hours; other containers keep an index or a header there that
    /// a byte seek would break); everything else seeks to the file's start time.
    func rewind() throws {
        heldUntilKey = nil
        landedOn = nil
        awaitsLanding = nil
        lastTimes = [:]
        jumpedTo = startOffsetSeconds
        serverCheck = ServerCheck()
        if let shift { _ = shift.seek(to: -.infinity); return }
        pieces?.jumped()
        clearStickyReadError()
        if let disc { try seekDisc { disc.restart() }; return }
        if isChainedAudioOgg { try reopenForChain(); return }
        lastPacketByte = 0
        runParts = nil
        usesTimeline = !staysOnFileClock && timeline?.wasReadThrough == true
        // An index at the end of a film that is still being downloaded is not waited for (as in a jump).
        let looks = growth?.source.looksAhead ?? false
        growth?.source.looksAhead = true
        defer { growth?.source.looksAhead = looks }
        if isUnindexedStream || isRawPictures, avformat_seek_file(context, -1, Int64.min, 0, 0, AVSEEK_FLAG_BYTE) >= 0 { return }
        let start = context.pointee.start_time != REEL_AV_NOPTS_VALUE ? context.pointee.start_time : 0
        try seekAt(start)
    }

    /// Seeks so that decoding restarts at the keyframe at or before `seconds` (timeline seconds, offset applied).
    /// `onFileClock`: `seconds` counts on the file's own clock (see `staysOnFileClock`).
    func seek(to seconds: Double, onFileClock: Bool = false) throws {
        Self.beforeSeek?()
        staysOnFileClock = onFileClock
        heldUntilKey = nil
        landedOn = nil
        awaitsLanding = nil
        lastTimes = [:]
        jumpedTo = seconds + startOffsetSeconds
        serverCheck = ServerCheck()
        if let shift {
            guard shift.seek(to: seconds) else { throw FFmpegError(-1, "Nothing is buffered yet") }
            return
        }
        pieces?.jumped()
        clearStickyReadError()
        growth?.source.looksAhead = true
        defer { growth?.source.looksAhead = false }
        if let disc {
            // A place after the end is the last picture, as in a file: a DVD refuses it, and a Blu-ray stays where it is and says nothing.
            let length = disc.layout.duration
            try seekDisc { disc.seek(toSeconds: max(0, length > 0 ? min(seconds, length - 0.05) : seconds)) }
            return
        }
        // The decoder counts these pictures from the top; whoever jumps leaves out those before the place.
        if isRawPictures { return try rewind() }
        usesTimeline = !onFileClock && timeline?.wasReadThrough == true
        runParts = nil
        defer { runParts = nil }   // the packets looked at here are not the run
        let target = FFmpeg.clampedInt64((seconds + startOffsetSeconds) * Double(AV_TIME_BASE))
        // A target before the first video keyframe has no keyframe "at or before" it, and libavformat then
        // jumps to a later one (transport streams: audio often starts before the first picture, and a
        // broadcast file may hold a single GOP). Start over from the top instead.
        if isUnindexedStream, let firstVideo = firstVideoStart, target <= firstVideo, (try? rewind()) != nil { return }
        // The live end of a recording in progress: a jump looks at what is written, it does not wait for the writer's next key picture.
        let growing = isUnindexedStream ? growth : nil
        growing?.source.neverWaits = true
        defer { if let growing { growing.source.neverWaits = false; Self.clearGrowthEOF(context) } }
        if try seekOnTimeline(to: seconds) { return }
        readFragments(to: target)
        relabel = nil
        if isChainedAudioOgg { try chainedSeek(to: seconds + startOffsetSeconds); return }
        serverCheck.target = target
        do { try seekAt(target) } catch { serverCheck.jumpFailed = filmFromServer != nil; throw error }
        try landOnKeyframe(target)
        beginRelabel()
        if dropsLeadingPictures, !isUnindexedStream { awaitsLanding = readVideoStream }
    }

    /// A read that the interrupt cut short (a session stopped while its reader was inside a read, or at the last buffer
    /// of a small file) leaves AVIOContext with `error = AVERROR_EXIT` and `eof_reached` set, and a seek that stays inside
    /// the buffered bytes does not clear either: every later read of the new session then fails with "Immediate exit
    /// requested" although the interrupt is down. The caller has lowered the interrupt and no reader is running.
    private func clearStickyReadError() {
        guard !interrupt.isCancelled, let pb = context.pointee.pb else { return }
        pb.pointee.error = 0
        pb.pointee.eof_reached = 0
    }

    /// A read failed and what follows it came all the same: something is missing in between (Matroska goes on with its next cluster and says nothing).
    private(set) var passedOverRead = false

    /// After a failed read: the next one asks the drive again. libavformat's readers of MPEG-TS, MP4 and bare AAC otherwise repeat the old error without asking.
    /// Not for the others: Matroska's reader has given up by then and would call that the end of the film.
    func readAgainAfterFailure() {
        guard url.isFileURL, disc == nil, let name = context.pointee.iformat?.pointee.name, ["mpegts", "mov,mp4,m4a,3gp,3g2,mj2", "aac"].contains(String(cString: name)) else { return }
        clearStickyReadError()
    }

    private func seekAt(_ target: Int64) throws {
        let r = breakable { avformat_seek_file(context, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD) }
        if serverCheck.lost { throw FFmpegError(Self.connectionGaveUp, "Seek failed") }
        if r < 0 {
            // Some demuxers only implement the older entry point.
            try FFmpeg.check(av_seek_frame(context, -1, target, AVSEEK_FLAG_BACKWARD), "Seek failed")
        }
    }

    /// The video stream whose pictures are held back until its next key picture (after a seek without an index).
    private var heldUntilKey: Int?
    /// The key picture a jump landed on (its stream and time), until the next one.
    private var landedOn: (stream: Int, key: Int64)?
    /// Set by readers that start a new decoder where they jump to (GIF export, converting): the leading pictures of an open
    /// group are left out after every jump. The player's window does not set it: its decoder is already running and shows them.
    var dropsLeadingPictures = false
    /// The video stream whose first picture after a jump through an index names the key picture.
    private var awaitsLanding: Int?

    /// Holds the pictures of `stream` back until its next key picture (a jump that lands between key pictures).
    func holdPicturesUntilKey(_ stream: Int) { heldUntilKey = stream }

    /// The first sound track that is being read.
    private var readSoundStream: Int? { (0..<streamCount).first { codecParameters($0).pointee.codec_type == AVMEDIA_TYPE_AUDIO && activeStreams.contains($0) } }

    /// The first video stream that is being read (cover art apart).
    private var readVideoStream: Int? {
        (0..<streamCount).first { index in
            let s = stream(index)
            return s.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO && activeStreams.contains(index)
                && s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0
        }
    }

    /// MPEG-TS has no index: libavformat bisects on packet timestamps and nearly always stops between two key pictures,
    /// where a decoder outputs nothing until the next one. Reads on to that key picture: when it is not after the target,
    /// playback starts there; otherwise tries earlier targets (1, 2, 4... s back) and finally the start of the file.
    /// The start only when it is near or when every look was a whole one. When the time is up or a read failed, nobody knows that there is no
    /// key picture before the target, and the start can be hours away: then it goes on from the place it got to, at the next key picture. Only when one
    /// was seen, though: pictures held back for one that never comes (a film with a single key picture) would leave the window empty to the end.
    private func landOnKeyframe(_ target: Int64) throws {
        guard isUnindexedStream, let video = readVideoStream else { return }
        // (On a server every step is several questions, and each can take half a second.)
        let began = Date(), limit: TimeInterval = url.isFileURL ? 3 : 10
        var until = began.addingTimeInterval(limit * 2), sawKey = false   // (twice that while no key picture was seen)
        var back: Int64 = 0
        var sawPicture = false, readFailed = false, isNearStart = false
        for _ in 0..<8 where Date() < until {
            let (anyPicture, key, failed) = nextKeyPicture(stream: video, until: until)
            sawPicture = sawPicture || anyPicture
            readFailed = readFailed || failed
            if key != nil { sawKey = true; until = began.addingTimeInterval(limit) }
            if let key, key <= target {
                try seekAt(target - back)   // the look-ahead consumed packets: go back to them
                heldUntilKey = video
                return
            }
            back = back == 0 ? Int64(AV_TIME_BASE) : back * 2
            if target - back <= (firstVideoStart ?? 0) { isNearStart = true; break }
            try seekAt(target - back)
        }
        if !isNearStart, sawKey, Date() >= until || readFailed {
            if Date() < until { try seekAt(target) }   // (every step back was tried: far from the target by now)
            heldUntilKey = video
            return
        }
        if sawPicture { try rewind() } else { try seekAt(target) }   // only sound is left there
    }

    private static let probeLimit = 4000

    /// The time of a key picture that has one (program streams leave some without); nil for every other packet.
    private static func keyPictureStamp(_ packet: Packet) -> Int64? {
        let stamp = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
        return packet.isKeyframe && stamp != REEL_AV_NOPTS_VALUE ? stamp : nil
    }

    /// Reads ahead (consuming packets): whether any picture of `stream` follows, and when the next key picture is shown
    /// (AV_TIME_BASE units; nil when there is none within reach).
    /// `failed`: a read failed, and what follows was not seen.
    private func nextKeyPicture(stream: Int, until: Date) -> (any: Bool, key: Int64?, failed: Bool) {
        var any = false
        for _ in 0..<Self.probeLimit {
            let result = readPacket()
            if case .failure = result { return (any, nil, true) }
            guard case .packet(let p) = result else { break }
            guard p.streamIndex == stream else { continue }
            any = true
            guard let stamp = Self.keyPictureStamp(p) else { if Date() < until { continue }; break }
            return (true, av_rescale_q(stamp, timeBase(stream), AVRational(num: 1, den: Int32(AV_TIME_BASE))), false)
        }
        return (any, nil, false)
    }
}


// MARK: - Discs

extension Demuxer {
    /// Moves a packet's timestamps onto the disc title's timeline (discs restart their clocks at every clip or VOB).
    fileprivate func adjustForDisc(_ packet: Packet) {
        guard let disc, let box = discBox else { return }
        let p = packet.pointer
        // Of several frames cut from one packet of the disc only the first says where it began. The others belong there too, not to
        // what was read last, which at a join is already the next clip.
        if p.pointee.pos >= 0 { discPositions[p.pointee.stream_index] = p.pointee.pos }
        let position = p.pointee.pos >= 0 ? p.pointee.pos : discPositions[p.pointee.stream_index] ?? box.delivered
        let offset = disc.timelineOffset(atBytePosition: position)
        guard offset != 0 else { return }
        let tb = stream(Int(p.pointee.stream_index)).pointee.time_base
        guard tb.num > 0, tb.den > 0 else { return }
        let ticks = FFmpeg.clampedInt64(offset * Double(tb.den) / Double(tb.num))
        if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts = p.pointee.pts &+ ticks }
        if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts = p.pointee.dts &+ ticks }
    }

    /// Moves the disc, then forgets everything FFmpeg had read from the old place.
    fileprivate func seekDisc(_ move: () -> Bool) throws {
        guard move() else { throw FFmpegError(-1, "Seek failed: the disc cannot go there") }
        discPositions.removeAll()
        avformat_flush(context)
        if let io = discContext { DiscAVIO.discardBuffered(io) }
    }
}

/// The pages of an Ogg file, read from their headers only.
enum OggPages {
    /// True when a logical stream starts after the data of another has begun: the file is several Ogg files in a row. A multiplexed file
    /// (video and sound) starts all its streams at the top and is not a chain. Reads the headers with ordinary reads: a share that goes away then is an error,
    /// where a mapped page that cannot be read ends the app.
    static func isChained(_ url: URL, limit: Int64 = 2 << 30, cancelled: () -> Bool = { false }) -> Bool {
        let file = Darwin.open(url.path, O_RDONLY)
        guard file >= 0 else { return false }
        defer { Darwin.close(file) }
        var st = stat()
        guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, Int64(st.st_size) <= limit else { return false }
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        var base: Int64 = 0, held = 0
        var offset: Int64 = 0
        var sawData = false
        while !cancelled() {
            if offset + 27 + 255 > base + Int64(held) { base = offset; held = max(0, pread(file, &bytes, bytes.count, offset)) }
            let at = Int(offset - base)
            guard held - at >= 27, bytes[at] == 0x4F, bytes[at + 1] == 0x67, bytes[at + 2] == 0x67, bytes[at + 3] == 0x53 else { return false }
            if bytes[at + 5] & 0x02 != 0 { if sawData { return true } } else { sawData = true }
            let segments = Int(bytes[at + 26])
            guard held - at >= 27 + segments else { return false }
            offset += Int64(27 + segments + bytes[at + 27..<at + 27 + segments].reduce(0) { $0 + Int($1) })
        }
        return false
    }
}
