import AppKit
import XCTest
@testable import Reel

/// Lane P5: Help ▸ Reel Help opens a window of Reel's own instead of the system's "Help isn't available", and says only what is true.
@MainActor
final class HuntP5HelpTests: XCTestCase {
    func testTheItemIsReelsOwn() throws {
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("CommandGroup(replacing: .help)"), "the system's item needs a help book, which Reel has not")
        XCTAssertTrue(source.contains(#"Button("Reel Help") { ReelHelpWindow.show() }"#))
        let lines = try ReelCLI.menus().filter { $0.menu == "Help" }
        XCTAssertEqual(lines.first?.title, "Reel Help")
        XCTAssertEqual(lines.first?.shortcut, "⌘?")
        XCTAssertEqual(lines.filter { $0.title == "Reel Help" }.count, 1)
    }

    func testEveryCommandInTheHelpIsInTheMenuBar() throws {
        let menus = Set(try ReelCLI.menus().map { $0.path.components(separatedBy: " ▸ ").map(MenuTitles.stableName(of:)).joined(separator: " ▸ ") })
        XCTAssertGreaterThan(menus.count, 200)
        for line in ReelHelpTopic.all.flatMap(\.lines) { XCTAssertTrue(menus.contains(line.command), line.command) }
    }

    func testTheKeysAreTheOnesTheMenuBarHasNow() {
        let menu = NSMenu(), file = NSMenuItem(title: "File", action: nil, keyEquivalent: ""), items = NSMenu(title: "File")
        file.submenu = items
        menu.addItem(file)
        items.addItem(withTitle: "Open…", action: nil, keyEquivalent: "y")
        XCTAssertEqual(ReelHelpWindow.keys(in: ShortcutCatalog.menuRows(from: menu))["File ▸ Open…"], ["⌘", "Y"])
    }

    func testTheWindowOpensOnceAndCloses() {
        _ = NSApplication.shared
        ReelHelpWindow.show()
        let first = ReelHelpWindow.current
        XCTAssertEqual(first?.title, "Reel Help")
        XCTAssertEqual(first?.contentView?.frame.size, ReelHelpView.size)
        ReelHelpWindow.show()
        XCTAssertTrue(ReelHelpWindow.current === first)
        ReelHelpWindow.close()
        XCTAssertNil(ReelHelpWindow.current)
    }
}
