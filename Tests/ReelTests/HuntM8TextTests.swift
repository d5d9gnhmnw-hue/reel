import XCTest
@testable import Reel

/// Merge check of 1.0.8: what the new Help window and What's New say is what Reel does.
@MainActor
final class HuntM8TextTests: XCTestCase {
    /// The Open panel takes no folder (Open Disc and a drop do), so the Help may not send anybody there with one.
    func testTheHelpPromisesNoFoldersInTheOpenPanel() throws {
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/App/WindowManager.swift"), encoding: .utf8)
        let panel = try XCTUnwrap(source.components(separatedBy: "func showOpenPanel()").last?.components(separatedBy: "panel.begin").first)
        let line = try XCTUnwrap(ReelHelpTopic.all.flatMap(\.lines).first { $0.command == "File ▸ Open…" })
        let offered = line.text.components(separatedBy: ";")[0]
        XCTAssertEqual(offered.contains("folder"), panel.contains("canChooseDirectories = true"), line.text)
        XCTAssertTrue(line.text.contains("folder"), "a folder can be dropped, and people look for it here")
        XCTAssertTrue(panel.contains("playlists") && panel.contains("disc images"), "the panel's own line names what can be chosen in it")
    }

    /// The first word of a line gets a capital, but not this one.
    func testWhatsNewSpellsIPhoneAsAppleDoes() throws {
        let text = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        XCTAssertFalse(text.contains("IPhone"))
        XCTAssertFalse(text.contains("IPad"))
    }
}
