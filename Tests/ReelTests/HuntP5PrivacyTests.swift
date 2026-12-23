import XCTest
@testable import Reel

/// Lane P5: what leaves Reel without a file name really has none, and a cleared list is forgotten outside Reel too.
@MainActor
final class HuntP5PrivacyTests: XCTestCase {
    func testAnApostropheInAFileNameDoesNotLeaveWordsInAnExportedLog() {
        let cases = [
            ("Opening '/Users/someone/Movies/Nobody's Private Holiday Film.mkv' for reading", "Opening '<file>' for reading"),
            ("[file @ 0x1] Setting default whitelist for \"/Users/someone/It's \"Our\" Film.mkv\"", "[file @ 0x1] Setting default whitelist for \"<file>\""),
            ("Opening '/Users/someone/a b.mkv' for reading", "Opening '<file>' for reading"),
        ]
        for (line, expected) in cases { XCTAssertEqual(LogRedaction.withoutFileNames(line), expected) }
        // Two paths in one line: rather one too much than a word too few.
        let two = LogRedaction.withoutFileNames("copying '/Users/someone/Anna's Film.mkv' to '/Users/someone/Bob's Copy.mkv' failed")
        XCTAssertFalse(two.contains("Film") || two.contains("Copy") || two.contains("Anna") || two.contains("Bob"), two)
        XCTAssertTrue(two.hasPrefix("copying '<file>'") && two.hasSuffix("failed"), two)
        // Nothing else changes.
        for line in ["Audio renderer didn't start in time", "decoder 'h264' 'aac' opened", "24 pictures/s"] { XCTAssertEqual(LogRedaction.withoutFileNames(line), line) }
    }

    func testAWriteErrorIsRecordedWithoutTheName() {
        let file = URL(fileURLWithPath: "/Users/someone/Movies/Very Private Holiday Film.mp4")
        let error = NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [NSFilePathErrorKey: "/Users/someone/Movies/.Very Private Holiday Film.reel-edit.mp4", "file": file.path])
        let text = LogRedaction.withoutName(of: file, in: "\(error)")
        for word in ["Private", "Holiday", "someone", "Movies"] { XCTAssertFalse(text.contains(word), text) }
        XCTAssertTrue(text.contains("513"), text)
        // A name of one or two letters is not cut out of every word.
        XCTAssertEqual(LogRedaction.withoutName(of: URL(fileURLWithPath: "/Users/someone/a.mp4"), in: "a disk is full"), "a disk is full")
    }

    func testMetadataEditingUsesIt() throws {
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/Metadata/MetadataEditing.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("Writing the new file failed: \\(LogRedaction.withoutName(of: url"))
    }

    func testClearMenuAlsoForgetsWhatTheSystemWasTold() {
        let recents = RecentFiles(stored: [URL(fileURLWithPath: "/Users/someone/a.mkv")])
        var forgotten = 0
        recents.forgetDonated = { forgotten += 1 }
        recents.clear()
        XCTAssertEqual(recents.urls, [])
        XCTAssertEqual(forgotten, 1)
    }

    func testTheForcedSubtitleSwitchIsOffWithSubtitlesOff() throws {
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("forced subtitles still show"), "the rule says otherwise (ForcedSubtitleRuleTests)")
        XCTAssertNotNil(source.range(of: #"\$prefs\.forcedSubtitleRule\)\s+\.disabled\(prefs\.preferredSubtitleLanguage == "off"\)"#, options: .regularExpression))
    }
}
