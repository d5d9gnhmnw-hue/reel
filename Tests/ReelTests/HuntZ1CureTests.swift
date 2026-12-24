import XCTest
@testable import Reel

/// Lane Z1, after the check: a film that the reconnect opens again after sleep stands.
@MainActor
final class HuntZ1SleepNetworkTests: HuntZ1Case {
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false) }

    private func server() throws -> P8Server {
        let file = try film("mkv", seconds: 60)
        let size = try Data(contentsOf: file).count
        return try P8Server(file, bytesPerSecond: Double(size) / 30)
    }

    private func staysStill(_ model: PlayerModel) {
        var played = false
        spin(20) { played = played || model.isPlaying; return played || model.status == .ready }
        stand(2)
        XCTAssertFalse(played || model.isPlaying, "nobody pressed Play, and the film plays after the wake")
    }

    /// The connection is lost while the Mac sleeps.
    func testANetworkFilmStandsWhenTheConnectionIsLostInTheSleep() throws {
        let server = try server()
        defer { server.goAway() }
        let model = playing(server.url)
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        spin { !model.isPlaying }
        server.goAway()
        stand(1)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin(90) { model.networkPlayback.attempts > 0 }
        XCTAssertGreaterThan(model.networkPlayback.attempts, 0, "never reconnected: the test shows nothing")
        try server.comeBack()
        staysStill(model)
    }

    /// The Mac falls asleep while a film waits to be reconnected.
    func testAFilmWaitingToReconnectStandsAfterTheWake() throws {
        let server = try server()
        defer { server.goAway() }
        let model = playing(server.url)
        server.goAway()
        spin(90) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "never waited: the test shows nothing")
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        stand(0.2)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        try server.comeBack()
        staysStill(model)
    }
}

/// Another film must not take this one's place, and a copy takes it once.
@MainActor
final class HuntZ1CopyTests: HuntZ1Case {
    private func folder() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-huntz1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func identity(_ disk: String, size: Int64 = 1000, name: String = "Film.mkv") -> FileIdentity { FileIdentity(name: name, size: size, disk: disk) }

    private func watched(_ url: URL, _ file: FileIdentity, in preferences: Preferences) {
        preferences.noteFile(file, for: url)
        preferences.savePosition(300, for: url, duration: 600)
        preferences.updateRememberedTracks(for: url) { $0.audioDelay = 0.25 }
    }

    /// Two files on one volume with two file numbers are two films, whatever their names and sizes say.
    func testAnotherFileOnTheSameVolumeIsAnotherFilm() {
        let preferences = Preferences(defaults: MemoryDefaults())
        watched(URL(fileURLWithPath: "/a/Film.mkv"), identity("A/1"), in: preferences)
        let other = URL(fileURLWithPath: "/b/Film.mkv")
        preferences.noteFile(identity("A/2"), for: other)
        XCTAssertNil(preferences.savedPosition(for: other))
        XCTAssertNil(preferences.rememberedTracks(for: other))
    }

    /// Every full part of a DVD has the same name and size: on another disk it is still another film.
    func testADiscPartIsNeverKnownByNameAndSize() {
        let preferences = Preferences(defaults: MemoryDefaults())
        let part = identity("A/1", size: 1_073_709_056, name: "VTS_01_1.VOB")
        watched(URL(fileURLWithPath: "/Volumes/One/A/VTS_01_1.VOB"), part, in: preferences)
        for disk in ["B/9", nil] {
            let other = URL(fileURLWithPath: "/Volumes/Two\(disk ?? "share")/B/VTS_01_1.VOB")
            preferences.noteFile(FileIdentity(name: part.name, size: part.size, disk: disk), for: other)
            XCTAssertNil(preferences.savedPosition(for: other), disk ?? "share")
            XCTAssertNil(preferences.rememberedTracks(for: other), disk ?? "share")
        }
        // The very file under a new name is still known by its number.
        let renamed = URL(fileURLWithPath: "/Volumes/One/A/Renamed.VOB")
        preferences.noteFile(identity("A/1", size: part.size, name: "Renamed.VOB"), for: renamed)
        XCTAssertEqual(preferences.savedPosition(for: renamed), 300)
    }

    /// A copy watched to its end starts over: without track choices nothing but the mark says that it has had its turn.
    func testAClearedPlaceStaysCleared() {
        let preferences = Preferences(defaults: MemoryDefaults())
        let original = URL(fileURLWithPath: "/Volumes/Big/Film.mkv"), copy = URL(fileURLWithPath: "/Volumes/Small/Film.mkv")
        preferences.noteFile(identity("A/1"), for: original)
        preferences.savePosition(300, for: original, duration: 600)
        preferences.noteFile(identity("B/7"), for: copy)
        XCTAssertEqual(preferences.savedPosition(for: copy), 300)
        preferences.savePosition(nil, for: copy, duration: 600)
        preferences.noteFile(identity("B/7"), for: copy)
        XCTAssertNil(preferences.savedPosition(for: copy))
    }

