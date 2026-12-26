import CFFmpeg
import XCTest
@testable import Reel

/// HUNT8 B1, B5 and B7: Record in Background when its source fails. Packet copies only.
final class Hunt8CheckBRecorderTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer?
    private var keptMode = NetworkCacheMode.normal

    override func setUpWithError() throws {
        scratch = try X5.scratch("h8cb-rec")
        keptMode = NetworkSettings.shared.cacheMode
        NetworkSettings.shared.cacheMode = .lowLatency
    }
    override func tearDownWithError() throws {
        server?.stop(); server = nil
        NetworkSettings.shared.cacheMode = keptMode
        try? FileManager.default.removeItem(at: scratch)
    }

    private func film(_ ext: String, seconds: Int) throws -> URL {
        let url = scratch.appendingPathComponent("film.\(ext)")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "2M", "-g", "30",
                       "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    /// The film in pieces of 2 s; `live` leaves out the end mark and all pieces but the first four.
    private func list(_ film: URL, live: Bool) throws -> URL {
        let folder = scratch.appendingPathComponent("hls", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let list = folder.appendingPathComponent("film.m3u8")
        try X5.ffmpeg(["-i", film.path, "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", "-hls_segment_filename", folder.appendingPathComponent("p%02d.ts").path, list.path])
        if live {
            let lines = try String(contentsOf: list, encoding: .utf8).components(separatedBy: "\n").filter { !$0.hasPrefix("#EXT-X-ENDLIST") && !$0.hasPrefix("#EXT-X-PLAYLIST-TYPE") }
            let end = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("p03.ts") })
            try (lines[...end].joined(separator: "\n") + "\n").write(to: list, atomically: true, encoding: .utf8)
        }
        return folder
    }

    private func recordings(_ name: String = "rec") throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Waits for the recorder's own end; the test's stop is a failure.
    private func ownEnd(of r: LiveRecorder, within limit: TimeInterval, file: StaticString = #filePath, line: UInt = #line) -> Result<LiveRecorder.Summary, Error>? {
        if let outcome = r.waitUntilFinished(timeout: limit) { return outcome }
        _ = r.stop(timeout: 10)
        XCTFail("the recording had not ended by itself after \(limit) s", file: file, line: line)
        return nil
    }

    private func files(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    // MARK: B1

    /// An HLS film whose server is away for three seconds: the whole film. One that stays away: what there is, and the reason.
    func testAnHLSFilmIsRecordedWholeOrTheReasonIsSaid() throws {
        let folder = try list(try film("ts", seconds: 40), live: false)
        for forGood in [false, true] {
            let made = try StubServer(); server = made
            defer { made.stop() }
            let away = StubServer.Box<Date?>(nil), refused = StubServer.Counter()
            made.route("/hls/") { [unowned made] request, conn in
                let name = (request.path as NSString).lastPathComponent
                if name == "p10.ts", away.value == nil { away.value = Date() }
                if let since = away.value, forGood || Date().timeIntervalSince(since) < 3 { _ = refused.next(); conn.drop(); return }
                guard let d = try? Data(contentsOf: folder.appendingPathComponent(name)) else { made.respond(conn, status: "404 Not Found", type: "text/plain", text: "no"); return }
                made.respond(conn, type: name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t", body: d)
            }
            let r = LiveRecorder(source: made.base("/hls/film.m3u8"), folder: try recordings("rec-\(forGood)"), baseName: "rec")
            r.start()
            guard let outcome = ownEnd(of: r, within: 90) else { continue }
            XCTAssertGreaterThan(refused.value, 0)
            switch outcome {
            case .failure(let error): XCTAssertTrue(forGood, "a short outage ended the recording: \(error.localizedDescription)")
            case .success(let s):
                let seconds = (try? MediaProbe.probe(s.url).duration) ?? -1
                if forGood { XCTAssertNotNil(s.stoppedBecause, "\(seconds) s of 40 are \"Saved\", and nothing says that half is missing") }
                else { XCTAssertEqual(seconds, 40, accuracy: 1.5, "after an outage of 3 s; stopped because \(s.stoppedBecause ?? "nil")") }
                XCTAssertLessThan(seconds, 42, "a part of the film was recorded twice")
            }
        }
    }

    // MARK: B7

    /// A film in one file whose server is away longer than FFmpeg's own tries (6 s in Low Latency), then back.
    func testAWebFilmIsNotRecordedTwice() throws {
        let data = try Data(contentsOf: try film("mkv", seconds: 40))
        let made = try StubServer(); server = made
        let limit = data.count / 2
        let away = StubServer.Box<Date?>(nil), refused = StubServer.Counter()
        made.route("/film.mkv") { request, conn in
            if let since = away.value, Date().timeIntervalSince(since) < 9 { _ = refused.next(); conn.drop(); return }
            var start = 0
            if let range = request.headers["range"], range.hasPrefix("bytes="), let f = Int(range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).first ?? "") { start = min(f, data.count - 1) }
            conn.send("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(data.count - 1)/\(data.count)\r\nAccept-Ranges: bytes\r\nContent-Type: video/x-matroska\r\nContent-Length: \(data.count - start)\r\nConnection: close\r\n\r\n")
            var offset = start
            while offset < data.count {
                if away.value == nil, offset >= limit, start < limit { away.value = Date(); conn.drop(); return }
                let end = min(data.count, offset + 65_536)
                if !conn.send(data[offset..<end]) { conn.close(); return }
                offset = end
            }
            conn.close()
        }
        let folder = try recordings()
        let r = LiveRecorder(source: made.base("/film.mkv"), folder: folder, baseName: "rec")
        r.start()
        guard let outcome = ownEnd(of: r, within: 120) else { return }
        XCTAssertGreaterThan(refused.value, 0)
        let total = files(folder).reduce(0.0) { $0 + ((try? MediaProbe.probe(folder.appendingPathComponent($1)).duration) ?? 0) }
        XCTAssertLessThan(total, 42, "a film of 40 s gave \(total) s: its beginning was recorded again; \(outcome)")
        XCTAssertGreaterThan(total, 15, "what came before the outage is gone")
        if case .success(let s) = outcome, total < 38 { XCTAssertNotNil(s.stoppedBecause, "\(total) s of 40, and nothing says so") }
    }

    // MARK: B5

    /// Only listening (Record from 30 Seconds Ago), nothing written: the message must not say that anything is saved.
    func testKeptSecondsThatAreGoneAreNotCalledSaved() throws {
        let folder = try recordings()
        let r = LiveRecorder(source: try film("ts", seconds: 20), folder: folder, baseName: "kept")
        r.preRollSeconds = 30
        r.maximumReconnects = 0
        r.simulatedReadFailuresAfter = [900]
        r.start()
        guard case .failure(let error) = ownEnd(of: r, within: 40) else { return XCTFail("it should have failed") }
        XCTAssertEqual(files(folder), [], "nothing was asked for")
        XCTAssertFalse(error.localizedDescription.contains("saved") && !error.localizedDescription.contains("Nothing"), "no file exists, and the person reads: \(error.localizedDescription)")
    }

    /// The same words are right when something was written.
    func testWhatWasWrittenIsCalledSaved_control() throws {
        let folder = try recordings()
        let r = LiveRecorder(source: try film("ts", seconds: 20), folder: folder, baseName: "kept")
        r.maximumReconnects = 0
        r.simulatedReadFailuresAfter = [900]
        r.start()
        guard case .failure(let error) = ownEnd(of: r, within: 40) else { return XCTFail("it should have failed") }
        XCTAssertEqual(files(folder).count, 1)
        XCTAssertTrue(error.localizedDescription.contains("What arrived before is saved."), error.localizedDescription)
    }

    /// A broadcast that goes away while the recorder only listens: nobody stopped it, so it must not end as if somebody had.
    func testAListeningRecorderSaysThatTheStreamIsLost() throws {
        let folder = try list(try film("ts", seconds: 20), live: true)
        let made = try StubServer(); server = made
        let lists = StubServer.Counter()
        made.route("/hls/") { [unowned made] request, conn in
            let name = (request.path as NSString).lastPathComponent
            if name.hasSuffix("m3u8"), lists.next() > 4 { made.respond(conn, status: "404 Not Found", type: "text/plain", text: "no"); return }
            guard let d = try? Data(contentsOf: folder.appendingPathComponent(name)) else { made.respond(conn, status: "404 Not Found", type: "text/plain", text: "no"); return }
            made.respond(conn, type: name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t", body: d)
        }
        let out = try recordings()
        let r = LiveRecorder(source: made.base("/hls/film.m3u8"), folder: out, baseName: "kept")
        r.preRollSeconds = 30
        r.endRetrySeconds = 3
        r.start()
        guard let outcome = ownEnd(of: r, within: 60) else { return }
        guard case .failure(let error) = outcome else { return XCTFail("nothing was asked for, and yet: \(outcome)") }
        XCTAssertNotEqual(error as? ConvertError, .cancelled, "nobody stopped it, and only the menu's quiet line says anything")
        XCTAssertEqual(files(out), [])
    }

    /// Stopped by the person while it only listened: still no failure and no alert.
    func testStoppingAListeningRecorderIsNoFailure_control() throws {
        let r = LiveRecorder(source: try film("ts", seconds: 20), folder: try recordings(), baseName: "kept")
        r.preRollSeconds = 30
        r.start()
        guard case .failure(let error) = r.stop(timeout: 10) else { return XCTFail("nothing was written") }
        XCTAssertEqual(error as? ConvertError, .cancelled)
    }
}
