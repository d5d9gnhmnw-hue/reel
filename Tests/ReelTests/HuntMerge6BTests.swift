import os
import XCTest
@testable import Reel

/// The merge check of 1.0.6, jumps: on a drive that has to wake up the film goes on where the viewer jumped to, and the message about the drive is there for as
/// long as the drive is silent.
@MainActor
final class HuntMerge6BJumpTests: XCTestCase {
    private var model: PlayerModel?
    private var gates: [K6.Gate] = []

    override func tearDown() async throws {
        Demuxer.beforeSeek = nil
        Demuxer.beforeRead = nil
        gates.forEach { $0.open() }
        gates = []
        model?.shutdown(); model = nil
        HybridEngine.slowDriveNotice = 3
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// A film of a minute that has begun to play.
    private func playing() async throws -> PlayerModel {
        model?.shutdown()
        let m = PlayerModel(preferences: K6.preferences())
        model = m
        m.volume = 0
        m.open(try K6.film())
        await wait(20) { m.isPlaying && m.currentTime > 0.3 }
        XCTAssertGreaterThan(m.currentTime, 0.3)
        return m
    }

    /// The drive sleeps when the next jump is made. `inTheJump`: the jump itself has to ask it. Otherwise only the first read at the new place does, as in a file
    /// with an index.
    private func fallAsleep(inTheJump: Bool) -> K6.Gate {
        let gate = K6.Gate(limit: 25), jumped = OSAllocatedUnfairLock(initialState: false)
        gates.append(gate)
        @Sendable func isReader() -> Bool { Thread.current.name == "reel.reader" }
        Demuxer.beforeSeek = {
            guard isReader() else { return }
            jumped.withLock { $0 = true }
            if inTheJump { gate.pass() }
        }
        Demuxer.beforeRead = { if !inTheJump, isReader(), jumped.withLock({ $0 }) { gate.pass() } }
        return gate
    }

    // MARK: Where the film goes on

    func testTheFilmGoesOnWhereTheViewerJumpedTo() async throws {
        let model = try await playing(), drive = fallAsleep(inTheJump: false)
        model.seek(to: 30)
        await wait(5) { drive.held > 0 }
        XCTAssertEqual(drive.held, 1, "the first read asks the drive")
        await wait(3)
        XCTAssertEqual(model.currentTime, 30, accuracy: 0.05, "the time went on although nothing had been read")
        let engine = try XCTUnwrap(model.engine as? HybridEngine), frames = engine.diagnostics.videoFrames
        drive.open()
        await wait(5) { engine.diagnostics.videoFrames > frames }
        XCTAssertEqual(model.currentTime, 30, accuracy: 0.4, "the film left out what the viewer jumped to")
        await wait(5) { model.currentTime > 30.5 }
        XCTAssertGreaterThan(model.currentTime, 30.5, "the film goes on")
        XCTAssertTrue(model.isPlaying)
    }

    /// Paused, a click on the timeline, then Play before the drive has answered. And the other way round: Pause while it is silent holds.
    func testPlayAndPauseBeforeTheDriveAnswers() async throws {
        let model = try await playing()
        model.togglePlayPause()
        await wait(0.3)
        XCTAssertFalse(model.isPlaying)
        let drive = fallAsleep(inTheJump: false)
        model.seek(to: 30)
        await wait(2)
        XCTAssertEqual(drive.held, 1)
        model.togglePlayPause()
        await wait(1)
        XCTAssertEqual(model.currentTime, 30, accuracy: 0.05, "the time went on although nothing had been read")
        drive.open()
        await wait(5) { model.currentTime > 30.5 }
        XCTAssertGreaterThan(model.currentTime, 30.5)
        XCTAssertLessThan(model.currentTime, 32)
        XCTAssertTrue(model.isPlaying)

        let again = fallAsleep(inTheJump: false)
        model.seek(to: 10)
        await wait(2)
        XCTAssertEqual(again.held, 1)
        model.togglePlayPause()
        again.open()
        await wait(1)
        XCTAssertFalse(model.isPlaying, "Pause was pressed last")
        XCTAssertEqual(model.currentTime, 10, accuracy: 0.05)
    }

    // MARK: The message

    /// How long the message is there after a jump on a drive that is silent for `silent` seconds.
    private func message(silent: Double, inTheJump: Bool, plays: Bool) async throws -> (first: Double, last: Double, longestGap: Double) {
        HybridEngine.slowDriveNotice = 0.5
        let model = try await playing()
        if !plays { model.togglePlayPause(); await wait(0.3) }
        let drive = fallAsleep(inTheJump: inTheJump), began = Date()
        model.seek(to: 40)
        var shown: [Double] = []
        await wait(silent + 2.5) {
            let now = Date().timeIntervalSince(began)
            if now > silent { drive.open() }
            if model.hud?.text == ResilienceWording.waitingForDrive { shown.append(now) }
            return false
        }
        XCTAssertEqual(model.isPlaying, plays)
        return (shown.first ?? 99, shown.last ?? 0, zip(shown.dropFirst(), shown).map { $0 - $1 }.max() ?? 0)
    }

    func testTheMessageGoesWhenTheDriveAnswers() async throws {
        for (inTheJump, plays) in [(true, true), (false, true), (true, false)] {
            let (first, last, _) = try await message(silent: 2, inTheJump: inTheJump, plays: plays)
            let what = "in the jump \(inTheJump), plays \(plays)"
            XCTAssertEqual(first, 0.5, accuracy: 0.3, what)
            XCTAssertGreaterThan(last, 1.7, "\(what): it went while the drive was silent")
            XCTAssertLessThan(last, 2.6, "\(what): it stayed although the drive had answered")
        }
    }

    func testTheMessageStaysWhileTheDriveIsSilent() async throws {
        let (_, last, gap) = try await message(silent: 8, inTheJump: true, plays: true)
        XCTAssertGreaterThan(last, 7.7, "it went while the drive was silent")
        XCTAssertLessThan(last, 8.6, "it stayed although the drive had answered")
        XCTAssertLessThan(gap, 0.3, "it blinked")
    }

    /// The volume is changed meanwhile: that is shown, and then the message again.
    func testTheMessageComesBackAfterAnotherOne() async throws {
        HybridEngine.slowDriveNotice = 0.3
        let model = try await playing(), drive = fallAsleep(inTheJump: true)
        model.seek(to: 40)
        await wait(3) { model.hud?.text == ResilienceWording.waitingForDrive }
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        model.flash(symbol: "speaker.wave.2.fill", text: "50%", duration: 0.6)
        await wait(0.3)
        XCTAssertEqual(model.hud?.text, "50%")
        await wait(2) { model.hud?.text == ResilienceWording.waitingForDrive }
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        // Another message that shows when the drive answers is left alone.
        model.flash(symbol: "exclamationmark.triangle", text: "something else", duration: 3)
        drive.open()
        await wait(5) { model.currentTime > 40.2 }
        await wait(0.3)
        XCTAssertEqual(model.hud?.text, "something else")
    }

    func testTheMessageGoesWithTheFilm() async throws {
        HybridEngine.slowDriveNotice = 0.3
        let next = HuntO6Case.root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        for closes in [false, true] {
            let model = try await playing()
            _ = fallAsleep(inTheJump: true)
            model.seek(to: 40)
            await wait(3) { model.hud?.text == ResilienceWording.waitingForDrive }
            XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
            Demuxer.beforeSeek = nil   // the next film lies on a drive that is awake
            if closes { model.close() } else { model.open(next) }
            await wait(0.6)
            XCTAssertNotEqual(model.hud?.text, ResilienceWording.waitingForDrive, closes ? "over an empty window" : "over the next film")
            gates.forEach { $0.open() }
        }
    }
}

/// The merge check of 1.0.6, opening: subtitles that come while a film waits for its drive.
@MainActor
final class HuntMerge6BSubtitleTests: HuntO6Case {
    private let manager = WindowManager.shared

