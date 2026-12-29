import AVFoundation
import XCTest
@testable import Reel

/// Lane B203: a web film in pieces (libx264, never the hardware encoder) with WebVTT pieces of its own. Line n belongs at second n + 0.1 of the film.
enum B203 {
    static let count = 14

    /// `start`: the clock of the first picture, in seconds.
    static func pieces(start: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let dir = Fixtures.dir.appendingPathComponent("b203-\(count)-\(Int(start * 1000))", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("done").path) { return dir }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(count)", "-f", "lavfi", "-i", "sine=duration=\(count)", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "300k",
                       "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-output_ts_offset", String(format: "%.6f", start), "-muxdelay", "0", "-muxpreload", "0",
                       "-f", "segment", "-segment_time", "1", "-segment_format", "mpegts", "-y", dir.appendingPathComponent("p%03d.ts").path])
        try Data().write(to: dir.appendingPathComponent("done"))
        return dir
    }

    static func stamp(_ t: Double) -> String { String(format: "%02d:%02d:%06.3f", Int(t) / 3600, Int(t) / 60 % 60, t.truncatingRemainder(dividingBy: 60)) }

    /// The text piece of second `n`. `local`: what the cues of the film's beginning read; `mpegts`: the clock that belongs to LOCAL (nil: no map).
    static func text(_ n: Int, mpegts: Int?, local: Double) -> String {
        "WEBVTT\n" + (mpegts.map { "X-TIMESTAMP-MAP=MPEGTS:\($0),LOCAL:\(stamp(local))\n" } ?? "") + "\n\(stamp(local + Double(n) + 0.1)) --> \(stamp(local + Double(n) + 0.8))\nLine \(n)\n"
    }

    @discardableResult
    static func serve(_ server: StubServer, start: Double, mpegts: Int?, local: Double = 0, live: Bool = false) throws -> URL {
        let dir = try pieces(start: start)
        for n in 0..<count {
            let data = try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", n)))
            server.route(String(format: "/p%03d.ts", n)) { [unowned server] _, conn in server.respond(conn, type: "video/mp2t", body: data) }
            let words = text(n, mpegts: mpegts, local: local)
            server.route("/s\(n).vtt") { [unowned server] _, conn in server.respond(conn, type: "text/vtt", text: words) }
        }
        let head = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:0\n" + (live ? "" : "#EXT-X-PLAYLIST-TYPE:VOD\n"), tail = live ? "" : "#EXT-X-ENDLIST\n"
        W16.serve(server, "/v.m3u8", head + (0..<count).map { String(format: "#EXTINF:1.0,\np%03d.ts\n", $0) }.joined() + tail)
        W16.serve(server, "/subs.m3u8", head + (0..<count).map { "#EXTINF:1.0,\ns\($0).vtt\n" }.joined() + tail)
        W16.serve(server, "/master.m3u8", "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"English\",LANGUAGE=\"en\",DEFAULT=YES,AUTOSELECT=YES,URI=\"subs.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS=\"avc1.42c00d,mp4a.40.2\",SUBTITLES=\"subs\"\nv.m3u8\n")
        return server.base("/master.m3u8")
    }

    /// The track read on its own, as for Translate and the second subtitle: line number to the second it is shown at.
    static func readAlone(_ url: URL) throws -> [Int: Double] {
        let index = try XCTUnwrap(try Demuxer(url: url, sharesNetworkSession: false).info.subtitleStreams.first?.index, "no subtitle track")
        var at: [Int: Double] = [:]
        for cue in try SubtitleFile.loadEmbedded(of: url, streamIndex: index) {
            if let n = cue.text.flatMap({ Int($0.dropFirst(5)) }) { at[n] = cue.start }
        }
        return at
    }
}

/// What the system player shows, and when.
final class B203Legible: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var seen: [String: Double] = [:]
    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        for s in strings where seen[s.string] == nil { seen[s.string] = itemTime.seconds }
    }
}
