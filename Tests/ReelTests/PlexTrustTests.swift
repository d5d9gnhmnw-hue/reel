import Security
import XCTest
@testable import Reel

/// Certificates: macOS judges, FFmpeg is given what macOS built. Throwaway certificates on 127.0.0.1; a test's root is trusted in memory
/// only (`SecTrustSetAnchorCertificates`), never in the Mac's or the person's settings.
final class PlexTrustTests: XCTestCase {
    private var standIns: [PlexStandIn] = []
    private var transports: [PlexURLTransport] = []
    private var folder: URL!
    private var servers: [Process] = []

    override func setUpWithError() throws {
        _ = FFmpeg.configure
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("px-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        SourceItems.remove()
        transports.forEach { $0.close() }
        standIns.forEach { $0.stop() }
        for server in servers { server.terminate(); server.waitUntilExit() }
        try? FileManager.default.removeItem(at: folder)
    }

    private func standIn(_ mode: String) throws -> PlexStandIn {
        var options = PlexStandIn.Options()
        options.tls = mode
        let standIn = try PlexStandIn(options)
        standIns.append(standIn)
        return standIn
    }

    private static func certificate(_ file: URL) throws -> SecCertificate {
        let text = try String(contentsOf: file, encoding: .utf8)
        let body = text.components(separatedBy: "-----BEGIN CERTIFICATE-----")[1].components(separatedBy: "-----END")[0]
        let der = try XCTUnwrap(Data(base64Encoded: body, options: .ignoreUnknownCharacters))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
    }

    /// A transport that knows the stand-in's root, and has the link that macOS would have fetched by itself.
    private func trusting(_ standIn: PlexStandIn) throws -> PlexURLTransport {
        let root = try Self.certificate(XCTUnwrap(standIn.certificates["root"]))
        let link = try Self.certificate(XCTUnwrap(standIn.certificates["link"]))
        let transport = PlexURLTransport(adjust: { shown in
            let sent = SecTrustCopyCertificateChain(shown) as? [SecCertificate] ?? []
            var made: SecTrust?
            SecTrustCreateWithCertificates((sent + [link]) as CFArray, SecPolicyCreateBasicX509(), &made)
            guard let made else { return shown }
            SecTrustSetAnchorCertificates(made, [root] as CFArray)
            return made
        })
        transports.append(transport)
        return transport
    }

    /// Opens through the player's own door: the item's address, the source's answer, FFmpeg with what `NetworkOptions` gives it.
    private func opens(_ media: OpenableMedia) async -> Bool {
        let source = PlexSampleProvider()
        SourceItems.register(source)
        let item = PlexItemAddress(server: PXNet.key, item: PlexItemID("100000")!).url
        source.offer(item, .init(media: media, name: "The Harbor"))
        try? await source.prepare(item, again: false, interrupt: IOInterruptToken())
        return (try? Demuxer(url: item)) != nil
    }

    private struct Film: Decodable, Sendable {
        struct Part: Decodable, Sendable { let key: String }
        struct Media: Decodable, Sendable { let Part: [Part] }
        struct One: Decodable, Sendable { let Media: [Media] }
        struct Container: Decodable, Sendable { let Metadata: [One] }
        let MediaContainer: Container
    }

    func testMacOSRefusesAThrowawayRootAndSaysWhatIsMissing() async throws {
        let transport = PlexURLTransport()
        transports.append(transport)
        for mode in ["missing-link", "full"] {
            let standIn = try standIn(mode)
            let request = PlexIdentity.request(standIn.server.appendingPathComponent("identity"), client: "c")
            do {
                _ = try await transport.data(for: request, maxBytes: 1 << 16, seconds: 10)
                XCTFail("\(mode): macOS does not know this root")
            } catch {
                XCTAssertEqual(error as? PlexNetFailure, .certificate(incomplete: true), mode)
            }
            XCTAssertEqual(try standIn.counts().total, 0, "nothing was sent to it")
        }
    }

    func testAWrongNameIsRefusedAlsoWithItsRootTrusted() throws {
        try makeAuthority("ca")
        try makeLeaf("other", authority: "ca", names: "DNS:other.invalid")
        let leaf = try Self.certificate(folder.appendingPathComponent("other.pem")), root = try Self.certificate(folder.appendingPathComponent("ca.pem"))
        func judge(_ host: String) throws -> PlexTrust.Verdict {
            var trust: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates([leaf] as CFArray, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
            let made = try XCTUnwrap(trust)
            SecTrustSetAnchorCertificates(made, [root] as CFArray)
            return PlexTrust.evaluate(made, host: host)
        }
        XCTAssertEqual(try judge("other.invalid"), .good)
        guard case .refused = try judge("127.0.0.1") else { return XCTFail("the name is not in the certificate") }
    }

    /// "Secure Connections: Disabled" is no bad certificate: the person is asked about it, and can say yes.
    func testAServerWithoutEncryptionIsNotCalledOneWithABadCertificate() async throws {
        let standIn = try PlexStandIn()
        standIns.append(standIn)
        let hangsUp = try serve(script: """
        import socket
        s = socket.create_server(('127.0.0.1', 0)); print(s.getsockname()[1], flush=True)
        while True:
            c, _ = s.accept(); c.recv(10); c.close()
        """)
        let transport = PlexURLTransport()
        transports.append(transport)
        for port in [standIn.server.port!, hangsUp] {
            do {
                _ = try await transport.data(for: URLRequest(url: URL(string: "https://127.0.0.1:\(port)/identity")!), maxBytes: 1_000, seconds: 5)
                XCTFail("no encryption there")
            } catch { XCTAssertEqual(error as? PlexNetFailure, .lost) }
        }
        let port = standIn.server.port!
        let server = PlexServerInfo(id: PlexServerKey(machineIdentifier: standIn.machineIdentifier), name: "Den Server", isOwned: true,
                                    connections: [PXNet.connection("https://127.0.0.1:\(port)", .home, address: "127.0.0.1", port: port)])
        let allowed = PXNet.Switch(false)
        let connector = PlexConnector(server: server, transport: transport, client: "c", mayGoUnencrypted: { allowed.value }, localNetworkDenied: { _, _ in false })
        let error = await PXNet.error { try await connector.best(again: false) }
        XCTAssertEqual(error, .encryptionUnavailable)
        allowed.value = true
        let one = try await connector.best(again: false)
        XCTAssertEqual(one.uri.absoluteString, "http://127.0.0.1:\(port)")
    }

    /// macOS may be fetching a missing link while it judges one server: the others go on, and the time limit holds for that one too.
    func testASlowJudgmentHoldsUpNobody() async throws {
        let slow = try standIn("full"), other = try PlexStandIn()
        standIns.append(other)
        let transport = PlexURLTransport(adjust: { Thread.sleep(forTimeInterval: 3); return $0 })
        transports.append(transport)
        let start = Date()
        let first = Task { () -> (PlexNetFailure?, Double) in
            do {
                _ = try await transport.data(for: PlexIdentity.request(slow.server.appendingPathComponent("identity"), client: "c"), maxBytes: 1 << 16, seconds: 1)
                return (nil, 0)
            } catch { return (error as? PlexNetFailure, Date().timeIntervalSince(start)) }
        }
        try await Task.sleep(for: .seconds(0.4))
        let from = Date()
        _ = try await transport.data(for: PlexIdentity.request(other.server.appendingPathComponent("identity"), client: "c"), maxBytes: 1 << 16, seconds: 2)
        XCTAssertLessThan(Date().timeIntervalSince(from), 1.5)
        let (failure, after) = await first.value
        XCTAssertEqual(failure, .timedOut)
        XCTAssertLessThan(after, 2.5, "a limit of 1 s")
    }

    func testTheOrderOfMacOSsTwoQuestions() {
        XCTAssertEqual(PlexTrust.verdict({ _ in true }, why: { "" }), .good)
        XCTAssertEqual(PlexTrust.verdict({ $0 }, why: { "" }), .incomplete)
        XCTAssertEqual(PlexTrust.verdict({ _ in false }, why: { "no" }), .refused("no"))
    }

    func testFFmpegOpensAServerWithoutItsMiddleLinkOnceItHasMacOSsChain() async throws {
        let standIn = try standIn("missing-link")
        let (client, _, _) = try await PXNet.client(standIn, transport: try trusting(standIn))
        let film = try await client.send(PlexRequest<Film>(path: "/library/metadata/100000"))
        let key = try XCTUnwrap(film.MediaContainer.Metadata.first?.Media.first?.Part.first?.key)
        let media = try await client.openable(path: key, session: "stand-in-session")
        let file = try XCTUnwrap(media.certificateFile)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8).components(separatedBy: "BEGIN CERTIFICATE").count, 5, "leaf, issuer, link and root")

        var opened = await opens(media)
        XCTAssertTrue(opened, "with macOS's chain")

        // The same server without it: with nothing, and with only the root it ends at.
        let root = try PlexTrust.remember(chain: [SecCertificateCopyData(try Self.certificate(XCTUnwrap(standIn.certificates["root"]))) as Data], host: "root.invalid")
        for file in [nil, root] {
            opened = await opens(OpenableMedia(url: media.url, certificateFile: file))
            XCTAssertFalse(opened, "the link is missing")
        }

        // A stranger: another server, whose certificates the chain of the first does not vouch for.
        let other = try self.standIn("full")
        var address = URLComponents(url: media.url, resolvingAgainstBaseURL: false)!
        address.port = other.server.port
        opened = await opens(OpenableMedia(url: address.url!, certificateFile: file))
        XCTAssertFalse(opened, "a stranger")
    }