    /// A folder on a disk that answers at once.
    private func ordinaryFolder() throws -> URL {
        let folder = Self.root.appendingPathComponent(".build/reel-m6b-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func words(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:09,000\nhello\n".write(to: url, atomically: true, encoding: .utf8)
        return SystemAddress.of(url.path)
    }

    /// What Reel says instead of taking the subtitles, while `body` runs.
    private func said(_ body: () async throws -> Void) async rethrows -> [String] {
        var titles: [String] = []
        let explain = manager.explainSubtitleNeedsVideo; defer { manager.explainSubtitleNeedsVideo = explain }
        manager.explainSubtitleNeedsVideo = { title, _ in titles.append(title) }
        try await body()
        return titles
    }

    private enum Way: CaseIterable { case dropped, opened }

    /// "English.srt" for a film that waits for its drive: dropped on its window, or opened in the Finder; the subtitles lie on the Mac's disk or beside the film.
    func testSubtitlesWithAnotherNameJoinTheFilmThatWaits() async throws {
        for way in Way.allCases {
            for beside in [false, true] {
                let what = "\(way), beside the film: \(beside)"
                drive.fallAsleep()
                let name = "film \(way) \(beside).mp4", film = try drive.put("pattern-h264-aac.mp4", as: name)
                let sub = try words("English.srt", in: beside ? drive.folder : ordinaryFolder())
                var window: PlayerModel?
                let titles = try await said {
                    manager.open([film])
                    let model = try XCTUnwrap(manager.current)
                    window = model
                    XCTAssertNotNil(model.driveWait, what)
                    switch way {
                    case .dropped: XCTAssertTrue(manager.drop([sub], on: model), what)
                    case .opened: manager.open([sub])
                    }
                    await wait(0.4)
                    drive.wake()
                    await wait(8) { model.status == .ready && model.activeExternalSubtitleID != nil }
                    await wait(0.3)
                }
                XCTAssertEqual(titles, [], "\(what): a film is being opened there")
                XCTAssertEqual(window?.url?.lastPathComponent, name, what)
                XCTAssertEqual(window?.status, .ready, what)
                XCTAssertEqual(window?.externalSubtitles.map(\.url.lastPathComponent), ["English.srt"], what)
                XCTAssertNotNil(window?.activeExternalSubtitleID, "\(what): they are shown")
                for controller in manager.controllers { controller.model.close() }
            }
        }
    }

    /// A window that waits for a playlist file shows no film yet, and is emptied when the list has been read: what is dropped on it is not lost without a word.
    func testSubtitlesDroppedOnAWaitingListAreNotLostInSilence() async throws {
        let list = drive.folder.appendingPathComponent("evening.m3u8"), sub = try words("English.srt", in: ordinaryFolder())
        try ("#EXTM3U\n" + [fixture("pattern-h264-aac.mp4"), fixture("bands-sdr.mp4")].map(\.path).joined(separator: "\n") + "\n").write(to: list, atomically: true, encoding: .utf8)
        var window: PlayerModel?
        let titles = try await said {
            manager.open([SystemAddress.of(list.path)])
            let model = try XCTUnwrap(manager.current)
            window = model
            XCTAssertNotNil(model.driveWait)
            XCTAssertTrue(manager.drop([sub], on: model))
            await wait(0.4)
            drive.wake()
            await wait(8) { model.playlist.count == 2 && model.status == .ready }
            await wait(0.5)
        }
        XCTAssertEqual(window?.playlist.count, 2, "the list")
        XCTAssertEqual(window?.status, .ready)
        let joined = window?.externalSubtitles.contains { $0.url.lastPathComponent == "English.srt" } == true
        XCTAssertTrue(joined || titles == ["Open a video first"], "they are gone and nothing was said")
    }

    /// What Reel cannot read is named as before, whatever the window is doing.
    func testSubtitlesReelCannotReadAreStillNamed() async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), sub = try words("English.ttml", in: ordinaryFolder())
        let titles = try await said {
            manager.open([film])
            let model = try XCTUnwrap(manager.current)
            XCTAssertTrue(manager.drop([sub], on: model))
            await wait(0.4)
            drive.wake()
            await wait(8) { model.status == .ready }
            XCTAssertEqual(model.status, .ready)
        }
        XCTAssertEqual(titles, ["Reel cannot read these subtitles"])
    }

    /// Nothing is being opened: the sentence that explains it still comes.
    func testSubtitlesForAnEmptyWindowAreStillExplained() async throws {
        drive.wake()
        let sub = try words("English.srt", in: ordinaryFolder()), model = manager.newWindow().model
        let titles = await said {
            XCTAssertTrue(manager.drop([sub], on: model))
            await wait(0.4)
        }
        XCTAssertEqual(titles, ["Open a video first"])
        XCTAssertTrue(model.externalSubtitles.isEmpty)
    }
}
