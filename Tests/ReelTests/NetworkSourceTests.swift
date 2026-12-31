import XCTest
@testable import Reel

/// Round 42 (H8): the network layer against a local stub server: allow list, secrets, resilience, ICY, logins.
final class NetworkSourceTests: XCTestCase {
    private var server: StubServer!
    private var mp3: Data!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("net-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 20)
        mp3 = try Data(contentsOf: url)
        server = try StubServer()
        CredentialVault.shared.forgetAllInMemory()
        NetworkSettings.shared.cacheMode = .normal
    }

    override func tearDown() {
        server?.stop()
        NetworkSettings.shared.cacheMode = .normal
    }

    /// Reads packets until the end, a failure or the time limit.
    private func drain(_ demuxer: Demuxer, seconds: TimeInterval = 20) -> (packets: Int, ended: Bool, failure: Int32?) {
        let deadline = Date().addingTimeInterval(seconds)
        var packets = 0
        while Date() < deadline {
            switch demuxer.readPacket() {
            case .packet: packets += 1
            case .endOfStream: return (packets, true, nil)
            case .failure(let code): return (packets, false, code)
            }
        }
        return (packets, false, nil)
    }

    // MARK: Allow list

    func testEveryProtocolInTheAllowListHasAReasonAndNoDiskAccess() {
        for entry in NetworkSource.entries {
            XCTAssertFalse(entry.reason.isEmpty, entry.id)
            for banned in ["file", "concat", "subfile", "pipe", "unix", "cache", "async", "ipfs", "ipns", "gopher"] {
                XCTAssertFalse(entry.whitelist.split(separator: ",").contains(Substring(banned)), "\(entry.id) allows \(banned)")
            }
            XCTAssertTrue(Set(entry.whitelist.split(separator: ",").map(String.init)).isSubset(of: Set(Demuxer.remoteProtocols.split(separator: ",").map(String.init))), entry.id)
        }
        XCTAssertFalse(Demuxer.localProtocols.contains("udp"))
        XCTAssertTrue(Demuxer.sdpProtocols.contains("udp"))
    }

    func testDecisionsNameWhatTheBuildLacks() throws {
        func decision(_ s: String) -> NetworkSource.Decision { NetworkSource.decision(for: URL(string: s)!) }
        if case .allowed(let e) = decision("https://example.com/a.m3u8") { XCTAssertEqual(e.id, "web") } else { XCTFail() }
        if case .allowed(let e) = decision("ftp://host/file.mkv") { XCTAssertEqual(e.id, "ftp") } else { XCTFail() }
        if case .allowed(let e) = decision("udp://239.1.1.1:5004") { XCTAssertEqual(e.id, "udp") } else { XCTFail() }
        if case .unavailable(let why) = decision("srt://host:9000") { XCTAssertTrue(why.contains("libsrt"), why) } else { XCTFail("srt must say it is missing") }
        if case .unavailable(let why) = decision("sftp://host/file") { XCTAssertTrue(why.contains("libssh"), why) } else { XCTFail() }
        if case .unavailable(let why) = decision("smb://nas/share") { XCTAssertTrue(why.contains("Browse Network"), why) } else { XCTFail() }
        if case .refused = decision("file:///etc/hosts") {} else { XCTFail("file URLs are not network sources") }
        if case .refused = decision("gopher://host") {} else { XCTFail() }
        if case .refused = decision("concat:a|b") {} else { XCTFail() }
        // The claim about the bundled build is read from the library, not assumed.
        XCTAssertFalse(NetworkSource.compiledProtocols.contains("srt"))
        XCTAssertFalse(NetworkSource.compiledProtocols.contains("sftp"))
        XCTAssertTrue(NetworkSource.compiledProtocols.contains("ftp"))
        XCTAssertEqual(NetworkSource.hasDashDemuxer, NetworkSource.hasDemuxer("dash"))
        if !NetworkSource.hasDashDemuxer, case .unavailable(let why) = decision("https://example.com/manifest.mpd") { XCTAssertTrue(why.contains("libxml2"), why) }
    }

