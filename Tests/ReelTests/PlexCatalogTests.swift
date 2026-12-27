import XCTest
@testable import Reel

/// A store that is slow when told to be, and counts.
private actor PXListStore: PlexLiveStore {
    var titles: [PlexTitle]
    var failure: PlexError?
    var delays: [PlexSort: Double] = [:]
    private(set) var seenCalls: [[PlexItemID]] = []
    private(set) var begun: [PlexSort] = []
    private var listeners: [AsyncStream<Void>.Continuation] = []

    init(_ titles: [PlexTitle], failure: PlexError? = nil) { self.titles = titles; self.failure = failure }

    func slow(_ sort: PlexSort, _ seconds: Double) { delays[sort] = seconds }
    func change(_ new: [PlexTitle], failure: PlexError? = nil) { titles = new; self.failure = failure; for one in listeners { one.yield() } }

    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement {
        begun.append(sort)
        if let seconds = delays[sort] { try? await Task.sleep(for: .seconds(seconds)) }
        let sorted = sort == .year ? titles.sorted { $0.year > $1.year } : titles
        return PlexArrangement(titles: sorted, keys: sorted.map { PlexArrangement.folded($0.title) })
    }

    func changes() async -> AsyncStream<Void> { AsyncStream { listeners.append($0) } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
    func check() async {}
    func seen(_ items: [PlexItemID]) async { seenCalls.append(items) }
    func taken(_ watched: PlexWatched, of items: [PlexItemID]) async {}
    func takeBack(_ watched: PlexWatched, of items: [PlexItemID]) async {}
    func trouble() async -> PlexError? { failure }
}

/// One finished arrangement, the same each time: what is measured is what the catalog does with it.
private struct PXReadyStore: PlexTitleStoring {
    let made: PlexArrangement
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement { made }
    func changes() async -> AsyncStream<Void> { AsyncStream { _ in } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
}

final class PlexCatalogTests: XCTestCase {
    @MainActor private func wait(_ yes: () -> Bool) async {
        for _ in 0..<500 where !yes() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(yes())
    }

    private let films = (0..<20_000).map(PlexSample.film)

    @MainActor func testTwentyThousandAreNarrowedAwayFromTheMainThread() async {
        let catalog = PlexCatalog(store: PXListStore(films))
        catalog.arrange(.title, show: .everything)
        await wait { catalog.count == 20_000 }
        let version = catalog.version
        catalog.narrow("HÁRBOR")
        XCTAssertEqual(catalog.count, 20_000, "nothing is filtered before the call returns")
        XCTAssertEqual(catalog.version, version)
        await wait { catalog.version > version }
        XCTAssertEqual(catalog.count, 2_000)
        XCTAssertTrue(catalog.title(at: 0)!.title.contains("Harbor"))
        XCTAssertNil(catalog.title(at: 2_000))
        catalog.narrow("")
        await wait { catalog.count == 20_000 }
    }

    /// (Twenty times as many as there are, so that the time it would take is far longer than what a busy Mac takes from the main thread.)
    @MainActor func testTheMainThreadStandsFreeWhileTitlesAreNarrowed() async {
        let many = (0..<20).flatMap { _ in films }
        let made = PlexArrangement(titles: many, keys: many.map { PlexArrangement.folded($0.title) })
        let work = await PXData.seconds { _ = made.keys.indices.filter { made.keys[$0].contains("harbor") } }
        let catalog = PlexCatalog(store: PXReadyStore(made: made))
        catalog.arrange(.title, show: .everything)
        await wait { catalog.count == 400_000 }
        let longest = await PXData.Watch.best {
            catalog.narrow("harbor")
            await self.wait { catalog.count == 40_000 }
            catalog.narrow("")
            await self.wait { catalog.count == 400_000 }
        }
        print("PX-DATA narrowing 400,000 takes \(work) s, the main thread stood still for \(longest) s at most")
        XCTAssertLessThan(longest, work / 3)
    }

    /// From the file to each order on the wall.
    @MainActor func testTheMainThreadStandsFreeWhileTitlesAreReadAndOrdered() async {
        let disk = PXData.disk(self), server = PXData(), titles = films
        let name = PlexDisk.name([server.server.raw, "1"])
        await Task.detached { _ = disk.write(PlexTitleFile.data(.init(changedAt: 1, titles: titles), owner: name), server.server, name, .titles, generation: 0) }.value
        let work = await PXData.seconds { _ = titles.sorted(by: PlexTitleStore.isBefore) }
        let longest = await PXData.Watch.best {
            let catalog = PlexCatalog(store: PlexTitleStore(library: PXData.library(), client: server, disk: disk))
            for sort in PlexSort.allCases {
                let version = catalog.version
                catalog.arrange(sort, show: .everything)
                await self.wait { catalog.version > version }
            }
            XCTAssertEqual(catalog.count, 20_000)
        }
        print("PX-DATA ordering 20,000 takes \(work) s, the main thread stood still for \(longest) s at most")
        XCTAssertLessThan(longest, work / 3)
        XCTAssertEqual(disk.onMainThread, 0)
        XCTAssertEqual(server.asked.count, 0)
    }

    @MainActor func testAnOlderAnswerNeverReplacesANewerWish() async {
        let store = PXListStore(Array(films.prefix(100)))
        await store.slow(.added, 0.2)
        let catalog = PlexCatalog(store: store)
        catalog.arrange(.added, show: .everything)
        // (The older one is being made already.)
        for _ in 0..<500 { if await store.begun == [.added] { break }; try? await Task.sleep(for: .milliseconds(2)) }
        catalog.arrange(.year, show: .everything)
        await wait { catalog.version > 0 }
        XCTAssertEqual(catalog.sort, .year)
        XCTAssertEqual(catalog.title(at: 0)?.year, films.prefix(100).map(\.year).max())
        XCTAssertEqual(catalog.version, 1)
        let begun = await store.begun
        XCTAssertEqual(begun, [.added, .year])
    }

    @MainActor func testNewTitlesAreShownByThemselvesAndAFailureWithNothingIsNoEmptyLibrary() async {
        let store = PXListStore([], failure: .noNetwork)
        let catalog = PlexCatalog(store: store)
        catalog.arrange(.title, show: .everything)
        await wait { catalog.failure == .noNetwork }
        XCTAssertEqual(catalog.version, 0, "the wall says nothing about an empty library")
        await store.change(Array(films.prefix(5)))
        await wait { catalog.count == 5 }
        XCTAssertNil(catalog.failure)
    }

    @MainActor func testAMarkSetByHandIsOnTheWallAtOnce() async throws {
        let server = PXData.server(PXData.World((0..<5).map { PXData.item($0) }))
        let catalog = PlexCatalog(store: PlexTitleStore(library: PXData.library(), client: server, disk: PXData.disk(self)))
        catalog.arrange(.title, show: .unwatched)
        await wait { catalog.count == 5 }
        catalog.set(.yes, place: 0, of: [PlexItemID("2")!])
        await wait { catalog.count == 4 }
    }

    @MainActor func testWhatIsSeenIsReportedOnceAndNotWhileItMoves() async {
        let store = PXListStore(Array(films.prefix(300)))
        let catalog = PlexCatalog(store: store)
        catalog.arrange(.title, show: .everything)
        await wait { catalog.count == 300 }
        catalog.wants(0..<40, velocity: 5)
        catalog.wants(0..<40, velocity: 0)
        catalog.wants(0..<40, velocity: 0)
        catalog.wants(20..<60, velocity: 0)
        for _ in 0..<500 {
            if await store.seenCalls.count == 2 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let calls = await store.seenCalls.map(\.count).sorted()
        XCTAssertEqual(calls, [20, 40])
    }
}
