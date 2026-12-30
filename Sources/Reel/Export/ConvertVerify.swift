import CFFmpeg
import Foundation

/// Opens a finished file again and compares it with what the plan promised.
enum ConvertVerify {
    struct Check: Equatable, Sendable {
        var name: String
        var passed: Bool
        var detail: String
    }

    static func fourCC(_ tag: UInt32) -> String {
        let bytes = [UInt8(tag & 0xff), UInt8((tag >> 8) & 0xff), UInt8((tag >> 16) & 0xff), UInt8((tag >> 24) & 0xff)]
        return String(bytes: bytes.map { $0 >= 32 && $0 < 127 ? $0 : 63 }, encoding: .ascii) ?? "????"
    }

    /// Codec tag of a stream in the written file (for example "hvc1").
    static func codecTag(of url: URL, streamIndex: Int) -> String? {
        guard let d = try? Demuxer(url: url, sharesNetworkSession: false), streamIndex < d.streamCount else { return nil }
        return fourCC(d.codecParameters(streamIndex).pointee.codec_tag)
    }

    /// Size and change date of a local source, read before and after a job: a file that was cut short or rewritten while it was being read gives a new file that is not whole.
    struct SourceStamp: Equatable, Sendable {
        var size: Int64
        var modified: Date
        init?(_ url: URL) {
            // stat, not URL resource values: a URL object caches those, and the second read would return the first answer.
            var info = stat()
            guard url.isFileURL, stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            self.size = Int64(info.st_size)
            self.modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
    }

    /// A failed check when the original is still there but is not what it was when the job began (nil otherwise: unchanged, not a local file, or gone, where what was read is complete).
    static func sourceChangedCheck(before: SourceStamp?, source: URL) -> Check? {
        guard let before, let after = SourceStamp(source), after != before else { return nil }
        return Check(name: "Original unchanged", passed: false, detail: "The original file changed while it was being converted (\(after.size < before.size ? "it got shorter" : "it was rewritten")), so the new file may be incomplete.")
    }

    static let partsLoaded = "Parts loaded"
    /// A failed check when parts of a film from a web server are missing (nil otherwise).
    static func missingPartsCheck(_ result: ConvertResult) -> Check? {
        result.missesParts ? Check(name: partsLoaded, passed: false, detail: "Parts of the original could not be loaded.") : nil
    }

