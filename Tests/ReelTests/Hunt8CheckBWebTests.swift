import CFFmpeg
import XCTest
@testable import Reel

/// HUNT8 B1 (with C1): a film from an HLS address of which parts cannot be loaded. Through the queue, as the Conversions window does it. Copies only.
@MainActor
final class Hunt8CheckBWebTests: XCTestCase {
    /// What the server answers to one request.
    enum Answer { case piece, status(Int), hangUp, half }

    /// How often each name was asked for (the connections have threads of their own).
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock(); private var counts: [String: Int] = [:]
        func next(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; counts[name, default: 0] += 1; return counts[name] ?? 1 }
    }

    private static let seconds = 40
    private var scratch: URL!
    private var server: StubServer?
    private var keptMode = NetworkCacheMode.normal
    private var keptPartial: UserDefaults!

    override func setUpWithError() throws {
        scratch = try X5.scratch("h8cb-web")
        keptMode = NetworkSettings.shared.cacheMode
        keptPartial = PartialFiles.defaults
        PartialFiles.defaults = MemoryDefaults()
    }
    override func tearDownWithError() throws {
        server?.stop(); server = nil
        NetworkSettings.shared.cacheMode = keptMode
        PartialFiles.defaults = keptPartial
        try? FileManager.default.removeItem(at: scratch)
    }

    /// 40 s of picture and sound in 20 pieces of 2 s, with an end mark; `rounded` gives every piece a length of 3 s in the list, as old packagers do.
    private func makeList(rounded: Bool = false) throws -> URL {
        let folder = scratch.appendingPathComponent("hls", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let list = folder.appendingPathComponent("film.m3u8")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=\(Self.seconds)", "-f", "lavfi", "-i", "sine=d=\(Self.seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "2M",
                       "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", "-hls_segment_filename", folder.appendingPathComponent("p%02d.ts").path, list.path])
        if rounded {
            let text = try String(contentsOf: list, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("#EXTINF") ? "#EXTINF:3," : ($0.hasPrefix("#EXT-X-TARGETDURATION") ? "#EXT-X-TARGETDURATION:3" : String($0)) }.joined(separator: "\n")
            try text.write(to: list, atomically: true, encoding: .utf8)
        }
        return folder
    }

    /// `answer` is asked with the number of the piece (nil for the list), how often it was asked for, and the seconds since `trouble` was first asked for.
    private func serve(_ folder: URL, trouble: Int = 10, _ answer: @escaping (Int?, Int, TimeInterval?) -> Answer) throws -> (url: URL, failed: StubServer.Counter) {
        let made = try StubServer()
        server = made
        let began = StubServer.Box<Date?>(nil), asked = Asked(), failed = StubServer.Counter()
        made.route("/hls/") { [unowned made] request, conn in
            let name = (request.path as NSString).lastPathComponent
            let number = name.hasPrefix("p") ? Int(name.dropFirst().prefix(2)) : nil
            if number == trouble, began.value == nil { began.value = Date() }
            let times = asked.next(name)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { made.respond(conn, status: "404 Not Found", type: "text/plain", text: "no"); return }
            let type = name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"
            var from = 0
            if let range = request.headers["range"], range.hasPrefix("bytes="), let start = Int(range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).first ?? "") { from = min(start, data.count - 1) }
            let head = from > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\n" : "HTTP/1.1 200 OK\r\n"
            let rest = "Accept-Ranges: bytes\r\nContent-Type: \(type)\r\nContent-Length: \(data.count - from)\r\nConnection: close\r\n\r\n"
            switch answer(number, times, began.value.map { Date().timeIntervalSince($0) }) {
            case .piece: conn.send(head + rest); conn.send(data[from...]); conn.close()
            case .status(let code): _ = failed.next(); made.respond(conn, status: "\(code) Trouble", type: "text/plain", text: "no")
            case .hangUp: _ = failed.next(); conn.drop()
            case .half: _ = failed.next(); conn.send(head + rest); conn.send(data[from..<from + (data.count - from) / 2]); Thread.sleep(forTimeInterval: 0.1); conn.drop()
            }
        }
        return (made.base("/hls/film.m3u8"), failed)
    }

    private struct Outcome { var job: ConversionJob; var took: TimeInterval; var seconds: Double; var packets: Int; var says: String }

    private func packets(of file: URL) -> Int {
        guard let demuxer = try? Demuxer(url: file) else { return -1 }
        var n = 0
        while case .packet = demuxer.readPacket() { n += 1 }
        return n
    }

    /// Converts (a copy) through the queue and says what the window's row would say.
    private func convert(_ url: URL, name: String, limit: TimeInterval = 100, cancelWhen: (() -> Bool)? = nil) async throws -> Outcome {
        let queue = ConversionQueue()
        let folder = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var request = ConvertRequest(source: url, destination: folder.appendingPathComponent("\(name).mkv"), preset: .keepQuality)
        request.container = .matroska
        let job = queue.enqueue(request)
        var began = Date(), cancelled = false
        while !job.state.isFinal, Date().timeIntervalSince(began) < limit {
            if !cancelled, cancelWhen?() == true { cancelled = true; queue.cancel(job); began = Date() }
            try await Task.sleep(for: .milliseconds(20))
        }
        let took = Date().timeIntervalSince(began)
        if !job.state.isFinal { queue.cancelAll(); XCTFail("\(name): no end after \(limit) s") }
        let there = job.state == .finished
        let seconds = there ? (try? MediaProbe.probe(job.outputURL).duration) ?? -1 : -1
        let says = ConversionRow(job: job, queue: queue).statusText
        return Outcome(job: job, took: took, seconds: seconds, packets: there ? packets(of: job.outputURL) : -1, says: String(format: "%@ (%.1f s of %d s, took %.1f s): %@", name, seconds, Self.seconds, took, says))
    }

    /// Everything, or the person is told: "Done" with nothing else is right for a whole film only.
    private func assertWholeOrSaid(_ o: Outcome, whole: Int, file: StaticString = #filePath, line: UInt = #line) {
        let isWhole = o.job.state == .finished && o.packets >= whole - 3
        let isSaid: Bool = { if case .failed = o.job.state { return true }; return o.job.state == .finished && !o.job.failedChecks.isEmpty }()
        XCTAssertTrue(isWhole || isSaid, "\(o.says); \(o.packets) of \(whole) packets, and nothing says that parts are missing", file: file, line: line)
    }

    // MARK: Control: right today, and right afterward

    func testAHealthyListIsDone_control() async throws {
        let (url, _) = try serve(try makeList()) { _, _, _ in .piece }
        let o = try await convert(url, name: "healthy")
        XCTAssertEqual(o.job.state, .finished, o.says)
        XCTAssertEqual(o.job.failedChecks.map(\.name), [], o.says)
        XCTAssertEqual(o.seconds, Double(Self.seconds), accuracy: 0.5)
    }

    /// The list promises 60 s and has 40: every piece was loaded, so there is nothing to say and nothing to wait for.
    func testAListThatPromisesTooMuchIsDone_control() async throws {
        let (url, failed) = try serve(try makeList(rounded: true)) { _, _, _ in .piece }
        let o = try await convert(url, name: "rounded")
        XCTAssertEqual(o.job.state, .finished, o.says)
        XCTAssertEqual(o.job.failedChecks.map(\.name), [], o.says)
        XCTAssertEqual(o.seconds, Double(Self.seconds), accuracy: 0.5)
        XCTAssertLessThan(o.took, 8, "a real end was waited for")
        XCTAssertEqual(failed.value, 0)
    }

    /// A server that is not there at all fails at once, also with the patience the pieces get.
    func testADeadAddressFailsAtOnce_control() async throws {
        let (url, _) = try serve(try makeList()) { _, _, _ in .status(404) }
        let o = try await convert(url, name: "dead")
        guard case .failed = o.job.state else { return XCTFail(o.says) }
        XCTAssertLessThan(o.took, 5, o.says)
    }

    // MARK: Short outages lose nothing

    /// A router that restarts, a tunnel: every request is hung up on for three seconds.
    func testAShortOutageLosesNothing() async throws {
        let folder = try makeList()
        let (whole, _) = try serve(folder) { _, _, _ in .piece }
        let healthy = try await convert(whole, name: "whole")
        for busy in [false, true] {
            server?.stop()
            let (url, failed) = try serve(folder) { _, _, since in
                if let since, since < 3 { return busy ? .status(503) : .hangUp }
                return .piece
            }
            let o = try await convert(url, name: busy ? "busy" : "away")
            XCTAssertGreaterThan(failed.value, 0, "the outage did not happen")
            XCTAssertEqual(o.job.state, .finished, o.says)
            XCTAssertEqual(o.job.failedChecks.map(\.name), [], o.says)
            XCTAssertGreaterThanOrEqual(o.packets, healthy.packets - 3, "\(o.says); \(failed.value) requests failed")
        }
    }

    /// One piece breaks off in its middle, once; asked again (from there or from its start) it comes whole.
    func testAPieceThatBreaksOffIsLoadedToItsEnd() async throws {
        let folder = try makeList()
        let (whole, _) = try serve(folder) { _, _, _ in .piece }
        let healthy = try await convert(whole, name: "whole")
        server?.stop()
        let (url, failed) = try serve(folder) { number, times, _ in number == 8 && times == 1 ? .half : .piece }
        let o = try await convert(url, name: "half")
        XCTAssertEqual(failed.value, 1)
        assertWholeOrSaid(o, whole: healthy.packets)
    }

    // MARK: What is missing for good is said

    func testMissingPiecesAreSaid() async throws {
        NetworkSettings.shared.cacheMode = .lowLatency
        let folder = try makeList()
        let (whole, _) = try serve(folder) { _, _, _ in .piece }
        let healthy = try await convert(whole, name: "whole")
        for (label, missing, code) in [("one", 9...9, 404), ("two", 5...6, 404), ("last", 16...19, 404), ("busy", 16...19, 503)] {
            server?.stop()
            let (url, failed) = try serve(folder) { number, _, _ in number.map(missing.contains) == true ? .status(code) : .piece }
            let o = try await convert(url, name: label)
            XCTAssertGreaterThan(failed.value, 0)
            assertWholeOrSaid(o, whole: healthy.packets)
            // One hole is hopped over and does not cost the rest of the film.
            if label == "one" {
                XCTAssertEqual(o.job.state, .finished, o.says)
                XCTAssertGreaterThan(o.packets, healthy.packets * 17 / 20, o.says)
                XCTAssertLessThan(o.took, 12, o.says)
            }
        }
    }

    /// The server goes away in the middle and stays away: a failure in bounded time, no half film under the name, nothing hidden left.
    func testAServerThatStaysAwayIsAFailure() async throws {
        NetworkSettings.shared.cacheMode = .lowLatency
        let (url, _) = try serve(try makeList()) { _, _, since in since == nil ? .piece : .hangUp }
        let o = try await convert(url, name: "gone")
        guard case .failed(let why) = o.job.state else { return XCTFail("half a film is \"\(o.says)\"") }
        XCTAssertFalse(why.isEmpty)
        XCTAssertLessThan(o.took, 60)
        let left = try FileManager.default.contentsOfDirectory(atPath: scratch.appendingPathComponent("out").path)
        XCTAssertEqual(left, [], "left behind")
        XCTAssertEqual(PartialFiles.paths, [])
    }

    /// Cancel is heard while a piece is waited for.
    func testCancelDuringTheWait() async throws {
        let away = StubServer.Box<Date?>(nil)
        let (url, _) = try serve(try makeList()) { _, _, since in
            guard since != nil else { return .piece }
            if away.value == nil { away.value = Date() }
            return .hangUp
        }
        let o = try await convert(url, name: "cancel", cancelWhen: { away.value.map { Date().timeIntervalSince($0) > 2 } ?? false })
        XCTAssertEqual(o.job.state, .cancelled, "over before anybody could cancel: \(o.says)")
        XCTAssertLessThan(o.took, 2.5, "Cancel was not heard")
    }
}
