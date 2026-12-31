import AppKit
import MediaPlayer
import SwiftUI
import XCTest
@testable import Reel

@MainActor
private func spin(_ seconds: Double, _ until: () -> Bool = { false }) { EV208.spin(seconds, until: until) }

private func folder(_ name: String) throws -> URL {
    let url = Fixtures.dir.appendingPathComponent("ev208-\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 1: a folder macOS keeps closed is said.
@MainActor
final class HuntEV208FolderTests: XCTestCase {
    override func setUp() async throws { PlayerModel.didSayFolderIsClosed = false }
    override func tearDown() async throws { SubtitleSidecars.listErrorForTests = nil; PlayerModel.didSayFolderIsClosed = false }

    private func season(_ name: String) throws -> URL {
        let dir = try folder(name), film = try EV208.film("mkv", seconds: 8)
        for n in 1...3 { try FileManager.default.copyItem(at: film, to: dir.appendingPathComponent("Serie S01E0\(n).mkv")) }
        try "1\n00:00:00,000 --> 00:00:07,000\nHallo\n".write(to: dir.appendingPathComponent("Serie S01E01.srt"), atomically: true, encoding: .utf8)
        return dir
    }

    /// Opens a film and returns what the small display over the picture said.
    private func open(_ model: PlayerModel, _ url: URL, playlist: Playlist? = nil, seconds: Double = 2.5) -> [String] {
        var said: [String] = []
        model.open(url, playlist: playlist)
        spin(8) { if let t = model.hud?.text, said.last != t { said.append(t) }; return model.isPlaying }
        spin(seconds) { if let t = model.hud?.text, said.last != t { said.append(t) }; return false }
        return said
    }

    func testAFolderThatMayNotBeListedIsSaidOnceAndOnlyNamesTheSettingWhenThatIsTheCause() throws {
        let dir = try season("refused")
        chmod(dir.path, 0o311)
        defer { chmod(dir.path, 0o755) }
        let model = EV208.model(.extended) { $0.queueNextEpisodes = true }
        defer { model.shutdown() }
        let said = open(model, dir.appendingPathComponent("Serie S01E01.mkv"))
        XCTAssertEqual(model.externalSubtitles.count, 0)
        XCTAssertTrue(said.contains(PlayerModel.folderIsClosedMessage), "\(said)")
        XCTAssertEqual(model.folderRefusal, .permissions)
        XCTAssertFalse(SubtitleSidecars.FolderRefusal.permissions.words.contains("System Settings"))
        spin(8) { model.hud == nil }
        XCTAssertFalse(open(model, dir.appendingPathComponent("Serie S01E02.mkv")).contains(PlayerModel.folderIsClosedMessage), "once in a run")
        XCTAssertNotNil(model.folderRefusal, "Media Info still says it")
    }

    func testMacOSsOwnRefusalNamesTheSettingAfterResumedAt() throws {
        // (No subtitle file beside the second episode: macOS's refusal shows Reel an empty folder.)
        let dir = try season("privacy"), url = dir.appendingPathComponent("Serie S01E02.mkv")
        SubtitleSidecars.listErrorForTests = { _ in EPERM }
        let long = try EV208.film("mkv", seconds: 30)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: long, to: url)
        let model = EV208.model(.extended)
        defer { model.shutdown() }
        model.preferences.savePosition(10, for: url, duration: 30)
        var said: [String] = []
        model.open(url)
        spin(10) { if let t = model.hud?.text, said.last != t { said.append(t) }; return said.contains(PlayerModel.folderIsClosedMessage) }
        XCTAssertTrue(said.first?.hasPrefix("Resumed at") == true && said.last == PlayerModel.folderIsClosedMessage, "\(said)")
        XCTAssertEqual(model.folderRefusal, .privacy)
        XCTAssertTrue(model.folderRefusal?.words.contains("Files & Folders") == true)
    }

    /// The way to a setting is written as everywhere else in Reel.
    func testTheWayToTheSettingIsWrittenAsElsewhere() {
        let words = SubtitleSidecars.FolderRefusal.privacy.words
        XCTAssertTrue(words.contains("System Settings ▸ Privacy & Security ▸ Files & Folders ▸ Reel"), words)
    }

    func testNotForAListNorAFolderThatIsThere() throws {
        let dir = try season("list")
        let both = [dir.appendingPathComponent("Serie S01E01.mkv"), dir.appendingPathComponent("Serie S01E02.mkv")]
        let model = EV208.model(.extended)
        defer { model.shutdown() }
        XCTAssertFalse(open(model, both[0]).contains(PlayerModel.folderIsClosedMessage))
        XCTAssertNil(model.folderRefusal)
        SubtitleSidecars.listErrorForTests = { _ in EACCES }
        XCTAssertFalse(open(model, both[1], playlist: .explicit(both)).contains(PlayerModel.folderIsClosedMessage), "a list the person put together")
        XCTAssertNil(model.folderRefusal)
        XCTAssertNil(SubtitleSidecars.FolderRefusal(errorNumber: ENOENT), "a folder that is gone")
    }

    func testTheReasonsMacOSAsksWith() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/Info.plist").standardized) as? [String: Any])
        for key in ["NSDownloadsFolderUsageDescription", "NSDesktopFolderUsageDescription", "NSDocumentsFolderUsageDescription", "NSRemovableVolumesUsageDescription", "NSNetworkVolumesUsageDescription"] {
            XCTAssertTrue((plist[key] as? String)?.hasPrefix("Reel ") == true, key)
        }
    }
}

