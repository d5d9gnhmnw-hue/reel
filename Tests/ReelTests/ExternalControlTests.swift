import AppKit
import AppIntents
import XCTest
@testable import Reel

// Lane U: the layer Shortcuts, AppleScript and reel:// links share. These tests drive ExternalControl and the intents' perform() directly, with a real
// player on a generated fixture; the Shortcuts app itself and Siri are not involved (only compiled).

@MainActor
class ExternalControlTestCase: XCTestCase {
    var control: ExternalControl!
    private var savedFront: (() -> PlayerModel?)!
    private var savedOpen: (([URL]) -> Void)!

    override func setUp() async throws {
        control = ExternalControl()
        // A refused link says why in the front window: one of the test's own, so that no real window is opened for it.
        let front = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        control.frontModel = { front }
        // The intents use the shared instance; point it at test windows and put it back afterwards.
        savedFront = ExternalControl.shared.frontModel
        savedOpen = ExternalControl.shared.openTargets
        ExternalControl.shared.resetCounts()
    }

    override func tearDown() async throws {
        ExternalControl.shared.frontModel = savedFront
        ExternalControl.shared.openTargets = savedOpen
        ExternalControl.shared.resetCounts()
    }

    func readyModel(_ name: String = "ext-control.mkv", seconds: Double = 20) async throws -> PlayerModel {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(name, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: seconds)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(30)
        while Date() < end, model.status != .ready { try await Task.sleep(for: .milliseconds(50)) }
        if model.status != .ready { model.shutdown() }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        return model
    }

    func aim(_ model: PlayerModel?) {
        control.frontModel = { model }
        ExternalControl.shared.frontModel = { model }
    }
}

// MARK: - Nothing open

final class ExternalControlNothingOpenTests: ExternalControlTestCase {
    func testEveryCommandSaysNothingIsOpen() async {
        aim(nil)
        let all: [ControlOutcome] = [
            control.play(via: .script), control.pause(via: .script), control.playPause(via: .script), control.stop(via: .script),
            control.seek(to: 10, via: .script), control.seek(toText: "1:00", via: .script), control.skip(by: 10, via: .script),
            control.skip(forward: true, via: .script), control.step(forward: true, via: .script),
            control.playlistStep(forward: true, via: .script), control.playlistStep(forward: false, via: .script),
            control.setVolume(percent: 50, via: .script), control.setMuted(true, via: .script), control.setRate(2, via: .script),
            control.setFullScreen(nil, via: .script),
        ]
        for outcome in all { XCTAssertEqual(outcome, .nothingOpen) }
        XCTAssertEqual(ControlOutcome.nothingOpenMessage, "Nothing is open in Reel. Open a video first.")
        XCTAssertNil(control.nowPlaying())
        let (snapshot, file) = await control.takeSnapshot(to: nil, via: .script)
        XCTAssertEqual(snapshot, .nothingOpen)
        XCTAssertNil(file)
        XCTAssertEqual(control.addToPlaylist(["/tmp/a.mkv"], via: .script), .nothingOpen)
    }

    func testAnEmptyWindowCountsAsNothingOpen() {
        let empty = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        aim(empty)
        XCTAssertEqual(control.play(via: .shortcuts), .nothingOpen)
        XCTAssertNil(control.nowPlaying())
    }

    func testEveryIntentThrowsThePlainMessage() async {
        aim(nil)
        let intents: [() async throws -> Void] = [
            { _ = try await PlayPauseIntent().perform() },
            { let i = SeekToTimeIntent(); i.time = "1:00"; _ = try await i.perform() },
            { _ = try await SkipForwardIntent().perform() },
            { _ = try await SkipBackIntent().perform() },
            { _ = try await NextItemIntent().perform() },
            { _ = try await PreviousItemIntent().perform() },
            { let i = SetVolumeIntent(); i.percent = 50; _ = try await i.perform() },
            { let i = SetPlaybackSpeedIntent(); i.speed = 2; _ = try await i.perform() },
            { _ = try await ToggleFullScreenIntent().perform() },
            { _ = try await TakeSnapshotIntent().perform() },
            { _ = try await GetNowPlayingIntent().perform() },
        ]
        for run in intents {
            do { try await run(); XCTFail("an intent with nothing open must throw") } catch let error as ReelIntentError {
                XCTAssertEqual(error.text, ControlOutcome.nothingOpenMessage)
            } catch { XCTFail("wrong error \(error)") }
        }
    }

