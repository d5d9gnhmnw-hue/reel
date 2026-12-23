import XCTest
@testable import Reel

/// Lane I2: stations, podcasts and Browse Network (audit-INPUT findings 6, 9, 10, 11, 12, 16, 18 and two smaller ones). Loopback only.
@MainActor
final class HuntI2NetworkTests: XCTestCase {
    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    // MARK: 6, long-running podcasts

    private func feed(_ items: Int, summary: String = "s") -> Data {
        var text = "<?xml version=\"1.0\"?><rss><channel><title>Long</title>"
        for i in 0..<items {
            text += "<item><title>E\(i)</title><guid>\(i)</guid><pubDate>x</pubDate><description>\(summary)</description><a/><b/><c/><d/><e/><f/><g/><h/><i/><j/><k/><l/>"
            text += "<enclosure url=\"http://127.0.0.1/\(i).mp3\" length=\"1\"/></item>"
        }
        return Data((text + "<itunes:author>After the items</itunes:author></channel></rss>").utf8)
    }

    func testAFeedOfFifteenHundredEpisodesOpens() throws {
        let parsed = try PodcastFeed.parse(feed(1500))
        XCTAssertEqual(parsed.episodes.count, PodcastFeed.maxEpisodes)
        XCTAssertEqual(parsed.author, "After the items")
    }

    func testAFeedOfThreeMegabytesOpens() throws {
        let data = feed(600, summary: String(repeating: "words ", count: 900))
        XCTAssertGreaterThan(data.count, 3 * 1024 * 1024)
        XCTAssertEqual(try PodcastFeed.parse(data).episodes.count, PodcastFeed.maxEpisodes)
    }

    func testAFeedStaysBounded() {
        XCTAssertThrowsError(try PodcastFeed.parse(Data(count: 17 * 1024 * 1024)))
        let many = "<rss><channel>" + String(repeating: "<x/>", count: 100_000) + "</channel></rss>"
        XCTAssertThrowsError(try PodcastFeed.parse(Data(many.utf8)))
        let deep = "<rss><channel>" + String(repeating: "<item>", count: 3) + String(repeating: "<x>", count: 100) + "</channel></rss>"
        XCTAssertThrowsError(try PodcastFeed.parse(Data(deep.utf8)))
    }

    // MARK: 16