/// 2: the update waits for a dialog that is not a player window's.
@MainActor
final class HuntEV208UpdateTests: XCTestCase {
    func testAnySheetHoldsTheUpdateBackUntilItIsClosed() throws {
        let controller = UpdateController(), model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        var told: [String] = [], installs = 0
        controller.tell = { told.append($0) }
        UpdateController.wire(controller) { [model] }
        let window = NSWindow(contentRect: NSRect(x: 60, y: 160, width: 500, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.orderBack(nil)
        window.beginSheet(sheet)
        spin(2) { window.attachedSheet != nil }
        XCTAssertTrue(controller.postponeIfBusy { installs += 1 })
        XCTAssertEqual(told.last, "Reel has a dialog open that is not finished. It will be installed when you quit Reel, or choose Install Update and Reopen from the Reel menu when that is finished.")
        window.endSheet(sheet)
        spin(2) { window.attachedSheet == nil }
        XCTAssertEqual(installs, 0, "it does not go on by itself")
        controller.installWaitingUpdate()
        XCTAssertEqual(installs, 1)
        window.close()
    }
}

/// 3: sheets on small screens.
@MainActor
final class HuntEV208SheetTests: XCTestCase {
    func testSheetsLeaveTheirButtonsInSightOnASmallScreen() {
        let was = SettingsWindow.visibleFrames
        defer { SettingsWindow.visibleFrames = was }
        let source = URL(fileURLWithPath: "/nirgends/film.mkv")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        for room in [878.0, 652.0, 572.0] {
            let frame = CGRect(x: 0, y: 60, width: 1024, height: room)
            SettingsWindow.visibleFrames = { ([frame], frame) }
            let sheets: [(String, Double, NSView)] = [
                ("Edit Details", EditDetailsSheet.chapterHeight, NSHostingView(rootView: EditDetailsSheet(model: EditDetailsModel(url: source, container: "matroska,webm"), onClose: {}))),
                ("Convert", ConvertSheet.size.height, NSHostingView(rootView: ConvertSheet(model: ConvertSheetModel(mode: .convert, source: source), onCancel: {}, onConvert: { _ in }, onChooseFile: {}, readsTheFile: false))),
                ("Stream to Network", StreamToNetworkSheet.height, NSHostingView(rootView: StreamToNetworkSheet(model: model))),
                ("Edit Several Files", BatchEditSheet.size.height, NSHostingView(rootView: BatchEditSheet(model: BatchEditModel(urls: [source]), close: {}))),
            ]
            for (what, full, view) in sheets {
                view.layoutSubtreeIfNeeded()
                let height = Double(view.fittingSize.height)
                XCTAssertLessThanOrEqual(height + 32, room, "\(what) with \(room) of room")
                if room == 878 { XCTAssertEqual(height, full, "\(what) keeps its size where there is room") }
            }
        }
    }
}

/// 4: damaged settings.
@MainActor
final class HuntEV208SettingsTests: XCTestCase {
    private func film(_ n: Int) -> URL { URL(fileURLWithPath: "/nirgends/Film \(n).mkv") }

    func testOneWrongEntryIsLeftOutAndNotTheWholeTable() throws {
        let d = MemoryDefaults(), p = Preferences(defaults: d)
        for n in 1...3 {
            p.savePosition(Double(n) * 100, for: film(n), duration: 6000)
            p.updateRememberedTracks(for: film(n)) { $0.audioDelay = 0.1 }
            p.bookmarkStore.save([Bookmark(time: 3, name: nil)], key: "k\(n)")
            p.dismissFromContinueWatching(film(n))
        }
        for key in ["positions", "positionDurations", "continueWatchingHidden", "trackChoices", "bookmarks"] {
            var table = try XCTUnwrap(d.dictionary(forKey: key), key)
            table["file:///quatsch"] = Date()
            d.set(table, forKey: key)
        }
        for key in ["positionsOrder", "trackChoicesOrder", "bookmarksOrder"] { d.set((d.array(forKey: key) ?? []) + [Date()], forKey: key) }
        p.savePosition(500, for: film(9), duration: 6000)
        p.updateRememberedTracks(for: film(9)) { $0.audioDelay = 1 }
        p.bookmarkStore.save([Bookmark(time: 4, name: nil)], key: "neu")
        XCTAssertEqual(p.resumePoints().map(\.position), [500, 300, 200, 100], "the order too")
        XCTAssertEqual(p.savedDuration(for: film(2)), 6000)
        XCTAssertTrue(p.isHiddenFromContinueWatching(film(2), position: 200))
        XCTAssertNotNil(p.rememberedTracks(for: film(1)))
        XCTAssertEqual(p.bookmarkStore.load(key: "k1").count, 1)

        d.set(["a": 0.1, "b": "c"] as [String: Any], forKey: "audioDeviceDelays")
        XCTAssertEqual(AudioSettings(defaults: d).deviceDelays, ["a": 0.1])
        d.set(["x": "y", "z": 3] as [String: Any], forKey: "discLastTitle")
        XCTAssertEqual(p.lastDiscURL(for: "x")?.absoluteString, "y")
    }

    func testTheTwoNumbersAreChecked() {
        let d = MemoryDefaults(), p = Preferences(defaults: d)
        d.set(Double.nan, forKey: "export.defaultQuality")
        XCTAssertEqual(ExportPreferences(defaults: d).defaultQuality, 0.6)
        for wrong in [Double.nan, 1e300, -5] {
            d.set(wrong, forKey: "miniPlayerWidth")
            XCTAssertNil(p.miniPlayerWidth, "\(wrong)")
        }
        d.set(412.0, forKey: "miniPlayerWidth")
        XCTAssertEqual(p.miniPlayerWidth, 412)
    }
}

/// 5: after a sleep, a film from a server is opened again at the next Play or jump, not before.
@MainActor
final class HuntEV208SleepTests: XCTestCase {
    override func setUp() async throws { PlayerModel.lineOutlivesSleep = 0 }
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false); PlayerModel.lineOutlivesSleep = 60 }

