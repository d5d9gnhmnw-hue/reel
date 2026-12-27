import XCTest
import CoreGraphics
import ImageIO
import Security

/// The stand-in server itself (tools/stand-in-plex): what later tests of the Plex lanes rest on.
final class PlexStandInTests: XCTestCase {
    private var running: [PlexStandIn] = []

    override func tearDown() {
        for standIn in running { XCTAssertTrue(standIn.stop(), "the stand-in did not end when asked") }
        running = []
    }

    private func start(_ options: PlexStandIn.Options = .init()) throws -> PlexStandIn {
        let standIn = try PlexStandIn(options)
        running.append(standIn)
        return standIn
    }

    private func keys(_ answer: PlexStandIn.Answer) -> [String] { answer.items.compactMap { $0["ratingKey"] as? String } }
    private func total(_ answer: PlexStandIn.Answer) -> Int? { answer.container["totalSize"] as? Int }
    private let films = "/library/sections/1/all"

    private func assertFields(_ item: [String: Any]?, _ names: [String], _ what: String) {
        let missing = names.filter { item?[$0] == nil }
        XCTAssertEqual(missing, [], what)
    }

    // MARK: Answers

    func testEveryAnswerParsesAndHasTheDocumentedFields() throws {
        let s = try start()
        let identity = try s.get("/identity", headers: ["X-Plex-Token": ""])
        XCTAssertEqual(identity.status, 200, "no token is needed")
        XCTAssertEqual(identity.container["machineIdentifier"] as? String, s.machineIdentifier)
        assertFields(try s.get("/").container, ["friendlyName", "machineIdentifier", "version"], "root")
        XCTAssertNotNil(try s.get("/media/providers").container["MediaProvider"])
        let sections = try XCTUnwrap(s.get("/library/sections/all").container["Directory"] as? [[String: Any]])
        XCTAssertEqual(sections.compactMap { $0["type"] as? String }, ["movie", "show"])
        assertFields(sections.first, ["key", "title", "type", "agent", "language", "updatedAt", "scannedAt", "contentChangedAt", "Location"], "library")
        let detail = try XCTUnwrap((s.get("/library/sections/1?includeDetails=1").container["Directory"] as? [[String: Any]])?.first)
        assertFields((detail["Type"] as? [[String: Any]])?.first, ["Filter", "Sort"], "library detail")

        let first = try s.page(films)
        XCTAssertEqual(first.items.count, 120)
        XCTAssertEqual(total(first), 20_000)
        assertFields(first.items.first, ["ratingKey", "key", "type", "title", "titleSort", "year", "addedAt", "updatedAt", "duration", "thumb", "art", "Media"], "film")
        XCTAssertEqual(total(try s.page("/library/sections/2/all")), 400)
        XCTAssertEqual(total(try s.page("/library/sections/2/all?type=4")), 50_000)
        assertFields(try s.page("/library/sections/2/all").items.first, ["leafCount", "viewedLeafCount"], "show")

        let seasons = try s.page("/library/metadata/200000/children")
        XCTAssertEqual(total(seasons), 20)
        let episodes = try s.page("/library/metadata/200000/allLeaves", start: 990, size: 50)
        XCTAssertEqual(total(episodes), 1000)
        XCTAssertEqual(episodes.items.count, 10)
        assertFields(episodes.items.first, ["index", "parentIndex", "parentRatingKey", "grandparentRatingKey", "parentTitle", "grandparentTitle", "parentThumb", "grandparentThumb", "grandparentArt"], "episode")
        XCTAssertEqual(total(try s.page("/library/metadata/3000001/children")), 50)

        let several = try s.get("/library/metadata/100000,100005,100050?includeChapters=1&includeMarkers=1")
        XCTAssertEqual(several.items.count, 3)
        let versions = several.items.map { ($0["Media"] as? [[String: Any]])?.count ?? 0 }
        let parts = several.items.map { (($0["Media"] as? [[String: Any]])?.first?["Part"] as? [[String: Any]])?.count ?? 0 }
        XCTAssertEqual(versions, [1, 2, 1])
        XCTAssertEqual(parts, [1, 1, 2])
        let part = try XCTUnwrap(((several.items[0]["Media"] as? [[String: Any]])?.first?["Part"] as? [[String: Any]])?.first)
        assertFields(part, ["id", "key", "file", "size", "duration", "container", "Stream"], "part")
        let streams = try XCTUnwrap(part["Stream"] as? [[String: Any]])
        XCTAssertEqual(Set(streams.compactMap { $0["streamType"] as? Int }), [1, 2, 3])
        assertFields(several.items[0], ["Chapter", "Marker"], "chapters and markers")
        XCTAssertEqual(try s.get("/library/metadata/1").status, 404)

        let outside = try XCTUnwrap(streams.compactMap { $0["key"] as? String }.first)
        XCTAssertTrue(String(decoding: try s.get(outside).body, as: UTF8.self).contains("-->"))
        let preview = try s.get("/library/parts/\(try XCTUnwrap(part["id"] as? Int))/indexes/sd/1000")
        XCTAssertNotNil(picture(preview.body))

        let hubs = try XCTUnwrap(s.get("/hubs/continueWatching").container["Hub"] as? [[String: Any]])
        XCTAssertEqual(hubs.first?["hubIdentifier"] as? String, "home.continue")
        XCTAssertGreaterThan((hubs.first?["Metadata"] as? [Any])?.count ?? 0, 8)
        let search = try XCTUnwrap(s.get("/hubs/search?query=harbor").container["Hub"] as? [[String: Any]])
        XCTAssertEqual(search.compactMap { $0["type"] as? String }, ["movie", "show", "episode"])
        XCTAssertEqual((search.first?["Metadata"] as? [Any])?.count, 3, "three a group unless more is asked")
        XCTAssertEqual(try s.get("/library/sections/all", headers: ["Accept": "*/*"]).status, 406, "a real server would answer XML")
        XCTAssertEqual(try s.get("/no/such/path").status, 404)
    }

