import Darwin
import Security
import XCTest
@testable import Reel

/// Lane N5: network input. Everything stays on 127.0.0.1; the Keychain is a stand-in.
final class HuntN5NetworkTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T
        init(_ v: T) { value = v }
        func set(_ v: T) { lock.withLock { value = v } }
        func get() -> T { lock.withLock { value } }
    }

    /// FFmpeg's RTMP protocol reads "timeout" as "wait for someone to connect to me".
    func testAnRTMPAddressIsConnectedToNotListenedOn() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, length) } }, 0)
        XCTAssertEqual(listen(listener, 4), 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        let port = UInt16(bigEndian: address.sin_port)
        let connected = Box(false)
        let accepted = expectation(description: "accept ends")
        Thread.detachNewThread {
            var p = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 8000) == 1 { let c = accept(listener, nil, nil); if c >= 0 { connected.set(true); Darwin.close(c) } }
            accepted.fulfill()
        }
        let interrupt = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 9) { interrupt.cancel() }
        _ = try? Demuxer(url: URL(string: "rtmp://127.0.0.1:\(port)/live/x")!, interrupt: interrupt)
        wait(for: [accepted], timeout: 12)
        XCTAssertTrue(connected.get(), "Reel connects to the server")
    }

    @MainActor
    func testAListOpenedAtALaterEntryStandsAtThatEntry() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let items = (1...5).map { URL(fileURLWithPath: "/nowhere/\($0).mp4") }
        model.adoptPlaylist(.explicit(items), for: items[2])
        XCTAssertEqual(model.playlist.current, items[2])
        XCTAssertEqual(model.playlist.index, 2)
    }

    func testAnIPv4HostLosesTheInterfaceZoneAndLinkLocalKeepsIt() {
        XCTAssertEqual(NetworkBrowserModel.serviceHost(fromDescription: "192.168.1.5%en0"), "192.168.1.5")
        XCTAssertEqual(NetworkBrowserModel.serviceHost(fromDescription: "fe80::1%en0"), "fe80::1%en0")
        XCTAssertEqual(NetworkBrowserModel.serviceHost(fromDescription: "nas.local"), "nas.local")
    }

    /// A stand-in for the Mac's file Keychain: a delete without "all" takes the first match only.
    private final class FakeKeychain: @unchecked Sendable {
        var accounts: [String]
        init(_ accounts: [String]) { self.accounts = accounts }
        var items: KeychainItems {
            KeychainItems(copy: { [unowned self] query, out in
                let q = query as! [String: Any]
                guard q[kSecReturnAttributes as String] as? Bool == true, !accounts.isEmpty else { return errSecItemNotFound }
                out.pointee = accounts.map { [kSecAttrAccount as String: $0] } as CFArray
                return errSecSuccess
            }, delete: { [unowned self] query in
                let q = query as! [String: Any]
                if let account = q[kSecAttrAccount as String] as? String { accounts.removeAll { $0 == account } }
                else if !accounts.isEmpty { accounts.removeFirst() }
                return errSecSuccess
            })
        }
    }

    func testForgetSavedLoginsForgetsEveryLoginButNotAPodcastAddress() {
        let fake = FakeKeychain(["http://a", "podcast:123", "http://b", "http://c"])
        var secrets = KeychainSecrets()
        secrets.items = fake.items
        secrets.removeAll()
        XCTAssertEqual(fake.accounts, ["podcast:123"])
    }

    func testClearStreamHistoryForgetsEveryToken() {
        let fake = FakeKeychain(["a", "b", "c"])
        var store = KeychainTokenStore()
        store.items = fake.items
        store.removeAll()
        XCTAssertEqual(fake.accounts, [])
    }

    func testAMediaServerPageWithLongDescriptionsKeepsEveryItem() {
        let device = URL(string: "http://127.0.0.1:8200/desc.xml")!
        let filler = String(repeating: "d", count: 3000)
        let items = (0..<100).map { "<item id=\"\($0)\" parentID=\"0\"><dc:title>Film \($0)</dc:title><upnp:class>object.item.videoItem</upnp:class><dc:description>\(filler)</dc:description><res protocolInfo=\"http-get:*:video/mp4:*\">http://127.0.0.1:8200/\($0).mp4</res></item>" }.joined()
        let didl = "<DIDL-Lite xmlns:dc=\"d\" xmlns:upnp=\"u\">\(items)</DIDL-Lite>"
        let body = "<s:Envelope xmlns:s=\"s\"><s:Body><u:BrowseResponse xmlns:u=\"u\"><Result>\(AVTransportClient.escape(didl))</Result><NumberReturned>100</NumberReturned><TotalMatches>100</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>"
        XCTAssertGreaterThan(didl.utf8.count, 262_144)
        XCTAssertEqual(ContentDirectory.parseBrowse(Data(body.utf8), device: device)?.entries.count, 100)
    }

    func testAServerThatDoesNotKnowTheTotalIsAskedForTheNextPage() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let calls = Box(0)
        server.route("/ctl") { [unowned server] _, c in
            let n = calls.get(); calls.set(n + 1)
            let items = n < 2 ? "<item id=\"\(n)\"><title>Film \(n)</title><class>object.item.videoItem</class><res>http://127.0.0.1:\(server.port)/\(n).mp4</res></item>" : ""
            let body = "<s:Envelope xmlns:s=\"s\"><s:Body><u:BrowseResponse xmlns:u=\"u\"><Result>\(AVTransportClient.escape("<DIDL-Lite>\(items)</DIDL-Lite>"))</Result><NumberReturned>\(n < 2 ? 1 : 0)</NumberReturned><TotalMatches>0</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>"
            c.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            c.close()
        }
        let device = ContentDirectory.Device(name: "T", location: server.base("/desc.xml"), controlURL: server.base("/ctl"))
        let entries = try await ContentDirectory.browse(device)
        XCTAssertEqual(entries.count, 2)
    }

    func testTheStreamThatIsStillPlayingKeepsItsSessionWhenManyOthersAreOpened() {
        let registry = NetworkRegistry()
        func open(_ n: Int) -> NetworkSession { registry.begin(url: URL(string: "http://127.0.0.1/\(n)")!, protocolLabel: "HTTP", mode: .normal, keepCounts: false) }
        let radio = open(0)
        for n in 1..<16 { _ = open(n) }
        Thread.sleep(forTimeInterval: 0.05)
        radio.noteRead(bytesRead: 1000, pts: 1, payload: 1000)
        _ = open(16)
        XCTAssertNotNil(registry.session(for: URL(string: "http://127.0.0.1/0")!))
        XCTAssertNotNil(registry.session(for: URL(string: "http://127.0.0.1/16")!))
        XCTAssertNil(registry.session(for: URL(string: "http://127.0.0.1/1")!), "the one silent the longest goes")
    }

    func testAPlusWrittenAsPercent2BStaysInARememberedAddress() {
        let url = URL(string: "http://example.invalid/s?name=a%2Bb&token=xyz")!
        XCTAssertEqual(NetworkSource.redacted(url), "http://example.invalid/s?name=a%2Bb&token=hidden")
    }

    func testTheProtectionCheckStopsReadingAPlaylistThatNeverEndsAndSendsTheLogin() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/endless.m3u8") { _, c in
            c.send("HTTP/1.1 200 OK\r\nContent-Type: application/x-mpegURL\r\nConnection: close\r\n\r\n#EXTM3U\n")
            let end = Date().addingTimeInterval(40)
            while Date() < end, c.send(String(repeating: "#x\n", count: 3000)) { Thread.sleep(forTimeInterval: 0.05) }
            c.close()
        }
        server.route("/login.m3u8") { request, c in
            let ok = request.headers["authorization"] != nil
            let body = ok ? "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n" : ""
            c.send("HTTP/1.1 \(ok ? "200 OK" : "401 Unauthorized")\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            c.close()
        }
        CredentialVault.shared.store(.init(user: "u", password: "p"), for: server.base("/login.m3u8"), remember: false)
        defer { CredentialVault.shared.forget(server.base("/login.m3u8")) }
        let protected = await ProtectionCheck.remotePlaylistIsProtected(server.base("/login.m3u8"))
        XCTAssertTrue(protected, "a playlist behind a login is read")
        let done = expectation(description: "the check ends")
        let url = server.base("/endless.m3u8")
        let task = Task { _ = await ProtectionCheck.remotePlaylistIsProtected(url); done.fulfill() }
        await fulfillment(of: [done], timeout: 25)
        task.cancel()
    }

    func testALongProtectedPlaylistFromAServerThatIgnoresTheRangeIsStillRefused() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let head = "#EXTM3U\n#EXT-X-VERSION:5\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n"
        let body = head + String(repeating: "#EXTINF:4,\nsegment.ts\n", count: 65_000)
        XCTAssertGreaterThan(body.utf8.count, 1_300_000)
        server.serve("/long.m3u8", data: Data(body.utf8), .init(ranges: false, contentType: "application/x-mpegURL"))
        let protected = await ProtectionCheck.remotePlaylistIsProtected(server.base("/long.m3u8"))
        XCTAssertTrue(protected)
    }

    func testAFailedPageAfterAnUnknownTotalEndsTheListAndKeepsWhatWasRead() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let calls = Box(0)
        server.route("/ctl") { [unowned server] _, c in
            let n = calls.get(); calls.set(n + 1)
            if n == 0 {
                let item = "<item id=\"0\"><title>Film</title><class>object.item.videoItem</class><res>http://127.0.0.1:\(server.port)/0.mp4</res></item>"
                let body = "<s:Envelope xmlns:s=\"s\"><s:Body><u:BrowseResponse xmlns:u=\"u\"><Result>\(AVTransportClient.escape("<DIDL-Lite>\(item)</DIDL-Lite>"))</Result><NumberReturned>1</NumberReturned><TotalMatches>0</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>"
                c.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            } else {
                c.send("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
            c.close()
        }
        let device = ContentDirectory.Device(name: "T", location: server.base("/desc.xml"), controlURL: server.base("/ctl"))
        let entries = try await ContentDirectory.browse(device)
        XCTAssertEqual(entries.map(\.title), ["Film"])
        XCTAssertEqual(calls.get(), 2)
        // The first page failing is still an error.
        do { _ = try await ContentDirectory.browse(device); XCTFail("an error is expected") } catch {}
    }

    func testCancelingWhileTheNextPageIsAwaitedIsStillACancellation() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let calls = Box(0)
        server.route("/ctl") { [unowned server] _, c in
            let n = calls.get(); calls.set(n + 1)
            if n == 0 {
                let item = "<item id=\"0\"><title>Film</title><class>object.item.videoItem</class><res>http://127.0.0.1:\(server.port)/0.mp4</res></item>"
                let body = "<s:Envelope xmlns:s=\"s\"><s:Body><u:BrowseResponse xmlns:u=\"u\"><Result>\(AVTransportClient.escape("<DIDL-Lite>\(item)</DIDL-Lite>"))</Result><NumberReturned>1</NumberReturned><TotalMatches>0</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>"
                c.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
            } else {
                Thread.sleep(forTimeInterval: 4)
            }
            c.close()
        }
        let device = ContentDirectory.Device(name: "T", location: server.base("/desc.xml"), controlURL: server.base("/ctl"))
        let task = Task { try await ContentDirectory.browse(device) }
        let end = Date().addingTimeInterval(5)
        while calls.get() < 2, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        do { _ = try await task.value; XCTFail("canceled") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    func testAnOnlineSubtitleClientLetsItsSessionGo() async throws {
        weak var delegate: AnyObject?
        do {
            let client = OpenSubtitlesClient(apiKey: "k")
            delegate = client.session.delegate
            XCTAssertNotNil(delegate)
        }
        let end = Date().addingTimeInterval(3)
        while delegate != nil, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(delegate)
    }

    func testTheBufferSeesAFullDiskBeforeItsOwnFolderExists() {
        let original = TimeShiftSettings.freeSpace, override = TimeShiftFolders.baseOverride
        defer { TimeShiftSettings.freeSpace = original; TimeShiftFolders.baseOverride = override }
        TimeShiftFolders.baseOverride = FileManager.default.temporaryDirectory.appendingPathComponent("n5-not-there-\(UUID().uuidString)")
        TimeShiftSettings.freeSpace = { FileManager.default.fileExists(atPath: $0.path) ? 1 << 30 : nil }
        XCTAssertEqual(TimeShiftSettings.byteCap(), 256 << 20)
    }

    @MainActor
    func testPlayFolderOnAShareStartsWithTheChosenFile() {
        let model = NetworkBrowserModel()
        var opened: ([URL], URL?)?
        model.openFiles = { opened = ($0, $0.first) }
        model.openList = { opened = ($0, $1) }
        let rows = (1...3).map { NetworkBrowserModel.Row(id: "\($0)", title: "\($0)", caption: "", symbol: "film", kind: .playable, url: URL(fileURLWithPath: "/Volumes/x/\($0).mp4")) }
        model.setRowsForTests(rows)
        model.playFolder(startingAt: rows[2])
        XCTAssertEqual(opened?.0.count, 3)
        XCTAssertEqual(opened?.1, rows[2].url)
    }

    /// A station playlist that arrives from outside (a link, a script, the command line) is read like one typed into Open URL.
    @MainActor
    func testAStationPlaylistFromTheCommandLinePlaysItsStream() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let song = try Data(contentsOf: X5.fixture("pattern-h264-aac.mp4"))
        server.serve("/song.mp4", data: song, .init(contentType: "video/mp4"))
        let station = "[playlist]\nFile1=\(server.base("/song.mp4").absoluteString)\nNumberOfEntries=1\n"
        server.serve("/station.pls", data: Data(station.utf8), .init(contentType: "audio/x-scpls"))
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.close() }
        let plan = await LaunchPlan.load(options: LaunchOptions(), inputs: [server.base("/station.pls")], languages: [])
        WindowManager.shared.performLaunch(plan, into: model)
        let end = Date().addingTimeInterval(8)
        while model.url?.lastPathComponent != "song.mp4", Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.url?.lastPathComponent, "song.mp4")
    }
}