    private func server(_ ext: String) throws -> EV208Server { try EV208Server(try EV208.heavy(ext, seconds: 40), rate: 1_200_000) }

    private func playing(_ model: PlayerModel, _ url: URL) {
        model.open(url)
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > 2 }, EV208.status(model))
    }

    /// The Mac sleeps and wakes; the lines that were open are dead afterwards.
    private func sleep(_ server: EV208Server?) {
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        server?.forgetOpenLines()
        spin(0.4)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin(1)
    }

    private func playAfterSleep(_ ext: String) throws {
        let server = try server(ext)
        defer { server.stub.stop() }
        let model = EV208.model { $0.autoAdvance = false }
        defer { model.shutdown() }
        playing(model, server.url)
        model.pause()
        spin(1)
        let place = model.currentTime, engine = model.engine
        sleep(server)
        XCTAssertTrue(model.engine === engine, "nothing is opened while nobody presses Play")
        XCTAssertEqual(model.status, .ready)
        model.play()
        XCTAssertFalse(model.engine === engine, "Play opens it once more")
        let going = EV208Going.watch(model, 9, from: place)
        XCTAssertNotNil(going.began, going.description)
        XCTAssertLessThan(going.longest, 3, going.description)
        XCTAssertGreaterThan(going.reached, 6, going.description)
        XCTAssertLessThan(going.reached, 9.7, going.description)
    }

    func testPlayAfterASleepMKV() throws { try playAfterSleep("mkv") }
    func testPlayAfterASleepMP4() throws { try playAfterSleep("mp4") }

    func testAJumpOpensItAtTheNewPlaceAndAPausedFilmStaysPaused() throws {
        for ext in ["mkv", "mp4"] {
            let server = try server(ext)
            defer { server.stub.stop() }
            let model = EV208.model()
            defer { model.shutdown() }
            playing(model, server.url)
            model.pause()
            sleep(server)
            let engine = model.engine
            model.seek(to: 25)
            XCTAssertFalse(model.engine === engine, ext)
            XCTAssertTrue(EV208.spin(8) { model.status == .ready && abs(model.currentTime - 25) < 0.6 }, "\(ext) \(EV208.status(model))")
            spin(1)
            XCTAssertFalse(model.isPlaying, ext)
            XCTAssertEqual(model.currentTime, 25, accuracy: 0.6, ext)
        }
    }

    func testAShortSleepAndAFilmOnADiskAreLeftAlone() throws {
        PlayerModel.lineOutlivesSleep = 60
        let server = try server("mp4")
        defer { server.stub.stop() }
        let model = EV208.model()
        defer { model.shutdown() }
        playing(model, server.url)
        model.pause()
        sleep(nil)
        var engine = model.engine
        model.play()
        XCTAssertTrue(model.engine === engine, "a short sleep")
        PlayerModel.lineOutlivesSleep = 0
        playing(model, try EV208.film("mp4", seconds: 30))
        model.pause()
        sleep(nil)
        engine = model.engine
        model.play()
        XCTAssertTrue(model.engine === engine, "a file on a disk")
    }

    /// The Mac wakes where the server is not: no card by itself; Play tries again and goes on when the server is there.
    func testWithoutTheServerPlayKeepsThePlaceAndTriesAgain() throws {
        let server = try server("mp4")
        defer { server.stub.stop() }
        let model = EV208.model()
        defer { model.shutdown() }
        playing(model, server.url)
        model.pause()
        spin(0.5)
        let place = model.currentTime, engine = model.engine
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        server.forgetOpenLines(); server.way = .away
        spin(0.4)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin(3)
        XCTAssertTrue(model.engine === engine)
        XCTAssertEqual(model.status, .ready, "the picture stays")
        model.play()
        XCTAssertTrue(EV208.spin(8) { model.hud?.text?.hasPrefix("Reconnecting") == true }, EV208.status(model))
        server.way = .serves
        XCTAssertTrue(EV208.spin(15) { model.isPlaying && model.currentTime > place }, EV208.status(model))
        XCTAssertEqual(model.currentTime, place, accuracy: 2)
    }

    /// Sound and subtitle picks, speed, delays and the list are the same after the film was opened again.
    func testWhatWasChosenStays() throws {
        let dir = try folder("tracks"), srt = dir.appendingPathComponent("a.srt"), film = dir.appendingPathComponent("two.mkv")
        try "1\n00:00:00,000 --> 00:00:29,000\nHallo\n".write(to: srt, atomically: true, encoding: .utf8)
        let base = try EV208.film("mkv", seconds: 30)
        try X5.ffmpeg(["-i", base.path, "-i", srt.path, "-i", srt.path, "-map", "0:v", "-map", "0:a", "-map", "0:a", "-map", "1", "-map", "2", "-c", "copy", "-c:s", "srt",
                       "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu", "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=deu", "-y", film.path])
        let server = try EV208Server(film, rate: 600_000)
        defer { server.stub.stop() }
        let model = EV208.model { $0.autoAdvance = false }
        defer { model.shutdown() }
        let other = server.url.deletingLastPathComponent().appendingPathComponent("next.mkv")
        model.open(server.url, playlist: .explicit([server.url, other]))
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > 1 }, EV208.status(model))
        let audio = try XCTUnwrap(model.audioTracks.last?.id), subtitle = try XCTUnwrap(model.subtitleTracks.last?.id)
        XCTAssertEqual(model.audioTracks.count, 2)
        model.selectAudioTrack(audio); model.selectSubtitleTrack(subtitle)
        model.rate = 1.25; model.setAudioDelay(0.2); model.setSubtitleDelay(-0.3)
        model.pause()
        spin(0.5)
        sleep(server)
        let engine = model.engine
        model.play()
        XCTAssertFalse(model.engine === engine)
        XCTAssertTrue(EV208.spin(10) { model.status == .ready && model.isPlaying }, EV208.status(model))
        spin(0.5)
        XCTAssertEqual(model.selectedAudioTrackID, audio)
        XCTAssertEqual(model.selectedSubtitleTrackID, subtitle)
        XCTAssertEqual(model.rate, 1.25)
        XCTAssertEqual(model.audioDelay, 0.2, accuracy: 0.001)
        XCTAssertEqual(model.subtitleDelay, -0.3, accuracy: 0.001)
        XCTAssertEqual((model.engine as? HybridEngine)?.audioDelay ?? 0, 0.2, accuracy: 0.001)
        XCTAssertEqual(model.playlist.items, [server.url, other])
        XCTAssertEqual(model.playlist.index, 0)
    }

    func testMusicFromAServer() throws {
        let server = try EV208Server(try EV208.song("m4a", seconds: 40), rate: 200_000)
        defer { server.stub.stop() }
        let model = EV208.model { $0.autoAdvance = false }
        defer { model.shutdown() }
        playing(model, server.url)
        model.pause()
        sleep(server)
        let place = model.currentTime, engine = model.engine
        model.togglePlayPause()
        XCTAssertFalse(model.engine === engine)
        XCTAssertTrue(EV208.spin(10) { model.isPlaying && model.currentTime > place + 0.5 }, EV208.status(model))
    }

    /// A film of a Xelp server: the place it is told, and the session, stay right.
    func testAXelpFilmTellsItsServerTheRightPlace() throws {
        let px = try PXPlay(long: true)
        defer { px.end() }
        let model = px.play(["100000"], from: .beginning)
        XCTAssertTrue(EV208.spin(15) { model.currentTime > 6 }, EV208.status(model))
        model.pause()
        spin(1.5)
        let place = model.currentTime, engine = model.engine
        let before = try px.reports("100000")
        let session = before.last?.headers.first { $0.key.lowercased() == "x-plex-session-identifier" }?.value
        sleep(nil)
        model.play()
        XCTAssertFalse(model.engine === engine)
        XCTAssertTrue(EV208.spin(10) { model.isPlaying && model.currentTime > place + 1.5 }, EV208.status(model))
        model.pause()
        spin(2)
        let after = try px.reports("100000").dropFirst(before.count)
        XCTAssertFalse(after.isEmpty)
        for report in after {
            XCTAssertGreaterThan(Double(report.query["time"] ?? "") ?? 0, (place - 1) * 1000, "\(report.query)")
            XCTAssertEqual(report.headers.first { $0.key.lowercased() == "x-plex-session-identifier" }?.value, session)
        }
    }
}

