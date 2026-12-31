import CFFmpeg
import Foundation

/// The libavformat options for a network source: one place, driven by the allow-list entry and the cache mode, so the
/// open plan printed by `--network-report` and what the Demuxer really does cannot drift apart.
enum NetworkOptions {
    /// Name/value pairs in the order they are applied (strings, as libavformat takes them).
    static func pairs(for url: URL, entry: NetworkSource.Entry, mode: NetworkCacheMode, useSystemProxy: Bool, proxy: String? = nil) -> [(String, String)] {
        var list: [(String, String)] = [("protocol_whitelist", entry.whitelist)]
        let microseconds = String(mode.timeoutSeconds * 1_000_000)
        list.append(("rw_timeout", microseconds))
        // For RTMP "timeout" means "wait to be connected to"; "rw_timeout" still bounds it.
        if entry.id != "rtmp" { list.append(("timeout", microseconds)) }
        if let probe = mode.probeSize { list.append(("probesize", String(probe))) }
        if let analyze = mode.analyzeMicroseconds { list.append(("analyzeduration", String(analyze))) }
        if mode == .lowLatency { list.append(("fflags", "+nobuffer")) }
        if entry.id == "web" {
            // A title of a source: the file is on the server that was asked for, or nowhere, and its certificate is judged by the chain macOS trusted.
            let item = SourceItems.openable(url)
            // Resume a dropped connection in place (a Range request for files, a new request for live streams), a bounded
            // number of times. Not at open: an unreachable server fails at once instead of making the owner wait.
            list.append(("reconnect", "1"))
            list.append(("reconnect_streamed", "1"))
            list.append(("reconnect_delay_max", String(mode.reconnectDelayMax)))
            list.append(("reconnect_max_retries", String(mode.ffmpegReconnectRetries)))
            list.append(("reconnect_delay_total_max", String(mode.ffmpegTotalDelay)))
            list.append(("max_redirects", item == nil ? "5" : "0"))
            list.append(("multiple_requests", "1"))
            list.append(("user_agent", "Reel"))
            if let item {
                list.append(("tls_verify", "1"))
                if let file = item.certificateFile { list.append(("ca_file", file)) }
            }
            if useSystemProxy, let proxy = proxy ?? SystemProxy.proxyURL(for: item?.url ?? url) { list.append(("http_proxy", proxy)) }
        }
        return list
    }

    static func apply(to dictionary: inout OpaquePointer?, url: URL, entry: NetworkSource.Entry, settings: NetworkSettings = .shared) {
        for (name, value) in pairs(for: url, entry: entry, mode: settings.cacheMode, useSystemProxy: settings.useSystemProxy) {
            av_dict_set(&dictionary, name, value, 0)
        }
    }
}

