import XCTest
@testable import Reel

final class ContinueWatchingRuleTests: XCTestCase {
    private func url(_ n: Int) -> URL { URL(fileURLWithPath: "/videos/Clip \(n).mkv") }

    private func items(_ points: [(Int, Double, Double)], exists: Bool = true, hidden: Bool = false, limit: Int = 8) -> [ContinueWatchingItem] {
        let lengths = Dictionary(uniqueKeysWithValues: points.map { (url($0.0), $0.2) })
        return ContinueWatching.items(points: points.map { (url($0.0), $0.1) }, duration: { lengths[$0] }, exists: { _ in exists }, hidden: { _, _ in hidden }, limit: limit)
    }

    func testOnlyVideosBetweenTwoAndNinetyFivePercentCount() {
        let result = items([(1, 1, 100), (2, 2, 100), (3, 50, 100), (4, 95, 100), (5, 96, 100)])
        XCTAssertEqual(result.map(\.url), [url(2), url(3), url(4)])
    }

    func testAtMostEightCardsKeepingTheNewestFirst() {
        let result = items((1...12).map { ($0, 30, 100) })
        XCTAssertEqual(result.count, 8)
        XCTAssertEqual(result.first?.url, url(1))
    }

    func testMissingFilesAndRemovedCardsAreLeftOut() {
        XCTAssertTrue(items([(1, 30, 100)], exists: false).isEmpty)
        XCTAssertTrue(items([(1, 30, 100)], hidden: true).isEmpty)
    }

    func testAPointWithoutKnownLengthWaitsAndStreamsNeverShow() {
        let none = ContinueWatching.items(points: [(url(1), 30)], duration: { _ in nil }, exists: { _ in true }, hidden: { _, _ in false })
        XCTAssertTrue(none.isEmpty)
        let stream = ContinueWatching.items(points: [(URL(string: "https://example.com/a.m3u8")!, 30)], duration: { _ in 100 }, exists: { _ in true }, hidden: { _, _ in false })
        XCTAssertTrue(stream.isEmpty)
    }

    func testTimeLeftWording() {
        XCTAssertEqual(ContinueWatching.remainingText(32 * 60), "32 min left")
        XCTAssertEqual(ContinueWatching.remainingText(65 * 60), "1 h 5 min left")
        XCTAssertEqual(ContinueWatching.remainingText(2 * 3600), "2 h left")
        XCTAssertEqual(ContinueWatching.remainingText(10), "Less than a minute left")
    }

    func testCacheNamesNeverContainTheFileNameAndFollowThePosition() {
        let a = ContinueWatching.cacheName(for: url(1), position: 100)
        XCTAssertFalse(a.contains("Clip"))
        XCTAssertTrue(a.hasSuffix(".jpg"))
        XCTAssertEqual(a, ContinueWatching.cacheName(for: url(1), position: 104))
        XCTAssertNotEqual(a, ContinueWatching.cacheName(for: url(1), position: 400))
        XCTAssertNotEqual(a, ContinueWatching.cacheName(for: url(2), position: 100))
    }
}

@MainActor
final class ContinueWatchingStoreTests: XCTestCase {
    private var dir: URL!
    private var prefs: Preferences!