/// 6: an MP4 whose server is gone.
@MainActor
final class HuntEV208SilentServerTests: XCTestCase {
    override func tearDown() async throws { PlayerModel.silenceAtMost = 45 }

    func testSilenceCountsOnlyWhatIsNew() {
        var s = Standstill(), now = 0.0
        func look(_ end: Double, place: Double = 5, plays: Bool = true, jumps: Bool = false) -> Double {
            now += 1
            _ = s.look(place: place, loaded: end, end: end, rate: 1, plays: plays, jumps: jumps, now: now)
            return s.silence
        }
        _ = look(10)
        for _ in 0..<5 { _ = look(10) }
        XCTAssertEqual(look(10), 6, "nothing new")
        XCTAssertEqual(look(7), 7, "thrown away")
        XCTAssertEqual(look(10), 8, "and fetched again")
        XCTAssertEqual(look(11), 0, "something new")
        XCTAssertEqual(look(11), 1)
        XCTAssertEqual(look(11, plays: false), 0, "paused")
        XCTAssertEqual(look(11, jumps: true), 0)
        XCTAssertEqual(look(3, place: 2), 0, "a jump back")
        XCTAssertEqual(look(4, place: 2), 0, "what comes there is new")
    }

    func testAnMP4WhoseServerIsGoneTakesTheWayOfALostConnection() throws {
        PlayerModel.silenceAtMost = 6
        let server = try EV208Server(try EV208.heavy("mp4", seconds: 40), rate: 700_000)
        defer { server.stub.stop() }
        let model = EV208.model()
        defer { model.shutdown() }
        model.open(server.url)
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > 2 }, EV208.status(model))
        server.way = .away; server.hangUp()
        XCTAssertTrue(EV208.spin(40) { model.hud?.text?.hasPrefix("Reconnecting") == true }, EV208.status(model))
        let place = model.networkPlayback.resumeAt ?? -1
        XCTAssertGreaterThan(place, 2)
        server.way = .serves
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > place + 0.5 }, EV208.status(model))
    }

    /// A server at under half the speed of the film is slow, not gone.
    func testASlowServerIsNotOpenedAgain() throws {
        PlayerModel.silenceAtMost = 8
        let server = try EV208Server(try EV208.heavy("mp4", seconds: 40), rate: 200_000)
        defer { server.stub.stop() }
        let model = EV208.model()
        defer { model.shutdown() }
        model.open(server.url)
        XCTAssertTrue(EV208.spin(20) { model.status == .ready }, EV208.status(model))
        var engine = model.engine, words: [String] = []
        spin(14) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
        XCTAssertTrue(model.engine === engine, "\(words)")
        XCTAssertFalse(words.contains { $0.hasPrefix("Reconnecting") }, "\(words)")
        engine = nil
    }
}

