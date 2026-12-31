import CFFmpeg
import Foundation

/// Fetches what a stream in pieces (HLS) asks for: its pieces, keys and lists. FFmpeg's list reader skips a piece it cannot open, at once and without a word,
/// and calls a list that does not come the end of the stream, so a server that is away for a second ends a film. This stands between the two: it waits and
/// asks again, and it knows afterward what is missing. FFmpeg's own opener does the work, so kept connections and loading ahead stay as they are.
///
/// Used only by the thread that reads the stream (the opening is over before the rewind buffer's thread starts).
final class PieceOpener: @unchecked Sendable {
    /// Parts of the film that could not be loaded since the last jump.
    private(set) var holes = 0
    /// The film's pieces do not come any more: nothing is asked for until the next jump, so the list reader is at its end at once.
    private var gaveUp = false
    /// Why a list could not be loaded again.
    private var listFailure: Int32?

    /// What FFmpeg calls the end (or an error) is a lost connection. A list that is gone (404) is the end of a broadcast, as in `NetworkSession.settled`.
    var isLost: Bool { hasStopped || listFailure.map { $0 != NetworkError.notFound } ?? false }
    /// The film's pieces do not come any more, although a read can still bring a packet: the picture goes on over its own connection when only the sound is missing.
    /// (A gap whose end was looked for within the read, and not found, is no gap.)
    var hasStopped: Bool { gaveUp || gap != nil }
    /// The pieces asked for last did not come: an end right here is not the film's own.
    var missesTheLast: Bool { places.values.contains { $0.missing > 0 } }
    /// The same for subtitles that come in pieces of their own. (The film goes on without them; who reads only them has not read all of them.)
    var missesTheLastText: Bool { !missingText.isEmpty }
    private var missingText: Set<UInt> = []
    /// Where the pictures' clock starts, once the stream is open: the text pieces' time maps are counted from there.
    var clockStart: Double?
    /// Text pieces that were given to FFmpeg with their times moved onto that clock; they are our own to free.
    private var moved: Set<UInt> = []

    /// What is known about one playlist (picture, sound and subtitles can have one each), by the address where it keeps its connection.
    private struct Place {
        /// A piece came at some time. A playlist that never gave one is left out, as FFmpeg does; it cannot end the film.
        var delivered = false
        /// Pieces in a row that could not be loaded, and when the first of them was asked for.
        var missing = 0, since = 0.0
        /// The server was busy or silent, and a piece was waited for in vain; the next one that comes ends this.
        var tookPatience = false
    }
    /// (All keys are kept as place 0.)
    private var places: [UInt: Place] = [:]
    private enum Kind { case list, ahead, piece(UInt) }

    /// Asked when pieces are missing after all the waits: the film was opened again because of this very place, so they are not there. Then it goes on behind them.
    var isKnownGap: (() -> Bool)?
    /// A piece of such a gap, while the one behind it is looked for.
    private final class Gap {
        let url: String, until: Double
        var options: OpaquePointer?
        init(_ url: UnsafePointer<CChar>, _ options: OpaquePointer?, until: Double) { self.url = String(cString: url); self.until = until; av_dict_copy(&self.options, options, 0) }
        deinit { av_dict_free(&options) }
    }
    private var gap: Gap?