    func testPagingSortingFiltersAndTheSameSeedGivesTheSameWorld() throws {
        var options = PlexStandIn.Options()
        options.seed = 7
        let a = try start(options), b = try start(options)
        options.seed = 8
        let other = try start(options)
        let path = films + "?sort=titleSort"
        XCTAssertEqual(try a.page(path, start: 300).body, try b.page(path, start: 300).body)
        XCTAssertNotEqual(try a.page(path).body, try other.page(path).body)

        let one = keys(try a.page(films, start: 0, size: 100)), two = keys(try a.page(films, start: 100, size: 100))
        XCTAssertEqual(Set(one + two).count, 200)
        XCTAssertEqual(keys(try a.page(films, start: 19_990, size: 100)).count, 10)
        let none = try a.page(films, size: 0)
        XCTAssertEqual(keys(none), [])
        XCTAssertEqual(total(none), 20_000)

        let years = try a.page(films + "?sort=year:desc").items.compactMap { $0["year"] as? Int }
        XCTAssertEqual(years, years.sorted(by: >))
        let added = try a.page(films + "?sort=addedAt").items.compactMap { $0["addedAt"] as? Int }
        XCTAssertEqual(added, added.sorted())
        let recent = try a.page(films + "?year%3E%3E=2000&sort=year")
        XCTAssertGreaterThan(try XCTUnwrap(recent.items.first?["year"] as? Int), 2000)
        XCTAssertLessThan(try XCTUnwrap(total(recent)), 20_000)
        let named = try a.page(films + "?title=harbor")
        XCTAssertTrue(named.items.allSatisfy { ($0["title"] as? String)?.lowercased().contains("harbor") == true })
        let unwatched = try a.page(films + "?unwatched=1")
        XCTAssertTrue(unwatched.items.allSatisfy { $0["viewCount"] == nil })
        XCTAssertLessThan(try XCTUnwrap(total(unwatched)), 20_000)
    }

    func testFiltersAreDoneOrRefused() throws {
        let s = try start()
        func many(_ query: String, in library: Int = 1) throws -> Int { try XCTUnwrap(total(s.page("/library/sections/\(library)/all?" + query, size: 1)), query) }
        // The text before the "=" is the operator: ">" is "or later", ">>" is "later" (api.md 3.4).
        XCTAssertEqual(try many("year%3E=2000"), try many("year%3E%3E=1999"))
        XCTAssertEqual(try many("year%3C=1960"), try many("year%3C%3C=1961"))
        XCTAssertEqual(try many("year%3E=2000"), try many("year%3E%3E=2000") + many("year=2000"))
        XCTAssertEqual(try many("year!=2000"), 20_000 - (try many("year=2000")))
        XCTAssertEqual(try many("year=1999,2000"), try many("year=1999") + many("year=2000"), "a comma means or")
        XCTAssertEqual(try many("title!=harbor"), 20_000 - (try many("title=harbor")))
        let begins = try s.page(films + "?title%3C=harbor").items.compactMap { $0["title"] as? String }
        XCTAssertFalse(begins.isEmpty)
        XCTAssertTrue(begins.allSatisfy { $0.lowercased().hasPrefix("harbor") })
        let ends = try s.page(films + "?title%3E=harbor").items.compactMap { $0["title"] as? String }
        XCTAssertFalse(ends.isEmpty)
        XCTAssertTrue(ends.allSatisfy { $0.lowercased().hasSuffix("harbor") })

        // A show is judged by its episodes.
        for (query, holds) in [("unwatched=1", { $0 < $1 }), ("unwatched=0", { $0 == $1 }), ("inProgress=1", { $0 > 0 && $0 < $1 })] as [(String, (Int, Int) -> Bool)] {
            let shows = try s.page("/library/sections/2/all?" + query, size: 400)
            XCTAssertFalse(shows.items.isEmpty, query)
            XCTAssertLessThan(shows.items.count, 400, query)
            XCTAssertTrue(shows.items.allSatisfy { holds($0["viewedLeafCount"] as? Int ?? -1, $0["leafCount"] as? Int ?? -1) }, query)
        }

        for wrong in ["nonsense=1", "year%3E%3E%3E=1", "year=soon", "unwatched=maybe", "addedAt%3E=5", "sort=charm", "sort=year:down", "type=2"] {
            XCTAssertEqual(try s.page(films + "?" + wrong).status, 400, wrong)
        }
        XCTAssertEqual(try s.page(films + "?type=1&sort=year:desc,titleSort&includeFields=title&X-Plex-Language=en").status, 200)
    }

    func testListsHaveNoStreamsAndATitlesOwnPageHas() throws {
        let s = try start()
        func parts(_ items: [[String: Any]]) -> [[String: Any]] {
            items.flatMap { ($0["Media"] as? [[String: Any]] ?? []).flatMap { $0["Part"] as? [[String: Any]] ?? [] } }
        }
        let hub = try XCTUnwrap((s.get("/hubs/continueWatching").container["Hub"] as? [[String: Any]])?.first?["Metadata"] as? [[String: Any]])
        for (name, list) in [("films", try s.page(films).items), ("episodes", try s.page("/library/metadata/200000/allLeaves").items),
                             ("season", try s.page("/library/metadata/3000001/children").items), ("hub", hub)] {
            XCTAssertFalse(parts(list).isEmpty, name)
            XCTAssertTrue(parts(list).allSatisfy { $0["Stream"] == nil && $0["key"] != nil }, name)
        }
        for path in ["/library/metadata/100000", "/video/:/transcode/universal/decision?path=%2Flibrary%2Fmetadata%2F100000&mediaIndex=0&partIndex=0&directPlay=1&hasMDE=1"] {
            XCTAssertNotNil(parts(try s.get(path).items).first?["Stream"], path)
        }
    }

    func testMoreSaysWhereTheRestIs() throws {
        let s = try start()
        func hubs(_ path: String) throws -> [[String: Any]] { try XCTUnwrap(s.get(path).container["Hub"] as? [[String: Any]]) }
        for hub in try hubs("/hubs/continueWatching?count=2") + hubs("/hubs/search?query=harbor") {
            let name = hub["title"] as? String ?? "?"
            XCTAssertEqual(hub["more"] as? Bool, true, name)
            let shown = (hub["Metadata"] as? [[String: Any]] ?? []).compactMap { $0["ratingKey"] as? String }
            let rest = try s.page(XCTUnwrap(hub["key"] as? String, name))
            XCTAssertEqual(rest.status, 200, name)
            XCTAssertGreaterThan(try XCTUnwrap(total(rest), name), shown.count, name)
            XCTAssertEqual(Array(keys(rest).prefix(shown.count)), shown, name)
        }
    }

