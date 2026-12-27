import XCTest
@testable import Reel

/// The first answers of the account and of a server have never been seen in their real form: what is written differently, or missing, and is not needed, must never be why nothing is shown.
final class PlexLooseAnswersTests: XCTestCase {
    private func servers(_ body: String) async throws -> [PlexServerInfo] {
        let account = PlexAccount(transport: PXNetStub { _, _ in .json(body) }, secrets: PXNet.secrets())
        return try await account.servers()
    }

    private func one(_ connection: String) async throws -> PlexConnection? {
        try await servers(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2","connections":[\#(connection)]}]"#).first?.connections.first
    }

    // MARK: The account's list

    func testTheWholeAddressIsEnough() async throws {
        let home = try await one(#"{"uri":"https://192-168-1-2.0123456789abcdef0123456789abcdef.plex.direct:32401"}"#)
        XCTAssertEqual(home, PlexConnection(uri: URL(string: "https://192-168-1-2.0123456789abcdef0123456789abcdef.plex.direct:32401")!, address: "192.168.1.2", port: 32401, reach: .home, isEncrypted: true))
        let away = try await one(#"{"uri":"https://203-0-113-5.0123456789abcdef0123456789abcdef.plex.direct"}"#)
        XCTAssertEqual(away, PlexConnection(uri: URL(string: "https://203-0-113-5.0123456789abcdef0123456789abcdef.plex.direct")!, address: "203.0.113.5", port: 443, reach: .away, isEncrypted: true))
        let own = try await one(#"{"uri":"https://films.den.invalid:8443"}"#)
        XCTAssertEqual(own?.address, "films.den.invalid")
        XCTAssertEqual(own?.port, 8443)
        XCTAssertEqual(own?.reach, .away)
        let six = try await one(#"{"uri":"https://fd00--1-2.0123456789abcdef0123456789abcdef.plex.direct:32401"}"#)
        XCTAssertEqual(six?.address, "fd00::1:2")
        XCTAssertEqual(six?.reach, .home)
        let plain = try await one(#"{"uri":"http://10.0.0.4:32401"}"#)
        XCTAssertEqual(plain?.address, "10.0.0.4")
        XCTAssertEqual(plain?.isEncrypted, false)
    }

    func testEveryFieldMayBeMissingOrWrittenInAnotherWay() async throws {
        let whole: [(String, String)] = [("protocol", #""https""#), ("address", #""192.168.1.2""#), ("port", "32401"), ("uri", #""https://den.invalid:32401""#), ("local", "true"), ("relay", "false")]
        func text(_ fields: [(String, String)]) -> String { "{" + fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}" }
        for (name, _) in whole where name != "uri" {
            for other in [nil, "null", "[]", "{}", #""""#] {
                var fields = whole.filter { $0.0 != name }
                if let other { fields.append((name, other)) }
                let found = try await one(text(fields))
                XCTAssertEqual(found?.uri.absoluteString, "https://den.invalid:32401", "\(name) \(other ?? "missing")")
                XCTAssertEqual(found?.port, 32401, "\(name) \(other ?? "missing")")
                XCTAssertNotEqual(found?.reach, .relay, name)
            }
        }
        let numbers: [(local: String, relay: String, reach: PlexConnection.Reach)] = [("1", "0", .home), (#""1""#, #""0""#, .home), ("0", "1", .relay), (#""0""#, #""1""#, .relay), (#""true""#, #""false""#, .home), ("false", "false", .away)]
        for (local, relay, reach) in numbers {
            let found = try await one(text([("address", #""192.168.1.2""#), ("port", #""32401""#), ("uri", #""https://den.invalid:32401""#), ("local", local), ("relay", relay)]))
            XCTAssertEqual(found?.reach, reach, "\(local) \(relay)")
            XCTAssertEqual(found?.port, 32401, "a number as text")
        }
    }

    func testABadConnectionAndABadEntryLoseOnlyThemselves() async throws {
        let good = #"{"uri":"https://den.invalid:32401"}"#
        for bad in ["null", "7", "[]", "{}", #"{"uri":5}"#, #"{"uri":"ftp://den.invalid"}"#, #"{"uri":"https://a:b@den.invalid"}"#, #"{"uri":"den.invalid"}"#, #"{"uri":"https://other.invalid","port":70000}"#] {
            let found = try await servers(#"[\#(bad),{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2","connections":[\#(bad),\#(good)]},"x"]"#)
            XCTAssertEqual(found.map(\.name), ["Den"], bad)
            XCTAssertEqual(found.first?.connections.map(\.uri.absoluteString), ["https://den.invalid:32401"], bad)
        }
        // Everything about the server itself but who it is and its token.
        let bare = try await servers(#"[{"clientIdentifier":"stand-in-machine-1","accessToken":"STAND-IN-TOKEN-2","connections":\#(good)}]"#)
        XCTAssertEqual(bare.map(\.name), ["Server"])
        XCTAssertEqual(bare.first?.connections.count, 1, "one that is not in a list")
        let odd = try await servers(#"[{"name":7,"clientIdentifier":"stand-in-machine-1","provides":"client, server","owned":"1","accessToken":"STAND-IN-TOKEN-2","connections":null}]"#)
        XCTAssertEqual(odd.map(\.name), ["7"])
        XCTAssertEqual(odd.first?.isOwned, true)
        // A phone stays a phone, and one without a token cannot be asked anything.
        let others = try await servers(#"[{"clientIdentifier":"a","provides":"player","accessToken":"STAND-IN-TOKEN-3"},{"clientIdentifier":"b","provides":"server"}]"#)
        XCTAssertEqual(others.count, 0)
    }

    func testTheCodeMayBeWrittenInAnotherWay() async throws {
        let account = PlexAccount(transport: PXNetStub { request, _ in
            request.httpMethod == "POST" ? .json(#"{"id":"1234","code":987654321,"authToken":null,"more":[1]}"#, 201) : .json(#"{"id":"1234","authToken":"STAND-IN-TOKEN-1"}"#)
        }, secrets: PlexMemorySecrets())
        let pin = try await account.beginSignIn()
        XCTAssertEqual(pin.id, 1234)
        XCTAssertEqual(pin.code, "987654321")
        let done = try await account.check(pin)
        XCTAssertTrue(done)
    }

    // MARK: Who is there

    func testAnIdentityThatDoesNotSayWhoIsBelievedOnlyWithACertificate() async throws {
        let ways = [PXNet.connection("https://home.invalid:1", .home, address: "192.168.1.2")]
        for body in ["{}", #"{"MediaContainer":{}}"#, #"{"MediaContainer":{"version":1.43}}"#, #"{"machineIdentifier":"stand-in-machine-1"}"#, #"{"MediaContainer":{"machineIdentifier":"stand-in-machine-1","size":"0"}}"#] {
            let connector = PXNet.connector(PXNetStub { _, _ in .json(body) }, ways)
            let found = await PXNet.error { try await connector.best(again: false) }
            XCTAssertNil(found, body)
        }
        // Without encryption a machine that does not say who it is could be anybody.
        let plain = PXNet.connector(PXNetStub { request, _ in request.url!.scheme == "https" ? .fails(.lost) : .json("{}") }, ways, allowed: true)
        let refused = await PXNet.error { try await plain.best(again: false) }
        XCTAssertEqual(refused, .unreachable(server: "Den Server"))
        let stranger = PXNet.connector(PXNetStub { _, _ in .json(#"{"MediaContainer":{"machineIdentifier":"somebody-else"}}"#) }, ways)
        let other = await PXNet.error { try await stranger.best(again: false) }
        XCTAssertEqual(other, .unreachable(server: "Den Server"), "another machine is never believed")
    }

    // MARK: Libraries and titles

    private func container(_ body: String) throws -> PlexAnswer.Container { try PlexJSON.decode(PlexAnswer.self, from: Data(body.utf8)).MediaContainer }

    func testLibrariesWrittenInAnotherWayAreShown() throws {
        let found = try container(#"{"MediaContainer":{"size":"3","allowSync":0,"Metadata":"nothing","Directory":[{"key":1,"title":"Films","type":"movie","contentChangedAt":"1700000000"},{"key":"2","type":"show"},{"title":"no key","type":"movie"},null]}}"#)
        XCTAssertEqual(found.directories.items.map(\.key), ["1", "2"])
        XCTAssertEqual(found.directories.items.map(\.title), ["Films", "Library"])
        XCTAssertEqual(found.directories.items.map(\.changedAt), [1_700_000_000, 0])
        XCTAssertEqual(found.directories.leftOut, 2)
        let single = try container(#"{"MediaContainer":{"Directory":{"key":"1","title":"Films","type":"movie"}}}"#)
        XCTAssertEqual(single.directories.items.count, 1)
        // An answer in which nothing can be read is no empty server.
        XCTAssertThrowsError(try container(#"{"MediaContainer":{"Directory":"nothing"}}"#))
    }

    func testATitleNeedsItsNumberAndItsNameOnly() throws {
        let found = try container(#"""
        {"MediaContainer":{"totalSize":"2","Metadata":[
          {"ratingKey":100000,"title":1917,"year":"2019","duration":"7140000","viewOffset":"60000","viewCount":"1","addedAt":"1700000000","thumb":5,
           "Media":{"id":"7","container":"mkv","bitrate":"8000","width":"3840","height":"1600","Part":{"id":"9","key":"/library/parts/9/1/file.mkv","size":"900","duration":"7140000",
             "Stream":[{"id":"1","streamType":"1","codec":"hevc","bitDepth":"10","colorTrc":"smpte2084"},{"id":2,"streamType":2,"selected":"1"},{"id":3,"streamType":"3","selected":0,"forced":1},{"streamType":"9"}]}},
           "Genre":[{"tag":"Drama"},{"tag":7},{}]},
          {"ratingKey":"100001","title":"Bare"}]}}
        """#)
        XCTAssertEqual(found.totalSize, 2)
        XCTAssertEqual(found.items.leftOut, 0)
        let film = try XCTUnwrap(found.items.items.first).details
        XCTAssertEqual(film.title.title, "1917")
        XCTAssertEqual(film.title.id.raw, "100000")
        XCTAssertEqual(film.title.year, 2019)
        XCTAssertEqual(film.title.duration, 7_140)
        XCTAssertEqual(film.title.place, 60)
        XCTAssertNil(film.title.picture)
        XCTAssertEqual(film.genres, ["Drama", "7"])
        let version = try XCTUnwrap(film.versions.first)
        XCTAssertEqual(version.width, 3_840)
        XCTAssertEqual(version.range, .hdr10)
        XCTAssertEqual(version.parts.first?.key, "/library/parts/9/1/file.mkv")
        XCTAssertEqual(version.streams.map(\.kind), [.video, .audio, .subtitle])
        XCTAssertEqual(version.streams.map(\.isSelected), [false, true, false])
        XCTAssertEqual(version.streams.map(\.isForced), [false, false, true])
        XCTAssertEqual(found.items.items.last?.title.title, "Bare")
    }

    func testOnlyAClearNoKeepsAFilmFromPlaying() throws {
        func refusal(_ body: String) throws -> PlexError? { try PlexJSON.decode(PlexDecision.self, from: Data(body.utf8)).refusal }
        for yes in [#"{"MediaContainer":{"directPlayDecisionCode":1000,"generalDecisionCode":1000}}"#, #"{"MediaContainer":{"directPlayDecisionCode":"1000"}}"#, #"{"MediaContainer":{"generalDecisionCode":1000.0}}"#, #"{"MediaContainer":{}}"#, "{}"] {
            XCTAssertNil(try refusal(yes), yes)
        }
        XCTAssertEqual(try refusal(#"{"MediaContainer":{"directPlayDecisionCode":"3000","directPlayDecisionText":"No","generalDecisionCode":1001}}"#), .refused(code: 3000, serverSays: "No"))
        XCTAssertEqual(try refusal(#"{"MediaContainer":{"generalDecisionCode":"2000","generalDecisionText":"Needs a pass"}}"#), .refused(code: 2000, serverSays: "Needs a pass"))
    }

    // MARK: The line of detail

    func testTheDetailSaysHowFarItGotAndNothingElse() async throws {
        let trace = PlexTrace.shared
        defer { trace.forget() }
        trace.forget()
        XCTAssertNil(trace.line)
        _ = try await servers(#"[{"name":"Den Server","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2"},{"name":"X"},{"clientIdentifier":"b","provides":"server"}]"#)
        XCTAssertEqual(trace.line, "Detail: the list of servers · 3 entries, 1 servers, 1 not readable, 1 without a token")
        let locked = PlexAccount(transport: PXNetStub { _, _ in .json("{}", 403) }, secrets: PXNet.secrets())
        _ = await PXNet.error { try await locked.servers() }
        XCTAssertEqual(trace.line, "Detail: the list of servers · status 403")
        _ = await PXNet.error { try await self.servers(#""<html>""#) }
        XCTAssertEqual(trace.line, "Detail: the list of servers · status 200, an answer Reel cannot read (8 bytes)")

        let connector = PXNet.connector(PXNetStub { request, _ in
            switch request.url!.host()! {
            case "slow.invalid": .fails(.timedOut)
            case "bad.invalid": .fails(.certificate(incomplete: false))
            case "other.invalid": .json(#"{"MediaContainer":{"machineIdentifier":"somebody-else"}}"#)
            default: .fails(.lost)
            }
        }, [PXNet.connection("https://slow.invalid", .home, address: "192.168.1.2"), PXNet.connection("https://bad.invalid", .home, address: "192.168.1.3"),
            PXNet.connection("https://other.invalid", .away), PXNet.connection("https://gone.invalid", .away)])
        _ = await PXNet.error { try await connector.best(again: false) }
        let line = try XCTUnwrap(trace.line)
        XCTAssertTrue(line.hasPrefix("Detail: reaching the server · 4 addresses with encryption: "), line)
        for part in ["1 no answer in time", "1 certificate not trusted", "1 connection failed", "1 answered as another machine", "2 addresses without: 2 connection failed"] { XCTAssertTrue(line.contains(part), line) }
        for secret in ["invalid", "192.", "Den", "STAND-IN", "somebody"] { XCTAssertFalse(line.contains(secret), line) }
    }
}