    static func verify(plan: ConvertPlan, source: MediaInfo, request: ConvertRequest, output: URL, measuredSeconds: Double? = nil) -> [Check] {
        var checks: [Check] = []
        guard let out = try? MediaProbe.probe(output) else {
            return [Check(name: "Opens again", passed: false, detail: "The new file could not be opened.")]
        }
        checks.append(Check(name: "Opens again", passed: true, detail: "\(out.containerLongName.isEmpty ? out.container : out.containerLongName), \(out.streams.count) tracks"))

        // Track counts by kind.
        let kept = plan.keptTracks
        func count(_ kind: StreamInfo.Kind, in streams: [StreamInfo]) -> Int { streams.filter { $0.kind == kind && !$0.isAttachedPicture }.count }
        for kind in [StreamInfo.Kind.video, .audio, .subtitle] {
            let want = kept.filter { $0.kind == kind && !isAttached($0, source) }.count
            let got = count(kind, in: out.streams)
            checks.append(Check(name: "\(kind.rawValue.capitalized) tracks", passed: want == got, detail: "planned \(want), found \(got)"))
        }

        // Duration within one frame (stream copy cut at key frames may start earlier: allow a whole key-frame interval).
        // A rate the file does not say (0): half a second, for its last picture has no stated length either.
        let stated = source.primaryVideo?.frameRate ?? 0
        let fps = stated > 0 ? max(stated, 1) : 3
        var tolerance = 1.5 / fps
        if plan.trimStart != nil, !plan.reencodesVideo { tolerance = 12 }
        if source.isAudioOnly || plan.container == .ipod || plan.container == .mp3 { tolerance = max(tolerance, 0.1) }
        // A disc states a title's length from its tables, which can differ from the stream by a few tenths of a second.
        let isDisc = source.containerLongName.hasPrefix("DVD-Video") || source.containerLongName.hasPrefix("Blu-ray")
        if isDisc { tolerance = max(tolerance, 0.5) }
        if plan.duration > 0 {
            var delta = abs(out.duration - plan.duration)
            // Containers sometimes state a length that includes padding; the length actually written is the second witness.
            // For a disc title it only counts when it is itself about the title's length: a copy that lost a part agrees with itself.
            if let measuredSeconds, delta > tolerance, !isDisc || abs(measuredSeconds - plan.duration) <= max(2, plan.duration * 0.02) {
                delta = min(delta, abs(out.duration - measuredSeconds))
            }
            // A copy cut at the end can hold the few pictures that the last ones asked for are built on: longer, never shorter.
            let copiesPicture = !plan.reencodesVideo && kept.contains { $0.kind == .video && !isAttached($0, source) }
            if plan.trimEnd != nil, plan.trimStart == nil, copiesPicture, out.duration > plan.duration { tolerance = max(tolerance, 17 / fps) }
            let ok = delta <= tolerance || (plan.trimStart != nil && !plan.reencodesVideo && out.duration >= plan.duration - tolerance && delta <= tolerance)
            checks.append(Check(name: "Length", passed: ok, detail: String(format: "expected %.3f s, found %.3f s (allowed %.3f s)", plan.duration, out.duration, tolerance)))
        }

        // A clip whose picture begins well after its sound, although the original has a picture there: the length alone does not show it.
        if let trim = plan.trimStart, let picture = out.primaryVideo?.startTime, let sound = out.audioStreams.first?.startTime, picture - sound > 0.5,
           let first = source.primaryVideo?.startTime, first - (source.streams.compactMap(\.startTime).min() ?? first) <= trim, showsPicture(source, request.source, by: trim) {
            checks.append(Check(name: "Picture from the start", passed: false, detail: String(format: "The picture begins %.1f s after the sound.", picture - sound)))
        }

        // Codecs, tags, HDR, languages.
        let outVideo = out.primaryVideo
        if let planned = kept.first(where: { $0.kind == .video && !isAttached($0, source) }), let v = outVideo {
            switch planned.action {
            case .encodeVideo(let e):
                let want = e.encoder.hasPrefix("hevc") ? "hevc" : e.encoder.hasPrefix("h264") ? "h264" : "prores"
                checks.append(Check(name: "Picture codec", passed: v.codecName == want, detail: "expected \(want), found \(v.codecName)"))
                if want == "hevc", plan.container.isAppleBox, let tag = codecTag(of: output, streamIndex: v.index) {
                    checks.append(Check(name: "HEVC tag", passed: tag == "hvc1", detail: "tag \(tag)"))
                }
                if let src = source.primaryVideo {
                    if e.toneMap {
                        checks.append(Check(name: "Standard range", passed: !v.isHDR, detail: "transfer \(v.hdr.transfer ?? "unspecified")"))
                    } else if src.isHDR {
                        let same = v.hdr.transfer == src.hdr.transfer && v.hdr.primaries == src.hdr.primaries
                        checks.append(Check(name: "HDR kept", passed: same, detail: "source \(src.hdr.transfer ?? "-")/\(src.hdr.primaries ?? "-"), new \(v.hdr.transfer ?? "-")/\(v.hdr.primaries ?? "-")"))
                        if src.hdr.maxCLL != nil || src.hdr.maxLuminance != nil {
                            let carried = (src.hdr.maxCLL == nil || v.hdr.maxCLL == src.hdr.maxCLL) && (src.hdr.maxLuminance == nil || v.hdr.maxLuminance == src.hdr.maxLuminance)
                            checks.append(Check(name: "HDR brightness data", passed: carried, detail: "MaxCLL \(src.hdr.maxCLL.map(String.init) ?? "-") → \(v.hdr.maxCLL.map(String.init) ?? "-"), peak \(src.hdr.maxLuminance.map { String(Int($0)) } ?? "-") → \(v.hdr.maxLuminance.map { String(Int($0)) } ?? "-")"))
                        }
                        checks.append(Check(name: "Bit depth", passed: v.bitDepth >= 10, detail: "\(v.bitDepth)-bit"))
                    }
                    if e.width == v.width || e.height == v.height {
                        checks.append(Check(name: "Size", passed: v.width == e.width && v.height == e.height, detail: "\(v.width)×\(v.height)"))
                    } else {
                        checks.append(Check(name: "Size", passed: false, detail: "expected \(e.width)×\(e.height), found \(v.width)×\(v.height)"))
                    }
                }
            case .copy, .copyRetagged:
                if let src = source.streams.first(where: { $0.index == planned.sourceIndex }) {
                    checks.append(Check(name: "Picture codec", passed: v.codecName == src.codecName, detail: "\(src.codecName) → \(v.codecName)"))
                    if src.isHDR { checks.append(Check(name: "HDR kept", passed: v.hdr.transfer == src.hdr.transfer && v.hdr.primaries == src.hdr.primaries, detail: "\(v.hdr.transfer ?? "-")")) }
                    if src.hdr.dolbyVisionProfile != nil, plan.container != .mov {
                        checks.append(Check(name: "Dolby Vision kept", passed: v.hdr.dolbyVisionProfile == src.hdr.dolbyVisionProfile, detail: "profile \(src.hdr.dolbyVisionProfile.map(String.init) ?? "-") → \(v.hdr.dolbyVisionProfile.map(String.init) ?? "-")"))
                    }
                    if case .copyRetagged(let tag) = planned.action, let found = codecTag(of: output, streamIndex: v.index) {
                        checks.append(Check(name: "HEVC tag", passed: found == tag, detail: "tag \(found)"))
                    }
                }
            default: break
            }
        }
        // Languages and flags of audio / subtitles, in order.
        let plannedLanguages = kept.filter { $0.kind == .audio || $0.kind == .subtitle }
            .compactMap { p in source.streams.first(where: { $0.index == p.sourceIndex }).map { ($0.kind, $0.language, $0.isDefault && plan.keepsDefaultMark(p, of: source), $0.isForced) } }
        let outLanguages = out.streams.filter { $0.kind == .audio || $0.kind == .subtitle }.map { ($0.kind, $0.language, $0.isDefault, $0.isForced) }
        let rawContainers: [OutputContainer] = [.ac3, .eac3, .mp3, .flac, .adts, .opus]
        if !plannedLanguages.isEmpty, plannedLanguages.count == outLanguages.count, !rawContainers.contains(plan.container) {
            let langOK = zip(plannedLanguages, outLanguages).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            let flagOK = zip(plannedLanguages, outLanguages).allSatisfy { (!$0.2 || $1.2) && $0.3 == $1.3 }
            checks.append(Check(name: "Languages", passed: langOK, detail: outLanguages.map { $0.1 ?? "und" }.joined(separator: ", ")))
            checks.append(Check(name: "Default and forced flags", passed: flagOK, detail: outLanguages.map { ($0.2 ? "default" : "") + ($0.3 ? " forced" : "") }.joined(separator: ", ")))
        }
        // Chapters.
        if (plan.container.isAppleBox || plan.container.isMatroska), !source.chapters.isEmpty, plan.trimStart == nil, plan.trimEnd == nil {
            checks.append(Check(name: "Chapters", passed: out.chapters.count == source.chapters.count, detail: "\(source.chapters.count) → \(out.chapters.count)"))
        }
        // Audio codec as planned.
        for planned in kept where planned.kind == .audio {
            if case .encodeAudio(let a) = planned.action {
                let want = a.encoder == "aac_at" ? "aac" : a.encoder == "libmp3lame" ? "mp3" : a.encoder.hasPrefix("pcm") ? a.encoder : a.encoder
                let found = out.audioStreams.map(\.codecName)
                checks.append(Check(name: "Sound codec", passed: found.contains(want), detail: "expected \(want), found \(found.joined(separator: ", "))"))
            }
        }
        return checks
    }