    func testOpenIntentNeedsSomethingToOpen() async {
        do { _ = try await OpenInReelIntent().perform(); XCTFail("must throw") } catch let error as ReelIntentError {
            XCTAssertTrue(error.text.contains("Choose a file or enter an address"))
        } catch { XCTFail("\(error)") }
    }

    func testCountsAndRefusalsShowInTheStatisticsLine() {
        aim(nil)
        XCTAssertNil(control.statisticsText)
        _ = control.play(via: .shortcuts)
        _ = control.play(via: .script)
        _ = control.play(via: .script)
        XCTAssertEqual(control.statisticsText, "3 commands · 1 Shortcuts, 2 AppleScript · 3 refused")
        XCTAssertEqual(control.lastRefusal, "play: Nothing is open in Reel. Open a video first.")
        XCTAssertFalse(control.lastRefusal?.contains("/") ?? false)
    }

    func testTheShortcutsProviderIsWithinTheLimit() {
        XCTAssertLessThanOrEqual(ReelShortcuts.appShortcuts.count, 10, "the system accepts at most ten App Shortcuts")
        XCTAssertEqual(ReelIntentCatalog.titles.count, 13)
        XCTAssertEqual(Set(ReelIntentCatalog.titles).count, 13)
    }
}

// MARK: - Open requests

