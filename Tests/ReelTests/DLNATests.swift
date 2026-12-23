import Darwin
import Network
import XCTest
@testable import Reel

/// Lane Z, item 5: pushing the playing item to a DLNA renderer. Everything runs against a renderer stub on 127.0.0.1 (built on the debug-only
/// StubServer); no real TV, receiver or speaker exists on this machine, so how real renderers behave with these requests and with an HLS stream
/// is unverified. The hostile-answer tests are what a bad device on the network could send.
final class DLNATests: XCTestCase {
    /// A renderer on the loopback: a description, and one AVTransport control address that answers per `mode`.
    final class Renderer: @unchecked Sendable {
        enum Mode { case normal, fault, huge, endless, redirect, garbage, deepXML, entityBomb, paddedEntityBomb, hugeText, vanishAfterPlay }
        let server: StubServer
        private let lock = NSLock()
        private var _actions: [(action: String, body: String)] = []
        private var _state = "STOPPED"
        private var _position = "0:00:00"
        /// What the TV says after Play (a real one says TRANSITIONING until it has enough pieces), and how long it takes to accept a new address.
        var playGives = "PLAYING"
        var addressDelay: TimeInterval = 0
        var mode: Mode = .normal { didSet { _ = oldValue } }
        var actions: [(action: String, body: String)] { lock.withLock { _actions } }
        var names: [String] { actions.map(\.action) }
        func setState(_ s: String) { lock.withLock { _state = s } }
        func setPosition(_ s: String) { lock.withLock { _position = s } }
        private var vanished = false

        init(name: String = "Test TV") throws {
            server = try StubServer()
            let description = Data("""
            <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>\(name)</friendlyName><modelName>Stub 1</modelName>
            <serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/ctl/AVT</controlURL></service></serviceList></device></root>
            """.utf8)
            server.route("/desc.xml") { _, c in c.send("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: \(description.count)\r\nConnection: close\r\n\r\n"); c.send(description); c.close() }
            server.route("/ctl/AVT") { [unowned self] request, c in self.control(request, c) }
        }

        var location: URL { server.base("/desc.xml") }
        var control: URL { server.base("/ctl/AVT") }
        var device: DLNARenderer { DLNARenderer(name: "Test TV", model: "Stub 1", location: location, controlURL: control) }
        func stop() { server.stop() }

        private func reply(_ c: StubServer.Connection, status: String = "200 OK", _ xml: String) {
            let body = Data(xml.utf8)
            c.send("HTTP/1.1 \(status)\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n")
            c.send(body)
            c.close()
        }
        private func envelope(_ action: String, _ inner: String) -> String {
            "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:\(action)Response xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\">\(inner)</u:\(action)Response></s:Body></s:Envelope>"
        }

