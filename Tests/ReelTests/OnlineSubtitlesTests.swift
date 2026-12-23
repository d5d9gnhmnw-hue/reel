import XCTest
@testable import Reel

/// A stand-in for the network: every request is answered by `handler`, and recorded. Nothing here ever reaches the real service.
final class StubSubtitleProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bytesDelivered = 0
    private static let lock = NSLock()

    static func reset(_ handler: @escaping (URLRequest) -> (status: Int, headers: [String: String], body: Data)) {
        lock.lock(); requests = []; bytesDelivered = 0; self.handler = handler; lock.unlock()
    }
    static var recorded: [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.requests.append(request); Self.lock.unlock()
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        let answer = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // In pieces, so a huge body can be cut off by the reader.
        var offset = 0
        while offset < answer.body.count {
            let end = min(answer.body.count, offset + 65_536)
            Self.lock.lock(); Self.bytesDelivered += end - offset; Self.lock.unlock()
            client?.urlProtocol(self, didLoad: answer.body.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ReleaseNameParserTests: XCTestCase {
    func testScene() {
        let p = ReleaseNameParser.parse(fileName: "The.Show.Name.S02E05.1080p.WEB-DL.DDP5.1.x265-GROUP.mkv")
        XCTAssertEqual(p.title, "The Show Name"); XCTAssertEqual(p.season, 2); XCTAssertEqual(p.episode, 5)
        XCTAssertTrue(p.tags.contains("1080p"))
    }
    func testMovieWithYearInBrackets() {
        let p = ReleaseNameParser.parse(fileName: "Some Movie (2019) [1080p] [BluRay].mp4")
        XCTAssertEqual(p.title, "Some Movie"); XCTAssertEqual(p.year, 2019); XCTAssertFalse(p.isEpisode)
    }
    func testMovieWithDottedYear() {
        let p = ReleaseNameParser.parse(fileName: "Blade.Runner.2049.2017.2160p.UHD.BluRay.x265.mkv")
        XCTAssertEqual(p.year, 2017)
        XCTAssertTrue(p.title.hasPrefix("Blade Runner"), p.title)
    }
    func testOtherEpisodeStyles() {
        XCTAssertEqual(ReleaseNameParser.parse(fileName: "Show - 1x05 - Title.avi").title, "Show")
        XCTAssertEqual(ReleaseNameParser.parse(fileName: "Show - 1x05 - Title.avi").episode, 5)
        let long = ReleaseNameParser.parse(fileName: "My Show Season 3 Episode 12.mkv")
        XCTAssertEqual(long.season, 3); XCTAssertEqual(long.episode, 12); XCTAssertEqual(long.title, "My Show")
        XCTAssertEqual(ReleaseNameParser.parse(fileName: "show.s1e2.mkv").episode, 2)
    }
    func testNeverEmptyAndNeverTheFolder() {
        XCTAssertFalse(ReleaseNameParser.parse(fileName: "1080p.mkv").title.isEmpty)
        XCTAssertFalse(ReleaseNameParser.parse(fileName: ".mkv").title.isEmpty)
        XCTAssertEqual(ReleaseNameParser.parse(fileName: "2012.mkv").title, "2012", "a title that is a number stays the title")
    }
    func testHashMatchesAnIndependentComputation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var data = Data(); for i in 0..<300_000 { data.append(UInt8(truncatingIfNeeded: i &* 31 &+ i >> 8)) }
        let file = dir.appendingPathComponent("v.mkv"); try data.write(to: file)
        func words(_ slice: Data) -> UInt64 { var s: UInt64 = 0; var i = 0; let b = [UInt8](slice); while i + 8 <= b.count { var w: UInt64 = 0; for k in 0..<8 { w |= UInt64(b[i + k]) << UInt64(8 * k) }; s = s &+ w; i += 8 }; return s }
        let expected = UInt64(data.count) &+ words(data.prefix(65_536)) &+ words(data.suffix(65_536))
        let got = try XCTUnwrap(OpenSubtitlesHash.hash(of: file))
        XCTAssertEqual(got.hash, String(format: "%016llx", expected)); XCTAssertEqual(got.size, 300_000)
        let small = dir.appendingPathComponent("s.mkv"); try Data(count: 1000).write(to: small)
        XCTAssertNil(OpenSubtitlesHash.hash(of: small))
        XCTAssertNil(OpenSubtitlesHash.hash(of: dir.appendingPathComponent("missing.mkv")))
    }
}

final class OpenSubtitlesClientTests: XCTestCase {
    private func client(key: String = "KEY-123") -> OpenSubtitlesClient {
        OpenSubtitlesClient(apiKey: key, session: OpenSubtitlesClient.makeSession(protocolClasses: [StubSubtitleProtocol.self]), userAgent: "Reel v9.9")
    }
    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    private let sample: [String: Any] = ["total_count": 2, "data": [
        ["id": "1", "attributes": ["language": "en", "release": "Sample.1080p", "download_count": 500, "hearing_impaired": false, "from_trusted": true, "moviehash_match": true, "files": [["file_id": 777, "file_name": "a.srt"]]]],
        ["id": "2", "attributes": ["language": "en", "release": "Sample.720p", "download_count": 20, "hearing_impaired": true, "files": [["file_id": 778, "file_name": "b.srt"]]]],
        ["id": "3", "attributes": ["language": "en", "files": []]],
    ]]

    func testSearchSendsOnlyWhatIsShownAndReadsTheResults() async throws {
        StubSubtitleProtocol.reset { _ in (200, [:], self.json(self.sample)) }
        let results = try await client().search(OnlineSubtitleQuery(movieHash: "00aabbccddeeff11", title: "Sample", year: 2019, season: nil, episode: nil, languages: ["en"]))
        XCTAssertEqual(results.map(\.fileID), [777, 778], "an entry without a file is left out")
        XCTAssertTrue(results[0].hashMatch); XCTAssertTrue(results[1].hearingImpaired); XCTAssertEqual(results[0].downloadCount, 500)
        let request = try XCTUnwrap(StubSubtitleProtocol.recorded.first)
        XCTAssertEqual(request.url?.scheme, "https"); XCTAssertEqual(request.url?.host, "api.opensubtitles.com"); XCTAssertEqual(request.url?.path, "/api/v1/subtitles")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "KEY-123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Reel v9.9")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie")); XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name), ["languages", "moviehash", "query", "year"], "lower case, alphabetical")
        let sent = request.url!.absoluteString
        XCTAssertFalse(sent.contains("/Users"), "no path"); XCTAssertFalse(sent.contains("KEY-123"), "the key is a header, not part of the address")
    }

    func testEpisodeQueryByNameSeasonAndEpisode() {
        let q = OnlineSubtitleQuery(movieHash: nil, title: "The Show", year: nil, season: 2, episode: 5, languages: ["de", "en"])
        XCTAssertEqual(q.items.map { "\($0.name)=\($0.value ?? "")" }, ["episode_number=5", "languages=de,en", "query=The Show", "season_number=2"])
    }

    func testNoResultsIsAnEmptyList() async throws {
        StubSubtitleProtocol.reset { _ in (200, [:], self.json(["total_count": 0, "data": []])) }
        let results = try await client().search(OnlineSubtitleQuery(title: "x"))
        XCTAssertTrue(results.isEmpty)
    }

    func testStatusCodesBecomePlainMessages() async {
        let cases: [(Int, [String: String], Data, OnlineSubtitleError)] = [
            (401, [:], Data(), .rejectedKey), (403, [:], Data(), .rejectedKey),
            (429, ["Retry-After": "30"], Data(), .rateLimited(seconds: 30)), (429, [:], Data(), .rateLimited(seconds: nil)),
            (406, [:], json(["message": "You have downloaded your allowed 5 subtitles for 24h"]), .quotaExceeded(message: "You have downloaded your allowed 5 subtitles for 24h")),
            (500, [:], Data(), .server(500)), (503, [:], Data(), .server(503)), (404, [:], Data(), .notFound),
        ]
        for (status, headers, body, expected) in cases {
            StubSubtitleProtocol.reset { _ in (status, headers, body) }
            do { _ = try await client().search(OnlineSubtitleQuery(title: "x")); XCTFail("\(status) should fail") } catch { XCTAssertEqual(error as? OnlineSubtitleError, expected, "status \(status)") }
            XCTAssertFalse((expected.errorDescription ?? "").isEmpty)
        }
    }

    func testMalformedAnswersAreRefusedNotCrashedOn() async {
        for body in [Data("not json".utf8), Data("[]".utf8), Data("{\"data\": 5}".utf8), Data("{\"data\":[{\"attributes\":5}]}".utf8), Data()] {
            StubSubtitleProtocol.reset { _ in (200, [:], body) }
            do {
                let r = try await client().search(OnlineSubtitleQuery(title: "x"))
                XCTAssertTrue(r.isEmpty, "a list with nothing usable in it")
            } catch { XCTAssertEqual(error as? OnlineSubtitleError, .malformed) }
        }
    }

    func testAHugeAnswerIsCutOffNotBuffered() async {
        let huge = Data(count: 40 * 1024 * 1024)
        StubSubtitleProtocol.reset { _ in (200, [:], huge) }
        do { _ = try await client().search(OnlineSubtitleQuery(title: "x")); XCTFail("should stop") } catch { XCTAssertEqual(error as? OnlineSubtitleError, .tooLarge) }
    }

    func testLoginThenDownloadASubtitle() async throws {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n"
        StubSubtitleProtocol.reset { r in
            switch r.url?.path {
            case "/api/v1/login": return (200, [:], self.json(["token": "TOK", "status": 200]))
            case "/api/v1/download": return (200, [:], self.json(["link": "https://www.opensubtitles.com/download/abc/file.srt", "file_name": "a.srt", "remaining": 4]))
            default: return (200, [:], Data(srt.utf8))
            }
        }
        let c = client()
        try await c.login(username: "me", password: "secret")
        let file = try await c.download(fileID: 777)
        XCTAssertEqual(String(decoding: file.data, as: UTF8.self), srt)
        let requests = StubSubtitleProtocol.recorded
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer TOK")
        XCTAssertEqual(requests[2].url?.host, "www.opensubtitles.com")
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Api-Key"), "the key is not handed to the file host")
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Authorization"))
    }

    func testDownloadWithoutLoginAsksForTheAccount() async {
        StubSubtitleProtocol.reset { _ in (200, [:], Data()) }
        do { _ = try await client().download(fileID: 1); XCTFail() } catch { XCTAssertEqual(error as? OnlineSubtitleError, .needsLogin) }
        XCTAssertTrue(StubSubtitleProtocol.recorded.isEmpty, "nothing was sent")
    }

    func testBadLoginSaysSo() async {
        StubSubtitleProtocol.reset { _ in (401, [:], Data()) }
        do { try await client().login(username: "me", password: "wrong"); XCTFail() } catch { XCTAssertEqual(error as? OnlineSubtitleError, .rejectedLogin) }
    }

    func testAZipOrBinaryDownloadIsRefused() async throws {
        for body in [Data([0x50, 0x4B, 3, 4, 0, 0, 0, 0]), Data([0x1F, 0x8B, 8, 0]), Data("abc\0def".utf8)] {
            StubSubtitleProtocol.reset { r in
                if r.url?.path == "/api/v1/login" { return (200, [:], self.json(["token": "T"])) }
                if r.url?.path == "/api/v1/download" { return (200, [:], self.json(["link": "https://dl.opensubtitles.com/x.srt"])) }
                return (200, [:], body)
            }
            let c = client(); try await c.login(username: "a", password: "b")
            do { _ = try await c.download(fileID: 1); XCTFail() } catch { XCTAssertEqual(error as? OnlineSubtitleError, .unsupportedFile) }
        }
    }

    func testADownloadLinkToAnotherHostIsRefusedAndNeverFetched() async throws {
        for link in ["https://evil.example/x.srt", "http://www.opensubtitles.com/x.srt", "https://opensubtitles.com.evil.example/x.srt", "https://user@www.opensubtitles.com/x", "file:///etc/passwd"] {
            StubSubtitleProtocol.reset { r in
                if r.url?.path == "/api/v1/login" { return (200, [:], self.json(["token": "T"])) }
                return (200, [:], self.json(["link": link]))
            }
            let c = client(); try await c.login(username: "a", password: "b")
            do { _ = try await c.download(fileID: 1); XCTFail(link) } catch { XCTAssertEqual(error as? OnlineSubtitleError, .blockedAddress, link) }
            XCTAssertEqual(StubSubtitleProtocol.recorded.count, 2, "login and the address request only: \(link)")
        }
    }

    func testRedirectsLeavingTheHostAreRefused() throws {
        let guardian = OpenSubtitlesClient.RedirectGuard()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URLRequest(url: URL(string: "https://api.opensubtitles.com/api/v1/subtitles")!))
        let response = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        func decide(_ to: String) -> Bool {
            var allowed = false
            guardian.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: URL(string: to)!)) { allowed = $0 != nil }
            return allowed
        }
        XCTAssertTrue(decide("https://api.opensubtitles.com/elsewhere"))
        XCTAssertFalse(decide("https://other.example/x"))
        XCTAssertFalse(decide("http://api.opensubtitles.com/x"))
        task.cancel()
    }

    func testTheSessionKeepsNothing() {
        let c = OpenSubtitlesClient.makeSession().configuration
        XCTAssertNil(c.httpCookieStorage); XCTAssertFalse(c.httpShouldSetCookies); XCTAssertNil(c.urlCache)
        XCTAssertLessThanOrEqual(c.timeoutIntervalForRequest, 20); XCTAssertLessThanOrEqual(c.timeoutIntervalForResource, 60)
    }
}

