import CFFmpeg
import CoreMedia
import Foundation
import ImageIO
import VideoToolbox

/// The trial's check (PLAN.md 5): runs only when the person asks, reads and never writes, and gives a text they can copy that holds
/// no name, no title, no address, no number of anything on the server and no token.
enum PlexSelfCheck {
    /// What FFmpeg found when it opened the original file.
    struct Probe: Sendable, Equatable {
        var opened = false
        /// FFmpeg's own words for a failure. Never an address.
        var failure = ""
        var openMilliseconds = 0
        var jumpEarly: Int?
        var jumpLate: Int?
        var codec = ""
    }

    static func run(_ client: PlexServerClient, item: PlexItemID, secretNames: [String] = [],
                    probe: @escaping @Sendable (OpenableMedia) async -> Probe = PlexSelfCheck.ffmpegProbe) async -> String {
        var lines = ["Reel \(PlexIdentity.version), macOS \(PlexIdentity.platformVersion)"]
        var secrets = secretNames
        do {
            try await examine(client, item: item, probe: probe, lines: &lines, secrets: &secrets)
        } catch {
            let said = (error as? PlexError)?.sentence ?? "Something went wrong."
            lines.append("Stopped: \(said)")
        }
        return scrub(lines.joined(separator: "\n"), of: secrets)
    }