        private func control(_ request: StubServer.Request, _ c: StubServer.Connection) {
            let header = request.headers["soapaction"] ?? ""
            let action = header.split(separator: "#").last.map { String($0.dropLast()) } ?? "?"
            lock.withLock { _actions.append((action, String(decoding: request.body, as: UTF8.self))) }
            if action == "Play" { lock.withLock { _state = playGives } }
            if action == "SetAVTransportURI", addressDelay > 0 { Thread.sleep(forTimeInterval: addressDelay) }
            if action == "Pause" { lock.withLock { _state = "PAUSED_PLAYBACK" } }
            if action == "Stop" { lock.withLock { _state = "STOPPED" } }
            if lock.withLock({ vanished }) { c.drop(); return }
            switch mode {
            case .normal:
                switch action {
                case "GetTransportInfo": reply(c, envelope(action, "<CurrentTransportState>\(lock.withLock { _state })</CurrentTransportState><CurrentTransportStatus>OK</CurrentTransportStatus><CurrentSpeed>1</CurrentSpeed>"))
                case "GetPositionInfo": reply(c, envelope(action, "<Track>1</Track><TrackDuration>0:00:06</TrackDuration><RelTime>\(lock.withLock { _position })</RelTime>"))
                default: reply(c, envelope(action, ""))
                }
            case .fault:
                reply(c, status: "500 Internal Server Error", "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns=\"urn:schemas-upnp-org:control-1-0\"><errorCode>716</errorCode><errorDescription>Resource\u{7} not\u{1b}[31m found</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
            case .huge:
                reply(c, envelope(action, "<X>" + String(repeating: "a", count: 3_000_000) + "</X>"))
            case .endless:
                c.send("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nConnection: close\r\n\r\n<s:Envelope>")
                let chunk = Data(repeating: 0x61, count: 65_536)
                for _ in 0..<2000 { if !c.send(chunk) { break } }
                c.close()
            case .redirect:
                c.send("HTTP/1.1 302 Found\r\nLocation: http://203.0.113.9/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); c.close()
            case .garbage:
                reply(c, "this is not xml at all \u{0}\u{1}")
            case .deepXML:
                reply(c, String(repeating: "<a>", count: 3000) + String(repeating: "</a>", count: 3000))
            case .entityBomb:
                reply(c, "<?xml version=\"1.0\"?><!DOCTYPE l [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;\"><!ENTITY c \"&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;\">]><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>&c;</s:Body></s:Envelope>")
            case .paddedEntityBomb:
                // The declaration starts after 9,000 bytes of comment: a check that reads only the first 8 KB for "<!ENTITY" does not see it.
                reply(c, "<?xml version=\"1.0\"?><!-- " + String(repeating: "x", count: 9000) + " --><!DOCTYPE l [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;\">]><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><X>&b;</X></s:Body></s:Envelope>")
            case .hugeText:
                reply(c, "<s:Envelope xmlns:s=\"x\"><s:Body><CurrentTransportState>" + String(repeating: "P", count: 60_000) + "</CurrentTransportState></s:Body></s:Envelope>")
            case .vanishAfterPlay:
                if action == "Play" { lock.withLock { vanished = true } }
                reply(c, envelope(action, ""))
            }
        }
    }

    private func client(_ r: Renderer, timeout: TimeInterval = 3) -> AVTransportClient {
        let c = AVTransportClient(controlURL: r.control, renderer: r.location)
        c.requestTimeout = timeout
        return c
    }

    // MARK: Description and discovery

    func testTheDescriptionGivesAControlAddressOnTheDevicesOwnHost() throws {
        let location = URL(string: "http://192.168.1.30:49152/desc.xml")!
        let ok = Data("<root><device><friendlyName>Living Room TV</friendlyName><serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/ctl/AVT</controlURL></service></serviceList></device></root>".utf8)
        XCTAssertEqual(DLNARenderer.parse(ok, location: location)?.controlURL.absoluteString, "http://192.168.1.30:49152/ctl/AVT")
        let elsewhere = Data("<root><device><friendlyName>x</friendlyName><serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>http://203.0.113.9/ctl</controlURL></service></serviceList></device></root>".utf8)
        XCTAssertNil(DLNARenderer.parse(elsewhere, location: location), "a control address on another host is refused")
        XCTAssertNil(DLNARenderer.parse(Data("<root><device><friendlyName>speaker</friendlyName></device></root>".utf8), location: location))
        let name = String(repeating: "N", count: 500)
        let long = Data("<root><device><friendlyName>\(name)</friendlyName><serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/c</controlURL></service></serviceList></device></root>".utf8)
        XCTAssertEqual(DLNARenderer.parse(long, location: location)?.name.count, 100)
    }

    func testDiscoveryFindsTheStubThroughALoopbackSSDPAnswer() async throws {
        let r = try Renderer()
        defer { r.stop() }
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(udp, $0, &length) } }
        let port = UInt16(bigEndian: address.sin_port)
        let answer = Data("HTTP/1.1 200 OK\r\nLOCATION: \(r.location.absoluteString)\r\nST: \(DLNARenderer.target)\r\nUSN: uuid:tv::\(DLNARenderer.target)\r\n\r\n".utf8)
        let received = Locked("")
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in(); var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &fromLength) } }
            if n > 0 {
                received.set(String(decoding: buffer.prefix(n), as: UTF8.self))
                answer.withUnsafeBytes { bytes in _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, bytes.baseAddress, answer.count, 0, $0, fromLength) } } }
            }
            Darwin.close(udp)
        }
        thread.start()
        let found = await DLNARenderer.discover(address: "127.0.0.1", port: port, seconds: 2)
        XCTAssertEqual(found.map(\.name), ["Test TV"])
        XCTAssertEqual(found.first?.controlURL, r.control)
        XCTAssertTrue(received.get().contains("ST: \(DLNARenderer.target)"), "only a MediaRenderer search is sent")
    }

    // MARK: Actions

    func testTheActionsGoOutAsStrictSOAPWithEscapedValues() async throws {
        let r = try Renderer()
        defer { r.stop() }
        let c = client(r)
        let url = URL(string: "http://192.168.1.5:50123/s/abcdef/index.m3u8?a=1&b=2")!
        try await c.setURI(url, title: "Tom & Jerry <HD> \u{7}")
        try await c.play()
        try await c.seek(to: 3723.4)
        try await c.pause()
        let info = try await c.transportInfo()
        XCTAssertEqual(info.state, "PAUSED_PLAYBACK")
        try await c.stop()
        XCTAssertEqual(r.names, ["SetAVTransportURI", "Play", "Seek", "Pause", "GetTransportInfo", "Stop"])
        let set = r.actions[0].body
        XCTAssertTrue(set.contains("<CurrentURI>http://192.168.1.5:50123/s/abcdef/index.m3u8?a=1&amp;b=2</CurrentURI>"), set)
        XCTAssertTrue(set.contains("&lt;dc:title&gt;Tom &amp;amp; Jerry &amp;lt;HD&amp;gt; &lt;/dc:title&gt;"), "the title is escaped twice (once for the description, once for the envelope) and loses control characters: \(set)")
        XCTAssertNoThrow(try BoundedXML.parse(Data(set.utf8)), "what Reel sends is itself well-formed XML")
        XCTAssertTrue(r.actions[2].body.contains("<Target>1:02:03</Target>"))
        let request = r.server.requests.first
        XCTAssertEqual(request?.headers["soapaction"], "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"")
        r.setPosition("0:00:04.5")
        let position = try await c.positionInfo()
        XCTAssertEqual(position.position ?? 0, 4.5, accuracy: 0.01)
        XCTAssertEqual(position.duration ?? 0, 6, accuracy: 0.01)
    }

    // MARK: Hostile answers

    private func assertRefuses(_ mode: Renderer.Mode, file: StaticString = #filePath, line: UInt = #line, _ check: (AVTransportClient.Failure) -> Bool) async throws {
        let r = try Renderer()
        defer { r.stop() }
        r.mode = mode
        let started = Date()
        do {
            _ = try await client(r).transportInfo()
            XCTFail("\(mode) should have been refused", file: file, line: line)
        } catch let failure as AVTransportClient.Failure {
            XCTAssertTrue(check(failure), "\(mode): \(failure)", file: file, line: line)
        } catch { XCTFail("\(mode): \(error)", file: file, line: line) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "\(mode) must be cut off quickly", file: file, line: line)
    }

    func testAHugeAnswerIsCutOffWhileItIsRead() async throws {
        try await assertRefuses(.huge) { $0 == .tooLarge }
        try await assertRefuses(.endless) { $0 == .tooLarge }
    }

    func testHostileXMLIsRefused() async throws {
        try await assertRefuses(.garbage) { $0 == .unreadable }
        try await assertRefuses(.deepXML) { $0 == .unreadable }
        try await assertRefuses(.entityBomb) { $0 == .unreadable }
        try await assertRefuses(.paddedEntityBomb) { $0 == .unreadable }
    }

    func testAnOversizedValueIsRefusedOrCappedNeverShownWhole() async throws {
        let r = try Renderer()
        defer { r.stop() }
        r.mode = .hugeText
        do {
            let info = try await client(r).transportInfo()
            XCTAssertLessThanOrEqual(info.state.count, 40)
        } catch { XCTAssertTrue(error is AVTransportClient.Failure) }
    }

    func testARedirectIsNotFollowed() async throws {
        try await assertRefuses(.redirect) { if case .refused = $0 { return true } else { return false } }
    }

    func testAFaultShowsTheRenderersTextWithoutControlCharacters() async throws {
        let r = try Renderer()
        defer { r.stop() }
        r.mode = .fault
        do { try await client(r).play(); XCTFail() } catch let failure as AVTransportClient.Failure {
            // The stub's text holds control characters, which XML 1.0 does not allow: the reader stops at the first one.
            guard case .refused(let text) = failure else { return XCTFail("\(failure)") }
            XCTAssertEqual(text, "Resource")
            XCTAssertTrue(failure.errorDescription?.hasPrefix("The TV refused the request: ") == true)
        }
    }

    func testCleanedTextHasNoControlCharactersAndIsShort() {
        XCTAssertEqual(AVTransportClient.cleaned("a\u{7}b\u{1b}[31mc\n"), "ab[31mc")
        XCTAssertEqual(AVTransportClient.cleaned(String(repeating: "z", count: 1000)).count, 120)
    }

    func testAControlAddressOnAnotherHostIsNeverCalled() async throws {
        let c = AVTransportClient(controlURL: URL(string: "http://203.0.113.9/ctl")!, renderer: URL(string: "http://127.0.0.1:9/desc.xml")!)
        do { try await c.play(); XCTFail() } catch let failure as AVTransportClient.Failure {
            if case .notAllowed = failure {} else { XCTFail("\(failure)") }
        }
    }

    // MARK: A window sending to the stub

    @MainActor
    private func model() async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        return model
    }

    private func waitFor(_ timeout: Double = 8, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @MainActor
    func testNothingListensOrSearchesUntilTheOwnerSends() async throws {
        let model = try await model()
        XCTAssertNil(model.streamState.session)
        XCTAssertFalse(model.streamState.isActive)
        XCTAssertFalse(model.streamState.dlna.isActive)
        XCTAssertNil(model.streamState.dlna.statisticsText)
        model.close()
    }

    @MainActor
    func testSendingStartsTheStreamHandsTheTVItsAddressAndStoppingClosesEverything() async throws {
        let r = try Renderer()
        defer { r.stop() }
        let model = try await model()
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([r.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        let session = try XCTUnwrap(model.streamState.session)
        XCTAssertTrue(session.isListening)
        XCTAssertEqual(r.names.prefix(2), ["SetAVTransportURI", "Play"])
        let sent = r.actions[0].body
        let playlist = try XCTUnwrap(session.server.playlistURL).absoluteString
        XCTAssertTrue(sent.contains(DLNATests.xmlEscaped(playlist)), "the TV is given this stream's address")
        XCTAssertEqual(dlna.statisticsText, "Test TV · playing")
        XCTAssertFalse((dlna.statisticsText ?? "").contains(session.server.token), "the secret never reaches a statistics row")
        XCTAssertFalse(dlna.playerText.contains(session.server.token))
        await waitFor { r.names.contains("GetTransportInfo") }
        XCTAssertTrue(r.names.contains("GetTransportInfo"), "the TV is polled for its state")
        dlna.togglePause()
        await waitFor { dlna.isPaused }
        XCTAssertTrue(dlna.isPaused)
        model.stopStreaming()
        XCTAssertEqual(dlna.phase, .idle)
        XCTAssertFalse(session.isListening, "the port is closed when sending stops")
        XCTAssertNil(model.streamState.session)
        await waitFor { r.names.contains("Stop") }
        XCTAssertTrue(r.names.contains("Stop"))
        model.close()
    }

    static func xmlEscaped(_ s: String) -> String { AVTransportClient.escape(s) }

    @MainActor
    func testARendererThatVanishesMidPlayEndsSendingAndClosesTheStream() async throws {
        let r = try Renderer()
        defer { r.stop() }
        r.mode = .vanishAfterPlay
        let model = try await model()
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(80)
        dlna.apply([r.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        let session = try XCTUnwrap(model.streamState.session)
        await waitFor(10) { dlna.phase == .idle }
        XCTAssertEqual(dlna.phase, .idle, "three silent polls end it")
        XCTAssertEqual(dlna.failure, "Test TV stopped answering, so sending ended.")
        XCTAssertFalse(session.isListening)
        XCTAssertFalse(model.streamState.isActive)
        model.close()
    }

    @MainActor
    func testARefusedAddressStopsTheStreamItStarted() async throws {
        let r = try Renderer()
        defer { r.stop() }
        r.mode = .fault
        let model = try await model()
        let dlna = model.streamState.dlna
        dlna.apply([r.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .idle)
        XCTAssertTrue((dlna.failure ?? "").hasPrefix("The TV refused the request"), dlna.failure ?? "")
        XCTAssertFalse(model.streamState.isActive, "the web server is not left running")
        XCTAssertNil(model.streamState.session)
        model.close()
    }

    @MainActor
    func testAStopWhileTheStreamIsStartingLeavesNothingRunning() async throws {
        let r = try Renderer()
        defer { r.stop() }
        let model = try await model()
        let dlna = model.streamState.dlna
        dlna.apply([r.device])
        let sending = Task { await dlna.send(model: model) }
        await Task.yield()
        dlna.stop(streamState: model.streamState)
        await sending.value
        await waitFor(1) { false }
        XCTAssertEqual(dlna.phase, .idle)
        XCTAssertFalse(model.streamState.isActive)
        XCTAssertNil(model.streamState.session)
        model.close()
    }

    @MainActor
    func testItRefusesThisMacOnlyAddressAndAliveChromecast() async throws {
        let r = try Renderer()
        defer { r.stop() }
        let model = try await model()
        let dlna = model.streamState.dlna
        dlna.apply([r.device])
        model.streamState.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        await dlna.send(model: model)
        XCTAssertEqual(dlna.failure, "Share on your network address, not this Mac only, so the TV can reach the stream.")
        XCTAssertTrue(r.names.isEmpty)
        model.close()
    }
}

private final class Locked: @unchecked Sendable {
    private let lock = NSLock(); private var value: String
    init(_ value: String) { self.value = value }
    func set(_ v: String) { lock.withLock { value = v } }
    func get() -> String { lock.withLock { value } }
}