final class OpenRequestTests: XCTestCase {
    private func dir() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-open-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.resolvingSymlinksInPath()
    }

    private func touch(_ folder: URL, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data([0]).write(to: url)
        return url
    }

    func testAutomationOpensMediaFilesAndPlaylists() throws {
        let folder = try dir()
        let mkv = try touch(folder, "a.mkv"), list = try touch(folder, "list.m3u")
        for url in [mkv, list] {
            guard case .success(.file(let got)) = OpenRequest.resolve(url.path, policy: .automation) else { return XCTFail("refused \(url.lastPathComponent)") }
            XCTAssertEqual(got.resolvingSymlinksInPath(), url)
        }
        guard case .success(.file) = OpenRequest.resolve(mkv.absoluteString, policy: .automation) else { return XCTFail("file URL refused") }
    }

    /// Hunt finding (Dec 18): `open location "/etc/passwd"` from AppleScript was accepted and handed the system's password file to the demuxer, because a
    /// plain file with an odd name counted as "plausible media". A script has no open panel to choose it with; only known media kinds open.
    func testAutomationRefusesFilesThatAreNotMedia() throws {
        let folder = try dir()
        let odd = try touch(folder, "clip.xyz"), text = try touch(folder, "notes.txt"), none = try touch(folder, "README")
        for path in [odd.path, text.path, none.path, "/etc/passwd", "/etc/hosts", "/System/Library/CoreServices/SystemVersion.plist"] {
            guard case .failure(let why) = OpenRequest.resolve(path, policy: .automation) else { return XCTFail("\(path) must be refused") }
            XCTAssertTrue(why.reason.contains("not a kind of media"), why.reason)
        }
    }

    func testRefusals() throws {
        let folder = try dir()
        let sub = try touch(folder, "a.srt")
        let cases: [(String, String)] = [
            ("", "No file or address"),
            ("   ", "No file or address"),
            (String(repeating: "a", count: 5000), "too long"),
            ("/tmp/a\u{0}.mkv", "characters Reel does not accept"),
            ("/tmp/a\n.mkv", "characters Reel does not accept"),
            ("/nonexistent/\(UUID().uuidString).mkv", "does not exist"),
            (folder.path, "folder"),
            (sub.path, "subtitle file"),
            ("file://otherhost/share/a.mkv", "only files on this Mac"),
            ("javascript:alert(1)", "not a file path"),
            ("ftp2://example.com/a.mkv", "not on Reel's list"),
            ("data:text/plain;base64,AAAA", "not a file path"),
            ("relative/path.mkv", "not a file path"),
        ]
        for (text, fragment) in cases {
            switch OpenRequest.resolve(text, policy: .automation) {
            case .success(let t): XCTFail("\"\(text.prefix(30))\" should be refused, got \(t)")
            case .failure(let why): XCTAssertTrue(why.reason.localizedCaseInsensitiveContains(fragment), "\"\(text.prefix(30))\": \(why.reason)")
            }
        }
    }

    func testAddressesFollowTheNetworkAllowList() {
        guard case .success(.stream(let url)) = OpenRequest.resolve("https://example.com/live.m3u8", policy: .automation) else { return XCTFail() }
        XCTAssertEqual(url.host, "example.com")
        guard case .success(.stream) = OpenRequest.resolve("rtsp://192.168.1.5/cam", policy: .automation) else { return XCTFail() }
        guard case .success(.stream) = OpenRequest.resolve("udp://@239.1.1.1:5004", policy: .automation) else { return XCTFail() }
        // A bare host is the open sheet's convenience; it is the same here.
        guard case .success(.stream(let bare)) = OpenRequest.resolve("example.com/a.mp4", policy: .automation) else { return XCTFail() }
        XCTAssertEqual(bare.scheme, "https")
    }

    func testRefusalTextNeverContainsTheAddressOrToken() {
        let secret = "SUPERSECRETTOKEN123"
        for text in ["gopher://user:\(secret)@example.com/x?token=\(secret)", "javascript://\(secret)", "smb://u:\(secret)@host/share/a.mkv"] {
            for policy in [OpenRequest.Policy.automation, .link] {
                if case .failure(let why) = OpenRequest.resolve(text, policy: policy) {
                    XCTAssertFalse(why.reason.contains(secret), why.reason)
                    XCTAssertFalse(why.reason.contains("example.com"), why.reason)
                }
            }
        }
    }

    // MARK: Links are stricter

    func testLinksOnlyOpenFilesInPlacesTheOwnerChose() throws {
        let home = try dir()
        let movies = home.appendingPathComponent("Movies"); try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        let ssh = home.appendingPathComponent(".ssh"); try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        let library = home.appendingPathComponent("Library/Application Support"); try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let hiddenInMovies = movies.appendingPathComponent(".hidden"); try FileManager.default.createDirectory(at: hiddenInMovies, withIntermediateDirectories: true)
        let ok = try touch(movies, "a.mkv"), inSSH = try touch(ssh, "a.mkv"), inLibrary = try touch(library, "a.mkv"), inHidden = try touch(hiddenInMovies, "a.mkv")
        let elsewhere = try dir(), outside = try touch(elsewhere, "a.mkv")

        guard case .success = OpenRequest.resolve(ok.path, policy: .link, home: home.path) else { return XCTFail("a Movies file must open") }
        for bad in [inSSH, inLibrary, inHidden, outside] {
            guard case .failure(let why) = OpenRequest.resolve(bad.path, policy: .link, home: home.path) else { return XCTFail("\(bad.path) must be refused") }
            XCTAssertFalse(why.reason.contains(bad.lastPathComponent == "a.mkv" ? home.path : "zzz"), "the refusal must not name the folder")
        }
        // A folder the owner opened files from is trusted; its parents are not.
        guard case .success = OpenRequest.resolve(outside.path, policy: .link, home: home.path, extraTrustedFolders: [elsewhere]) else { return XCTFail("recent folder") }
        XCTAssertFalse(OpenRequest.isTrusted(outside, home: home.path, extra: [URL(fileURLWithPath: "/")]), "a root of / must not trust everything")
        XCTAssertFalse(OpenRequest.isTrusted(outside, home: home.path, extra: [URL(fileURLWithPath: "/Users")]))
    }

    func testLinksRefuseNonMediaSystemFilesAndLookalikePaths() throws {
        let home = try dir()
        let movies = home.appendingPathComponent("Movies"); try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        let note = try touch(movies, "notes.txt")
        guard case .failure = OpenRequest.resolve(note.path, policy: .link, home: home.path) else { return XCTFail("a text file is not media") }
        // "Moviesx" must not count as inside "Movies"; a symbolic link out of Movies resolves to where it points.
        let lookalike = home.appendingPathComponent("Moviesx"); try FileManager.default.createDirectory(at: lookalike, withIntermediateDirectories: true)
        let file = try touch(lookalike, "a.mkv")
        guard case .failure = OpenRequest.resolve(file.path, policy: .link, home: home.path) else { return XCTFail("lookalike folder") }
        let target = try touch(try dir(), "t.mkv")
        let linked = movies.appendingPathComponent("linked.mkv")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: target)
        guard case .failure = OpenRequest.resolve(linked.path, policy: .link, home: home.path) else { return XCTFail("a symbolic link out of Movies must be refused") }
        guard case .failure = OpenRequest.resolve("/etc/passwd", policy: .link, home: home.path) else { return XCTFail() }
        guard case .failure = OpenRequest.resolve("/System/Library/CoreServices/SystemVersion.plist", policy: .link, home: home.path) else { return XCTFail() }
    }

    func testLinksOnlyTakeWebAndRtspAddressesWithoutALogin() {
        for good in ["https://example.com/a.mp4", "http://example.com/a.m3u8", "rtsp://cam.local/stream"] {
            guard case .success = OpenRequest.resolve(good, policy: .link) else { return XCTFail(good) }
        }
        for bad in ["ftp://example.com/a.mp4", "udp://@239.1.1.1:5004", "rtmp://example.com/live", "https://user:pw@example.com/a.mp4", "example.com/a.mp4", "mms://example.com/a"] {
            guard case .failure = OpenRequest.resolve(bad, policy: .link) else { return XCTFail("\(bad) must be refused from a link") }
        }
    }
}