    func testUnsubscribingWhileAFeedLoadsLeavesTheButtonsOn() async throws {
        let store = PodcastStore(defaults: MemoryDefaults(), secrets: nil)
        let subscription = store.subscribe(to: URL(string: "http://127.0.0.1/feed.xml")!, title: "T")
        let data = feed(1)
        let model = PodcastModel(store: store, fetch: { _ in try await Task.sleep(for: .milliseconds(300)); return data })
        model.select(subscription.id)
        XCTAssertTrue(model.isLoading)
        model.unsubscribe()
        await wait(0.8)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.message)
    }

    // MARK: 18, station addresses

    func testAByteOrderMarkIsNotPartOfTheStreamAddress() {
        let base = URL(string: "http://127.0.0.1/radio/station.m3u")!
        let data = Data("\u{FEFF}#EXTM3U\r\nhttp://127.0.0.1:8000/live\r\n".utf8)
        XCTAssertEqual(StreamResolver.firstEntry(in: data, kind: "m3u", base: base)?.absoluteString, "http://127.0.0.1:8000/live")
        let bare = Data("\u{FEFF}http://127.0.0.1:8000/live\n".utf8)
        XCTAssertEqual(StreamResolver.firstEntry(in: bare, kind: "m3u", base: base)?.absoluteString, "http://127.0.0.1:8000/live")
    }

    func testAnHLSDescriptionNamedM3UPlaysAsItself() {
        let base = URL(string: "http://127.0.0.1/tv/live.m3u")!
        let data = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg0.ts\n".utf8)
        XCTAssertEqual(StreamResolver.firstEntry(in: data, kind: "m3u", base: base), base)
    }

    // MARK: 9

    func testASlowStationListDoesNotReplaceWhatWasOpenedAfterIt() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/slow.pls") { [server] _, conn in
            Thread.sleep(forTimeInterval: 0.6)
            server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=\(server.base("/stream.mp3").absoluteString)\n")
        }
        let movie = fixture("bands-sdr.mp4")
        let model = PlayerModel()
        defer { model.shutdown() }
        model.openNetworkStream(server.base("/slow.pls"))
        model.open(movie, autoplay: false)
        await wait(1.5)
        XCTAssertEqual(model.url?.lastPathComponent, movie.lastPathComponent)
        XCTAssertNotEqual(model.hud?.symbol, "dot.radiowaves.left.and.right")
    }

    // MARK: 10 and 11, Browse Network

    func testEveryServerThatOffersConnectCanBeConnected() throws {
        for entry in NetworkBrowserModel.bonjourTypes where !entry.kind.playsDirectly {
            let url = try XCTUnwrap(NetworkBrowserModel.serviceURL(kind: entry.kind, host: "192.168.1.9", port: nil))
            guard case .ok = ShareURL.validate(url.absoluteString) else { XCTFail("\(entry.kind.rawValue) offers Connect and always refuses"); continue }
        }
    }

    func testAShareOnALinkLocalAddressCanBeConnected() throws {
        let url = try XCTUnwrap(NetworkBrowserModel.serviceURL(kind: .smb, host: "fe80::1c2:3ff%en0", port: nil))
        guard case .ok(let clean, _) = ShareURL.validate(url.absoluteString) else { return XCTFail("refused \(url.absoluteString)") }
        XCTAssertEqual(clean.host()?.removingPercentEncoding?.contains("%en0"), true, clean.absoluteString)
        for bad in ["smb://[fd00::1%25en0]/", "smb://[fe80::1%25]/", "smb://[fe80::1%25en0%3Bx]/", "smb://[fe80::1%25a%20b]/", "smb://na%25s.local/x"] {
            if case .ok(let u, _) = ShareURL.validate(bad) { XCTFail("\(bad) accepted as \(u.absoluteString)") }
        }
    }

    // MARK: 12

    func testAShareThatDoesNotAnswerIsGivenUpOn() async {
        let folder = URL(fileURLWithPath: "/nonexistent/reel-i2-silent-\(UUID().uuidString)")
        let reads = StubServer.Counter()
        let began = Date()
        let read: @Sendable (URL) -> [NetworkBrowserModel.Row] = { _ in _ = reads.next(); Thread.sleep(forTimeInterval: 3); return [] }
        let first = await NetworkBrowserModel.listFolder(folder, limit: 0.2, read: read)
        XCTAssertNil(first)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        let second = await NetworkBrowserModel.listFolder(folder, limit: 0.2, read: read)
        XCTAssertNil(second)
        XCTAssertEqual(reads.value, 1, "a folder that is still being listed is not listed again")
    }

    // MARK: smaller

    func testARedirectThatLosesTheEncryptionLosesTheLogin() {
        func drops(_ a: String, _ b: String) -> Bool { StreamResolver.RedirectLimit.dropsLogin(from: URL(string: a), to: URL(string: b)) }
        XCTAssertTrue(drops("https://h/x", "http://h/x"))
        XCTAssertTrue(drops("http://h:8000/x", "http://h:9000/x"))
        XCTAssertTrue(drops("http://h/x", "http://other/x"))
        XCTAssertFalse(drops("http://h/x", "https://h/x"))
        XCTAssertFalse(drops("https://h/x", "https://h/y"))
    }

    func testTVDescriptionsAreReadSideBySide() async {
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(udp, $0, &length) } }
        let port = UInt16(bigEndian: address.sin_port)
        Thread {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in(); var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &fromLength) } }
            if n > 0 {
                for i in 1...4 {
                    let answer = Data("HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:\(9000 + i)/d.xml\r\nST: \(DLNARenderer.target)\r\nUSN: uuid:tv\(i)::\(DLNARenderer.target)\r\n\r\n".utf8)
                    answer.withUnsafeBytes { bytes in _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, bytes.baseAddress, answer.count, 0, $0, fromLength) } } }
                }
            }
            Darwin.close(udp)
        }.start()
        let asked = StubServer.Counter()
        let running = StubServer.Box((now: 0, most: 0))
        let lock = NSLock()
        let found = await DLNARenderer.discover(address: "127.0.0.1", port: port, seconds: 1, fetch: { _ in
            _ = asked.next()
            lock.withLock { var v = running.value; v.now += 1; v.most = max(v.most, v.now); running.value = v }
            try await Task.sleep(for: .milliseconds(300))
            lock.withLock { var v = running.value; v.now -= 1; running.value = v }
            return Data()
        })
        XCTAssertTrue(found.isEmpty)
        XCTAssertEqual(asked.value, 4)
        XCTAssertGreaterThan(running.value.most, 1)
    }
}
