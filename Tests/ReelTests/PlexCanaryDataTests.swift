import XCTest
@testable import Reel

/// A marked token, a server name and an address are planted; after browsing none of them is in any file or file name.
final class PlexCanaryDataTests: XCTestCase {
    func testNothingKeptOnDiskSaysWhoOrWhere() async throws {
        let mark = "CANARY\(Int.random(in: 100_000...999_999))"
        let token = "STAND-IN-TOKEN-" + mark, host = "canary-host-\(mark).invalid", name = "Canary Server \(mark)"
        let world = PXData.World((0..<300).map { PXData.item($0) }), picture = PlexPicturesTests.png(76, 114)
        let transport = PXNetStub { request, _ in
            let url = request.url!
            if url.path == "/photo/:/transcode" { return .json(String(decoding: picture, as: UTF8.self)) }
            let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
            if url.path == "/hubs/continueWatching" { return .json(#"{"MediaContainer":{"Hub":[{"Metadata":[{"ratingKey":"1","title":"A"}]}]}}"#) }
            let answer = world.answer((url.path, query, request.value(forHTTPHeaderField: "X-Plex-Container-Start").flatMap(Int.init),
                                       request.value(forHTTPHeaderField: "X-Plex-Container-Size").flatMap(Int.init)))
            return .json(String(decoding: answer, as: UTF8.self))
        }
        let secrets = PXNet.secrets(account: "STAND-IN-TOKEN-" + mark + "A", server: token)
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://\(host):1", .home, address: host)), transport: transport, secrets: secrets)
        let disk = PXData.disk(self), queries = PlexQueries(client: client, disk: disk)
        let libraries = try await queries.libraries()
        let library = try XCTUnwrap(libraries.first)
        _ = try await queries.started(limit: 5)
        _ = try await queries.newest(in: library, limit: 5)
        let store = PlexTitleStore(library: library, client: client, disk: disk)
        try await store.loadAgain()
        await store.set(.yes, place: 0, of: [PlexItemID("1")!])
        // (The stub's answers are text, so the picture does not arrive whole; a real one is written beside it.)
        disk.write(picture, PXNet.key, PlexDisk.name([PXNet.key.raw, "/p", "1x1"]), .picture, generation: disk.generation(PXNet.key))
        XCTAssertGreaterThan(transport.requests.count, 4)
        let seen = (libraries: await queries.seenLibraries(), started: await queries.seenStarted(), newest: await queries.seenNewest(in: library))
        XCTAssertEqual(seen.libraries, libraries, "the last pages are there again")
        XCTAssertEqual(seen.started?.first?.title.title, "A")
        XCTAssertEqual(seen.newest?.count, 5)

        let paths = try FileManager.default.subpathsOfDirectory(atPath: disk.root.path)
        XCTAssertGreaterThan(paths.count, 5)
        for path in paths {
            let file = disk.root.appendingPathComponent(path)
            for secret in [token, mark, host, "canary-host", "Canary Server", name, "STAND-IN", "stand-in-machine"] {
                XCTAssertFalse(path.contains(secret), path)
                if let data = try? Data(contentsOf: file) { XCTAssertNil(data.range(of: Data(secret.utf8)), "\(secret) in \(path)") }
            }
            let mode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(mode.map { $0 & 0o077 }, 0, path)
        }
        PlexData.forget(PXNet.key, disk: disk)
        XCTAssertEqual(disk.bytes(.titles) + disk.bytes(.picture) + disk.bytes(.page), 0)
    }
}