    private let ffmpegOpen: (@convention(c) (UnsafeMutablePointer<AVFormatContext>?, UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?, UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Int32)?
    private let ffmpegClose: (@convention(c) (UnsafeMutablePointer<AVFormatContext>?, UnsafeMutablePointer<AVIOContext>?) -> Int32)?
    private let session: NetworkSession?
    /// How long a server that does not answer, or is busy, is waited for. Halved each time only the piece was missing and the one after it came.
    private var patience: Double
    /// Nothing is waited for while the address is being opened: one that is not there fails at once.
    private var isOpen = false
    /// The film is opened again to go on with it. FFmpeg takes the first piece that comes for the film's beginning and measures every place from there, so an
    /// opening in the middle of an outage would put the clock, the place and the subtitles off by all the pieces it stepped over: it is given up instead, and
    /// the next try comes later. (Only when more is missing than at the film's first opening: some films have no first piece at all.)
    private let isRetry: Bool
    /// First pieces that did not come while the address was being opened.
    private var missingAtStart = 0

    /// For one file on a server that was asked for: whatever the answer turns out to be, nothing else is opened because of it (the parts of a list can name other hosts).
    private let refusesParts: Bool
    /// It asked for one.
    private(set) var refusedParts = false
    /// What came last of the film stays in memory (`reel_kept_open`): only for the player's own reader.
    private let keepsWhatCame: Bool

    /// Has to outlive `context`. `isPlayer`: the player makes its own tries afterward, so one piece must not hold the picture for as long as a job may wait.
    init(_ context: UnsafeMutablePointer<AVFormatContext>, session: NetworkSession?, mode: NetworkCacheMode, isPlayer: Bool, isRetry: Bool = false, refusesParts: Bool = false, keeps: Bool = false) {
        self.session = session
        keepsWhatCame = keeps
        self.refusesParts = refusesParts
        self.isRetry = isRetry
        patience = isPlayer ? min(10, Double(mode.ffmpegTotalDelay)) : Double(mode.ffmpegTotalDelay)
        ffmpegOpen = context.pointee.io_open
        ffmpegClose = context.pointee.io_close2
        context.pointee.opaque = Unmanaged.passUnretained(self).toOpaque()
        context.pointee.io_open = { s, pb, url, flags, options in
            guard let s, let owner = s.pointee.opaque else { return PieceOpener.failed }
            return Unmanaged<PieceOpener>.fromOpaque(owner).takeUnretainedValue().open(s, pb, url, flags, options)
        }
        context.pointee.io_close2 = { s, pb in
            guard let s, let owner = s.pointee.opaque else { return PieceOpener.failed }
            return Unmanaged<PieceOpener>.fromOpaque(owner).takeUnretainedValue().close(s, pb)
        }
    }

    func noteOpened(isFilm: Bool) {
        isOpen = true
        // (Opened for the first time during an outage, a film lacked more than it has to: a try that found more of it sets the measure right.)
        if isFilm, let session, !isRetry || missingAtStart < session.missingAtStart ?? .max { session.noteMissingAtStart(missingAtStart) }
        // A film can begin without a key: its first one is waited for like a piece.
        places[0] = Place(delivered: true)
    }

    /// A jump: what was missing before it says nothing about the new place.
    func jumped() {
        places = places.mapValues { Place(delivered: $0.delivered) }
        holes = 0
        missingText = []
        gaveUp = false
        gap = nil
        listFailure = nil
        session?.noteList(failure: nil)
    }

    /// For an answer that is no, and for the pieces of a broadcast: asked again after half a second and once more a second later.
    private static let shortPatience = 1.5
    private static let failed: Int32 = -5   // AVERROR(EIO)
    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func open(_ s: UnsafeMutablePointer<AVFormatContext>, _ pb: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?, _ url: UnsafePointer<CChar>?, _ flags: Int32,
                      _ options: UnsafeMutablePointer<OpaquePointer?>?) -> Int32 {
        // The address itself (its kind is not known yet), and everything that is no list.
        guard let ffmpegOpen else { return Self.failed }
        if refusesParts, s.pointee.iformat != nil { refusedParts = true; return NetworkError.protocolNotFound }
        guard let format = s.pointee.iformat?.pointee.name, strcmp(format, "hls") == 0, let pb else {
            let result = ffmpegOpen(s, pb, url, flags, options)
            // The address itself, asked for exactly as ever; what it turns out to hold is looked at afterward.
            if result >= 0, keepsWhatCame, s.pointee.iformat == nil, let pb, let kept = reel_kept_open(pb.pointee) { pb.pointee = kept }
            return result
        }
        if gaveUp { return Self.failed }
        let isFilm = s.pointee.duration > 0, kind = kind(of: pb, options?.pointee), began = Self.now()
        var waited = 0.0, pause = 0.5
        while true {
            // Every try has its own copy: the opener takes out what it used (the place in the file, the key).
            var own: OpaquePointer?
            av_dict_copy(&own, options?.pointee, 0)
            if case .list = kind {} else if !Self.isPartUnderAKey(url, own) { goOnAfterABreak(&own, isFilm: isFilm) }
            let result = ffmpegOpen(s, pb, url, flags, &own)
            av_dict_free(&own)
            if result >= 0 {
                if case .piece(let at) = kind, at != 0, let gap {
                    if isThere(gap, s) {
                        // The server was only away. The film is opened again at its place, and nothing of it is left out.
                        _ = ffmpegClose?(s, pb.pointee)
                        pb.pointee = nil
                        gaveUp = true
                        return Self.failed
                    }
                    self.gap = nil
                }
                var isFirst = false
                if case .piece(let at) = kind { isFirst = places[at]?.delivered != true }
                came(kind)
                if case .piece = kind, let clockStart, Self.isText(url), let read = pb.pointee { pb.pointee = retimed(s, read, clockStart, isFirst: isFirst) }
                return result
            }
            if result == NetworkError.exit || Self.isInterrupted(s) { return NetworkError.exit }
            let refused = Self.isRefusal(result), limit = limit(kind, isFilm: isFilm, refused: refused)
            // An answer comes at once, silence takes its time: a refusal is asked again twice, everything else at least once.
            let left = limit - (refused ? waited : Self.now() - began)
            guard limit > 0, waited == 0 || left > 0.01 else {
                stayedAway(kind, isFilm: isFilm, result, url, options?.pointee, since: began)
                return result
            }
            let wait = min(pause, max(left, 0.5)), until = Self.now() + wait
            while Self.now() < until {
                if Self.isInterrupted(s) { return NetworkError.exit }
                Thread.sleep(forTimeInterval: 0.02)
            }
            waited += wait
            pause = min(8, pause * 2)
        }
    }

    private func close(_ s: UnsafeMutablePointer<AVFormatContext>, _ pb: UnsafeMutablePointer<AVIOContext>?) -> Int32 {
        if let inner = reel_kept_close(pb) { return ffmpegClose?(s, inner) ?? Self.failed }
        // A piece that broke off in its middle and could not be gone on with: the list reader takes the next one.
        if let pb, s.pointee.duration > 0, pb.pointee.error != 0, pb.pointee.error != REEL_AVERROR_EOF, pb.pointee.error != NetworkError.exit { holes += 1 }
        if let pb, moved.remove(UInt(bitPattern: pb)) != nil {
            var own: UnsafeMutablePointer<AVIOContext>? = pb
            av_freep(&pb.pointee.buffer)
            avio_context_free(&own)
            return 0
        }
        return ffmpegClose?(s, pb) ?? Self.failed
    }

    /// FFmpeg's list reader takes the times of a text piece as they stand and does not read its time map (X-TIMESTAMP-MAP), which says what they mean on the
    /// pictures' clock: in a stream that starts at 10 s every line came 10 s early. The piece is read here and handed on with its times on that clock, so
    /// the list reader's own jumps and catching up count right too. (A piece is a few hundred bytes, or the whole track.)
    private func retimed(_ s: UnsafeMutablePointer<AVFormatContext>, _ read: UnsafeMutablePointer<AVIOContext>, _ start: Double, isFirst: Bool) -> UnsafeMutablePointer<AVIOContext> {
        var data = Data(), part = [UInt8](repeating: 0, count: 32 << 10)
        while data.count < 8 << 20 {
            let count = avio_read(read, &part, Int32(part.count))
            guard count > 0 else { break }
            data.append(contentsOf: part[0..<Int(count)])
        }
        _ = close(s, read)   // (which notes a piece that broke off)
        var text = autoreleasepool { WebVTTTimeMap.apply(to: data, clockStart: start) } ?? data   // (the thread that reads has no pool of its own)
        // The list reader takes the first line it sees for the beginning of the whole list, and after every jump leaves out as much as that line came late.
        if isFirst { text.append(WebVTTTimeMap.beginning(start)) }
        let buffer = av_malloc(max(1, text.count))!.assumingMemoryBound(to: UInt8.self)
        text.copyBytes(to: buffer, count: text.count)
        // (Without a function that reads, FFmpeg takes the buffer for all there is.)
        let context = avio_alloc_context(buffer, Int32(text.count), 0, nil, nil, nil, nil)!
        moved.insert(UInt(bitPattern: context))
        return context
    }

    /// Which request this is, told by where the connection is to be put. Lists and keys: a variable of the function that asks (only lists ask for a connection
    /// that is kept). Pieces: a field of their playlist, which has a second one right behind it for the piece that is loaded ahead.
    private func kind(of pb: UnsafeMutableRawPointer, _ options: OpaquePointer?) -> Kind {
        let at = UInt(bitPattern: pb), thread = pthread_self(), top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        if at < top, top - at <= UInt(pthread_get_stacksize_np(thread)) {
            return av_dict_get(options, "multiple_requests", nil, 0) != nil ? .list : .piece(0)
        }
        // (A playlist's own field always comes first, and a playlist takes more than 4 KB.)
        if places[at] == nil {
            if places.keys.contains(where: { at > $0 && at - $0 < 4096 }) { return .ahead }
            places[at] = Place()
        }
        return .piece(at)
    }

    /// How long a request is made again after it failed; 0 is not at all.
    private func limit(_ kind: Kind, isFilm: Bool, refused: Bool) -> Double {
        guard isOpen else { return 0 }
        switch kind {
        // The list reader asks again when the piece's turn comes; a wait here would hold up the one that is being read.
        case .ahead: return 0
        // (FFmpeg asks for a list that did not come at every further read, and then for the next one: only the first was waited for.)
        case .list: return isLost ? 0 : refused ? Self.shortPatience : patience
        case .piece(let place):
            // After one that was waited for in vain, the next ones get one try each: a hole is hopped over.
            guard let known = places[place], known.delivered, known.missing == 0, !known.tookPatience else { return 0 }
            // In a broadcast a piece that is refused has fallen out of the list, and waiting for one makes the next ones fall out too.
            return isFilm ? (refused ? Self.shortPatience : patience) : (refused ? 0 : Self.shortPatience)
        }
    }

    private func came(_ kind: Kind) {
        switch kind {
        case .ahead: break
        case .list: if listFailure != nil { listFailure = nil; session?.noteList(failure: nil) }
        case .piece(let at):
            if let place = places[at], place.missing > 0, place.tookPatience { patience = max(Self.shortPatience, patience / 2) }
            places[at] = Place(delivered: true)
            missingText.remove(at)
        }
    }

    private func stayedAway(_ kind: Kind, isFilm: Bool, _ result: Int32, _ url: UnsafePointer<CChar>?, _ options: OpaquePointer?, since began: Double) {
        switch kind {
        case .ahead: break
        case .list: if isOpen { listFailure = result; session?.noteList(failure: result) }
        case .piece(let at):
            guard isFilm else { places[at]?.tookPatience = !Self.isRefusal(result); return }   // pieces of a broadcast come and go; its list says when it is lost
            holes += 1
            if !isOpen, places[at]?.delivered != true, !Self.isText(url) {
                missingAtStart += 1
                if isRetry, let known = session?.missingAtStart, missingAtStart > known { gaveUp = true }
            }
            // Subtitles that are missing do not end a film, and picture and sound stand still for one piece of them only.
            if Self.isText(url) { missingText.insert(at) }
            guard var place = places[at], place.delivered else { return }
            if Self.isText(url) { places[at]?.tookPatience = true; return }
            if place.missing == 0 { place.since = began; place.tookPatience = !Self.isRefusal(result) }
            place.missing += 1
            places[at] = place
            // A missing piece is hopped over; a server that is away, or refuses everything from here on, is not taken for a film full of holes.
            if let gap { gaveUp = Self.now() > gap.until; return }
            guard place.missing >= 10 || place.missing >= 2 && Self.now() - place.since >= patience else { return }
            // (The pieces behind a gap are asked for once each, for as long as one piece would be waited for. Without the key there is nothing behind it.)
            if let url, at != 0, isKnownGap?() == true { gap = Gap(url, options, until: Self.now() + patience) } else { gaveUp = true }
        }
    }

    /// Whether a piece that was missing a moment ago can be loaded now.
    private func isThere(_ gap: Gap, _ s: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        var connection: UnsafeMutablePointer<AVIOContext>?, own: OpaquePointer?
        av_dict_copy(&own, gap.options, 0)
        defer { av_dict_free(&own) }
        guard let ffmpegOpen, ffmpegOpen(s, &connection, gap.url, AVIO_FLAG_READ, &own) >= 0 else { return false }
        _ = ffmpegClose?(s, connection)
        return true
    }

    /// A piece whose connection breaks goes on where it stopped (FFmpeg hands the list's pieces none of Reel's options). Only where the server can do that:
    /// a piece that began again from its start would be played twice. The waits are 0, 1, 3, 7 ... s, up to the longest allowed.
    private func goOnAfterABreak(_ options: inout OpaquePointer?, isFilm: Bool) {
        av_dict_set_int(&options, "reconnect", 1, 0)
        av_dict_set_int(&options, "reconnect_delay_max", isFilm ? Int64(patience / 2) : 1, 0)
    }

    /// A part of a file with a key: FFmpeg's decryption reads past the end of the part, which the web reader would take for a break and wait for more.
    private static func isPartUnderAKey(_ url: UnsafePointer<CChar>?, _ options: OpaquePointer?) -> Bool {
        url.map { strncmp($0, "crypto", 6) == 0 } ?? false && av_dict_get(options, "end_offset", nil, 0) != nil
    }

    /// The server answered, and the answer was no. "Too many requests" is a busy server.
    private static func isRefusal(_ code: Int32) -> Bool {
        [NetworkError.badRequest, NetworkError.unauthorized, NetworkError.forbidden, NetworkError.notFound, NetworkError.otherClient, NetworkError.invalidData, NetworkError.protocolNotFound, -EINVAL].contains(code)
    }

    private static func isText(_ url: UnsafePointer<CChar>?) -> Bool {
        guard let url, let address = URL(string: String(cString: url)) else { return false }
        return ["vtt", "webvtt"].contains(address.pathExtension.lowercased())
    }

    private static func isInterrupted(_ s: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        let ask = s.pointee.interrupt_callback
        return ask.callback.map { $0(ask.opaque) != 0 } ?? false
    }
}

/// The time map of a WebVTT piece of an HLS stream: "MPEGTS:900000,LOCAL:00:00:00.000" says that a cue at LOCAL belongs to the picture stamped MPEGTS.
enum WebVTTTimeMap {
    /// The 33-bit clock of 90 kHz turns over after this many seconds.
    static let wrap = 8_589_934_592.0 / 90_000
    private static let cue = try! NSRegularExpression(pattern: #"^([ \t]*)((?:\d+:)?\d+:\d+\.\d+)([ \t]*-->[ \t]*)((?:\d+:)?\d+:\d+\.\d+)"#, options: .anchorsMatchLines)

    /// The piece with its cue times on the pictures' clock, which starts at `clockStart`; nil when nothing is to move (no map, or the times are on it already).
    static func apply(to data: Data, clockStart: Double) -> Data? {
        guard let text = String(data: data, encoding: .utf8), let map = map(of: text) else { return nil }
        // (Built from the front in one go: replacing inside a long text that is not plain ASCII walks through it every time.)
        var out = "", done = text.startIndex, moves = false
        for match in cue.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let first = Range(match.range(at: 2), in: text), let last = Range(match.range(at: 4), in: text),
                  let begins = seconds(text[first]), let ends = seconds(text[last]), begins.isFinite, ends.isFinite else { continue }
            // Of all the turns of the clock, the one that puts this line nearest to where the pictures are.
            let place = map.clock + begins - map.local, shift = place - ((place - clockStart) / wrap).rounded() * wrap - begins
            if abs(shift) > 0.001 { moves = true }
            out += text[done..<first.lowerBound]
            out += stamp(max(0, begins + shift), like: text[first])
            out += text[first.upperBound..<last.lowerBound]
            out += stamp(max(0, ends + shift), like: text[last])
            done = last.upperBound
        }
        out += text[done...]
        return moves ? Data(out.utf8) : nil
    }

