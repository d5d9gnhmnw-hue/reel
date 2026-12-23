import CFFmpeg
import Foundation

/// Command-line reports of the media-source layer (rewind buffer, growing files, audio CDs, video CDs, network shares). Each prints plain lines and
/// exits; none touches the owner's settings (every flag is in StateIsolation).
enum SourceReports {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        if ShiftReport.runIfRequested(args) { return true }
        if FollowReport.runIfRequested(args) { return true }
        if OpticalReport.runIfRequested(args) { return true }
        return false
    }

    static func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

/// `Reel --shift-report [URL] [--seconds N] [--minutes M]`: opens a live stream with the rewind buffer, lets it fill for N seconds (default 8),
/// goes back to the middle, reads a few seconds from there, goes live, and prints what the buffer held at each step (seconds and bytes, memory and
/// disk), the private folder it used and whether it was gone afterwards. With no address, a debug build serves a generated stream on 127.0.0.1.
enum ShiftReport {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard args.contains("--shift-report") else { return false }
        let seconds = SourceReports.value(after: "--seconds", in: args).flatMap(Double.init) ?? 8
        let minutes = SourceReports.value(after: "--minutes", in: args).flatMap(Int.init) ?? 5
        var address = SourceReports.value(after: "--shift-report", in: args).flatMap { $0.hasPrefix("--") ? nil : $0 }.flatMap(NetworkSource.parse)
        DispatchQueue.global().async {
            var cleanup: () -> Void = {}
            #if DEBUG
            if address == nil, let demo = DemoLiveStream.start() { address = demo.url; cleanup = demo.stop }
            #endif
            guard let url = address else { print("give a network address (http, https, rtsp, udp …)"); exit(2) }
            let lines = run(url: url, seconds: seconds, minutes: minutes)
            cleanup()
            print(lines.joined(separator: "\n"))
            exit(lines.last == "result: OK" ? 0 : 1)
        }
        return true
    }

    static func run(url: URL, seconds: Double, minutes: Int) -> [String] {
        var lines = ["address: \(NetworkSource.redacted(url.absoluteString))", "buffer: up to \(minutes) min, \(ShiftText.bytes(TimeShiftSettings.byteCap())) on disk"]
        let token = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 40) { token.cancel() }
        let policy = ShiftPolicy(maxSeconds: Double(minutes) * 60, maxBytes: TimeShiftSettings.byteCap())
        guard let demuxer = try? Demuxer(url: url, interrupt: token, shift: policy) else { return lines + ["result: could not open"] }
        guard let shift = demuxer.shift else { return lines + ["result: not buffered: this stream has a length (or is not a network stream), so it can seek by itself"] }
        let folder = try? FileManager.default.contentsOfDirectory(atPath: TimeShiftFolders.base.path).filter { $0.hasPrefix("run-\(getpid())-") }
        lines.append("folder: \(TimeShiftFolders.base.lastPathComponent)/\(folder?.first ?? "?") (private, removed at close)")
        Thread.sleep(forTimeInterval: seconds)
        func snapshot(_ label: String, playhead: Double) {
            lines.append("\(label): " + ShiftText.summary(shift.store.readout(), playhead: playhead))
        }
        var r = shift.store.readout()
        snapshot("after \(Int(seconds)) s", playhead: r.startTime)
        let middle = (r.startTime + r.endTime) / 2
        try? demuxer.seek(to: middle)
        var read = 0
        var firstTime: Double?
        let stopAt = Date().addingTimeInterval(2)
        while Date() < stopAt {
            guard case .packet(let p) = demuxer.readPacket() else { continue }
            read += 1
            if firstTime == nil, p.streamIndex == shift.anchorStreamIndex, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)) { firstTime = t - demuxer.startOffsetSeconds }
        }
        lines.append(String(format: "went back to %.1f s: first picture at %.1f s, read %d packets", middle, firstTime ?? -1, read))
        _ = shift.goLive()
        r = shift.store.readout()
        lines.append(String(format: "go to live: newest picture at %.1f s of %.1f s", shift.cursorTime ?? -1, r.endTime))
        snapshot("final", playhead: shift.cursorTime ?? r.endTime)
        shift.stop()
        let left = (try? FileManager.default.contentsOfDirectory(atPath: TimeShiftFolders.base.path).filter { $0.hasPrefix("run-\(getpid())-") }.count) ?? 0
        lines.append("folder after close: \(left == 0 ? "removed" : "STILL THERE")")
        lines.append(left == 0 && read > 0 ? "result: OK" : "result: failed")
        return lines
    }
}

/// `Reel --follow-report FILE [--seconds N]`: opens a file that is still being written, reads it for up to N seconds (default 20) or until it stops
/// growing, and prints how far the media reached, how the timeline end moved, how often the reader caught up with the writer and how it ended.
enum FollowReport {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let path = SourceReports.value(after: "--follow-report", in: args) else { return false }
        let seconds = SourceReports.value(after: "--seconds", in: args).flatMap(Double.init) ?? 20
        DispatchQueue.global().async {
            let lines = run(url: URL(fileURLWithPath: path), seconds: seconds)
            print(lines.joined(separator: "\n"))
            exit(lines.last == "result: OK" ? 0 : 1)
        }
        return true
    }

    static func run(url: URL, seconds: Double) -> [String] {
        var lines = ["file: \(url.lastPathComponent)"]
        lines.append("followed when modified within the last \(Int(GrowthFollower.recentWindow)) s; counted finished after \(Int(GrowthFollower.quietSeconds)) s without new data")
        let token = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 10) { token.cancel() }
        guard let demuxer = try? Demuxer(url: url, interrupt: token, follow: true) else { return lines + ["result: could not open"] }
        guard let growth = demuxer.growth else { return lines + ["not followed: the file is not being written (its date is old), so it plays to its length", "result: OK"] }
        var firstEnd: Double?
        var maxTime = 0.0, packets = 0
        let started = Date()
        var ended = false
        while Date().timeIntervalSince(started) < seconds, !ended {
            switch demuxer.readPacket() {
            case .packet(let p):
                packets += 1
                if let t = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)) { maxTime = max(maxTime, t - demuxer.startOffsetSeconds) }
                if firstEnd == nil, packets > 50 { firstEnd = demuxer.liveTimeline?.end }
            case .endOfStream: ended = true
            case .failure(let code): if code != REEL_AVERROR_EAGAIN { ended = true }
            }
        }
        let end = demuxer.liveTimeline?.end ?? 0
        lines.append(String(format: "read %d packets, media reached %.1f s; timeline end %.1f s then, %.1f s now", packets, maxTime, firstEnd ?? 0, end))
        lines.append("source: " + growth.summary(playhead: maxTime))
        lines.append(ended ? "ended: \(growth.source.ending == .none ? "by the demuxer" : "\(growth.source.ending)")" : "still going after \(Int(seconds)) s")
        lines.append("result: OK")
        return lines
    }
}