/// 7: the media keys after a window is closed.
@MainActor
final class HuntEV208KeysTests: XCTestCase {
    private final class Card: NowPlayingPublishing, RemoteCommandSurface {
        var title: String?, press: (@MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus)?
        func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) { title = info[MPMediaItemPropertyTitle] as? String }
        func clear() { title = nil }
        func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) { press = handler }
        func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {}
    }

    private func playing(_ center: NowPlayingController, _ ext: String) throws -> PlayerModel {
        let model = EV208.model()
        model.open(try EV208.film(ext, seconds: 30))
        spin(10) { model.isPlaying && model.currentTime > 0.3 }
        center.attach(model); center.update(for: model)
        return model
    }

    func testTheKeysGoOnToAPausedFilmAndNothingKeepsAClosedWindow() throws {
        let card = Card(), center = NowPlayingController(center: card, commands: card)
        let a = try playing(center, "mkv")
        defer { a.shutdown() }
        a.pause(); spin(0.3); center.update(for: a)
        var b: PlayerModel? = try playing(center, "mp4")
        XCTAssertTrue(center.owner === b)
        center.detach(b!)
        b?.shutdown()
        weak var gone = b
        b = nil
        spin(1)
        XCTAssertNil(gone, "the controller holds no closed window alive")
        XCTAssertTrue(center.owner === a)
        XCTAssertNotNil(card.title, "the card is the paused film's")
        XCTAssertEqual(card.press?(.play), .success)
        XCTAssertTrue(EV208.spin(3) { a.isPlaying })
        center.detach(a)
        XCTAssertNil(center.owner)
        XCTAssertNil(card.title, "the last one closed: no card")
    }

    /// Of several that are left, the one that plays; a window without a film (a card, nothing open) is passed over; Close All ends with no card.
    func testWhoGetsThem() throws {
        let card = Card(), center = NowPlayingController(center: card, commands: card)
        let a = try playing(center, "mkv"), b = try playing(center, "mp4"), c = try playing(center, "mkv")
        let empty = EV208.model()
        defer { [a, b, c].forEach { $0.shutdown() } }
        center.attach(empty)
        b.pause(); spin(0.3); center.update(for: b)
        XCTAssertTrue(center.owner === c)
        center.detach(c)
        XCTAssertTrue(center.owner === a, "the one that plays")
        center.detach(a)
        XCTAssertTrue(center.owner === b)
        center.detach(b)
        XCTAssertNil(center.owner)
        XCTAssertNil(card.title)
    }
}

