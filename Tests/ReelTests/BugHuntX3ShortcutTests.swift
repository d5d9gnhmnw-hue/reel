import XCTest
@testable import Reel

/// Hunt X3, area 5: shortcut files that spell a key in a way the recorder never produces.
final class BugHuntX3ShortcutTests: XCTestCase {
    private func file(_ entries: [(String, String, [String])]) -> Data {
        let list = entries.map { "{\"command\":\"\($0.0)\",\"key\":\"\($0.1)\",\"modifiers\":[\($0.2.map { "\"\($0)\"" }.joined(separator: ","))]}" }.joined(separator: ",")
        return Data("{\"format\":\"Reel Shortcuts\",\"version\":1,\"shortcuts\":[\(list)]}".utf8)
    }

    /// The recorder drops Shift from a symbol that Shift makes ("+" is Shift-"="); a file that spells it with Shift must mean the same shortcut.
    func testShiftedSymbolInAFileEqualsTheRecordedOne() throws {
        XCTAssertEqual(ShortcutBinding.fromFile(key: "+", modifiers: ["shift", "command"]), ShortcutBinding(key: "+", flags: [.command]))
        XCTAssertEqual(ShortcutBinding.fromFile(key: "?", modifiers: ["shift"]), ShortcutBinding(key: "?", flags: []))
        // A digit is a key of its own: Shift-1 stays Shift-1.
        XCTAssertEqual(ShortcutBinding.fromFile(key: "1", modifiers: ["shift"])?.flags, [.shift])
        // Letters and named keys keep Shift.
        XCTAssertEqual(ShortcutBinding.fromFile(key: "a", modifiers: ["shift"])?.flags, [.shift])
        XCTAssertEqual(ShortcutBinding.fromFile(key: "up", modifiers: ["shift"])?.flags, [.shift])
    }

    func testHostileFilesAreRefusedOrSkippedNeverCrash() throws {
        XCTAssertThrowsError(try ShortcutOverrides.parse(Data(repeating: 0x7B, count: 100_000)))
        XCTAssertThrowsError(try ShortcutOverrides.parse(Data(String(repeating: "[", count: 5000).utf8)))
        XCTAssertThrowsError(try ShortcutOverrides.parse(Data(count: 300_000)))
        let odd = try ShortcutOverrides.parse(file([("A ▸ B", "a\u{301}", []), ("D", "\u{F704}", []), ("E", "A", []), ("F", "q", ["command"]),
                                                    ("G", "x", ["command", "command", "shift", "option", "control"]), ("H", "x", ["hyper"]), ("I", "", ["command"])]))
        XCTAssertEqual(odd.accepted.count, 0, "\(odd.accepted)")
        XCTAssertEqual(odd.skipped.count, 7)
    }
}

/// Hunt X3, area 2: when the projection's display link may sleep.
final class BugHuntX3ProjectionIdleTests: XCTestCase {
    func testPausedWithADrawnPictureSleeps() {
        XCTAssertTrue(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: true, waitingFor: nil, nudged: false))
    }

    func testAnythingMovingKeepsItAwake() {
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: true, gliding: false, playing: false, drewAPicture: true, waitingFor: nil, nudged: false))
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: false, gliding: true, playing: false, drewAPicture: true, waitingFor: nil, nudged: false))
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: true, drewAPicture: true, waitingFor: nil, nudged: false))
    }

    /// A paused video whose picture never arrives, even after the one nudge, used to keep the link at the display's rate for good.
    func testPausedWithNoPictureEverSleepsAfterTheNudgeWentUnanswered() {
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: false, waitingFor: 1, nudged: false))
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: false, waitingFor: 1, nudged: true))
        XCTAssertTrue(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: false, waitingFor: 4, nudged: true))
        XCTAssertFalse(ProjectionLayerView.mayStopTicking(dirty: false, gliding: false, playing: false, drewAPicture: false, waitingFor: nil, nudged: false), "before the first picture it keeps looking")
    }
}