    /// A rename is not a copy: a name that was watched to its end once still takes the place back.
    func testRenamingBackToAClearedNameKeepsThePlace() {
        let preferences = Preferences(defaults: MemoryDefaults())
        let a = URL(fileURLWithPath: "/a/A.mkv"), b = URL(fileURLWithPath: "/a/B.mkv")
        preferences.noteFile(identity("A/1", name: "A.mkv"), for: a)
        preferences.savePosition(nil, for: a)
        preferences.savePosition(300, for: a, duration: 600)
        preferences.noteFile(identity("A/1", name: "B.mkv"), for: b)
        XCTAssertEqual(preferences.savedPosition(for: b), 300)
        preferences.noteFile(identity("A/1", name: "A.mkv"), for: a)
        XCTAssertEqual(preferences.savedPosition(for: a), 300)
    }

    func testTheLibraryShowsACopyWatchedToTheEndAsWatched() async throws {
        let dir = folder(), root = dir.appendingPathComponent("films")
        let copy = root.appendingPathComponent("Film.mkv"), original = URL(fileURLWithPath: "/Volumes/Big/Film.mkv")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("placeholder film".utf8).write(to: copy)
        let history = LibraryHistory(directory: dir.appendingPathComponent("hist")), preferences = Preferences(defaults: MemoryDefaults())
        let file = try XCTUnwrap(FileIdentity.of(copy))
        let there = FileIdentity(name: file.name, size: file.size, disk: "OTHER/1")
        history.noteOpened(original, file: there)
        watched(original, there, in: preferences)
        history.noteOpened(copy, file: file)
        preferences.noteFile(file, for: copy)
        preferences.savePosition(nil, for: copy)
        history.noteFinished(copy)
        let model = LibraryModel(store: LibraryStore(directory: dir.appendingPathComponent("support")), history: history, durations: LibraryDurations(directory: dir.appendingPathComponent("dur")),
                                 posters: LibraryPosters(directory: dir.appendingPathComponent("posters")), preferences: preferences, defaults: MemoryDefaults())
        defer { model.close() }
        model.open()
        model.addFolder(root)
        for _ in 0..<1200 {
            await model.deriveNow()
            if model.totalFiles == 1, !model.isScanning { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.groups.flatMap(\.items).first?.progress, .watched)
    }
}

/// The headphones and AirPlay.
@MainActor
final class HuntZ1ElsewhereTests: HuntZ1Case {
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false) }

    /// The headphones are gone when the lid opens. The device list may say so before or after the wake is announced.
    func testMusicDoesNotGoOnFromTheSpeakersAfterSleep() throws {
        for listFirst in [false, true] {
            let model = playing(try song())
            var speakers = AudioOutputDevice(uid: "BuiltInSpeakerDevice", name: "Speakers")
            speakers.transport = "built-in"
            var pods = AudioOutputDevice(uid: "pods", name: "Headphones")
            pods.transport = "Bluetooth"
            pods.isDefault = true
            var list = [pods, speakers]
            model.audioStage.deviceList = { list }
            model.audioStage.apply()
            WorkspaceEventHub.shared.postForTesting(sleep: true)
            spin { !model.isPlaying }
            model.stoppedByItselfAt = Date(timeIntervalSinceNow: -3600)   // an hour goes by
            speakers.isDefault = true
            list = [speakers]
            if listFirst { model.audioStage.apply(); WorkspaceEventHub.shared.postForTesting(sleep: false) }
            else { WorkspaceEventHub.shared.postForTesting(sleep: false); model.audioStage.apply() }
            var played = false
            let end = Date().addingTimeInterval(4)
            while Date() < end { stand(0.05); played = model.isPlaying }
            XCTAssertFalse(played, "list first \(listFirst): the music goes on from the speakers")
            model.shutdown()
        }
    }

    /// An MKV's way to AirPlay is its sound on an AirPlay speaker: the locked screen leaves it alone.
    func testAFilmWithItsSoundOnAirPlayGoesOnWhenTheScreenLocks() throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.pauseWhenScreenLocks = true
        let model = playing(try film(), preferences)
        var speaker = AudioOutputDevice(uid: "AirPlay", name: "Living Room")
        speaker.transport = "AirPlay"
        speaker.isDefault = true
        model.audioStage.deviceList = { [speaker] }
        model.audioStage.apply()
        WorkspaceEventHub.shared.postAwayForTesting()
        stand(0.5)
        XCTAssertTrue(model.isPlaying)
    }
}

/// The lock is heard at once, also while AppKit holds distributed notifications back (Reel not in front).
@MainActor
final class HuntZ1LockHeardTests: HuntZ1Case {
    func testTheLockIsHeardWhileNotificationsAreHeldBack() {
        let center = DistributedNotificationCenter.default()
        // A name of this test's own: nothing else on the Mac listens for it.
        let name = Notification.Name("reel.test.\(UUID().uuidString)")
        var heard = 0
        let listener = WorkspaceEventHub.listen(for: name, on: center) { heard += 1 }
        defer { center.removeObserver(listener); center.suspended = false }
        center.suspended = true
        center.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: false)
        spin(10) { heard > 0 }
        XCTAssertEqual(heard, 1)
    }
}