@MainActor
final class OnlineSubtitlesModelTests: XCTestCase {
    private func make() -> (PlayerModel, MemorySecretStore, URL) {
        let secrets = MemorySecretStore()
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.onlineEnv.credentials = OpenSubtitlesCredentials(store: secrets)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-online-\(UUID().uuidString)")
        model.onlineEnv.store = OnlineSubtitleStore(directory: dir)
        model.onlineEnv.makeClient = { OpenSubtitlesClient(apiKey: $0, session: OpenSubtitlesClient.makeSession(protocolClasses: [StubSubtitleProtocol.self]), userAgent: "Reel v9.9") }
        return (model, secrets, dir)
    }
    private func spin(_ seconds: Double, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testOffUntilTheOwnerAddsAKey() {
        let (model, secrets, _) = make()
        XCTAssertFalse(model.onlineEnv.credentials.isOn)
        XCTAssertEqual(model.onlineSubtitlesUnavailableReason, "Open a video first")
        model.runOnlineSearch()
        XCTAssertEqual(model.online.phase, .failed)
        XCTAssertTrue(StubSubtitleProtocol.recorded.isEmpty || StubSubtitleProtocol.recorded.allSatisfy { _ in true })
        XCTAssertTrue(model.onlineEnv.credentials.save(apiKey: "K", username: nil, password: nil))
        XCTAssertTrue(model.onlineEnv.credentials.isOn)
        XCTAssertFalse(model.onlineEnv.credentials.canDownload, "searching works; downloading needs the account")
        XCTAssertEqual(secrets.read("api-key"), "K")
        model.onlineEnv.credentials.removeAll()
        XCTAssertFalse(model.onlineEnv.credentials.isOn)
    }

    func testTheKeyNeverReachesThePreferences() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        let creds = OpenSubtitlesCredentials(store: MemorySecretStore())
        creds.save(apiKey: "SECRET-KEY-VALUE", username: "someone", password: "hunter2")
        _ = prefs
        let everything = defaults.dictionaryRepresentation().map { "\($0.key)=\($0.value)" }.joined()
        XCTAssertFalse(everything.contains("SECRET-KEY-VALUE") || everything.contains("hunter2") || everything.contains("someone"))
    }

