import XCTest
@testable import Reel

/// Next, Previous and the end of a file pass over playlist entries whose file is gone: dimmed in the list, one message with the count, and a
/// list of nothing but missing files ends instead of looping.
@MainActor
final class PlaylistSkipTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }
    private func gone(_ tag: String) -> URL { URL(fileURLWithPath: "/private/tmp/reel-missing-\(UUID().uuidString)-\(tag).mp4") }

    private func model(opening items: [URL], repeatMode: Playlist.RepeatMode = .off) async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        var list = Playlist.explicit(items)
        list.repeatMode = repeatMode
        model.open(items[0], playlist: list)
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.status, .ready)
        return model
    }

    func testNextPassesOverMissingEntriesAndSaysHowMany() async throws {
        let a = fixture("pattern-h264-aac.mp4"), b = fixture("bands-sdr.mp4")
        let m1 = gone("one"), m2 = gone("two")
        let model = try await model(opening: [a, m1, m2, b])
        model.openNext()
        XCTAssertEqual(model.playlist.current, b)
        XCTAssertEqual(model.hud?.text, "Skipped 2 missing files")
        XCTAssertTrue(PlaylistMetadata.shared.isMissing(m1) && PlaylistMetadata.shared.isMissing(m2), "dimmed in the list")
        XCTAssertEqual(model.playlist.items.count, 4, "the entries stay")
        model.close()
    }

    func testOneSkippedFileIsSingular() async throws {
        let a = fixture("pattern-h264-aac.mp4"), b = fixture("bands-sdr.mp4")
        let model = try await model(opening: [a, gone("only"), b])
        model.openNext()
        XCTAssertEqual(model.playlist.current, b)
        XCTAssertEqual(model.hud?.text, "Skipped 1 missing file")
        model.close()
    }

    func testPreviousPassesOverMissingEntriesToo() async throws {
        let a = fixture("pattern-h264-aac.mp4"), b = fixture("bands-sdr.mp4")
        let model = try await model(opening: [a, gone("mid"), b])
        model.openNext()
        for _ in 0..<100 where model.status != .ready || model.url != b { try await Task.sleep(for: .milliseconds(100)) }
        model.openPrevious()
        XCTAssertEqual(model.playlist.current, a)
        XCTAssertEqual(model.hud?.text, "Skipped 1 missing file")
        model.close()
    }

    func testAListOfNothingButMissingFilesEndsInsteadOfLooping() async throws {
        let a = fixture("pattern-h264-aac.mp4")
        for mode in [Playlist.RepeatMode.off, .all] {
            let model = try await model(opening: [a, gone("x"), gone("y"), gone("z")], repeatMode: mode)
            XCTAssertFalse(model.stepInPlaylist(forward: true), "nothing to play: \(mode)")
            XCTAssertEqual(model.playlist.current, a, "stays on the file that is playing")
            XCTAssertEqual(model.hud?.text, "Nothing to play: 3 files are missing")
            model.close()
        }
    }

    func testShuffleOverMostlyMissingEntriesStillEnds() async throws {
        let a = fixture("pattern-h264-aac.mp4"), b = fixture("bands-sdr.mp4")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        var list = Playlist.explicit([a, gone("1"), gone("2"), gone("3"), b])
        list.setShuffle(true)
        model.open(a, playlist: list)
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        let start = Date()
        XCTAssertTrue(model.stepInPlaylist(forward: true))
        XCTAssertEqual(model.playlist.current, b, "the one other file that exists")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        model.close()
    }
}