    func testRemoteSourceCannotReadLocalFilesThroughAPlaylist() throws {
        let playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2.0,\nfile:///etc/hosts\n#EXT-X-ENDLIST\n"
        server.route("/evil.m3u8") { _, conn in self.server.respond(conn, type: "application/vnd.apple.mpegurl", text: playlist) }
        XCTAssertThrowsError(try Demuxer(url: server.base("/evil.m3u8")))
        let concat = "ffconcat version 1.0\nfile '/etc/hosts'\n"
        server.route("/evil.ffconcat") { _, conn in self.server.respond(conn, type: "text/plain", text: concat) }
        XCTAssertThrowsError(try Demuxer(url: server.base("/evil.ffconcat")))
    }

    func testNetworkAddressesAreParsedAndRefusedSafely() {
        XCTAssertEqual(NetworkSource.parse("  https://example.com/a.mp4 \n")?.absoluteString, "https://example.com/a.mp4")
        XCTAssertEqual(NetworkSource.parse("radio.example.com:8000/live")?.scheme, "https")
        XCTAssertNil(NetworkSource.parse(""))
        XCTAssertNil(NetworkSource.parse("/Users/me/file.mp4"))
        XCTAssertNil(NetworkSource.parse("https://exa mple.com"))
        XCTAssertNil(NetworkSource.parse("https://x.com/\u{0007}"))
        XCTAssertNil(NetworkSource.parse(String(repeating: "a", count: 5000)))
        XCTAssertTrue(NetworkSource.looksLikeStream("rtsp://cam.local/stream"))
        XCTAssertTrue(NetworkSource.looksLikeStream("srt://host:1"))
        XCTAssertFalse(NetworkSource.looksLikeStream("hello world"))
    }

    // MARK: Secrets

    func testCredentialsAndTokensNeverReachWhatIsShown() {
        let url = URL(string: "ftp://alice:s3cret@files.example.com:2121/movies/a.mkv")!
        XCTAssertEqual(NetworkSource.credentials(in: url), NetworkSource.Credentials(user: "alice", password: "s3cret"))
        XCTAssertEqual(NetworkSource.stripped(url).absoluteString, "ftp://files.example.com:2121/movies/a.mkv")
        for shown in [NetworkSource.redacted(url), NetworkSource.storageKey(url), NetworkSource.displayName(url), NetworkSource.plan(for: url).displayAddress] {
            XCTAssertFalse(shown.contains("s3cret"), shown)
            XCTAssertFalse(shown.contains("alice"), shown)
        }
        let tokened = URL(string: "https://cdn.example.com/v.mp4?Signature=abc123&expires=5&token=xyz")!
        let shown = NetworkSource.redacted(tokened)
        XCTAssertFalse(shown.contains("abc123") || shown.contains("xyz"), shown)
        XCTAssertTrue(shown.contains("expires=5"))
        XCTAssertEqual(NetworkSource.origin(of: url), "ftp://files.example.com:2121")
    }

    func testLoginsAndTokensAreBlankedInLogLines() {
        XCTAssertEqual(NetworkSource.redactLogLine("[ftp @ 0x1] Cannot open ftp://alice:s3cret@host:21/a.mkv\n"), "[ftp @ 0x1] Cannot open ftp://host:21/a.mkv\n")
        XCTAssertEqual(NetworkSource.redactLogLine("GET https://cdn.example.com/v.mp4?x=1&token=abc123&y=2 failed"), "GET https://cdn.example.com/v.mp4?x=1&tokenhidden&y=2 failed".replacingOccurrences(of: "tokenhidden", with: "token=hidden"))
        XCTAssertEqual(NetworkSource.redactLogLine("plain line with no address"), "plain line with no address")
    }