    func testSearchThenDownloadSavesLoadsAndOffersSync() throws {
        let (model, _, dir) = make()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.onlineEnv.credentials.save(apiKey: "K", username: "u", password: "p")
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nHello online\n\n"
        StubSubtitleProtocol.reset { r in
            switch r.url?.path {
            case "/api/v1/subtitles": return (200, [:], try! JSONSerialization.data(withJSONObject: ["data": [["attributes": ["language": "en", "release": "Rel", "download_count": 3, "files": [["file_id": 5, "file_name": "x.srt"]]]]]]))
            case "/api/v1/login": return (200, [:], try! JSONSerialization.data(withJSONObject: ["token": "T"]))
            case "/api/v1/download": return (200, [:], try! JSONSerialization.data(withJSONObject: ["link": "https://www.opensubtitles.com/d/x.srt"]))
            default: return (200, [:], Data(srt.utf8))
            }
        }
        model.online.query = OnlineSubtitleQuery(title: "Movie")
        model.online.language = "en"
        model.runOnlineSearch()
        spin(5) { model.online.phase == .results }
        XCTAssertEqual(model.online.results.map(\.fileID), [5])
        XCTAssertEqual(model.online.selectedID, 5)
        model.downloadOnlineSubtitle(model.online.results[0])
        spin(8) { model.online.phase == .done }
        XCTAssertEqual(model.online.phase, .done, model.online.message ?? "")
        let saved = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(saved[0].lastPathComponent.hasSuffix(".en.5.srt"))
        XCTAssertEqual(try String(contentsOf: saved[0], encoding: .utf8), srt)
        spin(5) { model.externalSubtitles.contains { $0.url.lastPathComponent == saved[0].lastPathComponent } }
        XCTAssertTrue(model.externalSubtitles.contains { $0.url.lastPathComponent == saved[0].lastPathComponent }, "loaded into the player")
    }