extension Demuxer {
    /// Called after every read of a network source: counts reconnects FFmpeg made inside the read, tracks bytes and
    /// the newest packet time (for the buffer readout), and picks up a new ICY title.
    /// True when the reconnects came so fast that the read must end (see ReconnectGovernor).
    @discardableResult
    func noteNetworkRead(_ session: NetworkSession, result: Int32, packet: Packet) -> Bool {
        let reconnects = ReconnectLog.take()
        session.noteReconnects(reconnects)
        // A server that was connected to anew may have another file by now.
        if reconnects > 0 { reel_kept_forget(context.pointee.pb) }
        // (Pieces bring their own waits, and never start again from their beginning.)
        let giveUp = !session.isInPieces && session.govern(reconnects: reconnects, cancelled: { [interrupt] in interrupt.isCancelled })
        guard result == 0 else { return giveUp }
        var pts: Double?
        if packet.pts != REEL_AV_NOPTS_VALUE || packet.dts != REEL_AV_NOPTS_VALUE {
            pts = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, timeBase(packet.streamIndex)).map { $0 - startOffsetSeconds }
        }
        // (With a keeper only what came from the server counts, and a packet may be one from memory.)
        let kept = reel_kept_is(context.pointee.pb) != 0
        session.noteRead(bytesRead: reel_kept_received(context.pointee.pb), pts: pts, payload: kept ? 0 : Int(packet.pointer.pointee.size))
        if context.pointee.event_flags & AVFMT_EVENT_FLAG_METADATA_UPDATED != 0 {
            context.pointee.event_flags &= ~AVFMT_EVENT_FLAG_METADATA_UPDATED
            session.setTitle(FFmpeg.dictionaryValue(context.pointee.metadata, "StreamTitle"))
        }
        Self.noteSong(session, in: context, packet: packet)
        return giveUp
    }

    /// A station in Ogg says what it plays with the tags of its stream: every song begins with new ones. A file (it has a length) is left as it is.
    static func noteSong(_ session: NetworkSession, in context: UnsafeMutablePointer<AVFormatContext>, packet: Packet) {
        let index = packet.streamIndex
        guard index >= 0, index < Int(context.pointee.nb_streams), let stream = context.pointee.streams[index],
              stream.pointee.event_flags & AVSTREAM_EVENT_FLAG_METADATA_UPDATED != 0 else { return }
        stream.pointee.event_flags &= ~AVSTREAM_EVENT_FLAG_METADATA_UPDATED
        guard context.pointee.duration <= 0 || session.isLive, let title = FFmpeg.dictionaryValue(stream.pointee.metadata, "title") else { return }
        session.setTitle(FFmpeg.dictionaryValue(stream.pointee.metadata, "artist").map { "\($0) - \(title)" } ?? title)
    }

    /// A file of known length from a server that cannot resume (no Range support): FFmpeg's in-place reconnect would
    /// start the file again from byte 0 in the middle of playback and repeat what was already played. Live streams
    /// (no known length) keep it. Without it a drop ends the read, and the player's own retry decides what to do.
    /// Not for a film in pieces (HLS): this connection is that of its list, which says nothing about the pieces, and such a film can always go on at its place.
    static func limitReconnectForFiniteUnseekable(_ context: UnsafeMutablePointer<AVFormatContext>, session: NetworkSession?) {
        guard session != nil, let pb = context.pointee.pb, pb.pointee.seekable & AVIO_SEEKABLE_NORMAL == 0, context.pointee.duration > 0,
              context.pointee.iformat?.pointee.name.map({ String(cString: $0) }) != "hls" else { return }
        av_opt_set_int(pb, "reconnect_streamed", 0, AV_OPT_SEARCH_CHILDREN)
        av_opt_set_int(pb, "reconnect", 0, AV_OPT_SEARCH_CHILDREN)
        session?.markCannotResume()
    }

    /// A station or a broadcast (a transport stream without a length) that closes its connection in the ordinary way has not ended: FFmpeg asks for a new
    /// one inside the read, so playing, recording and the rewind buffer go on. FFmpeg up to 9.0.1 did so for every answer without a length, also for a song,
    /// which then began again; since 9.0.3 it takes such a close for the end unless it is told otherwise.
    static func keepBroadcastConnected(_ context: UnsafeMutablePointer<AVFormatContext>, session: NetworkSession?) {
        guard let session, let pb = context.pointee.pb, pb.pointee.seekable & AVIO_SEEKABLE_NORMAL == 0, context.pointee.duration <= 0,
              avio_size(pb) <= 0 else { return }   // one that said its length ends there
        let format = context.pointee.iformat?.pointee.name.map { String(cString: $0) }
        guard session.isLive || format == "mpegts" else { return }
        av_opt_set_int(pb, "reconnect_at_eof", 1, AV_OPT_SEARCH_CHILDREN)
        session.markGoesOnAfterClose()
    }

    /// Station name, genre and advertised bit rate from the Shoutcast/Icecast response headers, and the first title.
    static func readStationHeaders(_ context: UnsafeMutablePointer<AVFormatContext>, into session: NetworkSession?) {
        guard let session else { return }
        let metadata = context.pointee.metadata
        let kbps = FFmpeg.dictionaryValue(metadata, "icy-br").flatMap { Int($0.split(separator: ",").first.map(String.init) ?? "") }
        session.setStation(name: FFmpeg.dictionaryValue(metadata, "icy-name"), genre: FFmpeg.dictionaryValue(metadata, "icy-genre"), kbps: kbps)
        session.setTitle(FFmpeg.dictionaryValue(metadata, "StreamTitle"))
    }
}

/// Marks a reopen that the player makes after a drop, so the counters of the stream carry over instead of starting again.
enum NetworkRetry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var retrying: Set<String> = []
    static func mark(_ url: URL) { lock.lock(); retrying.insert(NetworkSource.storageKey(url)); lock.unlock() }
    static func clear(_ url: URL) { lock.lock(); retrying.remove(NetworkSource.storageKey(url)); lock.unlock() }
    static func isRetrying(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return retrying.contains(NetworkSource.storageKey(url)) }
}

/// Moves a login out of an address the owner typed: the address that is kept has none, the vault has it.
enum NetworkLogin {
    /// The address to play and remember: no user name or password. A login in the address goes to the vault (memory only).
    static func adopt(_ url: URL, vault: CredentialVault = .shared) -> URL {
        guard !url.isFileURL, let login = NetworkSource.credentials(in: url) else { return url }
        let clean = NetworkSource.stripped(url)
        vault.store(login, for: clean, remember: false)
        return clean
    }
}