    func testStoredLoginIsPutBackOnlyForTheSameServer() {
        let vault = CredentialVault(persistent: nil)
        let url = URL(string: "ftp://files.example.com/a.mkv")!
        vault.store(.init(user: "bob", password: "pw"), for: url, remember: false)
        XCTAssertEqual(NetworkSource.address(for: url, vault: vault, mode: .normal), "ftp://bob:pw@files.example.com/a.mkv")
        XCTAssertEqual(NetworkSource.address(for: URL(string: "ftp://other.example.com/a.mkv")!, vault: vault, mode: .normal), "ftp://other.example.com/a.mkv")
        XCTAssertEqual(NetworkSource.address(for: URL(string: "ftp://files.example.com:2121/a.mkv")!, vault: vault, mode: .normal), "ftp://files.example.com:2121/a.mkv")
        XCTAssertEqual(NetworkSource.address(for: URL(string: "ftp://carol:x@files.example.com/a.mkv")!, vault: vault, mode: .normal), "ftp://carol:x@files.example.com/a.mkv")
    }

    func testAdoptingAnAddressMovesTheLoginOutOfTheURL() {
        let adopted = NetworkLogin.adopt(URL(string: "http://dave:pw@host.example.com/x.mp4")!, vault: CredentialVault.shared)
        XCTAssertEqual(adopted.absoluteString, "http://host.example.com/x.mp4")
        XCTAssertEqual(CredentialVault.shared.credentials(for: adopted)?.user, "dave")
        let file = URL(fileURLWithPath: "/tmp/a.mp4")
        XCTAssertEqual(NetworkLogin.adopt(file, vault: CredentialVault.shared), file)
    }

    // MARK: Options and plan

    func testUDPGetsABufferAndOptionsFollowTheCacheMode() throws {
        let web = try XCTUnwrap(NetworkSource.entries.first { $0.id == "web" })
        let low = NetworkOptions.pairs(for: URL(string: "https://x.test/a")!, entry: web, mode: .lowLatency, useSystemProxy: false)
        let long = NetworkOptions.pairs(for: URL(string: "https://x.test/a")!, entry: web, mode: .long, useSystemProxy: false)
        func value(_ name: String, _ list: [(String, String)]) -> String? { list.first { $0.0 == name }?.1 }
        XCTAssertEqual(value("rw_timeout", low), "8000000")
        XCTAssertEqual(value("fflags", low), "+nobuffer")
        XCTAssertEqual(value("reconnect", low), "1")
        XCTAssertEqual(value("max_redirects", low), "5")
        XCTAssertEqual(value("protocol_whitelist", low), web.whitelist)
        XCTAssertNil(value("fflags", long))
        XCTAssertEqual(value("reconnect_delay_max", long), "20")
        XCTAssertEqual(NetworkCacheMode.long.extraReadAheadSeconds, 30)
        XCTAssertEqual(NetworkCacheMode.normal.extraReadAheadSeconds, 10)   // (2 s before 2.0.7)
        let udp = NetworkSource.address(for: URL(string: "udp://239.1.1.1:5004")!, mode: .normal)
        XCTAssertTrue(udp.contains("buffer_size=4194304") && udp.contains("overrun_nonfatal=1") && udp.contains("reuse=1"), udp)
        XCTAssertEqual(NetworkSource.address(for: URL(string: "https://x.test/a?b=1")!, mode: .normal), "https://x.test/a?b=1")
        let ftp = try XCTUnwrap(NetworkSource.entries.first { $0.id == "ftp" })
        XCTAssertNil(value("reconnect", NetworkOptions.pairs(for: URL(string: "ftp://x.test/a")!, entry: ftp, mode: .normal, useSystemProxy: false)))
    }