    func testFFmpegRefusesAWrongNameAlsoWithItsRoot() async throws {
        try makeAuthority("ca")
        try makeLeaf("good", authority: "ca", names: "IP:127.0.0.1")
        try makeLeaf("other", authority: "ca", names: "DNS:other.invalid")
        try wav().write(to: folder.appendingPathComponent("a.wav"))
        let ca = folder.appendingPathComponent("ca.pem").path
        var port = try serve("good")
        var opened = await opens(OpenableMedia(url: URL(string: "https://127.0.0.1:\(port)/a.wav")!, certificateFile: ca))
        XCTAssertTrue(opened, "the control: the same way with the right name")
        port = try serve("other")
        opened = await opens(OpenableMedia(url: URL(string: "https://127.0.0.1:\(port)/a.wav")!, certificateFile: ca))
        XCTAssertFalse(opened)
    }

    func testTheChainFilesAreSmallPrivateAndFew() throws {
        PlexTrust.forget()
        var last = ""
        var all: [String] = []
        for number in 0..<25 {
            last = try PlexTrust.remember(chain: [Data([UInt8(number)])], host: "host\(number).invalid")
            all.append(last)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(number))], ofItemAtPath: last)
        }
        XCTAssertEqual(all.map { FileManager.default.fileExists(atPath: $0) }, (0..<25).map { $0 >= 5 }, "the oldest go")
        let files = try FileManager.default.contentsOfDirectory(atPath: PlexTrust.folder.path)
        XCTAssertEqual(files.count, PlexTrust.filesKept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: last))
        let rights = try FileManager.default.attributesOfItem(atPath: last)[.posixPermissions] as? Int
        XCTAssertEqual(rights, 0o600)
        XCTAssertTrue(try String(contentsOfFile: last, encoding: .utf8).hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        XCTAssertFalse(files.contains { $0.contains("host") }, "a file's name names no server")
        PlexTrust.forget()
    }

    // MARK: Throwaway certificates and a server (as in HuntN5TLSTests)

    private func serve(_ name: String) throws -> Int {
        try serve(script: """
        import http.server, ssl, functools
        class H(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *a): pass
        s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(H, directory='.'))
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        c.load_cert_chain('\(name).pem', '\(name).key')
        s.socket = c.wrap_socket(s.socket, server_side=True)
        print(s.server_address[1], flush=True)
        s.serve_forever()
        """)
    }

    /// `script` prints its port.
    private func serve(script: String) throws -> Int {
        let python = try XCTUnwrap(PlexStandIn.python)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", "-c", script]
        p.currentDirectoryURL = folder
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        servers.append(p)
        var waiting = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        XCTAssertGreaterThan(poll(&waiting, 1, 15_000), 0, "the server did not start")
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        return try XCTUnwrap(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func wav() -> Data {
        var data = Data("RIFF".utf8)
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let samples = 8000
        le(UInt32(36 + samples * 2)); data.append(Data("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(8000)); le(UInt32(16000)); le(UInt16(2)); le(UInt16(16))
        data.append(Data("data".utf8)); le(UInt32(samples * 2)); data.append(Data(count: samples * 2))
        return data
    }

    private func openssl(_ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = arguments
        p.currentDirectoryURL = folder
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func makeAuthority(_ name: String) throws {
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(name).key", "-out", "\(name).pem", "-days", "2", "-subj", "/CN=Reel test \(name)"])
    }

    private func makeLeaf(_ name: String, authority: String, names: String) throws {
        try "subjectAltName=\(names)\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n".write(to: folder.appendingPathComponent("\(name).ext"), atomically: true, encoding: .utf8)
        try openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(name).key", "-out", "\(name).csr", "-subj", "/CN=Reel test server"])
        try openssl(["x509", "-req", "-in", "\(name).csr", "-CA", "\(authority).pem", "-CAkey", "\(authority).key", "-CAcreateserial", "-days", "2", "-extfile", "\(name).ext", "-out", "\(name).pem"])
    }
}