    override func setUp() {
        super.setUp()
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-cwtest-\(UUID().uuidString)", isDirectory: true)
        prefs = Preferences(defaults: MemoryDefaults())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func store() -> ContinueWatchingStore {
        ContinueWatchingStore(preferences: prefs, thumbnails: ContinueWatchingThumbnails(directory: dir), fileExists: { _ in true })
    }

    private func point(_ name: String, _ position: Double, _ length: Double) -> URL {
        let url = URL(fileURLWithPath: "/videos/\(name).mkv")
        prefs.savePosition(position, for: url, duration: length)
        return url
    }

    func testListsResumePointsAndFollowsBothSwitches() async {
        _ = point("One", 600, 3000)
        let s = store()
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1)
        prefs.showContinueWatching = false
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty, "its own switch hides it")
        prefs.showContinueWatching = true
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1)
        prefs.resumePlayback = false
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty, "no resume points are used while resuming is off")
    }

    func testRemoveHidesTheCardButKeepsTheResumePointUntilWatchingMoves() async {
        let url = point("One", 600, 3000)
        let s = store()
        await s.refreshAndWait()
        s.remove(s.items[0])
        XCTAssertTrue(s.items.isEmpty)
        XCTAssertEqual(prefs.savedPosition(for: url), 600)
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty, "still hidden after a refresh")
        prefs.savePosition(900, for: url, duration: 3000)
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1, "watching more brings it back")
    }

    func testStartFromBeginningForgetsThePoint() async {
        let url = point("One", 600, 3000)
        let s = store()
        await s.refreshAndWait()
        s.forgetPosition(of: s.items[0])
        XCTAssertNil(prefs.savedPosition(for: url))
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty)
    }

    func testFinishedAndBarelyStartedPointsDoNotShow() async {
        _ = point("Done", 2900, 3000)
        _ = point("Barely", 20, 3000)
        let s = store()
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty)
    }

    func testPicturesAreMadeOffTheMainThreadSavedUnderHashedNamesAndReused() async throws {
        let video = try Fixtures.make("cw-clip.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let info = try MediaProbe.probe(video)
        prefs.savePosition(info.duration * 0.4, for: video, duration: info.duration)
        let s = store()
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1)
        XCTAssertNil(s.picture(for: s.items[0]), "a placeholder until the picture exists")
        for _ in 0..<150 where s.picture(for: s.items[0]) == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotNil(s.picture(for: s.items[0]))
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertFalse(files[0].contains("cw-clip"), "the cache never carries the file name")
        let thumbs = ContinueWatchingThumbnails(directory: dir)
        XCTAssertNotNil(thumbs.cached(for: s.items[0]), "the next launch reads it from disk")
        s.stop()
    }

    func testOldResumePointsGetTheirLengthFromTheFile() async throws {
        let video = try Fixtures.make("cw-clip.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        prefs.savePosition(8, for: video)   // saved before lengths were kept
        let s = store()
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty)
        for _ in 0..<100 where s.items.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotNil(prefs.savedDuration(for: video))
        s.stop()
    }

    func testPreferenceDefaultsOn() async {
        XCTAssertTrue(prefs.showContinueWatching)
    }
}

// MARK: - Round 23: files that do not answer

@MainActor
final class BugHunt23ContinueWatchingTests: XCTestCase {
    private var prefs: Preferences!
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cw23-\(UUID().uuidString)", isDirectory: true)
        prefs = Preferences(defaults: MemoryDefaults())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func store(timeout: TimeInterval = 0.5, exists: @escaping @Sendable (URL) -> Bool) -> ContinueWatchingStore {
        ContinueWatchingStore(preferences: prefs, thumbnails: ContinueWatchingThumbnails(directory: dir), checkTimeout: timeout, fileExists: exists)
    }

    @discardableResult
    private func point(_ path: String, _ position: Double = 600, _ length: Double = 3000) -> URL {
        let url = URL(fileURLWithPath: path)
        prefs.savePosition(position, for: url, duration: length)
        return url
    }

