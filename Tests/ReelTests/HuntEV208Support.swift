import AppKit
import Foundation
import XCTest
@testable import Reel

/// Lane EV208: a film server on 127.0.0.1 with the faults of an evening, and small helpers (taken over from the hunter EV208).
@MainActor
enum EV208 {
    nonisolated static func say(_ text: String) { print("EV208 " + text); fflush(stdout) }
    nonisolated static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    /// Turns the run loop until `until` is true; false when the limit came first.
    @discardableResult
    static func spin(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let end = uptime + limit
        while uptime < end {
            if until() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return until()
    }

    // MARK: Films (small, libx264)

    nonisolated static let pictures = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30"]
    nonisolated static func film(_ ext: String = "mkv", seconds: Double = 60) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("ev208-film-\(Int(seconds)).\(ext)", pictures + ["-c:a", "aac"], seconds: seconds)
    }
    nonisolated static func song(_ ext: String = "m4a", seconds: Double = 60) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("ev208-song-\(Int(seconds)).\(ext)", ["-map", "1:a", "-c:a", ext == "mp3" ? "libmp3lame" : "aac"], seconds: seconds)
    }
    /// About 4 Mbit a second, so that no player has the whole film after a few seconds.
    nonisolated static func heavy(_ ext: String, seconds: Double = 120) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("ev208-heavy-\(Int(seconds)).\(ext)", ["-vf", "noise=alls=40:allf=t"] + pictures + ["-b:v", "4M", "-maxrate", "4M", "-bufsize", "4M", "-c:a", "aac"]
                                 + (ext == "mp4" ? ["-movflags", "+faststart"] : []), seconds: seconds)
    }

    static func status(_ m: PlayerModel) -> String {
        let s: String
        switch m.status {
        case .empty: s = "empty"
        case .loading: s = "loading"
        case .ready: s = "ready"
        case .failed(let why): s = "CARD \(why)"
        }
        return "\(s)\(m.isPlaying ? ", plays" : ", stands") at \(String(format: "%.2f", m.currentTime))" + (m.hud?.text.map { " [\($0)]" } ?? "")
    }

    static func model(_ mode: EngineSelector.Mode = .automatic, _ change: (Preferences) -> Void = { _ in }) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = mode
        prefs.queueNextEpisodes = false
        change(prefs)
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        return model
    }
}

/// A film server on 127.0.0.1 with the faults of an evening: it hangs up on everybody, it falls silent with its lines open, it is away, it is back.
final class EV208Server: @unchecked Sendable {
    enum Way { case serves, away, silent }
    let stub: StubServer
    let url: URL
    private let lock = NSLock()
    private var _way = Way.serves, _generation = 0, _served = 0, _refused = 0, _open = 0
    /// Requests that got the film; requests turned away; transfers under way now.
    var served: Int { lock.withLock { _served } }
    var refused: Int { lock.withLock { _refused } }
    var open: Int { lock.withLock { _open } }
    var way: Way { get { lock.withLock { _way } } set { lock.withLock { _way = newValue } } }
    /// Ends every transfer that is under way (`reset`: as when a router forgot it; else as a server that closes an idle line).
    func hangUp() { lock.withLock { _generation += 1 } }
    /// The lines that are open now stay open and never bring anything again (the other side of a sleeping Mac's old connection). New ones are served.
    func forgetOpenLines() { lock.withLock { silentUpTo = _generation; _generation += 1 } }
    private var silentUpTo = -1

    /// `rate`: bytes a second one transfer brings at most.
    init(_ film: URL, rate: Double) throws {
        stub = try StubServer()
        url = stub.base("/\(film.lastPathComponent)")
        let data = try Data(contentsOf: film), type = film.pathExtension == "mp4" ? "video/mp4" : "video/x-matroska"
        stub.route("/") { [weak self] request, line in
            guard let self else { line.close(); return }
            let (way, mine) = self.lock.withLock { (self._way, self._generation) }
            if way == .away { self.lock.withLock { self._refused += 1 }; line.drop(); return }
            self.lock.withLock { self._served += 1; self._open += 1 }
            defer { self.lock.withLock { self._open -= 1 } }
            let asked = request.headers["range"]?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) } ?? [0, nil]
            let from = min(asked.first.flatMap { $0 } ?? 0, data.count - 1), to = min((asked.count > 1 ? asked[1] : nil) ?? data.count - 1, data.count - 1)
            line.send("HTTP/1.1 206 Partial Content\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(to - from + 1)\r\nContent-Range: bytes \(from)-\(to)/\(data.count)\r\nConnection: close\r\n\r\n")
            guard request.method != "HEAD" else { line.close(); return }
            let piece = 32 << 10
            var at = from
            // Never blocked in a send for good: what the player does not take waits here, where a hang-up is noticed.
            _ = fcntl(line.fd, F_SETFL, O_NONBLOCK)
            while at <= to {
                let (now, silent) = self.lock.withLock { (self._generation, self._way == .silent || self.silentUpTo >= mine) }
                if silent { usleep(20_000); if self.stub.isStoppingForEV208(line.fd) { break }; continue }
                if now != mine { break }
                let end = min(to + 1, at + piece)
                let n = data[at..<end].withUnsafeBytes { Darwin.send(line.fd, $0.baseAddress!, end - at, 0) }
                if n < 0 { if errno == EAGAIN { usleep(5_000); continue }; break }
                at += n
                usleep(useconds_t(Double(n) / rate * 1_000_000))
            }
            line.close()
        }
    }
}

extension StubServer {
    /// The other side is gone (a silent line would otherwise be kept for good).
    func isStoppingForEV208(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return n == 0 || n < 0 && errno != EAGAIN
    }
}


/// What happens after Play is pressed: when the clock goes on, how long it stands in the first half minute, and whether it leaves its place.
@MainActor
struct EV208Going {
    var began: Double?, longest = 0.0, stoodAt = 0.0, leap = 0.0, words: [String] = [], reached = 0.0, end = ""
    var description: String {
        "goes on after \(began.map { String(format: "%.1f s", $0) } ?? "NEVER"), then stands at most \(String(format: "%.1f s (at %.1f)", longest, stoodAt)), leaves its place by \(String(format: "%.2f s", leap)), \(String(format: "%.0f s played", reached)), says \(words), at last \(end)"
    }
    static func watch(_ m: PlayerModel, _ seconds: Double, from place: Double, then act: ((Double) -> Void)? = nil) -> EV208Going {
        var g = EV208Going()
        let start = EV208.uptime
        var last = m.currentTime, lastMove = start, before = start
        g.leap = last - place
        while EV208.uptime - start < seconds {
            act?(EV208.uptime - start)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            let now = EV208.uptime, t = m.currentTime
            if let w = m.hud?.text, g.words.last != w { g.words.append(w) }
            if t != last {
                if g.began == nil, abs(t - place) > 0.08 { g.began = now - start; if abs(t - place) > 1 { g.leap = t - place } }
                if g.began != nil, now - lastMove > g.longest, lastMove > start { g.longest = now - lastMove; g.stoodAt = lastMove - start }
                let jumped = t - last - (now - before)
                if abs(jumped) > 0.5, g.began != nil { g.leap += jumped }
                g.reached = t - place
                last = t; lastMove = now
            }
            before = now
        }
        if g.began != nil, EV208.uptime - lastMove > g.longest { g.longest = EV208.uptime - lastMove; g.stoodAt = lastMove - start }
        g.end = EV208.status(m)
        return g
    }
}