    func testAPagedAnswerSaysSoInItsHeaders() throws {
        let s = try start()
        func headers(_ mode: String?) throws -> [String?] {
            try s.faultsOff()
            if let mode { try s.fault("paging", ["mode": mode, "by": "5"]) }
            let answer = try s.page("/library/sections/2/all", start: 6, size: 3)
            return ["X-Plex-Container-Start", "X-Plex-Container-Total-Size"].map { name in
                answer.headers.first { $0.key.lowercased() == name.lowercased() }?.value
            }
        }
        XCTAssertEqual(try headers(nil), ["6", "400"])
        XCTAssertEqual(try headers("nototal"), ["6", nil])
        XCTAssertEqual(try headers("wrongtotal"), ["6", "405"])
        XCTAssertEqual(try headers("ignored"), [nil, nil])
    }

    // MARK: A world that is not only old films with a place

    func testATitleThatArrives() throws {
        let s = try start()
        func changes() throws -> [Int] {
            try XCTUnwrap(s.get("/library/sections/all").container["Directory"] as? [[String: Any]]).compactMap { $0["contentChangedAt"] as? Int }
        }
        let newest = "?sort=addedAt:desc"
        _ = try s.page(films + newest)
        _ = try s.page("/library/sections/2/all?type=4&sort=addedAt:desc")
        let before = try changes()
        let film = try XCTUnwrap(s.add(title: "The Stand-in Newcomer").first)
        XCTAssertEqual(try changes(), [before[0] + 1, before[1]])
        let first = try s.page(films + newest)
        XCTAssertEqual(total(first), 20_001)
        XCTAssertEqual(first.items.first?["ratingKey"] as? String, film)
        XCTAssertEqual(Double(try XCTUnwrap(first.items.first?["addedAt"] as? Int)), Date().timeIntervalSince1970, accuracy: 60)
        XCTAssertNil(first.items.first?["viewCount"])
        XCTAssertEqual(keys(try s.page(films + "?title=stand-in%20newcomer")), [film])
        XCTAssertEqual(keys(try s.page(films + "?addedAt%3E%3E=-2w")), [film])
        XCTAssertNotNil(picture(try s.get("/library/metadata/\(film)/thumb/1").body))

        let older = try s.add(days: 9, count: 3)
        XCTAssertEqual(Array(keys(try s.page(films + newest)).prefix(4)), [film] + older)
        let episodes = try s.add("episode", count: 3)
        XCTAssertEqual(try changes(), [before[0] + 4, before[1] + 3])
        let latest = try s.page("/library/sections/2/all?type=4&sort=addedAt:desc")
        XCTAssertEqual(Array(keys(latest).prefix(3)), episodes)
        let show = try XCTUnwrap(latest.items.first?["grandparentRatingKey"] as? String)
        XCTAssertEqual(total(try s.page("/library/metadata/\(show)/allLeaves")), try s.get("/library/metadata/" + show).items.first?["leafCount"] as? Int)
        XCTAssertThrowsError(try s.add("song"))
    }

    func testPeopleAndChosenStreams() throws {
        let s = try start()
        func film(_ id: String) throws -> [String: Any] { try XCTUnwrap(s.get("/library/metadata/" + id).items.first) }
        let page = try film("100001")
        assertFields(page, ["Director", "Writer", "Role", "tagline", "studio"], "a film's page")
        let actor = try XCTUnwrap((page["Role"] as? [[String: Any]])?.first)
        assertFields(actor, ["id", "tag", "role"], "a person")
        let theirs = try s.page(films + "?actor=\(try XCTUnwrap(actor["id"] as? Int))", size: 500)
        XCTAssertTrue(keys(theirs).contains("100001"))
        XCTAssertLessThan(try XCTUnwrap(total(theirs)), 200)
        XCTAssertTrue(try (0..<40).contains { try film("\(100_000 + $0)")["Role"] == nil }, "some name nobody")

        /// [language] of the chosen sound, and of the chosen subtitle with "forced" when it is.
        func chosen(_ id: String) throws -> [String] {
            let part = ((try film(id)["Media"] as? [[String: Any]])?.first?["Part"] as? [[String: Any]])?.first
            return (part?["Stream"] as? [[String: Any]] ?? []).filter { $0["selected"] as? Bool == true }
                .map { "\($0["streamType"] ?? "") \($0["languageCode"] ?? "")" + ($0["forced"] as? Bool == true ? " forced" : "") }
        }
        XCTAssertEqual(try chosen("100000"), ["2 eng"])
        XCTAssertEqual(try chosen("100029"), ["2 deu"], "the second sound")
        XCTAssertEqual(try chosen("100008"), ["2 eng", "3 eng"], "a subtitle inside the file")
        XCTAssertEqual(try chosen("100009"), ["2 eng", "3 deu"], "one beside it")
        XCTAssertEqual(try chosen("100003"), ["2 eng", "3 deu forced"])
    }

    func testTheNextEpisodeIsInContinueWatching() throws {
        let s = try start()
        func list() throws -> [[String: Any]] {
            try XCTUnwrap(((s.get("/hubs/continueWatching?count=50").container["Hub"] as? [[String: Any]])?.first)?["Metadata"] as? [[String: Any]])
        }
        let due = try list().filter { $0["viewOffset"] == nil }
        XCTAssertTrue(due.contains { $0["parentIndex"] as? Int == 2 && $0["index"] as? Int == 1 }, "after a whole season")
        XCTAssertTrue(due.allSatisfy { $0["type"] as? String == "episode" && $0["viewCount"] == nil })
        // The fourth episode of the long show was begun; when it is finished, the fifth is due and stands first.
        XCTAssertFalse(try list().contains { $0["ratingKey"] as? String == "4000004" })
        XCTAssertEqual(try s.get("/:/scrobble?identifier=com.plexapp.plugins.library&key=4000003", method: "PUT").status, 200)
        XCTAssertEqual(try list().first?["ratingKey"] as? String, "4000004")
        XCTAssertFalse(try list().contains { $0["ratingKey"] as? String == "4000003" })
        XCTAssertEqual(try s.get("/actions/removeFromContinueWatching?ratingKey=4000004", method: "PUT").status, 200)
        XCTAssertFalse(try list().contains { $0["ratingKey"] as? String == "4000004" })
    }

    // MARK: Files and pictures

