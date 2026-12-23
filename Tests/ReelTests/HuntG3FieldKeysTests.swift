import XCTest

/// Editing keys in the playlist search, sent through the built app and its own menu bar (throwaway settings).
final class HuntG3FieldKeysTests: XCTestCase {
    @MainActor
    func testTheArrowKeysMoveTheCaretInThePlaylistSearch() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/bands-sdr.mp4")
        setenv("REEL_SHORTCUT_FIELD", "1", 1)
        defer { unsetenv("REEL_SHORTCUT_FIELD") }
        let (status, output) = try IntegrationLNTests.runReel(["--shortcuts", "--shortcut-play", fixture.path])
        XCTAssertEqual(status, 0, output)
        let lines = output.split(separator: "\n").map(String.init).filter { $0.hasPrefix("field\t") || $0.hasPrefix("typed\t") || $0.hasPrefix("unfocused\t") }
        print(lines.joined(separator: "\n"))
        // Text is "ab cd"; the caret starts after it for Left and Up, before it for Right and Down.
        let expected = ["left\t4,0", "option left\t3,0", "command left\t0,0", "shift command left\t0,5", "shift left\t4,1", "right\t1,0", "option right\t2,0",
                        "command right\t5,0", "shift command right\t0,5", "up\t0,0", "down\t5,0"]
        for line in expected {
            XCTAssertTrue(lines.contains("field\t\(line)\tindex=0"), "wanted \(line); got \(lines.filter { $0.hasPrefix("field\t" + line.prefix { $0 != "\t" } + "\t") })")
        }
        XCTAssertTrue(lines.contains("typed\tm ak\tmuted=false\tpaused=false\tindex=0"), lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains("unfocused\tcommand right\ttaken=false"), "\(lines)")
    }
}