    private struct Identity: Decodable, Sendable {
        let version: String?
        private enum Key: String, CodingKey { case MediaContainer, version }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            version = ((try? box.nestedContainer(keyedBy: Key.self, forKey: .MediaContainer)) ?? box).words(.version)
        }
    }

    /// The title as the pages read it, and every name in it, so that none stays in the text. (One the pages would leave out is examined too: that is what the check is for.)
    private struct Title: Decodable, Sendable {
        let media: [PlexMediaAnswer]
        let markers: Int, chapters: Int
        let duration: Float
        let names: [String]
        private enum Key: String, CodingKey { case title, grandparentTitle, parentTitle, originalTitle, duration, Media }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            let answer = try? PlexItemAnswer(from: decoder)
            media = answer?.media ?? box.list(PlexMediaAnswer.self, .Media)
            (markers, chapters) = (answer?.markers.count ?? 0, answer?.chapters.count ?? 0)
            duration = answer?.title.duration ?? Float(box.number(.duration, at: 1e9) / 1000)
            names = [Key.title, .grandparentTitle, .parentTitle, .originalTitle].compactMap { box.words($0) }
        }
    }

    private struct Titles: Decodable, Sendable {
        struct Container: Decodable, Sendable { let Metadata: PlexList<Title>? }
        let MediaContainer: Container
    }

    private static func examine(_ client: PlexServerClient, item: PlexItemID, probe: @Sendable (OpenableMedia) async -> Probe,
                                lines: inout [String], secrets: inout [String]) async throws {
        let identity = try await client.send(PlexRequest<Identity>(path: "/identity"))
        lines.append("Server version: \(word(identity.version, 40))")
        if let connection = await client.connection() {
            secrets += [connection.address, connection.uri.host() ?? ""]
            lines.append("Reached: \(connection.reach.words.lowercased()), \(connection.isEncrypted ? "encrypted" : "not encrypted")")
        }
        let id = item.raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let found = try await client.send(PlexRequest<Titles>(path: "/library/metadata/\(id)", query: [("includeMarkers", "1"), ("includeChapters", "1")]))
        guard let title = found.MediaContainer.Metadata?.items.first else { throw PlexError.gone }
        secrets += title.names
        guard let media = title.media.first, let part = media.parts.first else {
            lines.append("File: the server names none for this title")
            return
        }
        secrets += [part.key]
        lines.append("File: \(word(media.container, 8)), \(word(media.videoCodec, 16)) \(word(media.profile, 16)), \(media.width)x\(media.height), sound \(word(media.audioCodec, 16))")

        let session = UUID().uuidString
        let home = await client.connection()?.reach == .home
        var decision = PlexRequest<PlexDecision>(path: "/video/:/transcode/universal/decision",
                                             query: [("path", "/library/metadata/\(item.raw)"), ("mediaIndex", "0"), ("partIndex", "0"), ("protocol", "http"),
                                                     ("directPlay", "1"), ("directStream", "0"), ("hasMDE", "1"), ("location", home ? "lan" : "wan")])
        decision.headers = [("X-Plex-Session-Identifier", session), ("X-Plex-Client-Profile-Name", "Generic")]
        do {
            let said = try await client.send(decision)
            let code = said.directPlayCode ?? said.generalCode
            lines.append("Server's decision: \(code.map(String.init) ?? "no code") \(PlexError.plain(said.generalText).map { String($0.prefix(120)) } ?? "")")
        } catch {
            lines.append("Server's decision: \(error.sentence)")
        }

        let playable = try await client.openable(path: part.key, session: session)
        if playable.url.scheme == "https" {
            lines.append("Certificate: macOS accepts it\(playable.needsExtendedEngine ? ", after fetching a link the server did not send" : "")")
            lines.append("Root: \(rootKind(playable.certificateFile))")
        }
        lines.append("Ranges: \(await client.takesRanges(playable) ? "yes" : "no")")

        let result = await probe(playable)
        if result.opened {
            if playable.url.scheme == "https" { lines.append("Reel's own reader accepts the certificate: yes") }
            lines.append("Opened in \(result.openMilliseconds) ms; jump in the first third \(result.jumpEarly.map { "\($0) ms" } ?? "failed"), in the last third \(result.jumpLate.map { "\($0) ms" } ?? "failed")")
        } else {
            lines.append("Reel's own reader could not open it: \(result.failure)")
        }
        let codec = result.codec.isEmpty ? media.videoCodec : result.codec
        let container = media.container.lowercased()
        let system = ["mp4", "mov", "m4v"].contains(container) && !playable.needsExtendedEngine
        lines.append("Codec: \(word(codec, 16)); player: \(system ? "the system's" : "Reel's own"); this Mac's media engine decodes it: \(decodes(codec) ? "yes" : "no")")

        lines.append("Markers: \(title.markers == 0 ? "no" : "yes (\(title.markers))"); chapters: \(title.chapters)")
        // (Milliseconds; what a server says was cut to a sensible size when it was read.)
        let middle = Int(Double(title.duration > 0 ? title.duration : Float(part.duration)) * 1_000 / 2)
        if let picture = try? await client.data(path: "/library/parts/\(part.id)/indexes/sd/\(middle)", query: [], maxBytes: 4 << 20, seconds: 10),
           let size = pixels(picture) {
            lines.append("Preview pictures: \(size.0)x\(size.1), \(picture.count) bytes")
        } else {
            lines.append("Preview pictures: none")
        }
    }

    /// Words of a server's that may stand in the text: short, plain letters and digits.
    private static func word(_ text: String?, _ most: Int) -> String {
        guard let text, !text.isEmpty else { return "?" }
        let fine = text.count <= most && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._- +".contains($0)) }
        return fine ? text : "other"
    }

    /// Only the names of well-known public authorities are said; a private one could name the person.
    private static func rootKind(_ file: String?) -> String {
        guard let file, let text = try? String(contentsOfFile: file, encoding: .utf8),
              let last = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").last,
              let der = Data(base64Encoded: last.components(separatedBy: "-----END")[0], options: .ignoreUnknownCharacters),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let name = SecCertificateCopySubjectSummary(certificate) as String? else { return "unknown" }
        return ["ISRG", "DigiCert", "GlobalSign", "USERTrust", "Amazon", "GTS ", "Baltimore"].contains { name.hasPrefix($0) } ? name : "another root"
    }

    private static func decodes(_ codec: String) -> Bool {
        let types: [String: CMVideoCodecType] = ["h264": kCMVideoCodecType_H264, "hevc": kCMVideoCodecType_HEVC, "av1": kCMVideoCodecType_AV1,
                                                 "vp9": kCMVideoCodecType_VP9, "mpeg2video": kCMVideoCodecType_MPEG2Video]
        guard let type = types[codec.lowercased()] else { return false }
        return type == kCMVideoCodecType_H264 || VTIsHardwareDecodeSupported(type)
    }

    private static func pixels(_ data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let found = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = found[kCGImagePropertyPixelWidth] as? Int, let height = found[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// The last barrier: whatever a server put into its words, names, addresses and numbers of this person's go out.
    static func scrub(_ text: String, of secrets: [String]) -> String {
        var out = NetworkSource.redactLogLine(text)
        for secret in secrets.filter({ $0.count >= 3 }).sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(of: secret, with: "…", options: .caseInsensitive)
        }
        // (Not the version line: a server's version has four numbers too.)
        let address = #"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.-])|(?:[0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:]+"#
        return out.components(separatedBy: "\n").map { line in
            line.hasPrefix("Server version:") || line.hasPrefix("Reel ") ? line : line.replacingOccurrences(of: address, with: "…", options: .regularExpression)
        }.joined(separator: "\n")
    }

    // MARK: FFmpeg

    /// Opens the original as the player would (the same checks of the certificate), and jumps into its first and last third.
    @Sendable static func ffmpegProbe(_ media: OpenableMedia) async -> Probe {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: probeNow(media)) }
        }
    }

    private static func probeNow(_ media: OpenableMedia) -> Probe {
        var result = Probe()
        guard PlexURLTransport.mayBeAsked(media.url) else { result.failure = "not on this Mac"; return result }
        _ = FFmpeg.configure
        let token = IOInterruptToken()
        let limit = DispatchWorkItem { token.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: limit)
        defer { limit.cancel() }
        guard let allocated = avformat_alloc_context() else { return result }
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(token.flag)
        // As the player does: one file, or nothing. A list of parts in its place could name other hosts, and none of them is asked.
        let gate = PieceOpener(allocated, session: nil, mode: .normal, isPlayer: false, refusesParts: true)
        defer { withExtendedLifetime(gate) {} }   // (declared first, so it ends last: it has to outlive the context)
        // What FFmpeg writes about this server goes into the log without its address.
        SourceItems.noteServer(media.url)
        var options: OpaquePointer?
        var list = [("protocol_whitelist", "http,https,tls,tcp"), ("rw_timeout", "15000000"), ("timeout", "15000000"),
                    ("max_redirects", "0"), ("user_agent", "Reel"), ("tls_verify", "1")]
        if let file = media.certificateFile { list.append(("ca_file", file)) }
        for (name, value) in list { av_dict_set(&options, name, value, 0) }
        var context: UnsafeMutablePointer<AVFormatContext>? = allocated
        let start = ContinuousClock.now
        func milliseconds(since from: ContinuousClock.Instant) -> Int {
            let passed = from.duration(to: .now).components
            return Int(passed.seconds) * 1_000 + Int(passed.attoseconds / 1_000_000_000_000_000)
        }
        var status = avformat_open_input(&context, media.url.absoluteString, nil, &options)
        av_dict_free(&options)
        defer { if context != nil { avformat_close_input(&context) } }
        if status >= 0, let context { status = avformat_find_stream_info(context, nil) }
        if gate.refusedParts {
            result.failure = "the server sent a list of parts in place of the film"
            return result
        }
        guard status >= 0, let context else {
            var buffer = [CChar](repeating: 0, count: 128)
            av_strerror(status, &buffer, buffer.count)
            result.failure = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return result
        }
        result.opened = true
        result.openMilliseconds = milliseconds(since: start)
        for index in 0..<Int(context.pointee.nb_streams) {
            guard let parameters = context.pointee.streams[index]?.pointee.codecpar, parameters.pointee.codec_type == AVMEDIA_TYPE_VIDEO else { continue }
            result.codec = String(cString: avcodec_get_name(parameters.pointee.codec_id))
            break
        }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        func jump(_ part: Double) -> Int? {
            let length = context.pointee.duration
            guard length > 0 else { return nil }
            let from = ContinuousClock.now
            guard av_seek_frame(context, -1, Int64(Double(length) * part), AVSEEK_FLAG_BACKWARD) >= 0, av_read_frame(context, packet) >= 0 else { return nil }
            av_packet_unref(packet)
            return milliseconds(since: from)
        }
        result.jumpEarly = jump(1.0 / 6)
        result.jumpLate = jump(5.0 / 6)
        return result
    }
}

extension PlexServerClient {
    /// Whether the file is handed out in pieces: two bytes are asked for.
    func takesRanges(_ media: OpenableMedia) async -> Bool {
        var request = PlexIdentity.request(media.url, client: clientIdentifier)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await transportForCheck.data(for: request, maxBytes: 64 << 10, seconds: 10) else { return false }
        return response.statusCode == 206
    }
}
