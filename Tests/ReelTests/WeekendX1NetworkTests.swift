import XCTest
@testable import Reel

/// Weekend lane X1: hostile servers against the real demuxer (loopback only).
final class WeekendX1NetworkTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        server = try StubServer()
    }

    override func tearDown() { server?.stop() }

    private func openFDs() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }

    private func tone() throws -> URL { try Fixtures.make("x1-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 4) }

    /// An HLS list on a web server that names a file on this Mac as its segment must never read it.
    func testAWebPlaylistCannotPullInALocalFile() throws {
        let local = try tone()
        let playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:4,\nfile://\(local.path)\n#EXT-X-ENDLIST\n"
        server.route("/hls.m3u8") { _, conn in
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(playlist.utf8.count)\r\nConnection: close\r\n\r\n\(playlist)"); conn.close()
        }
        XCTAssertThrowsError(try Demuxer(url: server.base("/hls.m3u8")), "a local file was opened through a web playlist")
    }

    func testAnHLSKeyOrSubfileOrConcatCannotReachTheDisk() throws {
        let local = try tone()
        for body in ["#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:4,\nconcat:\(local.path)\n#EXT-X-ENDLIST\n",
                     "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:4,\nsubfile,,start,0,end,0,,:\(local.path)\n#EXT-X-ENDLIST\n",
                     "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"file://\(local.path)\"\n#EXTINF:4,\nseg.ts\n#EXT-X-ENDLIST\n"] {
            let s = try StubServer(); defer { s.stop() }
            s.route("/hls.m3u8") { _, conn in conn.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"); conn.close() }
            XCTAssertThrowsError(try Demuxer(url: s.base("/hls.m3u8")), body)
        }
    }

    func testARedirectToALocalFileIsRefused() throws {
        let local = try tone()
        server.route("/go") { _, conn in conn.send("HTTP/1.1 302 Found\r\nLocation: file://\(local.path)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close() }
        XCTAssertThrowsError(try Demuxer(url: server.base("/go")))
    }

    /// A server that accepts and never answers: the open ends by the time limit, and the interrupt ends it at once.
    func testAServerThatNeverAnswersCanBeInterrupted() throws {
        server.route("/hang") { _, conn in Thread.sleep(forTimeInterval: 20); conn.close() }
        let token = IOInterruptToken()
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { token.cancel() }
        XCTAssertThrowsError(try Demuxer(url: server.base("/hang"), interrupt: token))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// Fifty failed opens and fifty drops leave no descriptor behind.
    func testFiftyFailedOpensLeakNoDescriptors() throws {
        server.route("/hangup") { _, conn in conn.drop() }
        server.route("/garbage") { _, conn in conn.send("HTTP/1.1 200 OK\r\nContent-Length: 20000\r\nConnection: close\r\n\r\n" + String(repeating: "x", count: 20000)); conn.close() }
        _ = try? Demuxer(url: server.base("/hangup"))
        _ = try? Demuxer(url: server.base("/garbage"))
        let before = openFDs()
        for i in 0..<50 { _ = try? Demuxer(url: server.base(i % 2 == 0 ? "/hangup" : "/garbage")) }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThanOrEqual(openFDs(), before + 3, "descriptors before \(before) after \(openFDs())")
    }

    func testFiftyGoodOpensLeakNoDescriptors() throws {
        let data = try Data(contentsOf: tone())
        server.serve("/tone.mp3", data: data)
        _ = try Demuxer(url: server.base("/tone.mp3"))
        let before = openFDs()
        for _ in 0..<50 { _ = try Demuxer(url: server.base("/tone.mp3")) }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThanOrEqual(openFDs(), before + 3, "descriptors before \(before) after \(openFDs())")
    }

    // MARK: Resolver and feeds

    func testAPlaylistAddressThatRedirectsToAFileIsRefused() async throws {
        server.route("/list.pls") { _, conn in conn.send("HTTP/1.1 302 Found\r\nLocation: file:///etc/hosts\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close() }
        do { _ = try await StreamResolver.fetch(server.base("/list.pls")); XCTFail("followed a redirect to a file") } catch { }
    }

    func testAnEndlessAnswerIsCutAtTheLimitQuickly() async throws {
        server.route("/big.pls") { _, conn in
            conn.send("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
            let chunk = Data(repeating: 0x41, count: 65536)
            while conn.send(chunk) { }
            conn.close()
        }
        let start = Date()
        do { _ = try await StreamResolver.fetch(server.base("/big.pls")); XCTFail("read an endless answer") } catch { }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testAPodcastFeedCanOnlyNameWebEpisodes() throws {
        let feed = """
        <rss><channel><title>t</title>
        <item><title>udp</title><enclosure url="udp://@239.1.1.1:5000" type="audio/mpeg"/></item>
        <item><title>rtsp</title><enclosure url="rtsp://192.168.1.9/cam" type="audio/mpeg"/></item>
        <item><title>ftp</title><enclosure url="ftp://192.168.1.9/a.mp3" type="audio/mpeg"/></item>
        <item><title>file</title><enclosure url="file:///etc/hosts" type="audio/mpeg"/></item>
        <item><title>web</title><enclosure url="https://example.com/a.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let parsed = try PodcastFeed.parse(Data(feed.utf8))
        XCTAssertEqual(parsed.episodes.map(\.title), ["web"])
    }
}

private final class FakeSecrets: CredentialVault.Persistent {
    var items: [String: NetworkSource.Credentials] = [:]
    func read(origin: String) -> NetworkSource.Credentials? { items[origin] }
    func write(_ credentials: NetworkSource.Credentials, origin: String) { items[origin] = credentials }
    func remove(origin: String) { items[origin] = nil }
    func removeAll() { items = [:] }
}

@MainActor
final class WeekendX1PodcastTests: XCTestCase {
    private let feed = Data("<rss><channel><title>Show</title><item><title>One</title><guid>g1</guid><enclosure url=\"http://example.com/one.mp3\"/></item><item><title>Two</title><guid>g1</guid><enclosure url=\"http://example.com/two.mp3\"/></item></channel></rss>".utf8)

    private func wait(_ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A private feed typed with a login: after a relaunch the feed still opens with that login.
    func testAFeedSubscribedWithALoginStillHasItAfterARelaunch() async throws {
        CredentialVault.shared.forgetAllInMemory()
        let secrets = FakeSecrets()
        let defaults = MemoryDefaults()
        let store = PodcastStore(defaults: defaults, secrets: secrets)
        let model = PodcastModel(store: store, fetch: { [feed] _ in feed })
        model.newAddress = "http://alice:pw@example.com/private/feed.xml"
        model.subscribe()
        await wait { !model.subscriptions.isEmpty }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        XCTAssertFalse(subscription.shownAddress.contains("pw") || subscription.shownAddress.contains("alice"))
        XCTAssertFalse(String(data: defaults.data(forKey: "podcastSubscriptions") ?? Data(), encoding: .utf8)?.contains("pw") ?? false, "the password is in the defaults")
        // A relaunch: nothing in memory, the same defaults and Keychain.
        CredentialVault.shared.forgetAllInMemory()
        var fetched: URL?
        let again = PodcastModel(store: PodcastStore(defaults: defaults, secrets: secrets), fetch: { [feed] url in fetched = url; return feed })
        again.select(subscription.id)
        await wait { again.feed != nil || again.message != nil }
        let url = try XCTUnwrap(fetched)
        let login = NetworkSource.credentials(in: url) ?? CredentialVault.shared.credentials(for: url)
        XCTAssertEqual(login?.user, "alice")
        XCTAssertEqual(login?.password, "pw")
    }

    func testTwoEpisodesWithTheSameGuidAreTwoEpisodes() throws {
        let parsed = try PodcastFeed.parse(feed)
        XCTAssertEqual(Set(parsed.episodes.map(\.id)).count, 2, "marking one played marks the other")
    }

    func testALinkLocalHostKeepsItsInterfaceZone() {
        XCTAssertEqual(NetworkBrowserModel.serviceHost(fromDescription: "fe80::1%en0"), "fe80::1%en0")
        XCTAssertEqual(NetworkBrowserModel.serviceHost(fromDescription: "192.168.1.5"), "192.168.1.5")
    }

    func testIPv6HostBuildsAnAddress() {
        XCTAssertEqual(NetworkBrowserModel.serviceURL(kind: .rtsp, host: "fd00::1", port: 8554)?.absoluteString, "rtsp://[fd00::1]:8554/")
        // A link-local address means nothing without its interface: the zone stays in the address (as %25 in a URL).
        let linkLocal = NetworkBrowserModel.serviceURL(kind: .rtsp, host: "fe80::1%en0", port: 554)
        XCTAssertNotNil(linkLocal)
        XCTAssertTrue(linkLocal?.absoluteString.contains("fe80::1%25en0") ?? false, "\(String(describing: linkLocal))")
        XCTAssertEqual(NetworkBrowserModel.serviceURL(kind: .ftp, host: "192.168.1.9", port: nil)?.absoluteString, "ftp://192.168.1.9/")
    }
}
