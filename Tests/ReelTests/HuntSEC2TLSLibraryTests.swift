import XCTest
@testable import Reel

/// Security pass, lane SEC2: the library that makes encrypted connections for streams. Its certificates are the system's or the
/// person's own (its settings file: HuntSEC4LibraryLoadingTests), and a server whose certificate cannot be checked gets no request (so no login, token or address ever reaches it).
final class HuntSEC2TLSLibraryTests: XCTestCase {
    private static let names = ["SSL_CERT_DIR", "SSL_CERT_FILE"]
    private var saved: [String: String?] = [:]

    private func env(_ name: String) -> String? { getenv(name).map { String(cString: $0) } }

    override func setUp() {
        for name in Self.names { saved[name] = env(name) }
    }

    override func tearDown() {
        for (name, value) in saved { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
        // Whatever a test set: the process ends as the app would be.
        FFmpeg.useTheSystemsCertificates()
    }

    func testACertificateFileThePersonChoseIsKept() {
        setenv("SSL_CERT_FILE", "/tmp/company-ca.pem", 1)
        setenv("SSL_CERT_DIR", "/tmp/company-ca", 1)
        FFmpeg.useTheSystemsCertificates()
        XCTAssertEqual(env("SSL_CERT_FILE"), "/tmp/company-ca.pem")
        XCTAssertEqual(env("SSL_CERT_DIR"), "/tmp/company-ca")
    }

    // MARK: A real encrypted connection

    private var serverProcess: Process?

    /// An HTTPS server on 127.0.0.1 with a certificate made for this test; every request that arrives is written to `log`.
    private func startServer(folder: URL) throws -> (port: Int, certificate: URL, log: URL) {
        let python = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") ? "/usr/bin/python3" : "/opt/homebrew/bin/python3"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: python) && FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl"), "python3 or openssl is not installed")
        let certificate = folder.appendingPathComponent("cert.pem"), key = folder.appendingPathComponent("key.pem")
        let make = Process()
        make.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        make.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", certificate.path, "-days", "2", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"]
        // The tool needs its own settings file: what Reel sets for its TLS library is not meant for it (another test of this process may have set it already).
        make.environment = ProcessInfo.processInfo.environment.filter { !Self.names.contains($0.key) }
        make.standardOutput = FileHandle.nullDevice
        make.standardError = FileHandle.nullDevice
        try make.run()
        make.waitUntilExit()
        try reelSkipUnless(make.terminationStatus == 0 && FileManager.default.fileExists(atPath: certificate.path), "the test certificate could not be made")
        let log = folder.appendingPathComponent("requests.log"), portFile = folder.appendingPathComponent("port")
        let script = folder.appendingPathComponent("server.py")
        try """
        import http.server, ssl, sys
        folder, cert, key = sys.argv[1], sys.argv[2], sys.argv[3]
        body = open(folder + "/tone.wav", "rb").read()
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                with open(folder + "/requests.log", "a") as f: f.write("%s authorization=%s\\n" % (self.path, self.headers.get("Authorization")))
                self.send_response(200); self.send_header("Content-Type", "audio/wav"); self.send_header("Content-Length", str(len(body))); self.end_headers()
                self.wfile.write(body)
        class S(http.server.ThreadingHTTPServer):
            def handle_error(self, request, client_address): pass
        s = S(("127.0.0.1", 0), H)
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(cert, key)
        s.socket = c.wrap_socket(s.socket, server_side=True)
        open(folder + "/port.tmp", "w").write(str(s.server_address[1]))
        import os; os.rename(folder + "/port.tmp", folder + "/port")
        s.serve_forever()
        """.write(to: script, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: python)
        server.arguments = [script.path, folder.path, certificate.path, key.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        serverProcess = server
        let end = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: portFile.path), Date() < end, server.isRunning { Thread.sleep(forTimeInterval: 0.05) }
        let port = Int((try? String(contentsOf: portFile, encoding: .utf8)) ?? "") ?? 0
        try reelSkipUnless(port > 0, "the test server did not start")
        return (port, certificate, log)
    }

    func testAServerWhoseCertificateCannotBeCheckedGetsNoRequestAndATrustedOneStillPlays() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sec2-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            serverProcess?.terminate()
            serverProcess?.waitUntilExit()
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.copyItem(at: try Fixtures.make("sec2-tone.wav", ["-map", "1:a", "-c:a", "pcm_s16le"], seconds: 1), to: folder.appendingPathComponent("tone.wav"))
        let server = try startServer(folder: folder)
        let address = URL(string: "https://127.0.0.1:\(server.port)/tone.wav")!
        CredentialVault.shared.store(NetworkSource.Credentials(user: "viewer", password: "kept-private"), for: address, remember: false)
        defer { CredentialVault.shared.forgetAllInMemory() }

        // Nobody vouches for this certificate: the connection ends before anything is asked of the server.
        unsetenv("SSL_CERT_FILE")
        unsetenv("SSL_CERT_DIR")
        FFmpeg.useTheSystemsCertificates()
        XCTAssertThrowsError(try Demuxer(url: address), "an unchecked server is not played from")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual((try? String(contentsOf: server.log, encoding: .utf8)) ?? "", "", "no request, and so no login, reached the unchecked server")

        // The same server once its certificate is one the person trusts: encrypted connections still work with the library closed off.
        setenv("SSL_CERT_FILE", server.certificate.path, 1)
        FFmpeg.useTheSystemsCertificates()
        do {
            let demuxer = try Demuxer(url: address)
            XCTAssertFalse(demuxer.info.audioStreams.isEmpty, "the stream opened over the checked connection")
        }
        let requests = (try? String(contentsOf: server.log, encoding: .utf8)) ?? ""
        XCTAssertTrue(requests.contains("/tone.wav"), "the trusted server was asked: \(requests)")
    }
}