// MARK: - With a real video

final class ExternalControlPlayerTests: ExternalControlTestCase {
    func testTransportCommandsMakeTheMenuCalls() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)

        XCTAssertEqual(control.play(via: .shortcuts), .done("Playing."))
        await until { model.isPlaying }
        XCTAssertEqual(control.pause(via: .shortcuts), .done("Paused."))
        await until { !model.isPlaying }
        XCTAssertEqual(control.pause(via: .shortcuts), .done("Paused."), "pausing twice ends paused")

        XCTAssertEqual(control.seek(to: 12, via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, 12, accuracy: 0.01)
        XCTAssertEqual(control.seek(toText: "+3", via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, 15, accuracy: 0.01)
        XCTAssertEqual(control.seek(toText: "0:05", via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, 5, accuracy: 0.01)
        XCTAssertEqual(control.skip(by: -10, via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01, "held to the start")
        let interval = model.preferences.skipInterval
        XCTAssertEqual(control.skip(forward: true, via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, interval, accuracy: 0.01)
        XCTAssertEqual(control.skip(forward: false, via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01)
        XCTAssertEqual(control.stop(via: .shortcuts), .done("Stopped at the start."))
    }

    func testBadTimesAreRefusedWithoutMovingTheVideo() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        _ = control.seek(to: 7, via: .script)
        for text in ["", "abc", "1:99", "9999999999999999999999", "NaN", String(repeating: "9", count: 100)] {
            XCTAssertFalse(control.seek(toText: text, via: .script).succeeded, text)
        }
        for value in [Double.nan, .infinity, -1, 1e12, 100_000] {
            XCTAssertFalse(control.seek(to: value, via: .script).succeeded, "\(value)")
            if !value.isFinite || abs(value) > TimeFormatting.maximumSeconds { XCTAssertFalse(control.skip(by: value, via: .script).succeeded, "\(value)") }
        }
        XCTAssertEqual(model.currentTime, 7, accuracy: 0.01)
    }

    func testVolumeSpeedAndMute() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        XCTAssertEqual(control.setVolume(percent: 40, via: .shortcuts).succeeded, true)
        XCTAssertEqual(model.volume, 0.4, accuracy: 0.001)
        for bad in [-1.0, 201, .nan, .infinity, 1e9] { XCTAssertFalse(control.setVolume(percent: bad, via: .shortcuts).succeeded, "\(bad)") }
        XCTAssertEqual(model.volume, 0.4, accuracy: 0.001)
        XCTAssertEqual(control.setMuted(true, via: .shortcuts).succeeded, true)
        XCTAssertTrue(model.isMuted)
        XCTAssertEqual(control.setMuted(true, via: .shortcuts).succeeded, true)
        XCTAssertTrue(model.isMuted, "muting twice stays muted")
        XCTAssertEqual(control.setMuted(false, via: .shortcuts).succeeded, true)
        XCTAssertFalse(model.isMuted)
        XCTAssertEqual(control.setRate(1.5, via: .shortcuts), .done("Speed 1.5×."))
        XCTAssertEqual(model.rate, 1.5)
        for bad in [0.0, 0.1, 4.5, .nan, -2, .infinity] { XCTAssertFalse(control.setRate(bad, via: .shortcuts).succeeded, "\(bad)") }
        XCTAssertEqual(model.rate, 1.5)
    }

    func testIntentsAreThinWrappers() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        let volume = SetVolumeIntent(); volume.percent = 65
        _ = try await volume.perform()
        XCTAssertEqual(model.volume, 0.65, accuracy: 0.001)
        let speed = SetPlaybackSpeedIntent(); speed.speed = 2
        _ = try await speed.perform()
        XCTAssertEqual(model.rate, 2)
        let play = PlayPauseIntent(); play.action = .play
        _ = try await play.perform()
        await until { model.isPlaying }
        play.action = .pause
        _ = try await play.perform()
        await until { !model.isPlaying }
        let seek = SeekToTimeIntent(); seek.time = "0:09"
        _ = try await seek.perform()
        XCTAssertEqual(model.currentTime, 9, accuracy: 0.01)
        let forward = SkipForwardIntent(); forward.seconds = 4
        _ = try await forward.perform()
        XCTAssertEqual(model.currentTime, 13, accuracy: 0.01)
        let back = SkipBackIntent(); back.seconds = 3
        _ = try await back.perform()
        XCTAssertEqual(model.currentTime, 10, accuracy: 0.01)
        let bad = SeekToTimeIntent(); bad.time = "soon"
        do { _ = try await bad.perform(); XCTFail("must throw") } catch let error as ReelIntentError { XCTAssertTrue(error.text.contains("does not understand")) }
        XCTAssertEqual(ExternalControl.shared.statisticsText?.hasPrefix("8 commands"), true, ExternalControl.shared.statisticsText ?? "nil")
    }

    func testNowPlayingNeverShowsAnAddress() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        _ = control.seek(to: 6, via: .script)
        let snapshot = try XCTUnwrap(control.nowPlaying())
        XCTAssertEqual(snapshot.position, 6, accuracy: 0.01)
        XCTAssertEqual(snapshot.duration, 20, accuracy: 0.6)
        XCTAssertEqual(snapshot.fileURL?.lastPathComponent, "ext-control.mkv")
        XCTAssertFalse(snapshot.isStream)
        let result = try await GetNowPlayingIntent().perform()
        _ = result
        // A network source: the snapshot has no URL and no path piece of the address.
        let secret = "TOKEN-9f3a"
        let address = URL(string: "https://user:pw@stream.example.com/\(secret)/live.m3u8?token=\(secret)")!
        let title = ExternalControl.displayTitle(url: address, title: "live.m3u8 (stream.example.com)", isLive: false)
        XCTAssertFalse(title.contains(secret))
        XCTAssertFalse(title.contains("pw"))
        XCTAssertEqual(title, "stream.example.com")
        XCTAssertEqual(ExternalControl.displayTitle(url: model.url, title: "My Movie", isLive: false), "My Movie")
    }

    func testAddToPlaylistRefusesWhatOpenRefuses() async throws {
        // Another media file in the same folder (a single test process keeps every class's fixtures in one folder) becomes part of the opened file's
        // playlist; the test must not assume the list holds only the opened file.
        _ = try Fixtures.make("ext-control-neighbor.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 1)
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        let before = model.playlist.items
        XCTAssertGreaterThan(before.count, 1, "the neighbor in the folder is part of the list, as in a single process holding every class's fixtures")
        let outcome = control.addToPlaylist(["/nonexistent/\(UUID().uuidString).mkv", "javascript:1"], via: .script)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(model.playlist.items, before, "a refused request adds nothing")
        let second = try Fixtures.make("ext-control-2.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3)
        let ok = control.addToPlaylist([second.path, "/nonexistent/x.mkv"], via: .script)
        XCTAssertEqual(ok, .done("Added 1 item to the playlist. 1 could not be added."))
        await until { model.playlist.items.contains { $0.lastPathComponent == "ext-control-2.mkv" } }
    }

    func testStepAndPlaylistGuards() async throws {
        let model = try await readyModel()
        defer { model.shutdown() }
        aim(model)
        XCTAssertEqual(control.step(forward: true, via: .script).succeeded, model.canStepFrames)
        let next = control.playlistStep(forward: true, via: .script)
        XCTAssertEqual(next.succeeded, model.canOpenNext)
        if !next.succeeded { XCTAssertEqual(next, .refused("There is no next item.")) }
    }

    func testOpenGoesThroughTheSameCallAsTheFinder() throws {
        var opened: [URL] = []
        control.openTargets = { opened = $0 }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-open-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.mkv"); try Data([0]).write(to: file)
        XCTAssertEqual(control.open(file.path, policy: .automation, via: .script), .done("Opening the file in Reel."))
        XCTAssertEqual(opened.map(\.lastPathComponent), ["a.mkv"])
        opened = []
        XCTAssertFalse(control.open("/no/such/file.mkv", policy: .automation, via: .script).succeeded)
        XCTAssertTrue(opened.isEmpty, "a refused request opens nothing")
        XCTAssertEqual(control.open("https://example.com/a.mp4", policy: .automation, via: .shortcuts), .done("Opening the address in Reel."))
        XCTAssertEqual(opened.first?.host, "example.com")
    }

    func until(_ timeout: Double = 15, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "timed out")
    }
}


// MARK: - Snapshots

final class ExternalControlSnapshotTests: ExternalControlTestCase {
    private func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-snap-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path); try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testASnapshotIsAPngAtTheFrameShown() async throws {
        let model = try await readyModel("ext-snap.mkv", seconds: 4)
        defer { model.shutdown() }
        aim(model)
        let folder = try scratch()
        let target = folder.appendingPathComponent("frame.png")
        let (outcome, url) = await control.takeSnapshot(to: target, via: .script)
        XCTAssertEqual(outcome, .done("Saved a snapshot."))
        XCTAssertEqual(url?.lastPathComponent, "frame.png")
        let data = try Data(contentsOf: target)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG signature")
        let image = try XCTUnwrap(NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)
        // Never over an existing file.
        let (again, none) = await control.takeSnapshot(to: target, via: .script)
        XCTAssertFalse(again.succeeded)
        XCTAssertNil(none)
        XCTAssertEqual(try Data(contentsOf: target), data)
    }

    func testTheIntentReturnsTheImageFile() async throws {
        let model = try await readyModel("ext-snap-intent.mkv", seconds: 4)
        defer { model.shutdown() }
        aim(model)
        // perform() itself needs the App Intents runtime's metadata (only generated by an Xcode build), which a test host lacks; the work is in snapshotFile().
        let file = try await TakeSnapshotIntent.snapshotFile()
        let url = try XCTUnwrap(file.fileURL)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(url.pathExtension, "png")
        // Running the same Shortcut again at the same moment gives a second file, not an error (found when this test ran twice).
        let again = try await TakeSnapshotIntent.snapshotFile()
        defer { if let second = again.fileURL { try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) } }
        XCTAssertNotEqual(again.fileURL, file.fileURL)
        XCTAssertEqual(ExternalControl.shared.counts[.shortcuts], 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testUnwritablePlacesAreRefusedWithAPlainMessageAndLeaveNothingBehind() async throws {
        let model = try await readyModel("ext-snap-bad.mkv", seconds: 4)
        defer { model.shutdown() }
        aim(model)
        let folder = try scratch()
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        let cases: [(URL, String)] = [
            (locked.appendingPathComponent("a.png"), "Could not save"),
            (folder.appendingPathComponent("missing/a.png"), "does not exist"),
            (folder.appendingPathComponent("a.jpg"), "PNG"),
            (folder.appendingPathComponent("a"), "PNG"),
            (URL(fileURLWithPath: "/System/Library/a.png"), "home folder"),
            (URL(fileURLWithPath: "/private/etc/a.png"), "home folder"),
            (URL(string: "https://example.com/a.png")!, "on this Mac"),
            (URL(fileURLWithPath: NSHomeDirectory() + "/Library/Preferences/a.png"), "Library"),
            (URL(fileURLWithPath: NSHomeDirectory() + "/.ssh/a.png"), "hidden"),
            (folder.appendingPathComponent(String(repeating: "x", count: 2000) + ".png"), "not accepted"),
        ]
        for (destination, fragment) in cases {
            let (outcome, url) = await control.takeSnapshot(to: destination, via: .script)
            XCTAssertNil(url)
            guard case .refused(let message) = outcome else { XCTFail("\(destination.lastPathComponent.prefix(20)) should be refused"); continue }
            XCTAssertTrue(message.localizedCaseInsensitiveContains(fragment), "\(destination.path.prefix(60)): \(message)")
            XCTAssertFalse(message.contains(folder.path), "the refusal must not repeat the path")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: locked.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["locked"], "no partial file anywhere")
    }

    func testASymbolicLinkAtTheTargetIsNotFollowed() async throws {
        let model = try await readyModel("ext-snap-link.mkv", seconds: 4)
        defer { model.shutdown() }
        aim(model)
        let folder = try scratch()
        let victim = folder.appendingPathComponent("victim.txt")
        try "keep".write(to: victim, atomically: true, encoding: .utf8)
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        let (outcome, _) = await control.takeSnapshot(to: link, via: .script)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep")
    }

    func testAnAudioFileHasNoSnapshot() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("ext-audio.m4a", ["-vn", "-c:a", "aac"], seconds: 2)
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(20)
        while Date() < end, model.status != .ready { try await Task.sleep(for: .milliseconds(50)) }
        defer { model.shutdown() }
        try reelSkipUnless(model.status == .ready, "audio fixture did not load")
        aim(model)
        let (outcome, file) = await control.takeSnapshot(to: nil, via: .script)
        XCTAssertNil(file)
        XCTAssertEqual(outcome, .refused("A snapshot needs a video from a file on this Mac."))
    }

    func testTheDefaultNameNeverOverwrites() throws {
        let home = try scratch()
        let pictures = home.appendingPathComponent("Pictures"); try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        guard case .success(let first) = SnapshotDestination.resolve(nil, title: "Movie", seconds: 5, home: home.path) else { return XCTFail() }
        try Data([1]).write(to: first)
        guard case .success(let second) = SnapshotDestination.resolve(nil, title: "Movie", seconds: 5, home: home.path) else { return XCTFail() }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(second.deletingLastPathComponent().lastPathComponent, "Pictures")
    }
}