    /// Whether the original itself shows a picture by this place: a broadcast recorded from the middle of a group of pictures shows none before its first key picture.
    private static func showsPicture(_ info: MediaInfo, _ url: URL, by place: Double) -> Bool {
        guard let index = info.primaryVideo?.index, let demuxer = try? Demuxer(url: url, sharesNetworkSession: false), index < demuxer.streamCount else { return false }
        demuxer.setActiveStreams([index])
        for _ in 0..<4000 {
            guard case .packet(let packet) = demuxer.readPacket() else { return false }
            guard packet.streamIndex == index, packet.pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 else { continue }
            let time = packet.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointer.pointee.pts : packet.pointer.pointee.dts
            return (FFmpeg.seconds(time, demuxer.timeBase(index)) ?? .infinity) - demuxer.startOffsetSeconds <= place
        }
        return false
    }

    private static func isAttached(_ t: TrackPlan, _ source: MediaInfo) -> Bool {
        source.streams.first(where: { $0.index == t.sourceIndex })?.isAttachedPicture ?? false
    }

    /// Plain text for the CLI and the Conversions window.
    static func summary(_ checks: [Check]) -> String {
        checks.map { "  \($0.passed ? "ok  " : "FAIL") \($0.name): \($0.detail)" }.joined(separator: "\n")
    }
}