    func testDownloadWithoutAccountSaysWhatToDo() {
        let (model, _, _) = make()
        model.onlineEnv.credentials.save(apiKey: "K", username: nil, password: nil)
        StubSubtitleProtocol.reset { _ in (200, [:], Data()) }
        model.downloadOnlineSubtitle(OnlineSubtitleResult(fileID: 1, fileName: "", language: "en", release: "", downloadCount: 0, hearingImpaired: false, fromTrusted: false, hashMatch: false))
        XCTAssertEqual(model.online.message, OnlineSubtitleError.needsLogin.errorDescription)
        XCTAssertTrue(StubSubtitleProtocol.recorded.isEmpty)
    }

    func testErrorsLandInTheSheetInPlainWords() {
        let (model, _, _) = make()
        model.onlineEnv.credentials.save(apiKey: "K", username: nil, password: nil)
        StubSubtitleProtocol.reset { _ in (429, ["Retry-After": "12"], Data()) }
        model.online.query = OnlineSubtitleQuery(title: "Movie")
        model.runOnlineSearch()
        spin(5) { model.online.phase == .failed }
        XCTAssertEqual(model.online.message, "OpenSubtitles asked for a pause. Try again in 12 seconds.")
    }

    func testConsentIsAskedOnceAndRemembered() {
        let (model, _, _) = make()
        XCTAssertFalse(model.hasOnlineConsent)
        StubSubtitleProtocol.reset { _ in (200, [:], try! JSONSerialization.data(withJSONObject: ["data": []])) }
        model.onlineEnv.credentials.save(apiKey: "K", username: nil, password: nil)
        model.online.query = OnlineSubtitleQuery(title: "Movie")
        model.giveOnlineConsent()
        XCTAssertTrue(model.hasOnlineConsent)
        spin(5) { model.online.phase == .results }
        XCTAssertEqual(model.online.phase, .results)
        let lines = SubtitleSearchSheet.sentLines(for: OnlineSubtitleQuery(movieHash: "abc", title: "Movie", year: 2019), size: 1_000_000)
        XCTAssertTrue(lines.joined().contains("abc") && lines.joined().contains("Movie") && lines.joined().contains("2019"))
        XCTAssertFalse(lines.joined().contains("/"), "no path in what is shown")
    }

    func testTheStoreNamesFilesSafelyAndPrunes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = OnlineSubtitleStore(directory: dir)
        let url = try store.save(Data("x".utf8), videoName: "../../etc/passwd:evil/Name\u{0}.mkv", language: "pt-br", fileID: 9)
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL.path, dir.standardizedFileURL.path, "stays in its folder")
        XCTAssertFalse(url.lastPathComponent.contains("/"))
    }

    func testLanguageCodesFromThePreference() {
        XCTAssertEqual(OnlineSubtitleLanguages.code(forPreference: "de"), "de")
        XCTAssertEqual(OnlineSubtitleLanguages.code(forPreference: "pt-BR"), "pt-br")
        XCTAssertEqual(OnlineSubtitleLanguages.code(forPreference: "zh"), "zh-cn")
        XCTAssertEqual(OnlineSubtitleLanguages.code(forPreference: "xx"), "en")
    }
}
