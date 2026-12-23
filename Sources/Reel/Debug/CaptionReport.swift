import Foundation

/// `Reel --captions FILE [--field 1|2 | --channel cc1..cc4|t1..t4|s1..s6] [--latency MS]`: what closed captions a file carries and what they say, without a window.
/// For a video: the CC1/CC3 channels found in its first seconds, then the cues of the chosen field (CC1 by default) and what reading
/// them cost. For an .scc or .mcc file: the cues. Times are on the player's timeline.
enum CaptionReport {
    static func lines(for url: URL, channel: CaptionChannel?, latency: Int, own608: Bool = false) -> [String] {
        var out = ["file: \(url.lastPathComponent)"]
        if CaptionFile.isCaptionFile(url) {
            do {
                let cues = try CaptionFile.load(url)
                out.append("caption file: \(cues.count) cues")
                out += describe(cues)
            } catch {
                out.append("failed: \(PlayerModel.plainWords(for: error))")
            }
            return out
        }
        guard let presence = CaptionDetector.scan(url: url) else {
            out.append("no captions: this file's video cannot carry captions this reader knows (H.264, HEVC and MPEG-2 can)")
            return out
        }
        out.append("channels: CC1 pairs \(presence.field1Pairs) (\(presence.field1Data) with data) · field 2 pairs \(presence.field2Pairs) (\(presence.field2Data) with data) · CEA-708 bytes \(presence.dtvccBytes) · damaged 708 packets \(presence.damagedPackets)")
        let languages = CaptionDescriptors.serviceLanguages(url: url)
        var withLanguage = presence
        withLanguage.serviceLanguages = languages
        out.append("menu: " + (presence.channels.isEmpty ? "—" : presence.channels.map { $0.menuTitle(language: $0.serviceNumber.flatMap { languages[$0] }) }.joined(separator: ", ")))
        let preferred = presence.channels.contains(.service(1)) ? CaptionChannel.service(1) : presence.channels.first ?? .cc(1)
        let channel = channel ?? preferred
        out.append("reading: \(channel.menuTitle(language: channel.serviceNumber.flatMap { languages[$0] }))")
        do {
            let started = Date()
            let result = try CaptionReader.read(url: url, channel: channel, latencyMilliseconds: latency, forceOwn608: own608)
            let s = result.statistics
            out.append(String(format: "read: %d packets, %d with captions, %d pairs, %d cues · parse %.1f µs per packet · whole read %.2f s",
                              s.packets, s.packetsWithCaptions, s.triplets, result.cues.count, s.microsecondsPerPacket, Date().timeIntervalSince(started))
                       + (s.malformed > 0 ? " · \(s.malformed) damaged caption packets skipped" : ""))
            out += describe(result.cues)
        } catch {
            out.append("failed: \(PlayerModel.plainWords(for: error))")
        }
        return out
    }

    static func describe(_ cues: [SubtitleCue]) -> [String] {
        cues.enumerated().map { i, cue in
            String(format: "%3d  %8.3f --> %8.3f  %@", i + 1, cue.start, cue.end, (cue.text ?? "").replacingOccurrences(of: "\n", with: " / "))
        }
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--captions"), i + 1 < args.count else { return false }
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        var channel: CaptionChannel?
        if let name = option("--channel") {
            channel = parseChannel(name)
        } else if let f = option("--field").flatMap(Int.init) { channel = f == 2 ? .cc(3) : .cc(1) }
        let latency = option("--latency").flatMap(Int.init) ?? CaptionDecoder.defaultLatencyMilliseconds
        print(lines(for: URL(fileURLWithPath: args[i + 1]), channel: channel, latency: latency, own608: args.contains("--own-608")).joined(separator: "\n"))
        exit(0)
    }

    /// `Reel --export-captions FILE OUT [--channel NAME] [--styled]`: the same export as Subtitles ▸ Export Captions…, without a window. Prints the line count.
    @MainActor
    static func runExportIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--export-captions"), i + 2 < args.count else { return false }
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let url = URL(fileURLWithPath: args[i + 1]), target = URL(fileURLWithPath: args[i + 2])
        let source: CaptionExport.Source
        if CaptionFile.isCaptionFile(url) { source = .file(url) } else {
            let channel = option("--channel").flatMap(parseChannel) ?? CaptionDetector.scan(url: url).flatMap { p in p.channels.contains(.service(1)) ? .service(1) : p.channels.first } ?? .cc(1)
            source = .channel(channel)
        }
        do {
            let count = try CaptionExport.export(url: url, source: source, to: target, styled: args.contains("--styled"))
            print("exported \(count) lines to \(target.lastPathComponent)")
            exit(0)
        } catch {
            print("failed: \(PlayerModel.plainWords(for: error))")
            exit(1)
        }
    }

    static func parseChannel(_ name: String) -> CaptionChannel? {
        let n = name.lowercased()
        return n.hasPrefix("cc") ? CaptionChannel(id: "cc:" + n.dropFirst(2)) : CaptionChannel(id: "cc:" + n)
    }

    /// `Reel --teletext-report FILE`: the Teletext stream of a file read by Reel's own decoder: page, cues, what the decoder counted.
    @MainActor
    static func runTeletextIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--teletext-report"), i + 1 < args.count else { return false }
        print(teletextLines(for: URL(fileURLWithPath: args[i + 1])).joined(separator: "\n"))
        exit(0)
    }

    static func teletextLines(for url: URL) -> [String] {
        var out = ["file: \(url.lastPathComponent)"]
        do {
            let demuxer = try Demuxer(url: url)
            guard let index = demuxer.info.streams.first(where: { $0.codecName == "dvb_teletext" })?.index else { return out + ["no Teletext stream"] }
            let parameters = demuxer.codecParameters(index)
            let descriptor = parameters.pointee.extradata.map { Array(UnsafeBufferPointer(start: $0, count: Int(max(0, parameters.pointee.extradata_size)))) } ?? []
            let page = TeletextPageSelection.firstSubtitlePage(inDescriptor: descriptor)
            out.append("page: " + (page.map { String(format: "%d%02X", $0.magazine, $0.page) } ?? "the first page flagged as a subtitle"))
            let decoder = try SubtitleDecoder(parameters: parameters, timeBase: demuxer.timeBase(index), startOffsetSeconds: demuxer.startOffsetSeconds)
            demuxer.setActiveStreams([index])
            let track = SubtitleTrack()
            var packets = 0
            let started = Date()
            while packets < 2_000_000, case .packet(let packet) = demuxer.readPacket() {
                guard packet.streamIndex == index else { continue }
                packets += 1
                track.add(decoder.decode(packet))
            }
            let cues = track.all.map { cue -> SubtitleCue in var c = cue; if c.end == .infinity { c.end = c.start + CaptionFile.finalCaptionDuration }; return c }
            out.append(String(format: "read: %d packets, %d cues · %.3f s", packets, cues.count, Date().timeIntervalSince(started)))
            out += describe(cues)
        } catch {
            out.append("failed: \(PlayerModel.plainWords(for: error))")
        }
        return out
    }
}