    func testRanges() throws {
        let s = try start()
        let file = try Data(contentsOf: PlexStandIn.repository.appendingPathComponent("Fixtures/pattern-h264-aac.mkv"))
        let key = try partKey(s, "100000")
        let whole = try s.get(key)
        XCTAssertEqual(whole.status, 200)
        XCTAssertEqual(whole.body, file)
        XCTAssertEqual(whole.headers["Accept-Ranges"], "bytes")
        let middle = try s.get(key, headers: ["Range": "bytes=100-199"])
        XCTAssertEqual(middle.status, 206)
        XCTAssertEqual(middle.body, file.subdata(in: 100..<200))
        XCTAssertEqual(middle.headers["Content-Range"], "bytes 100-199/\(file.count)")
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=-50"]).body, file.suffix(50))
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=\(file.count - 10)-"]).body, file.suffix(10))
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=\(file.count)-"]).status, 416)
        // The token in the query, as a player's engine sends it.
        XCTAssertEqual(try s.get(key + "?X-Plex-Token=\(s.serverToken)", headers: ["X-Plex-Token": "", "Range": "bytes=0-9"]).status, 206)
    }

    func testNamedFilesAreServedWithTheirOwnRunningTime() throws {
        var options = PlexStandIn.Options()
        let file = PlexStandIn.repository.appendingPathComponent("Fixtures/hdr10-pq.mp4")
        options.media = [file]
        options.realDurations = true
        let s = try start(options)
        let item = try XCTUnwrap(s.page(films, size: 1).items.first)
        XCTAssertEqual(item["duration"] as? Int, 6000)
        XCTAssertEqual(try s.get(partKey(s, "100000")).body, try Data(contentsOf: file))
    }

    func testPlacesLieInsideTheRunningTimeThatIsSaid() throws {
        var options = PlexStandIn.Options()
        let invented = try start(options)
        options.realDurations = true
        let real = try start(options)
        func started(_ s: PlexStandIn) throws -> [String: Double] {
            let hub = try XCTUnwrap((s.get("/hubs/continueWatching?count=50").container["Hub"] as? [[String: Any]])?.first)
            var shares: [String: Double] = [:]
            for item in hub["Metadata"] as? [[String: Any]] ?? [] {
                guard let place = item["viewOffset"] as? Int, let whole = item["duration"] as? Int, let key = item["ratingKey"] as? String else { continue }
                shares[key] = Double(place) / Double(whole)
            }
            return shares
        }
        let one = try started(invented), other = try started(real)
        XCTAssertGreaterThan(one.count, 8)
        XCTAssertEqual(Set(one.keys), Set(other.keys))
        for (key, share) in one { XCTAssertEqual(try XCTUnwrap(other[key]), share, accuracy: 0.01, key) }
        XCTAssertLessThan(try XCTUnwrap(other.values.max()), 1)

        for s in [invented, real] {  // a film in two parts is as long as both together
            let film = try XCTUnwrap(s.get("/library/metadata/100050").items.first)
            let media = try XCTUnwrap((film["Media"] as? [[String: Any]])?.first)
            let parts = (media["Part"] as? [[String: Any]] ?? []).compactMap { $0["duration"] as? Int }
            XCTAssertEqual(parts.count, 2)
            XCTAssertEqual(parts.reduce(0, +), media["duration"] as? Int)
            XCTAssertEqual(film["duration"] as? Int, media["duration"] as? Int)
        }
        let sorted = try real.page(films + "?sort=duration", size: 8000).items.compactMap { $0["duration"] as? Int }
        XCTAssertEqual(sorted, sorted.sorted(), "sorted by the time that is said")
    }

    func testPicturesAreTheAskedSizeEachTitleItsOwn() throws {
        let s = try start()
        func ask(_ id: Int, _ kind: String, _ width: Int, _ height: Int) throws -> (CGImage, Data) {
            let answer = try s.get("/photo/:/transcode?url=%2Flibrary%2Fmetadata%2F\(id)%2F\(kind)%2F1&width=\(width)&height=\(height)&minSize=1&format=jpg")
            return (try XCTUnwrap(picture(answer.body)), answer.body)
        }
        let poster = try ask(100_001, "thumb", 380, 570)
        XCTAssertEqual([poster.0.width, poster.0.height], [380, 570])
        XCTAssertGreaterThan(poster.1.count, 40_000, "about as heavy as a real poster")
        XCTAssertNotEqual(poster.1, try ask(100_002, "thumb", 380, 570).1)
        let wide = try ask(100_001, "art", 1280, 720)
        XCTAssertEqual([wide.0.width, wide.0.height], [1280, 720])
        XCTAssertEqual(try s.get("/photo/:/transcode?url=http%3A%2F%2Fexample.invalid%2Fa.jpg&width=10&height=10").status, 404, "nothing is fetched")
    }

    // MARK: Tokens, marks, playing