    /// A network volume that stopped answering: the call that looks for the file never returns in time. The refresh itself comes back at once
    /// (the main thread is not in the file system), the cards that do answer show after the wait, and the silent one is not among them.
    func testAFileOnAVolumeThatDoesNotAnswerNeitherHangsTheRefreshNorShows() async {
        point("/Volumes/Dead/Stuck.mkv")
        point("/videos/Fine.mkv")
        let s = store(timeout: 0.5) { url in
            if url.path.hasPrefix("/Volumes/Dead") { Thread.sleep(forTimeInterval: 30) }
            return true
        }
        let started = Date()
        s.refresh()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1, "refresh returns at once")
        await s.refreshAndWait()
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "the cards are there after the wait, not after the volume answers")
        XCTAssertEqual(s.items.map(\.url.lastPathComponent), ["Fine.mkv"])
        s.stop()
    }

    /// A file that exists but cannot be opened for its length (damaged, not a video) with a resume point that never got a length: it is tried once.
    func testAFileThatCannotBeProbedIsTriedOnceNotForever() async throws {
        let junk = Fixtures.dir.appendingPathComponent("cw23-junk.mkv")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 2000).write(to: junk)
        prefs.savePosition(30, for: junk)
        let s = store { _ in true }
        await s.refreshAndWait()
        try await Task.sleep(for: .seconds(2))
        let first = s.probeCount
        XCTAssertEqual(first, 1)
        for _ in 0..<3 { await s.refreshAndWait(); try await Task.sleep(for: .milliseconds(500)) }
        XCTAssertEqual(s.probeCount, first, "the same unreadable file is not probed again by later refreshes")
        s.stop()
    }

    /// The same file through a link is one card; two files with the same name in different folders are two.
    func testALinkToTheSameFileIsOneCardAndSameNamesInTwoFoldersAreTwo() async throws {
        let base = Fixtures.dir.appendingPathComponent("cw23-links", isDirectory: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("b"), withIntermediateDirectories: true)
        let real = base.appendingPathComponent("a/Same.mkv")
        try Data([1]).write(to: real)
        let other = base.appendingPathComponent("b/Same.mkv")
        try Data([2]).write(to: other)
        let link = base.appendingPathComponent("link.mkv")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        point(link.path, 700)
        point(real.path, 600)
        point(other.path, 500)
        let s = store { FileManager.default.fileExists(atPath: $0.path) }
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 2, "link and target are one video; the other folder's file is another")
        XCTAssertFalse(s.items.contains { $0.url.lastPathComponent == "link.mkv" }, "the older path to the same file is dropped")
        s.stop()
    }

    /// More than eight candidates: the newest eight that still exist, newest first, even when some of the newest are gone.
    func testMoreThanEightCandidatesKeepTheNewestEightThatExist() async {
        for i in 0..<15 { point("/videos/v\(i).mkv", 600 + Double(i)) }
        let s = store { $0.lastPathComponent != "v14.mkv" && $0.lastPathComponent != "v13.mkv" }
        await s.refreshAndWait()
        XCTAssertEqual(s.items.map(\.url.lastPathComponent), (5...12).reversed().map { "v\($0).mkv" })
        s.stop()
    }

    /// Zero cards and one card; the section follows the switches while the store lives.
    func testZeroOneAndTheSwitchToggling() async {
        let s = store { _ in true }
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty)
        point("/videos/Only.mkv")
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1)
        prefs.showContinueWatching = false
        await s.refreshAndWait()
        XCTAssertTrue(s.items.isEmpty)
        prefs.showContinueWatching = true
        await s.refreshAndWait()
        XCTAssertEqual(s.items.count, 1)
    }

    /// A damaged, empty or unwritable picture cache is only a missing picture; the picture of a file that is gone is removed.
    func testACorruptEmptyOrUnwritableCacheNeverBreaksACard() async throws {
        let video = try Fixtures.make("cw-clip.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let info = try MediaProbe.probe(video)
        prefs.savePosition(info.duration * 0.4, for: video, duration: info.duration)
        let s = store { FileManager.default.fileExists(atPath: $0.path) }
        await s.refreshAndWait()
        let item = try XCTUnwrap(s.items.first)
        let thumbs = ContinueWatchingThumbnails(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for contents in [Data(), Data(repeating: 0xFF, count: 5000)] {
            try contents.write(to: thumbs.fileURL(for: item))
            XCTAssertNil(thumbs.cached(for: item), "a damaged file is no picture")
            let made = await thumbs.image(for: item)
            XCTAssertNotNil(made, "the picture is made again over it")
            XCTAssertNotNil(thumbs.cached(for: item))
        }
        // Unwritable folder: still a picture, nothing thrown.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: thumbs.fileURL(for: item))
        let again = await thumbs.image(for: item)
        XCTAssertNotNil(again)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        thumbs.remove(for: item)
        XCTAssertNil(thumbs.cached(for: item))
        s.stop()
    }

    /// Cache size stays bounded: 150 pictures written, at most the limit remain.
    func testTheCacheKeepsAtMostEightyPictures() async throws {
        let video = try Fixtures.make("cw-clip.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let info = try MediaProbe.probe(video)
        let thumbs = ContinueWatchingThumbnails(directory: dir)
        for i in 0..<90 {
            let item = ContinueWatchingItem(url: video, position: 2 + Double(i) * 10 + 0.5, duration: max(info.duration, 1000))
            _ = await thumbs.image(for: item)
        }
        let count = (try FileManager.default.contentsOfDirectory(atPath: dir.path)).count
        XCTAssertLessThanOrEqual(count, ContinueWatchingThumbnails.fileLimit)
    }

    /// Open Recent and the welcome list: a file on another volume that never answers does not hold the call up.
    func testRecentsOnAVolumeThatDoesNotAnswerDoNotBlock() async {
        let dead = URL(fileURLWithPath: "/Volumes/Dead/Stuck.mkv")
        let recents = RecentFiles(stored: [dead, URL(fileURLWithPath: "/videos/Fine.mkv")]) { url in
            if url.path.hasPrefix("/Volumes/Dead") { Thread.sleep(forTimeInterval: 30) }
            return true
        }
        let started = Date()
        _ = recents.existingURLs
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "listing never waits for a volume")
        recents.verifyRemote(timeout: 0.4)
        try? await Task.sleep(for: .seconds(1))
        XCTAssertEqual(recents.existingURLs.map(\.lastPathComponent), ["Fine.mkv"], "after the check the silent one is hidden")
    }
}
