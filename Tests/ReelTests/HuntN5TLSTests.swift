import XCTest
@testable import Reel

/// https through FFmpeg on a Mac that has only the app: the certificates come from the file macOS ships, and a wrong certificate is still refused.
/// A TLS server on 127.0.0.1 with throwaway certificates. To show that nothing from Homebrew is needed, the class also runs under
/// `sandbox-exec` with /opt/homebrew/etc unreadable.
final class HuntN5TLSTests: XCTestCase {
    private var folder: URL!
    private var servers: [Process] = []
    private var saved: String?

    override func setUpWithError() throws {
        _ = FFmpeg.configure
        saved = getenv("SSL_CERT_FILE").map { String(cString: $0) }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("n5-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let saved { setenv("SSL_CERT_FILE", saved, 1) } else { unsetenv("SSL_CERT_FILE") }
        for server in servers { server.terminate(); server.waitUntilExit() }
        try? FileManager.default.removeItem(at: folder)
    }

    func testFFmpegIsGivenTheCertificatesThatMacOSShips() throws {
        let path = try XCTUnwrap(getenv("SSL_CERT_FILE").map { String(cString: $0) }, "without it the bundled OpenSSL looks only where Homebrew keeps its certificates")
        XCTAssertEqual(path, "/etc/ssl/cert.pem")
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertGreaterThan(text.components(separatedBy: "BEGIN CERTIFICATE").count, 50)
    }

    func testAGoodCertificateIsAccepted() throws {
        try makeAuthority("ca")
        try makeLeaf("good", authority: "ca", names: "DNS:localhost,IP:127.0.0.1")
        try wav().write(to: folder.appendingPathComponent("a.wav"))
        let port = try serve("good")
        setenv("SSL_CERT_FILE", folder.appendingPathComponent("ca.pem").path, 1)
        XCTAssertNoThrow(try Demuxer(url: URL(string: "https://localhost:\(port)/a.wav")!))
        XCTAssertNoThrow(try Demuxer(url: URL(string: "https://127.0.0.1:\(port)/a.wav")!))
    }

    func testAnHLSStreamAndItsSegmentsOpenOverHTTPS() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is needed to make the segments")
        try makeAuthority("ca")
        try makeLeaf("good", authority: "ca", names: "DNS:localhost,IP:127.0.0.1")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=4", "-c:a", "aac", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod", folder.appendingPathComponent("v.m3u8").path])
        let port = try serve("good")
        setenv("SSL_CERT_FILE", folder.appendingPathComponent("ca.pem").path, 1)
        let demuxer = try Demuxer(url: URL(string: "https://localhost:\(port)/v.m3u8")!)
        var packets = 0
        while case .packet = demuxer.readPacket() { packets += 1 }
        XCTAssertGreaterThan(packets, 100, "the segments are fetched over https too")
    }

    func testACertificateNobodyVouchesForIsRefused() throws {
        try makeAuthority("ca")
        try makeAuthority("stranger")
        try makeLeaf("bad", authority: "stranger", names: "DNS:localhost,IP:127.0.0.1")
        try wav().write(to: folder.appendingPathComponent("a.wav"))
        let port = try serve("bad")
        setenv("SSL_CERT_FILE", folder.appendingPathComponent("ca.pem").path, 1)
        XCTAssertThrowsError(try Demuxer(url: URL(string: "https://localhost:\(port)/a.wav")!))
        // And with the certificates Reel really uses.
        setenv("SSL_CERT_FILE", "/etc/ssl/cert.pem", 1)
        XCTAssertThrowsError(try Demuxer(url: URL(string: "https://localhost:\(port)/a.wav")!))
    }

    func testACertificateForAnotherNameIsRefused() throws {
        try makeAuthority("ca")
        try makeLeaf("other", authority: "ca", names: "DNS:other.invalid")
        try wav().write(to: folder.appendingPathComponent("a.wav"))
        let port = try serve("other")
        setenv("SSL_CERT_FILE", folder.appendingPathComponent("ca.pem").path, 1)
        XCTAssertThrowsError(try Demuxer(url: URL(string: "https://localhost:\(port)/a.wav")!), "the name in the address is not the one in the certificate")
        XCTAssertThrowsError(try Demuxer(url: URL(string: "https://127.0.0.1:\(port)/a.wav")!), "the number in the address is not in the certificate")
    }

    // MARK: Throwaway certificates and the server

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

    /// Serves the folder over TLS with the named certificate and returns the port.
    private func serve(_ name: String) throws -> Int {
        let python = try XCTUnwrap(["/opt/homebrew/bin/python3", "/usr/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) })
        let script = """
        import http.server, ssl, functools
        class H(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *a): pass
        s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(H, directory='.'))
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        c.load_cert_chain('\(name).pem', '\(name).key')
        s.socket = c.wrap_socket(s.socket, server_side=True)
        print(s.server_address[1], flush=True)
        s.serve_forever()
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", "-c", script]
        p.currentDirectoryURL = folder
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        servers.append(p)
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        return try XCTUnwrap(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)), "the server did not start")
    }

    private func wav() -> Data {
        var data = Data("RIFF".utf8)
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let samples = 8000
        le(UInt32(36 + samples * 2)); data.append(Data("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(8000)); le(UInt32(16000)); le(UInt16(2)); le(UInt16(16))
        data.append(Data("data".utf8)); le(UInt32(samples * 2)); data.append(Data(count: samples * 2))
        return data
    }
}
