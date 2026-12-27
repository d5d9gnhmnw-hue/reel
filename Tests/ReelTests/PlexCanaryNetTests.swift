import XCTest
@testable import Reel

/// A marked token is planted and everything of the network layer is made to talk; then it is searched for. Found once is red.
final class PlexCanaryNetTests: XCTestCase {
    private let mark = "CANARY" + String(UInt64.random(in: 1_000_000...9_999_999_999))
    private let host = "10-9-8-7.0123456789abcdef0123456789abcdef.plex.direct"

    override func setUp() { LogStore.shared.clear() }

    private func exported() -> String {
        let lines = LogStore.shared.snapshot()
        XCTAssertFalse(lines.isEmpty, "an empty log proves nothing")
        return LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: true, header: "", now: Date())
    }

    func testEverySpellingOfATokenIsBlankedInTheLog() {
        let spellings = [
            #"body: {"data":"{\"authToken\":\"\#(mark)\"}"}"#,
            #"headers: [AnyHashable("X-Plex-Token"): "\#(mark)"]"#,
            #"[AnyHashable("X-Plex-Token"): AnyHashable("\#(mark)")]"#,
            "<authToken>\(mark)</authToken>",
            #"URLQueryItem(name: "X-Plex-Token", value: "\#(mark)")"#,
            #"URLQueryItem(name: "X-Plex-Token", value: Optional("\#(mark)"))"#,
            "https://\(host):32401/library?X-Plex-Token=\(mark)",
            #"accessToken="\#(mark)""#,
            "X-Plex-Token: \(mark)",
        ]
        for line in spellings { LogStore.shared.record(.error, "plex", line) }
        let text = exported()
        XCTAssertFalse(text.contains(mark), text)
        XCTAssertFalse(text.contains("plex.direct"), text)
        XCTAssertFalse(text.contains("10-9-8-7"), text)
        XCTAssertEqual(PlexRedaction.blank("The authToken is missing: null"), "The authToken is missing: null")
    }

    func testNothingThatCanBeLoggedOrShownHoldsIt() async throws {
        let secrets = PlexSecrets(clientIdentifier: "stand-in-client", accountToken: mark, serverTokens: [PXNet.key.raw: mark])
        let store = PlexMemorySecrets(secrets)
        var said = ["\(secrets)", String(reflecting: secrets), "\(Mirror(reflecting: secrets).children.map { $0 })"]
        let stub = PXNetStub { request, _ in
            request.url!.path == "/fails" ? .fails(.lost) : .json(#"{"errors":[{"message":"bad X-Plex-Token=\#(self.mark) at https://\#(self.host)/x"}]}"#, 400)
        }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://\(host):1", .home)), transport: stub, secrets: store)
        for path in ["/identity", "/fails"] {
            do { _ = try await client.send(PlexRequest<PlexNothing>(path: path)) } catch {
                said += ["\(error)", error.sentence, error.localizedDescription, String(reflecting: error)]
            }
        }
        let account = PlexAccount(transport: PXNetStub { _, _ in .fails(.lost) }, secrets: store)
        do { _ = try await account.servers() } catch { said += ["\(error)", error.sentence] }
        let media = OpenableMedia(url: URL(string: "https://\(host):1/x?X-Plex-Token=\(mark)")!)
        said += ["\(media)", String(reflecting: media), "\(Mirror(reflecting: media).children.map { $0 })"]
        said.append(PlexSelfCheck.scrub("Server's decision: X-Plex-Token=\(mark) Den Server 192.168.1.2 fe80:1:2:3::4 \(host)", of: ["Den Server"]))
        for text in said {
            XCTAssertFalse(text.contains(mark), text)
            XCTAssertFalse(text.contains("10-9-8-7") || text.contains("192.168.1.2") || text.contains("Den Server") || text.contains("fe80"), text)
        }
        for line in said { LogStore.shared.record(.warning, "plex", line) }
        XCTAssertFalse(exported().contains(mark))
    }

    /// No answer and no address is kept on disk: the session has no cache, no cookies and no stored logins.
    func testNoSessionOfReelsKeepsAnything() async throws {
        let standIn = try PlexStandIn()
        defer { standIn.stop() }
        let transport = PlexURLTransport()
        defer { transport.close() }
        var request = PlexIdentity.request(standIn.server.appendingPathComponent("library/sections/all"), client: "c", token: standIn.serverToken)
        request.url = URL(string: request.url!.absoluteString + "?mark=\(mark)")
        _ = try await transport.data(for: request, maxBytes: 1 << 20, seconds: 10)
        let session = Mirror(reflecting: transport).children.compactMap { $0.value as? URLSession }.first
        let configuration = try XCTUnwrap(session?.configuration)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCredentialStorage)
    }
}