    func testOnlyTheServersTokenOpensTheServer() throws {
        let s = try start()
        XCTAssertEqual(try s.get(films, headers: ["X-Plex-Token": ""]).status, 401)
        XCTAssertEqual(try s.get(films, headers: ["X-Plex-Token": s.accountToken]).status, 401)
        var counts = try s.counts()
        XCTAssertEqual(counts.accountTokenAtServer, 1)
        XCTAssertEqual(counts.wrongToken, 1)
        let old = s.serverToken
        try s.fault("revoke")
        XCTAssertNotEqual(s.serverToken, old)
        XCTAssertEqual(try s.get(films, headers: ["X-Plex-Token": old]).status, 401)
        XCTAssertEqual(try s.page(films, size: 1).status, 200)
        let resources = try s.get("/api/v2/resources?includeHttps=1", tv: true)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: resources.body) as? [[String: Any]])
        XCTAssertEqual(list.first?["accessToken"] as? String, s.serverToken)
        XCTAssertEqual(list.first?["clientIdentifier"] as? String, s.machineIdentifier)
        let connection = try XCTUnwrap((list.first?["connections"] as? [[String: Any]])?.first)
        XCTAssertEqual(connection["uri"] as? String, s.server.absoluteString)
        assertFields(connection, ["protocol", "address", "port", "uri", "local", "relay"], "connection")
        counts = try s.counts()
        XCTAssertEqual(counts.kinds["resources"], 1)
    }

    func testSigningInAndOutAtPlexTV() throws {
        let s = try start()
        let made = try s.get("/api/v2/pins?strong=true", tv: true, method: "POST", headers: ["X-Plex-Token": ""])
        XCTAssertEqual(made.status, 201)
        let id = try XCTUnwrap(made.json["id"] as? Int)
        XCTAssertNotNil(made.json["code"] as? String)
        XCTAssertTrue(made.json["authToken"] is NSNull)
        XCTAssertTrue(try s.get("/api/v2/pins/\(id)", tv: true).json["authToken"] is NSNull)
        try s.claim()
        XCTAssertEqual(try s.get("/api/v2/pins/\(id)", tv: true).json["authToken"] as? String, s.accountToken)
        XCTAssertEqual(try s.get("/api/v2/pins/\(id)", tv: true, headers: ["X-Plex-Client-Identifier": "someone-else"]).status, 404)
        XCTAssertEqual(try s.get("/api/v2/user", tv: true).status, 200)
        XCTAssertEqual(try s.get("/api/v2/user", tv: true, headers: ["X-Plex-Token": "nonsense"]).status, 401)
        XCTAssertEqual(try s.get("/api/v2/users/signout", tv: true, method: "DELETE").status, 204)
        XCTAssertEqual(try s.get("/api/v2/user", tv: true).status, 401)
    }

    func testPlacesAndMarksStay() throws {
        let s = try start()
        func film() throws -> [String: Any] { try XCTUnwrap(s.get("/library/metadata/100501").items.first) }
        func started() throws -> [String] {
            let hub = try XCTUnwrap((s.get("/hubs/continueWatching?count=50").container["Hub"] as? [[String: Any]])?.first)
            return (hub["Metadata"] as? [[String: Any]] ?? []).compactMap { $0["ratingKey"] as? String }
        }
        let report = "/:/timeline?ratingKey=100501&key=%2Flibrary%2Fmetadata%2F100501&time=61000&duration=900000&state="
        let session = ["X-Plex-Session-Identifier": "session-1"]
        XCTAssertNil(try film()["viewOffset"])
        XCTAssertEqual(try s.get(report + "playing", method: "POST", headers: session).status, 200)
        XCTAssertEqual(try film()["viewOffset"] as? Int, 61_000)
        XCTAssertEqual(try started().first, "100501")
        XCTAssertEqual(try s.counts().openSessions, ["session-1"])
        XCTAssertEqual(try s.get(report + "stopped", method: "POST", headers: session).status, 200)
        XCTAssertEqual(try s.counts().openSessions, [])
        XCTAssertEqual(try s.get("/actions/removeFromContinueWatching?ratingKey=100501", method: "PUT").status, 200)
        XCTAssertFalse(try started().contains("100501"))
        let identifier = "identifier=com.plexapp.plugins.library&key=100501"
        XCTAssertEqual(try s.get("/:/scrobble?" + identifier, method: "PUT").status, 200)
        XCTAssertEqual(try film()["viewCount"] as? Int, 1)
        XCTAssertNil(try film()["viewOffset"])
        XCTAssertEqual(try s.get("/:/unscrobble?" + identifier, method: "PUT").status, 200)
        XCTAssertNil(try film()["viewCount"])

        XCTAssertNil(try s.get(report + "playing", method: "POST").container["terminationCode"])
        try s.fault("termination")
        let ended = try s.get(report + "playing", method: "POST")
        XCTAssertEqual(ended.container["terminationCode"] as? Int, 2006)
        XCTAssertNotNil(ended.container["terminationText"] as? String)
    }

    func testSeasonsAndShowsCountAndCanBeMarked() throws {
        let s = try start()
        func seen(_ key: String) throws -> [Int?] {
            let item = try s.get("/library/metadata/" + key).items.first
            return [item?["viewedLeafCount"] as? Int, item?["leafCount"] as? Int]
        }
        func mark(_ key: String, _ what: String = "scrobble") throws -> Int {
            try s.get("/:/\(what)?identifier=com.plexapp.plugins.library&key=\(key)", method: "PUT").status
        }
        XCTAssertEqual(try seen("200000"), [3, 1000])
        for episode in 8..<12 { XCTAssertEqual(try mark("\(4_000_000 + episode)"), 200) }
        XCTAssertEqual(try seen("3000001"), [7, 50])
        XCTAssertEqual(try seen("200000"), [7, 1000], "not only the first eight")
        XCTAssertEqual(try mark("4000008"), 200)
        XCTAssertEqual(try seen("200000"), [7, 1000], "watched twice is one episode")

        XCTAssertEqual(try mark("3000002"), 200)
        XCTAssertEqual(try seen("3000002"), [50, 50])
        XCTAssertEqual(try seen("200000"), [57, 1000])
        XCTAssertEqual(try mark("200000"), 200)
        XCTAssertEqual(try seen("200000"), [1000, 1000])
        XCTAssertEqual(try s.page("/library/metadata/3000001/children").items.filter { $0["viewCount"] == nil }.count, 0)
        XCTAssertEqual(try mark("3000001", "unscrobble"), 200)
        XCTAssertEqual(try seen("200000"), [950, 1000])
        XCTAssertEqual(try mark("200000", "unscrobble"), 200)
        XCTAssertEqual(try seen("200000"), [0, 1000])
        XCTAssertEqual(try mark("299999"), 404)
    }

    func testTheDecisionAndThatNothingIsConverted() throws {
        let s = try start()
        let ask = "/video/:/transcode/universal/decision?path=%2Flibrary%2Fmetadata%2F100000&mediaIndex=0&partIndex=0&directPlay=1&hasMDE=1"
        let fine = try s.get(ask)
        XCTAssertEqual(fine.container["generalDecisionCode"] as? Int, 1000)
        XCTAssertEqual(fine.container["directPlayDecisionCode"] as? Int, 1000)
        XCTAssertEqual(try s.counts().conversions, 0)
        for (code, expected) in [("2000", 2000), ("3000", 3000), ("4000", 4000), ("convert", 1001)] {
            try s.faultsOff()
            try s.fault("decision", ["code": code])
            let answer = try s.get(ask)
            XCTAssertEqual(answer.container["generalDecisionCode"] as? Int, expected)
            XCTAssertNotNil(answer.container["generalDecisionText"] as? String)
        }
        _ = try s.get("/video/:/transcode/universal/start.m3u8?path=%2Flibrary%2Fmetadata%2F100000")
        XCTAssertEqual(try s.counts().conversions, 1, "a request to convert is seen")
    }

    // MARK: Faults

    func testStatusFaultsAndTheirScope() throws {
        let s = try start()
        try s.fault("status", ["code": "401", "next": "2"])
        XCTAssertEqual(try (0..<3).map { _ in try s.page(films, size: 1).status }, [401, 401, 200])
        try s.fault("status", ["code": "401", "path": "/library/parts/*", "after": "1"])
        let key = try partKey(s, "100000")
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=0-9"]).status, 206, "the first request passes")
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=10-19"]).status, 401, "in the middle of a film")
        XCTAssertEqual(try s.page(films, size: 1).status, 200, "other paths are untouched")
        try s.faultsOff()
        for code in ["498", "422", "429"] {
            try s.fault("status", ["code": code, "retry": "7"])
            let answer = try s.get("/api/v2/user", tv: true)
            XCTAssertEqual("\(answer.status)", code)
            XCTAssertEqual(answer.headers["Retry-After"], code == "429" ? "7" : nil)
            XCTAssertEqual(try s.page(films, size: 1).status, 200, "a fault of plex.tv")
            try s.faultsOff()
        }
        try s.fault("status", ["code": "503", "state": "databaseMigration"])
        let starting = try s.get("/identity")
        XCTAssertEqual(starting.status, 503)
        XCTAssertNotNil(starting.headers["Retry-After"])
        XCTAssertEqual((starting.json["Response"] as? [String: Any])?["state"] as? String, "databaseMigration")
        XCTAssertThrowsError(try s.fault("earthquake"), "only the faults of the table")
        XCTAssertThrowsError(try s.fault("status", ["code": "418"]))
    }

    func testSlowClosedResetSilentAndGone() throws {
        let s = try start()
        try s.fault("slow", ["delay": "300", "jitter": "20"])
        var began = Date()
        XCTAssertEqual(try s.get("/identity").status, 200)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.29)
        try s.faultsOff()
        try s.fault("slow", ["bits": "2000000", "path": "/library/parts/*"])
        let key = try partKey(s, "100000")
        began = Date()
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=0-99999"]).body.count, 100_000)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.3, "0.8 Mbit at 2 Mbit/s")
        try s.faultsOff()

        for name in ["close", "reset"] {
            try s.fault(name)
            XCTAssertThrowsError(try s.get("/identity"), name)
            try s.faultsOff()
            try s.fault(name, ["bytes": "1000", "path": "/library/parts/*"])
            XCTAssertThrowsError(try s.get(key), "\(name) in the middle of a file")
            try s.faultsOff()
        }
        try s.fault("silent", ["seconds": "30"])
        XCTAssertThrowsError(try s.get("/identity", seconds: 1))
        try s.faultsOff()
        XCTAssertEqual(try s.get("/identity").status, 200)

        let before = s.server
        try s.fault("gone")
        XCTAssertThrowsError(try s.get("/identity", seconds: 3))
        try s.faultsOff()
        XCTAssertEqual(s.server, before, "back where it was")
        XCTAssertEqual(try s.get("/identity").status, 200)
        try s.fault("move", ["seconds": "3"])
        XCTAssertNotEqual(s.server, before)
        XCTAssertThrowsError(try s.get("/identity", seconds: 3), "not there yet")
        usleep(3_400_000)
        XCTAssertEqual(try s.get("/identity").status, 200)
    }

    func testANarrowLineKeepsItsConnectionAndCountsOnlyRealCancels() throws {
        let s = try start()
        try s.fault("slow", ["bits": "2000000"])
        for n in 0..<20 {
            let answer = try s.get("/photo/:/transcode?url=%2Flibrary%2Fmetadata%2F\(100_000 + n)%2Fthumb%2F1&width=190&height=285")
            XCTAssertNotNil(picture(answer.body))
        }
        XCTAssertEqual(try s.counts().canceled, 0, "every answer was taken whole")
        XCTAssertEqual(try s.counts().total, 20, "and asked for once")
        // One that is given up in the middle still counts.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let given = session.dataTask(with: s.request(try partKey(s, "100000"))) { _, _, _ in }
        given.resume()
        usleep(400_000)
        given.cancel()
        let end = Date().addingTimeInterval(5)
        while try s.counts().canceled == 0, Date() < end { usleep(50_000) }
        XCTAssertEqual(try s.counts().canceled, 1)
    }

    func testForTheListenerWhatIsAskedLastHolds() throws {
        let s = try start()
        try s.fault("move", ["seconds": "1"])
        try s.fault("gone")
        usleep(1_500_000)
        XCTAssertFalse(try s.counts().listening, "gone, though a move was under way")
        try s.faultsOff()
        XCTAssertTrue(try s.counts().listening)

        try s.fault("move", ["seconds": "1"])
        try s.fault("move", ["seconds": "4"])
        try s.fault("slow", ["delay": "1"])
        try s.faultsOff("slow")
        XCTAssertFalse(try s.counts().listening, "the end of another fault does not end the move")
        usleep(1_500_000)
        XCTAssertFalse(try s.counts().listening, "the first move is forgotten")
        let end = Date().addingTimeInterval(10)
        while try !s.counts().listening, Date() < end { usleep(100_000) }
        XCTAssertEqual(try s.get("/identity").status, 200)

        try s.fault("gone")
        try s.fault("move")
        XCTAssertEqual(try s.get("/identity").status, 200, "gone, then back on another port")
    }

    func testFaultsThatWouldDoNothingAreRefused() throws {
        let s = try start()
        let wrong: [(String, [String: String])] = [
            ("slow", [:]), ("slow", ["dleay": "3000"]), ("silent", ["role": "servr"]), ("slow", ["path": "library/sections"]), ("slow", ["next": "0"]),
            ("short", ["by": "10"]), ("paging", ["mode": "nototal", "role": "tv"]), ("gone", ["next": "1"]), ("slow", ["delay": "soon"]),
        ]
        for (name, parameters) in wrong { XCTAssertThrowsError(try s.fault(name, parameters), "\(name) \(parameters)") }
        XCTAssertThrowsError(try s.faultsOff("slwo"))
        XCTAssertEqual((try s.get("/stand-in/counts", tv: true).json["faults"] as? [Any])?.count, 0)
        try s.fault("slow", ["delay": "10", "jitter": "5", "bits": "9000000", "path": "/library/*", "next": "2", "after": "1", "role": "tv"])
    }

    func testFileFaults() throws {
        let s = try start()
        let key = try partKey(s, "100000")
        let size = try s.get(key).body.count
        for name in ["noranges", "everything"] {
            try s.fault(name)
            let answer = try s.get(key, headers: ["Range": "bytes=10-19"])
            XCTAssertEqual(answer.status, 200, name)
            XCTAssertEqual(answer.body.count, size, name)
            XCTAssertEqual(answer.headers["Accept-Ranges"], name == "noranges" ? "none" : "bytes")
            try s.faultsOff()
        }
        try s.fault("wronglength", ["by": "500"])
        XCTAssertThrowsError(try s.get(key), "fewer bytes than said")
        try s.faultsOff()
        try s.fault("wronglength", ["by": "-500"])
        XCTAssertEqual(try s.get(key).body.count, size - 500)
        // A closed range that ends before the end is whole; only the total is wrong.
        let file = try Data(contentsOf: PlexStandIn.repository.appendingPathComponent("Fixtures/pattern-h264-aac.mkv"))
        for by in [-500, 500] {
            try s.faultsOff()
            try s.fault("wronglength", ["by": "\(by)"])
            for range in [0...1, 5...9] {
                let answer = try s.get(key, headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound)"])
                XCTAssertEqual(answer.status, 206)
                XCTAssertEqual(answer.headers["Content-Range"], "bytes \(range.lowerBound)-\(range.upperBound)/\(size + by)")
                XCTAssertEqual(answer.body, file.subdata(in: range.lowerBound..<range.upperBound + 1))
            }
            if by > 0 { XCTAssertThrowsError(try s.get(key, headers: ["Range": "bytes=\(size - 10)-"]), "the end does not come") }
        }
        try s.faultsOff()
        try s.fault("short", ["at": "5000"])
        XCTAssertThrowsError(try s.get(key), "the file ends early")
        XCTAssertEqual(try s.get(key, headers: ["Range": "bytes=0-999"]).body.count, 1000, "what is before the end is fine")
        XCTAssertThrowsError(try s.get(key, headers: ["Range": "bytes=6000-6999"], seconds: 5))
    }

    func testPagingFaults() throws {
        let s = try start()
        try s.fault("paging", ["mode": "nototal"])
        XCTAssertNil(total(try s.page(films)))
        try s.faultsOff()
        try s.fault("paging", ["mode": "wrongtotal", "by": "5"])
        XCTAssertEqual(total(try s.page(films)), 20_005)
        try s.faultsOff()
        try s.fault("paging", ["mode": "samepage"])
        XCTAssertEqual(keys(try s.page(films, start: 0)), keys(try s.page(films, start: 240)))
        try s.faultsOff()
        try s.fault("paging", ["mode": "ignored"])
        XCTAssertEqual(try s.page("/library/sections/2/all", start: 100, size: 10).items.count, 400)
    }

    func testPictureFaults() throws {
        let s = try start()
        let path = "/library/metadata/100000/thumb/1"
        func ask(_ kind: String) throws -> PlexStandIn.Answer {
            try s.faultsOff()
            try s.fault("picture", ["kind": kind])
            return try s.get(path)
        }
        XCTAssertEqual(try ask("empty").body.count, 0)
        XCTAssertGreaterThan(try ask("huge").body.count, 10_000_000)
        XCTAssertTrue(String(decoding: try ask("html").body, as: UTF8.self).hasPrefix("<!doctype html>"))
        let giant = try ask("giant")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(giant.body as CFData, nil))
        let size = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(size[kCGImagePropertyPixelWidth] as? Int, 20_000)
        XCTAssertEqual(size[kCGImagePropertyPixelHeight] as? Int, 20_000)
        XCTAssertLessThan(giant.body.count, 1_000_000)
    }

    func testHostileData() throws {
        let s = try start()
        func page(_ kind: String) throws -> PlexStandIn.Answer {
            try s.faultsOff()
            try s.fault("hostile", ["kind": kind])
            return try s.page(films, size: 10)
        }
        let healthy = keys(try s.page(films, size: 1))
        let ids = keys(try page("ids"))
        XCTAssertEqual(ids.first, healthy.first, "the first title stays good")
        for bad in ["../", "://", "?", "%00"] { XCTAssertTrue(ids.contains { $0.contains(bad) }, bad) }
        let titles = try page("titles").items.compactMap { $0["title"] as? String }
        XCTAssertTrue(titles.contains { $0.count >= 100_000 })
        XCTAssertTrue(titles.contains { $0.contains("\n") && $0.contains("\u{202e}") })
        XCTAssertTrue(String(decoding: try page("nesting").body, as: UTF8.self).contains(String(repeating: "[", count: 10_000)))
        XCTAssertTrue(String(decoding: try page("numbers").body, as: UTF8.self).contains("1e999"))
        let strayed = try XCTUnwrap(page("key").items.dropFirst().first?["key"] as? String)
        XCTAssertTrue(strayed.hasPrefix("http://localhost:"), "another host, still this Mac")
        XCTAssertEqual(try s.counts().trap, 0)
        // A client that follows is seen, with what it took along.
        try s.faultsOff()
        _ = try s.send(URLRequest(url: try XCTUnwrap(URL(string: strayed + "?X-Plex-Token=x"))))
        try s.fault("hostile", ["kind": "redirect", "next": "1"])
        XCTAssertEqual(try s.page(films, size: 1).status, 200, "URLSession follows by itself")
        let counts = try s.counts()
        XCTAssertEqual(counts.trap, 2)
        XCTAssertGreaterThanOrEqual(counts.trapWithToken, 1)
    }

    func testAStrangerAtTheAddress() throws {
        let s = try start()
        try s.fault("stranger")
        XCTAssertNotEqual(try s.get("/identity").container["machineIdentifier"] as? String, s.machineIdentifier)
    }

    // MARK: Counts

    func testCountsRequestsAtOnceAndSilence() throws {
        let s = try start()
        try s.fault("slow", ["delay": "400"])
        let group = DispatchGroup()
        for _ in 0..<6 {
            DispatchQueue.global().async(group: group) { _ = try? s.get("/identity", headers: ["X-Mark": "six"]) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        try s.faultsOff()
        var counts = try s.counts()
        XCTAssertEqual(counts.peakAtOnce, 6)
        XCTAssertEqual(counts.atOnce, 0)
        XCTAssertEqual(counts.total, 6)
        XCTAssertEqual(counts.kinds["identity"], 6)
        let seen = try s.requests(last: 6)
        XCTAssertEqual(seen.map(\.path), Array(repeating: "/identity", count: 6))
        XCTAssertEqual(seen.first?.headers.first { $0.key.lowercased() == "x-mark" }?.value, "six")
        usleep(500_000)
        counts = try s.counts()
        XCTAssertEqual(counts.total, 6, "asking for the counts is not counted")
        XCTAssertGreaterThan(try XCTUnwrap(counts.idle), 0.45)
        try s.reset()
        XCTAssertEqual(try s.counts().total, 0)
        // One after another is never two at once, however quickly the next one follows.
        for _ in 0..<200 { XCTAssertEqual(try s.get("/identity").status, 200) }
        XCTAssertEqual(try s.counts().peakAtOnce, 1)
    }

    /// What the README says about proving a limit.
    func testThePeakIsExactWithADelay() throws {
        let s = try start()
        try s.fault("slow", ["delay": "20"])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 9
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let group = DispatchGroup()
        for client in 0..<9 {
            DispatchQueue.global().async(group: group) {
                for n in 0..<12 { _ = try? s.send(s.request("/library/metadata/\(100_000 + client * 12 + n)/thumb/1"), through: session) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(try s.counts().peakAtOnce, 9)
    }

    // MARK: TLS

    func testTLSWithTheWholeChainAndWithoutItsMiddleLink() throws {
        for (mode, aloneIsEnough) in [("full", true), ("missing-link", false)] {
            var options = PlexStandIn.Options()
            options.tls = mode
            let s = try start(options)
            XCTAssertEqual(s.server.scheme, "https")
            let root = try certificate(try XCTUnwrap(s.certificates["root"]))
            let link = try certificate(try XCTUnwrap(s.certificates["link"]))
            XCTAssertEqual(trusts(s, root: root, extra: []), aloneIsEnough, mode)
            XCTAssertTrue(trusts(s, root: root, extra: [link]), "\(mode), with the link at hand")
            XCTAssertThrowsError(try s.get("/identity", seconds: 5), "no Mac trusts this root by itself")
        }
    }

    private func certificate(_ file: URL) throws -> SecCertificate {
        let text = try String(contentsOf: file, encoding: .utf8)
        let body = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").last?.components(separatedBy: "-----END").first ?? ""
        let data = try XCTUnwrap(Data(base64Encoded: body, options: .ignoreUnknownCharacters))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
    }

    private func trusts(_ s: PlexStandIn, root: SecCertificate, extra: [SecCertificate]) -> Bool {
        final class Judge: NSObject, URLSessionDelegate {
            let root: SecCertificate, extra: [SecCertificate]
            init(root: SecCertificate, extra: [SecCertificate]) { self.root = root; self.extra = extra }
            func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                guard let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
                var chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
                chain += extra
                var fresh: SecTrust?
                SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, challenge.protectionSpace.host as CFString), &fresh)
                guard let fresh else { return completionHandler(.cancelAuthenticationChallenge, nil) }
                SecTrustSetAnchorCertificates(fresh, [root] as CFArray)
                SecTrustSetNetworkFetchAllowed(fresh, false)
                SecTrustEvaluateWithError(fresh, nil)
                    ? completionHandler(.useCredential, URLCredential(trust: trust)) : completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: Judge(root: root, extra: extra), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return (try? s.send(s.request("/identity"), seconds: 10, through: session))?.status == 200
    }

    // MARK: Its own end

    func testItEndsWhenItsParentIsGoneAndAfterItsTimeLimit() throws {
        let python = try XCTUnwrap(PlexStandIn.python)
        // A shell starts it and leaves; the stand-in must notice. The shell prints its process number.
        for extra in ["", "--parent $$"] {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "\"$0\" -I \"$1\" --seconds 60 \(extra) >/dev/null 2>&1 & echo $!; sleep 1", python, PlexStandIn.script.path]
            let pipe = Pipe()
            shell.standardOutput = pipe
            try shell.run()
            let number = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            let child = try XCTUnwrap(pid_t(number.trimmingCharacters(in: .whitespacesAndNewlines)))
            XCTAssertEqual(kill(child, 0), 0, "it runs while its parent does")
            shell.waitUntilExit()
            XCTAssertTrue(gone(child, within: 10), "left behind \(extra)")
        }
        var options = PlexStandIn.Options()
        options.seconds = 1
        let s = try start(options)
        usleep(2_500_000)
        XCTAssertThrowsError(try s.get("/identity", seconds: 3))
    }

    private func gone(_ process: pid_t, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if kill(process, 0) != 0 { return true }
            usleep(50_000)
        }
        return false
    }

    // MARK: Speed (generous limits: the machine may be busy)

    func testTheFirstPageAndPicturesAreFast() throws {
        var began = Date()
        let s = try start()
        let startUp = Date().timeIntervalSince(began)
        began = Date()
        XCTAssertEqual(try s.page(films).items.count, 120)
        let first = Date().timeIntervalSince(began)
        XCTAssertLessThan(first, 0.5)
        let group = DispatchGroup(), lock = NSLock(), slots = DispatchSemaphore(value: 6)
        var good = 0
        began = Date()
        for n in 0..<200 {
            XCTAssertEqual(slots.wait(timeout: .now() + 30), .success)
            DispatchQueue.global().async(group: group) {
                let answer = try? s.get("/library/metadata/\(100_000 + n)/thumb/1")
                lock.lock()
                if answer?.status == 200 { good += 1 }
                lock.unlock()
                slots.signal()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        let pictures = Date().timeIntervalSince(began)
        print(String(format: "stand-in: ready %.0f ms, first page %.1f ms, 200 pictures %.0f ms", startUp * 1000, first * 1000, pictures * 1000))
        XCTAssertEqual(good, 200)
        XCTAssertLessThan(pictures, 5)
    }

    // MARK: Helpers

    private func partKey(_ s: PlexStandIn, _ id: String) throws -> String {
        let item = try XCTUnwrap(s.get("/library/metadata/" + id).items.first)
        let part = ((item["Media"] as? [[String: Any]])?.first?["Part"] as? [[String: Any]])?.first
        return try XCTUnwrap(part?["key"] as? String)
    }

    private func picture(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}