@MainActor
private final class SmallWindow: PictureInPictureControlling {
    var isPictureInPictureActive = false
    var isPictureInPicturePossible = true
    var starts = 0
    func startPictureInPicture() { starts += 1; isPictureInPictureActive = true }
    func stopPictureInPicture() { isPictureInPictureActive = false }
    func invalidatePlaybackState() {}
}

/// 5: the small window is there again after the film was opened once more (a stand-in for AVKit's: the real one opens a window on the screen).
@MainActor
final class HuntEV208SmallWindowTests: XCTestCase {
    override func setUp() async throws { PlayerModel.lineOutlivesSleep = 0 }
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false); PlayerModel.lineOutlivesSleep = 60 }

    func testPictureInPictureComesBack() throws {
        let server = try EV208Server(try EV208.film("mkv", seconds: 30), rate: 600_000)
        defer { server.stub.stop() }
        let model = EV208.model { $0.autoAdvance = false }
        defer { model.shutdown() }
        var made: [SmallWindow] = []
        let pip = PictureInPicture(model: model)
        pip.isSupported = { true }
        pip.hasPicture = { _ in true }   // no window here
        pip.makeController = { _ in made.append(SmallWindow()); return made.last }
        model.open(server.url)
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > 2 }, EV208.status(model))
        pip.toggle()
        XCTAssertTrue(EV208.spin(5) { made.first?.starts == 1 })
        model.pause()
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        server.forgetOpenLines()
        EV208.spin(0.4)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        EV208.spin(1)
        model.play()
        XCTAssertTrue(EV208.spin(10) { model.status == .ready && model.isPlaying && made.count == 2 && made[1].starts == 1 }, "\(made.map(\.starts)) \(EV208.status(model))")
        XCTAssertTrue(pip.isActive)
    }
}
