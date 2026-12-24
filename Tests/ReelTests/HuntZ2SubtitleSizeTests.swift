import XCTest
@testable import Reel

/// Lane Z2: Subtitles ▸ Larger, Smaller, Default Size.
@MainActor
final class HuntZ2SubtitleSizeTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(60)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func opened(_ url: URL, _ preferences: Preferences) async throws -> PlayerModel {
        let model = PlayerModel(preferences: preferences)
        model.open(url, autoplay: false)
        await waitUntil { model.status == .ready }
        if model.status != .ready { model.shutdown() }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        return model
    }

    func testNothingOpenSaysWhy() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(model.subtitleSizeUnavailableReason, "Open a video first")
    }

    func testLargerSmallerAndDefaultChangeTheSettingAndSayIt() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("z2-size.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 4)
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = try await opened(url, preferences)
        defer { model.shutdown() }
        XCTAssertNil(model.subtitleSizeUnavailableReason)
        model.stepSubtitleSize(by: 1)
        XCTAssertEqual(preferences.subtitleScale, 1.1)
        XCTAssertEqual(model.hud?.text, "Subtitles 110%")
        model.stepSubtitleSize(by: -1)
        model.stepSubtitleSize(by: -1)
        XCTAssertEqual(preferences.subtitleScale, 0.9)
        XCTAssertEqual(model.hud?.text, "Subtitles 90%")
        for _ in 0..<30 { model.stepSubtitleSize(by: -1) }
        XCTAssertEqual(preferences.subtitleScale, 0.6, "the Settings slider's least")
        for _ in 0..<30 { model.stepSubtitleSize(by: 1) }
        XCTAssertEqual(preferences.subtitleScale, 1.8, "the Settings slider's most")
        model.resetSubtitleSize()
        XCTAssertEqual(preferences.subtitleScale, 1)
        XCTAssertEqual(model.hud?.text, "Subtitles 100%")
    }

    func testPictureSubtitlesKeepTheirSizeAndSayWhy() async throws {
        let film = HuntPUBCase.root.appendingPathComponent("Fixtures/bitmap-dvdsub.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: film.path), "no bitmap fixture")
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = try await opened(film, preferences)
        defer { model.shutdown() }
        let track = try XCTUnwrap(model.embeddedSubtitleTracks.first { $0.isBitmapSubtitle })
        model.selectSubtitleTrack(track.id)
        await waitUntil { model.selectedSubtitleTrackID == track.id }
        XCTAssertEqual(model.subtitleSizeUnavailableReason, "Picture subtitles keep their own size")
        model.stepSubtitleSize(by: 1)
        XCTAssertEqual(preferences.subtitleScale, 1, "nothing changes")
        XCTAssertEqual(model.hud?.text, "Picture subtitles keep their own size")
        model.selectSubtitleTrack(nil)
        await waitUntil { model.selectedSubtitleTrackID == nil }
        XCTAssertNil(model.subtitleSizeUnavailableReason)
    }

    func testTheSubtitlesMenuHasTheThreeItemsWithKeys() throws {
        final class Token {}
        let binary = Bundle(for: Token.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--menus"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
        var keys: [String: String] = [:]
        for line in lines where line.count > 1 { keys[line[0]] = line[1] }
        XCTAssertEqual(keys["Subtitles ▸ Larger"], "⌥=")
        XCTAssertEqual(keys["Subtitles ▸ Smaller"], "⌥-")
        XCTAssertEqual(keys["Subtitles ▸ Default Size"], "⌥0")
        XCTAssertEqual(ShortcutCatalog.fullNames["Subtitles ▸ Larger"], "Larger Subtitles", "Keyboard Shortcuts shows the item without its menu")
        XCTAssertNotNil(ReelHelpTopic.all.flatMap(\.lines).first { $0.command == "Subtitles ▸ Larger" })
    }
}
