import Darwin
import XCTest
@testable import Reel

/// Round 42 (H8): discovery (SSDP, UPnP ContentDirectory), station playlists, podcasts and the bounded XML reader.
final class NetworkDiscoveryTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws { server = try StubServer() }
    override func tearDown() { server?.stop() }

    // MARK: Fixtures written the way real devices answer

    private func ssdpAnswer(location: String, usn: String = "uuid:abc::urn:schemas-upnp-org:device:MediaServer:1", extra: String = "") -> Data {
        Data("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\nLOCATION: \(location)\r\nSERVER: Linux/5.4 UPnP/1.0 MiniDLNA/1.3\r\nST: urn:schemas-upnp-org:device:MediaServer:1\r\nUSN: \(usn)\r\n\(extra)\r\n".utf8)
    }

    private func description(host: String, controlHost: String? = nil) -> Data {
        Data("""
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>
        <device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType><friendlyName>Living Room NAS</friendlyName>
        <manufacturer>Example Co</manufacturer><modelName>MiniMedia 3</modelName>
        <iconList><icon><mimetype>image/png</mimetype><width>48</width><height>48</height><url>/icons/sm.png</url></icon></iconList>
        <serviceList>
        <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/ctl/CM</controlURL></service>
        <service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId><controlURL>\(controlHost.map { "http://\($0)" } ?? "")/ctl/ContentDir</controlURL><eventSubURL>/evt/ContentDir</eventSubURL><SCPDURL>/ContentDir.xml</SCPDURL></service>
        </serviceList></device></root>
        """.utf8)
    }

    private func browseAnswer(host: String, evilHost: String? = nil) -> Data {
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/">
        <container id="64" parentID="0" childCount="12" restricted="1"><dc:title>Movies</dc:title><upnp:class>object.container.storageFolder</upnp:class></container>
        <item id="64$1" parentID="64" restricted="1"><dc:title>Big Buck &amp; Friends</dc:title><upnp:class>object.item.videoItem</upnp:class><upnp:albumArtURI>http://\(host)/art/1.jpg</upnp:albumArtURI>
        <res protocolInfo="http-get:*:video/mp4:DLNA.ORG_PN=AVC_MP4" size="123456" duration="0:09:56.500">http://\(host)/MediaItems/1.mp4</res></item>
        <item id="64$2" parentID="64"><dc:title>Elsewhere</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><res protocolInfo="http-get:*:audio/mpeg:*">http://\(evilHost ?? "203.0.113.9")/x.mp3</res></item>
        <item id="64$3" parentID="64"><dc:title>Song</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><upnp:albumArtURI>http://\(evilHost ?? "203.0.113.9")/art.jpg</upnp:albumArtURI><res protocolInfo="http-get:*:audio/mpeg:*" duration="0:03:01">http://\(host)/MediaItems/2.mp3</res></item>
        <item id="64$4"><dc:title>Local file trick</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:video/mp4:*">file:///etc/hosts</res></item>
        </DIDL-Lite>
        """
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
        return Data("""
        <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1"><Result>\(esc(didl))</Result><NumberReturned>4</NumberReturned><TotalMatches>4</TotalMatches><UpdateID>7</UpdateID></u:BrowseResponse></s:Body></s:Envelope>
        """.utf8)
    }

    // MARK: SSDP

    func testSSDPAnswerIsReadAndMustComeFromTheDeviceItDescribes() throws {
        let ok = try XCTUnwrap(SSDP.parse(ssdpAnswer(location: "http://192.168.1.20:8200/rootDesc.xml"), from: "192.168.1.20"))
        XCTAssertEqual(ok.location.absoluteString, "http://192.168.1.20:8200/rootDesc.xml")
        XCTAssertEqual(ok.server, "Linux/5.4 UPnP/1.0 MiniDLNA/1.3")
        XCTAssertNil(SSDP.parse(ssdpAnswer(location: "http://203.0.113.9/evil.xml"), from: "192.168.1.20"), "a description from another host is refused")
        XCTAssertNil(SSDP.parse(ssdpAnswer(location: "file:///etc/hosts"), from: nil))
        XCTAssertNil(SSDP.parse(ssdpAnswer(location: "https://192.168.1.20/x"), from: nil), "UPnP descriptions are plain HTTP")
        XCTAssertNil(SSDP.parse(ssdpAnswer(location: "http://192.168.1.20/x", extra: "NTS: ssdp:byebye\r\n"), from: nil))
        XCTAssertNil(SSDP.parse(Data(repeating: 65, count: 5000), from: nil))
        XCTAssertNil(SSDP.parse(Data("GET / HTTP/1.1\r\n\r\n".utf8), from: nil))
        let request = String(decoding: SSDP.searchRequest(), as: UTF8.self)
        XCTAssertTrue(request.hasPrefix("M-SEARCH * HTTP/1.1\r\n") && request.contains("MAN: \"ssdp:discover\"") && request.contains("ST: urn:schemas-upnp-org:device:MediaServer:1"))
    }

    func testDeviceDescriptionFindsTheContentDirectoryOnTheSameHost() throws {
        let location = URL(string: "http://192.168.1.20:8200/rootDesc.xml")!
        let device = try XCTUnwrap(ContentDirectory.device(from: description(host: "192.168.1.20"), location: location))
        XCTAssertEqual(device.name, "Living Room NAS")
        XCTAssertEqual(device.controlURL.absoluteString, "http://192.168.1.20:8200/ctl/ContentDir")
        XCTAssertEqual(device.iconURL?.absoluteString, "http://192.168.1.20:8200/icons/sm.png")
        XCTAssertNil(ContentDirectory.device(from: description(host: "x", controlHost: "203.0.113.9"), location: location), "a control address on another host is refused")
        XCTAssertNil(ContentDirectory.device(from: Data("<root><device><friendlyName>no services</friendlyName></device></root>".utf8), location: location))
    }

    func testBrowseAnswerBecomesFoldersAndPlayableItemsFromTheServerOnly() throws {
        let location = URL(string: "http://192.168.1.20:8200/rootDesc.xml")!
        let page = try XCTUnwrap(ContentDirectory.parseBrowse(browseAnswer(host: "192.168.1.20:8200"), device: location))
        XCTAssertEqual(page.total, 4)
        let titles = page.entries.map(\.title)
        XCTAssertEqual(titles, ["Movies", "Big Buck & Friends", "Song"], "the item on another host and the file: address are dropped: \(titles)")
        XCTAssertEqual(page.entries[0].kind, .folder)
        XCTAssertEqual(page.entries[0].childCount, 12)
        XCTAssertEqual(page.entries[1].kind, .video)
        XCTAssertEqual(page.entries[1].duration ?? 0, 596.5, accuracy: 0.001)
        XCTAssertEqual(page.entries[1].url?.absoluteString, "http://192.168.1.20:8200/MediaItems/1.mp4")
        XCTAssertEqual(page.entries[1].artwork?.absoluteString, "http://192.168.1.20:8200/art/1.jpg")
        XCTAssertNil(page.entries[2].artwork, "thumbnails only from the same host")
        XCTAssertEqual(ContentDirectory.duration(from: "1:02:03.5/0"), 3723.5)
        XCTAssertNil(ContentDirectory.duration(from: "garbage"))
        XCTAssertNil(ContentDirectory.duration(from: "0:99:00"))
    }

    func testSearchAndBrowseAgainstALocalStubDevice() async throws {
        let host = "127.0.0.1:\(server.port)"
        server.route("/rootDesc.xml") { _, conn in self.server.respond(conn, type: "text/xml", body: self.description(host: host)) }
        let requests = StubServer.Counter()
        server.route("/ctl/ContentDir") { request, conn in
            _ = requests.next()
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.headers["soapaction"], "\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"")
            self.server.respond(conn, type: "text/xml", body: self.browseAnswer(host: host))
        }
        // A UDP socket on the loopback plays the multicast group: it answers one M-SEARCH.
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(udp, $0, &length) } }
        let udpPort = UInt16(bigEndian: address.sin_port)
        let answer = ssdpAnswer(location: "http://\(host)/rootDesc.xml")
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in(); var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &fromLength) } }
            if n > 0 {
                answer.withUnsafeBytes { bytes in
                    _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, bytes.baseAddress, answer.count, 0, $0, fromLength) } }
                }
            }
            Darwin.close(udp)
        }
        thread.start()
        let found = SSDP.search(address: "127.0.0.1", port: udpPort, seconds: 2)
        XCTAssertEqual(found.count, 1)
        let device = try await ContentDirectory.describe(try XCTUnwrap(found.first))
        XCTAssertEqual(device.name, "Living Room NAS")
        let entries = try await ContentDirectory.browse(device)
        XCTAssertEqual(entries.map(\.title), ["Movies", "Big Buck & Friends", "Song"])
        XCTAssertEqual(requests.value, 1)
    }

    func testSearchEndsAtItsTimeLimitWhenNobodyAnswers() {
        let started = Date()
        XCTAssertTrue(SSDP.search(address: "127.0.0.1", port: 9, seconds: 0.6).isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        let token = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let t2 = Date()
        _ = SSDP.search(address: "127.0.0.1", port: 9, seconds: 6, cancel: token)
        XCTAssertLessThan(Date().timeIntervalSince(t2), 2, "closing the browser stops the search")
    }

    // MARK: Station playlists

    func testFirstStreamOfAStationPlaylist() {
        let base = URL(string: "https://radio.example.com/listen/station.pls")!
        let pls = "[playlist]\nNumberOfEntries=2\nFile1=http://stream.example.com:8000/live\nTitle1=Live\nFile2=http://backup.example.com/live\nVersion=2\n"
        XCTAssertEqual(StreamResolver.firstEntry(in: Data(pls.utf8), kind: "pls", base: base)?.absoluteString, "http://stream.example.com:8000/live")
        let m3u = "#EXTM3U\n#EXTINF:-1,Station\n\n/relative/stream.mp3\n"
        XCTAssertEqual(StreamResolver.firstEntry(in: Data(m3u.utf8), kind: "m3u", base: base)?.absoluteString, "https://radio.example.com/relative/stream.mp3")
        let xspf = "<?xml version=\"1.0\"?><playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\"><trackList><track><location>http://s.example.com/a.mp3</location></track></trackList></playlist>"
        XCTAssertEqual(StreamResolver.firstEntry(in: Data(xspf.utf8), kind: "xspf", base: base)?.absoluteString, "http://s.example.com/a.mp3")
        let asx = "<asx version=\"3.0\"><entry><ref href=\"mms://w.example.com/live\"/></entry></asx>"
        XCTAssertEqual(StreamResolver.firstEntry(in: Data(asx.utf8), kind: "asx", base: base)?.absoluteString, "mms://w.example.com/live")
        XCTAssertNil(StreamResolver.firstEntry(in: Data("#EXTM3U\n#only comments\n".utf8), kind: "m3u", base: base))
        XCTAssertTrue(StreamResolver.needsResolving(URL(string: "https://x.test/a.pls")!))
        XCTAssertFalse(StreamResolver.needsResolving(URL(string: "https://x.test/live.m3u8")!), "HLS playlists are streams, not station lists")
        XCTAssertFalse(StreamResolver.needsResolving(URL(fileURLWithPath: "/tmp/a.pls")))
    }

    func testAStationPlaylistCannotPointAtTheDiskOrAnUnsupportedProtocol() async throws {
        server.route("/evil.pls") { _, conn in self.server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=file:///etc/hosts\n") }
        server.route("/srt.m3u") { _, conn in self.server.respond(conn, type: "audio/x-mpegurl", text: "srt://host:9000\n") }
        server.route("/good.pls") { _, conn in self.server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=http://127.0.0.1:\(self.server.port)/live\n") }
        do { _ = try await StreamResolver.resolve(server.base("/evil.pls")); XCTFail("file: must be refused") } catch {}
        do { _ = try await StreamResolver.resolve(server.base("/srt.m3u")); XCTFail("srt is not in this build") } catch let failure as StreamResolver.Failure {
            if case .notAllowed(let why) = failure { XCTAssertTrue(why.contains("libsrt"), why) } else { XCTFail("\(failure)") }
        }
        let resolved = try await StreamResolver.resolve(server.base("/good.pls"))
        XCTAssertEqual(resolved.path, "/live")
    }

    func testDownloadsAreBoundedInSizeRedirectsAndScheme() async throws {
        server.route("/big") { _, conn in self.server.respond(conn, type: "text/plain", body: Data(repeating: 65, count: 400_000)) }
        server.route("/loop/") { request, conn in
            conn.send("HTTP/1.1 302 Found\r\nLocation: /loop/x\(request.path.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
        }
        server.route("/slow") { _, conn in Thread.sleep(forTimeInterval: 3); self.server.respond(conn, type: "text/plain", text: "late") }
        do { _ = try await StreamResolver.fetch(server.base("/big")); XCTFail("over the limit") } catch {}
        do { _ = try await StreamResolver.fetch(server.base("/loop/a")); XCTFail("endless redirects") } catch {}
        do { _ = try await StreamResolver.fetch(URL(string: "file:///etc/hosts")!); XCTFail("not a web address") } catch {}
        let started = Date()
        do { _ = try await StreamResolver.fetch(server.base("/slow"), timeout: 1); XCTFail("too slow") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.5)
    }

    // MARK: Bounded XML

    func testXMLLimitsRefuseHostileDocuments() throws {
        XCTAssertNoThrow(try BoundedXML.parse(Data("<a><b>x</b></a>".utf8)))
        let deep = String(repeating: "<a>", count: 60) + String(repeating: "</a>", count: 60)
        XCTAssertThrowsError(try BoundedXML.parse(Data(deep.utf8))) { XCTAssertEqual($0 as? BoundedXML.Failure, .tooDeep) }
        let wide = "<r>" + String(repeating: "<i/>", count: 30_000) + "</r>"
        XCTAssertThrowsError(try BoundedXML.parse(Data(wide.utf8))) { XCTAssertEqual($0 as? BoundedXML.Failure, .tooManyNodes) }
        XCTAssertThrowsError(try BoundedXML.parse(Data(repeating: 32, count: 2_000_000))) { XCTAssertEqual($0 as? BoundedXML.Failure, .tooLarge) }
        let bomb = "<?xml version=\"1.0\"?><!DOCTYPE lolz [<!ENTITY lol \"lol\"><!ENTITY lol2 \"&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;\">]><lolz>&lol2;</lolz>"
        XCTAssertThrowsError(try BoundedXML.parse(Data(bomb.utf8))) { XCTAssertEqual($0 as? BoundedXML.Failure, .hasEntityDeclarations) }
        // An external entity is never read, with or without a declaration the guard saw.
        let xxe = "<?xml version=\"1.0\"?><!DOCTYPE r SYSTEM \"file:///etc/passwd\"><r>&ext;</r>"
        let tree = try? BoundedXML.parse(Data(xxe.utf8))
        XCTAssertFalse((tree?.trimmed ?? "").contains("root:"), "no file content from an external entity")
        XCTAssertThrowsError(try BoundedXML.parse(Data("not xml at all".utf8)))
    }

    // MARK: Podcasts

    private let feed = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>The Test Cast</title><itunes:author>Reel Team</itunes:author>
    <item><title>Episode 2: Later</title><pubDate>Tue, 15 Dec 2026 08:00:00 +0000</pubDate><itunes:duration>1:02:03</itunes:duration><guid>ep-2</guid><description>&lt;p&gt;Second &amp;amp; best&lt;/p&gt;</description><enclosure url="https://cdn.example.com/ep2.mp3" length="4096" type="audio/mpeg"/></item>
    <item><title>Episode 1</title><pubDate>Tue, 08 Dec 2026 08:00:00 GMT</pubDate><itunes:duration>45:10</itunes:duration><enclosure url="https://cdn.example.com/ep1.mp3?token=abc" type="audio/mpeg"/></item>
    <item><title>Local trick</title><enclosure url="file:///etc/hosts" type="audio/mpeg"/></item>
    <item><title>No audio</title></item>
    <item><title>Seconds only</title><itunes:duration>2710</itunes:duration><enclosure url="http://cdn.example.com/ep0.mp3" type="audio/mpeg"/></item>
    </channel></rss>
    """

    func testPodcastFeedIsReadWithDatesDurationsAndOnlyPlayableEpisodes() throws {
        let parsed = try PodcastFeed.parse(Data(feed.utf8))
        XCTAssertEqual(parsed.title, "The Test Cast")
        XCTAssertEqual(parsed.author, "Reel Team")
        XCTAssertEqual(parsed.episodes.map(\.title), ["Episode 2: Later", "Episode 1", "Seconds only"], "file: and enclosure-less items are left out")
        XCTAssertEqual(parsed.episodes[0].duration, 3723)
        XCTAssertEqual(parsed.episodes[1].duration, 2710)
        XCTAssertEqual(parsed.episodes[2].duration, 2710)
        XCTAssertEqual(parsed.episodes[0].id, "ep-2")
        XCTAssertEqual(parsed.episodes[0].summary, "Second & best")
        let date = try XCTUnwrap(parsed.episodes[0].date)
        XCTAssertEqual(Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).day, 15)
        XCTAssertNotNil(parsed.episodes[1].date, "GMT dates parse too")
        XCTAssertThrowsError(try PodcastFeed.parse(Data("<html><body/></html>".utf8)))
        XCTAssertThrowsError(try PodcastFeed.parse(Data("<rss><channel><title>x</title></channel></rss>".utf8)))
    }

    func testAHugeFeedIsCappedAtFiveHundredEpisodes() throws {
        var xml = "<rss><channel><title>Big</title>"
        for i in 0..<900 { xml += "<item><title>E\(i)</title><enclosure url=\"https://c.example.com/\(i).mp3\"/></item>" }
        xml += "</channel></rss>"
        XCTAssertEqual(try PodcastFeed.parse(Data(xml.utf8)).episodes.count, 500)
    }

    func testSubscriptionsKeepPlayedStateAndSecretsOutOfTheDefaults() throws {
        let defaults = MemoryDefaults()
        let store = PodcastStore(defaults: defaults, secrets: nil)
        let private1 = URL(string: "https://feeds.example.com/private.xml?token=SECRETTOKEN")!
        let public1 = URL(string: "https://feeds.example.com/public.xml")!
        let a = store.subscribe(to: private1, title: "Private")
        let b = store.subscribe(to: public1, title: "Public")
        let raw = String(decoding: defaults.data(forKey: "podcastSubscriptions") ?? Data(), as: UTF8.self)
        XCTAssertFalse(raw.contains("SECRETTOKEN"), "a secret in a feed address is not written to the defaults")
        XCTAssertNil(a.address)
        XCTAssertEqual(store.address(of: a), private1, "...but the app can still fetch the feed")
        XCTAssertEqual(store.address(of: b), public1)
        XCTAssertEqual(store.subscriptions.map(\.title), ["Public", "Private"])
        store.setPlayed(true, episode: "ep-2", in: b.id)
        XCTAssertEqual(store.subscriptions.first { $0.id == b.id }?.played, ["ep-2"])
        store.notePlaying(stream: URL(string: "https://cdn.example.com/ep1.mp3")!, subscription: b.id, episode: "ep-1")
        store.markFinished(streamURL: URL(string: "https://cdn.example.com/ep1.mp3")!)
        XCTAssertEqual(store.subscriptions.first { $0.id == b.id }?.played, ["ep-1", "ep-2"])
        store.setPlayed(false, episode: "ep-2", in: b.id)
        XCTAssertEqual(store.subscriptions.first { $0.id == b.id }?.played, ["ep-1"])
        store.unsubscribe(a.id)
        XCTAssertEqual(store.subscriptions.count, 1)
        XCTAssertNil(store.address(of: a))
    }

    func testAFeedIsFetchedFromTheStubAndParsed() async throws {
        server.route("/feed.xml") { _, conn in self.server.respond(conn, type: "application/rss+xml", text: self.feed) }
        let data = try await StreamResolver.fetch(server.base("/feed.xml"), maxBytes: 2_097_152, timeout: 5)
        XCTAssertEqual(try PodcastFeed.parse(data).episodes.count, 3)
    }

    // MARK: Fuzz

    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; var x = state; x ^= x >> 33; x &*= 0xff51afd7ed558ccd; x ^= x >> 33; return x }
    }

    private func mutate(_ data: Data, _ rng: inout SeededRandom) -> Data {
        var bytes = [UInt8](data)
        guard !bytes.isEmpty else { return data }
        for _ in 0..<Int.random(in: 1...8, using: &rng) {
            let i = Int.random(in: 0..<bytes.count, using: &rng)
            switch Int.random(in: 0..<5, using: &rng) {
            case 0: bytes[i] = UInt8.random(in: 0...255, using: &rng)
            case 1: bytes.remove(at: i); if bytes.isEmpty { return Data() }
            case 2: bytes.insert(contentsOf: bytes[i..<min(bytes.count, i + Int.random(in: 1...40, using: &rng))], at: i)
            case 3: bytes = Array(bytes.prefix(i + 1))
            default: bytes[i] = [0x3C, 0x3E, 0x26, 0x22, 0x0D, 0x0A, 0x00, 0xFF].randomElement(using: &rng)!
            }
        }
        return Data(bytes)
    }

    /// A few thousand mutated inputs per parser: nothing may crash or hang (the whole run has a time limit).
    func testParsersSurviveMutatedInput() throws {
        var rng = SeededRandom(state: 4242)
        let location = URL(string: "http://192.168.1.20:8200/rootDesc.xml")!
        let seeds: [(String, Data, (Data) -> Void)] = [
            ("ssdp", ssdpAnswer(location: "http://192.168.1.20:8200/rootDesc.xml"), { _ = SSDP.parse($0, from: "192.168.1.20") }),
            ("device", description(host: "192.168.1.20"), { _ = ContentDirectory.device(from: $0, location: location) }),
            ("browse", browseAnswer(host: "192.168.1.20:8200"), { _ = ContentDirectory.parseBrowse($0, device: location) }),
            ("rss", Data(feed.utf8), { _ = try? PodcastFeed.parse($0) }),
            ("pls", Data("[playlist]\nFile1=http://a.example.com/x\n".utf8), { _ = StreamResolver.firstEntry(in: $0, kind: "pls", base: location) }),
            ("xspf", Data("<playlist><trackList><track><location>http://a/b</location></track></trackList></playlist>".utf8), { _ = StreamResolver.firstEntry(in: $0, kind: "xspf", base: location) }),
            ("title", Data("StreamTitle='Artist - Song';StreamUrl='';".utf8), { _ = NetworkSession.cleanTitle(String(decoding: $0, as: UTF8.self)) }),
            ("address", Data("https://user:pw@host.example.com:8080/a/b.mp4?token=1&x=2#f".utf8), { _ = NetworkSource.parse(String(decoding: $0, as: UTF8.self)); _ = NetworkSource.redactLogLine(String(decoding: $0, as: UTF8.self)) }),
        ]
        let started = Date()
        var total = 0
        for (_, seed, run) in seeds {
            for _ in 0..<600 { run(mutate(seed, &rng)); total += 1 }
        }
        XCTAssertEqual(total, 4800)
        XCTAssertLessThan(Date().timeIntervalSince(started), 60, "no input made a parser hang")
    }
}
