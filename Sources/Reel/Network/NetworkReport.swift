import Foundation

/// `Reel --network-report URL [--seconds N] [--cache low|normal|long]`: prints the open plan for a network address
/// (protocol, allow-list decision, timeouts, reconnect rules, proxy), then opens it, reads for N seconds (default 3) and
/// says what happened: time to open, streams, bytes and rate in, reconnects, the station and the current title.
/// A login inside the address is never printed.
enum NetworkReport {
    static func planLines(for url: URL, mode: NetworkCacheMode) -> [String] {
        let plan = NetworkSource.plan(for: url, mode: mode)
        var lines = ["address: \(plan.displayAddress)\(plan.credentialsInAddress ? " (a login in the address is used and never shown)" : "")"]
        switch plan.decision {
        case .allowed(let entry):
            lines.append("allow list: ALLOWED as \(entry.label)")
            lines.append("  why: \(entry.reason)")
            lines.append("  protocols it may use: \(entry.whitelist)  (never file, concat, subfile, pipe, unix)")
        case .unavailable(let why):
            lines.append("allow list: NOT AVAILABLE in this build: \(why)")
        case .refused(let why):
            lines.append("allow list: REFUSED: \(why)")
        }
        lines.append("network cache: \(plan.cacheMode.label) · gives up on a silent server after \(plan.timeoutSeconds) s · reads \(Int(plan.cacheMode.extraReadAheadSeconds)) s further ahead than usual")
        lines.append("reconnect: \(plan.reconnect)")
        if let proxy = plan.proxy { lines.append("proxy: \(proxy)") }
        lines.append("redirects: at most 5, only to protocols on the same list")
        return lines
    }

    /// The last line, which also decides the exit code (only a last line of exactly "result: OK" exits 0). Reading a short video on demand to its end
    /// before the time is up is a success; so is a live stream that ends after delivering packets. A read that failed, or ended with nothing, is not.
    static func resultLine(packets: Int, ended: Bool, failed: Bool) -> String {
        if failed { return "result: stream ended or stopped" }
        if ended { return packets > 0 ? "result: OK" : "result: stream ended or stopped" }
        return "result: OK"
    }

    /// Opens and reads; returns the report lines. Runs off the main thread with a hard time limit.
    static func run(url: URL, seconds: Double, mode: NetworkCacheMode) -> [String] {
        var lines = planLines(for: url, mode: mode)
        guard case .allowed = NetworkSource.decision(for: url) else { lines.append("result: not opened"); return lines }
        let token = IOInterruptToken()
        let limit = Double(mode.timeoutSeconds) + seconds + 5
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { token.cancel() }
        let started = Date()
        do {
            let demuxer = try Demuxer(url: url, interrupt: token)
            let opened = Date().timeIntervalSince(started)
            let info = demuxer.info
            lines.append(String(format: "opened in %.2f s: %@ · %d video, %d audio stream%@", opened, info.container, info.videoStreams.count, info.audioStreams.count, info.duration > 0 ? " · duration \(TimeFormatting.clock(info.duration))" : " · live or unknown length"))
            var packets = 0
            let end = Date().addingTimeInterval(seconds)
            var ended = false
            var failed = false
            while Date() < end {
                switch demuxer.readPacket() {
                case .packet: packets += 1
                case .endOfStream: ended = true
                case .failure(let code): lines.append("read stopped: \(NetworkError.plain(code: code) ?? FFmpeg.message(for: code))"); ended = true; failed = true
                }
                if ended { break }
            }
            if let session = demuxer.network {
                let snap = session.snapshot()
                lines.append("read \(packets) packets, \(snap.bytes) bytes in \(String(format: "%.1f", Date().timeIntervalSince(started) - opened)) s" + (snap.inKbps.map { " · " + NetworkSession.kbpsText($0) + " in" } ?? ""))
                lines.append("reconnects: \(snap.reconnects) · server can resume (Range): \(session.cannotResume ? "no" : "yes or live")")
                if let station = snap.station { lines.append("station: \(station)\(snap.genre.map { " · \($0)" } ?? "")\(snap.advertisedKbps.map { " · \($0) kbps" } ?? "")") }
                if let title = snap.title { lines.append("title now: \(title)") }
            }
            lines.append(Self.resultLine(packets: packets, ended: ended, failed: failed))
        } catch {
            let code = (error as? FFmpegError)?.code
            lines.append("result: could not open: \(code.flatMap { NetworkError.plain(code: $0) } ?? PlayerModel.plainNetworkFailure(error) ?? error.localizedDescription)")
        }
        return lines
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--network-report"), i + 1 < args.count else { return false }
        guard let url = NetworkSource.parse(args[i + 1]) else { print("not a network address: \(NetworkSource.redacted(args[i + 1]))"); exit(2) }
        let seconds = args.firstIndex(of: "--seconds").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 3
        let mode = args.firstIndex(of: "--cache").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }.flatMap { name in
            NetworkCacheMode.allCases.first { $0.rawValue.lowercased().hasPrefix(name.lowercased().replacingOccurrences(of: "-", with: "")) }
        } ?? NetworkSettings.shared.cacheMode
        let clean = NetworkLogin.adopt(url)
        DispatchQueue.global().async {
            let lines = run(url: clean, seconds: seconds, mode: mode)
            print(lines.joined(separator: "\n"))
            exit(lines.last == "result: OK" ? 0 : 1)
        }
        return true
    }
}