    /// What the header says: the pictures' clock at LOCAL, both in seconds.
    private static func map(of text: String) -> (clock: Double, local: Double)? {
        // Only the header, which ends with the first empty line.
        // ("\r\n" is one character to Swift: `isNewline`, not "\n".)
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.isEmpty { return nil }
            guard line.hasPrefix("X-TIMESTAMP-MAP=") else { continue }
            var clock: Double?, local: Double?
            for part in line.dropFirst("X-TIMESTAMP-MAP=".count).split(separator: ",") {
                let pair = part.trimmingCharacters(in: .whitespaces)
                if pair.hasPrefix("MPEGTS:") { clock = Double(pair.dropFirst(7)) }
                if pair.hasPrefix("LOCAL:") { local = seconds(pair.dropFirst(6)) }
            }
            guard let clock, let local, clock.isFinite, local.isFinite else { return nil }
            return (clock / 90_000, local)
        }
        return nil
    }

    /// A line without words at the beginning of the pictures.
    static func beginning(_ clockStart: Double) -> Data {
        let time = stamp(max(0, clockStart), like: "::")
        return Data("\n\n\(time) --> \(time)\n<i></i>\n".utf8)
    }

    private static func seconds(_ text: some StringProtocol) -> Double? {
        let parts = text.split(separator: ":").map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }

    /// As long as the time it takes the place of, where that can be: a piece can be a range of a file, and its length is then in the list.
    private static func stamp(_ time: Double, like old: Substring) -> String {
        let milliseconds = Int((min(time, 1e9) * 1000).rounded())
        if milliseconds < 3_600_000, old.count(where: { $0 == ":" }) == 1 { return String(format: "%02d:%02d.%03d", milliseconds / 60_000, milliseconds / 1000 % 60, milliseconds % 1000) }
        return String(format: "%02d:%02d:%02d.%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