    func testProxyFollowsSystemSettings() {
        let settings: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "proxy.corp", "HTTPPort": 3128, "HTTPSEnable": 1, "HTTPSProxy": "sproxy.corp", "HTTPSPort": 8443,
                                       "ExceptionsList": ["*.internal.example", "intranet"], "ExcludeSimpleHostnames": 1]
        XCTAssertEqual(SystemProxy.proxyURL(for: URL(string: "http://media.example.com/a")!, settings: settings), "http://proxy.corp:3128")
        XCTAssertEqual(SystemProxy.proxyURL(for: URL(string: "https://media.example.com/a")!, settings: settings), "http://sproxy.corp:8443")
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "https://a.internal.example/a")!, settings: settings))
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "http://intranet/a")!, settings: settings))
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "http://nas/a")!, settings: settings))
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "http://127.0.0.1:8080/a")!, settings: settings))
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "rtsp://cam/a")!, settings: settings))
        XCTAssertNil(SystemProxy.proxyURL(for: URL(string: "http://media.example.com/a")!, settings: [:]))
    }

    func testReconnectScheduleIsBoundedAndGrows() {
        let p = ReconnectPolicy.standard
        let delays = (1...p.maxAttempts).compactMap { p.delay(beforeAttempt: $0) }
        XCTAssertEqual(delays, [1, 2, 4, 8, 15])
        XCTAssertNil(p.delay(beforeAttempt: p.maxAttempts + 1))
        XCTAssertNil(p.delay(beforeAttempt: 0))
        XCTAssertFalse(ReconnectPolicy.isRetryable(code: NetworkError.notFound))
        XCTAssertFalse(ReconnectPolicy.isRetryable(code: NetworkError.unauthorized))
        XCTAssertTrue(ReconnectPolicy.isRetryable(code: NetworkError.server))
        XCTAssertTrue(ReconnectPolicy.isRetryable(code: -5))   // EIO
        XCTAssertEqual(NetworkError.unauthorized, -825_242_872)
        XCTAssertEqual(NetworkError.notFound, -875_574_520)
    }

    // MARK: Streams against the stub

    func testIcyTitleAndStationAreReadFromAShoutcastStream() throws {
        server.serveICY("/radio", data: mp3, metaint: 4096, titles: ["Artist One - First Song", "Artist Two - Second Song"])
        let demuxer = try Demuxer(url: server.base("/radio"))
        let session = try XCTUnwrap(demuxer.network)
        XCTAssertEqual(session.snapshot().station, "Test Radio")
        XCTAssertEqual(session.snapshot().genre, "Tone")
        XCTAssertEqual(session.snapshot().advertisedKbps, 64)
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, seen.count < 2 {
            guard case .packet = demuxer.readPacket() else { break }
            if let t = session.snapshot().title { seen.insert(t) }
        }
        XCTAssertEqual(seen, ["Artist One - First Song", "Artist Two - Second Song"], "the title changes while the stream plays")
        let rows = NetworkSession.rows(session.snapshot())
        XCTAssertTrue(rows.contains { $0.0 == "Now playing" })
        XCTAssertTrue(rows.contains { $0.0 == "Station" && $0.1.contains("Test Radio") })
    }

    /// ICY blocks are parsed by FFmpeg; this feeds it random lengths and bytes in the metadata slots (and a bogus metaint)
    /// and checks that Reel neither crashes nor hangs, and never shows more than a bounded, printable title.
    func testGarbageIcyMetadataNeverCrashesOrHangs() throws {
        var state: UInt64 = 99
        func next() -> UInt8 { state = state &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: state >> 33) }
        for round in 0..<12 {
            let path = "/garbage\(round)"
            server.serveICY(path, data: mp3, metaint: round % 5 == 0 ? 1 : 4096, titles: ["x"], pace: 0, raw: { _ in
                var block = Data([next() % 17]) // length byte: 0 to 16 blocks of 16
                block.append(contentsOf: (0..<Int(next() % 64)).map { _ in next() })
                return block
            })
            let started = Date()
            if let demuxer = try? Demuxer(url: server.base(path), interrupt: { let t = IOInterruptToken(); DispatchQueue.global().asyncAfter(deadline: .now() + 3) { t.cancel() }; return t }()) {
                _ = drain(demuxer, seconds: 1.5)
                if let title = demuxer.network?.snapshot().title { XCTAssertLessThanOrEqual(title.count, 201); XCTAssertFalse(title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }) }
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 8, "round \(round) did not hang")
        }
    }

    func testTitleCleaningBoundsWhatAServerCanPutInTheTitleBar() {
        XCTAssertEqual(NetworkSession.cleanTitle("  Song \0\0\0"), "Song")
        XCTAssertEqual(NetworkSession.cleanTitle("A\u{7}B\nC"), "ABC")
        XCTAssertLessThanOrEqual(NetworkSession.cleanTitle(String(repeating: "x", count: 5000)).count, 201)
    }

    func testADroppedDownloadResumesWithARangeRequestAndIsCounted() throws {
        server.serve("/clip.mp3", data: mp3, .init(dropAfter: 60_000, dropConnections: 1))
        let demuxer = try Demuxer(url: server.base("/clip.mp3"))
        let result = drain(demuxer)
        XCTAssertTrue(result.ended, "the stream must reach its end, got \(result)")
        let session = try XCTUnwrap(demuxer.network)
        XCTAssertGreaterThanOrEqual(session.snapshot().reconnects, 1, "the drop must be counted")
        XCTAssertTrue(server.requests.contains { $0.headers["range"].map { $0.hasPrefix("bytes=") && $0 != "bytes=0-" } ?? false }, "the second request resumes at an offset: \(server.requests.map { $0.headers["range"] ?? "-" })")
        // Nothing was lost: the packets of the full file arrived (a 20 s mp3 at 44.1 kHz has about 765 frames).
        XCTAssertGreaterThan(result.packets, 700)
    }

    /// Found in this round: with Range support off, FFmpeg's in-place reconnect restarted a finite file at byte 0 and
    /// replayed what had played (1,155 packets instead of 765 for a 20 s file). A server that cannot resume now ends the
    /// read with a plain error and the player's own retry decides.
    func testAServerWithoutRangesNeverReplaysTheFileFromTheStart() throws {
        server.serve("/noranges.mp3", data: mp3, .init(ranges: false, dropAfter: 60_000, dropConnections: 1))
        let demuxer = try Demuxer(url: server.base("/noranges.mp3"))
        XCTAssertEqual(demuxer.network?.cannotResume, true)
        let result = drain(demuxer, seconds: 30)
        XCTAssertFalse(result.ended, "a cut download is not a finished one: \(result)")
        XCTAssertNotNil(result.failure)
        XCTAssertLessThan(result.packets, 765, "no repeated audio: \(result)")
    }

    func testASlowStartAndAShortStallDoNotBreakPlaybackAndTheStallIsSeen() throws {
        server.serve("/slow.mp3", data: mp3, .init(startDelay: 1.0, stallAfter: 80_000, stall: 3.0))
        let started = Date()
        let demuxer = try Demuxer(url: server.base("/slow.mp3"))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.9, "the slow start is waited out")
        let session = try XCTUnwrap(demuxer.network)
        var longest = 0.0
        let watcher = Thread { for _ in 0..<80 { longest = max(longest, session.secondsSinceData); Thread.sleep(forTimeInterval: 0.1) } }
        watcher.start()
        let result = drain(demuxer)
        XCTAssertTrue(result.ended, "\(result)")
        XCTAssertGreaterThan(longest, 2.0, "the stall shows as silence of the connection")
    }

    func testCancelingWhileTheServerIsSilentReturnsPromptly() throws {
        server.serve("/hang.mp3", data: mp3, .init(stallAfter: 70_000, stall: 30))
        let token = IOInterruptToken()
        let demuxer = try Demuxer(url: server.base("/hang.mp3"), interrupt: token)
        let started = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { token.cancel() }
        let result = drain(demuxer, seconds: 20)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "canceling works while blocked on the network: \(result)")
    }

    func testRedirectsAreFollowedUpToTheLimit() throws {
        server.serve("/target.mp3", data: mp3)
        server.route("/hop/") { request, conn in
            let n = Int(request.path.dropFirst("/hop/".count)) ?? 0
            let next = n > 1 ? "/hop/\(n - 1)" : "/target.mp3"
            conn.send("HTTP/1.1 302 Found\r\nLocation: \(next)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
        }
        XCTAssertNoThrow(try Demuxer(url: server.base("/hop/3")))
        XCTAssertThrowsError(try Demuxer(url: server.base("/hop/12")), "more than 5 redirects is refused")
    }

    func testRedirectCannotLeadToALocalFile() throws {
        server.route("/to-file") { _, conn in
            conn.send("HTTP/1.1 302 Found\r\nLocation: file:///etc/hosts\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
        }
        XCTAssertThrowsError(try Demuxer(url: server.base("/to-file")))
    }

    func testBasicAndDigestLoginsAreAnsweredFromTheVault() throws {
        for digest in [false, true] {
            let prefix = digest ? "/digest.mp3" : "/basic.mp3"
            server.protect(prefix, user: "reel", password: "pw", digest: digest) { request, conn in
                var data = self.mp3!
                _ = request
                data = data.prefix(40_000)
                self.server.respond(conn, type: "audio/mpeg", body: data)
            }
            let url = server.base(prefix)
            do { _ = try Demuxer(url: url); XCTFail("must need a login") } catch let error as FFmpegError {
                XCTAssertEqual(error.code, NetworkError.unauthorized, "\(digest ? "digest" : "basic"): \(error)")
            }
            CredentialVault.shared.store(.init(user: "reel", password: "wrong"), for: url, remember: false)
            XCTAssertThrowsError(try Demuxer(url: url), "a wrong password is refused")
            CredentialVault.shared.store(.init(user: "reel", password: "pw"), for: url, remember: false)
            XCTAssertNoThrow(try Demuxer(url: url), "\(digest ? "digest" : "basic") login with the stored password")
            CredentialVault.shared.forgetAllInMemory()
        }
    }

    func testUnsupportedProtocolsFailWithTheReasonNotAGenericError() {
        XCTAssertThrowsError(try Demuxer(url: URL(string: "srt://127.0.0.1:9000")!)) { error in
            XCTAssertTrue("\(error)".contains("libsrt") || (error as? FFmpegError)?.context.contains("libsrt") == true, "\(error)")
        }
    }

    /// An HLS source fetches its segments over connections of its own: the first connection's total only counted the playlist (217 bytes for four
    /// segments of about 230 KB, measured with `--network-report` on a loopback HLS stream before the fix).
    func testBytesIncludeWhatNestedConnectionsDelivered() {
        let session = NetworkSession(address: "http://127.0.0.1/index.m3u8", protocolLabel: "HTTP", cacheMode: .normal)
        for _ in 0..<10 { session.noteRead(bytesRead: 217, pts: nil, payload: 90_000) }
        XCTAssertEqual(session.snapshot().bytes, 900_000, "the media that came in cannot be less than the media read")
        let plain = NetworkSession(address: "http://127.0.0.1/a.mp4", protocolLabel: "HTTP", cacheMode: .normal)
        for i in 1...5 { plain.noteRead(bytesRead: Int64(i) * 100_000, pts: nil, payload: 60_000) }
        XCTAssertEqual(plain.snapshot().bytes, 500_000, "a plain file's own connection total, which includes headers and is larger, stays")
    }

    func testTheNetworkReportCallsAWholeShortStreamReadASuccess() {
        XCTAssertEqual(NetworkReport.resultLine(packets: 616, ended: true, failed: false), "result: OK", "a short video on demand read to its end")
        XCTAssertEqual(NetworkReport.resultLine(packets: 10, ended: false, failed: false), "result: OK")
        XCTAssertNotEqual(NetworkReport.resultLine(packets: 0, ended: true, failed: false), "result: OK", "ended with nothing read")
        XCTAssertNotEqual(NetworkReport.resultLine(packets: 50, ended: true, failed: true), "result: OK", "a read that failed")
    }

    func testSessionRowsForTheStatisticsPanel() {
        let session = NetworkSession(address: "https://x.test/a", protocolLabel: "HTTPS", cacheMode: .long)
        session.noteReconnects(2)
        session.noteRead(bytesRead: 0, pts: 1)
        Thread.sleep(forTimeInterval: 1.2)
        session.noteRead(bytesRead: 250_000, pts: 5)
        let snap = session.snapshot(playhead: 2)
        XCTAssertEqual(snap.reconnects, 2)
        XCTAssertEqual(snap.readAheadSeconds ?? 0, 3, accuracy: 0.01)
        XCTAssertGreaterThan(snap.inKbps ?? 0, 1000)
        let rows = NetworkSession.rows(snap)
        XCTAssertTrue(rows[0].1.hasPrefix("HTTPS"))
        XCTAssertTrue(rows[1].1.contains("Long cache") && rows[1].1.contains("2 reconnects") && rows[1].1.contains("3.0 s ahead"), rows[1].1)
    }
}
