import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Check of the merged 1.0.9: Open URL in a window of its own, and a display that falls back slowly.
final class HuntHDR1MergeTests: HDR1Case {
    private static let chosen = "https://example.com/chosen.mp4", pasted = "https://example.com/pasted.mp4"

    private func box(in window: NSWindow) -> NSComboBox? {
        var queue = [window.contentView].compactMap { $0 }
        while let view = queue.popLast() {
            if let found = view as? NSComboBox { return found }
            queue += view.subviews
        }
        return nil
    }

    /// Without a player window in front Open URL is a modal window. An address chosen from its list, then Return: that one opens, not what was in the box before.
    func testAnAddressFromTheListOpensAlsoInAWindowOfItsOwn() throws {
        StreamHistory.shared.clear()
        defer { StreamHistory.shared.clear() }
        StreamHistory.shared.note(try XCTUnwrap(URL(string: Self.chosen)))
        for pasted in [nil, Self.pasted] {
            var opened: [String] = [], step = 0, done = false
            let began = Date()
            let timer = Timer(timeInterval: 0.3, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard let window = NSApp.modalWindow else { return }
                    // Return opens nothing when the choice did not arrive: the dialog is ended by force, so that a fault cannot hold the run.
                    if Date().timeIntervalSince(began) > 10 { NSApp.abortModal(); timer.invalidate(); return }
                    guard let box = self.box(in: window) else { return }
                    step += 1
                    if step == 1 { box.selectItem(at: 0) }
                    if step == 4, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                               context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { NSApp.postEvent(event, atStart: false) }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            RunLoop.main.perform { MainActor.assumeIsolated { OpenStreamSheet.ask(pasteboardText: pasted, model: nil) { opened.append($0.url.absoluteString) }; done = true } }
            wait(upTo: 15) { done }
            timer.invalidate()
            XCTAssertEqual(opened, [Self.chosen], "in the box before: \(pasted ?? "nothing")")
        }
    }

    /// The same as a sheet of the player window, where it was right.
    func testAnAddressFromTheListOpensInTheSheet() throws {
        StreamHistory.shared.clear()
        defer { StreamHistory.shared.clear() }
        StreamHistory.shared.note(try XCTUnwrap(URL(string: Self.chosen)))
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        defer { controller.model.shutdown(); window.close() }
        var opened: [String] = []
        OpenStreamSheet.ask(pasteboardText: Self.pasted, model: controller.model) { opened.append($0.url.absoluteString) }
        let sheet = try XCTUnwrap(window.attachedSheet, "not a sheet of the player window")
        XCTAssertTrue(wait(upTo: 5) { self.box(in: sheet) != nil })
        let box = try XCTUnwrap(box(in: sheet))
        XCTAssertEqual(box.stringValue, Self.pasted)
        box.selectItem(at: 0)
        spin(0.3)   // the box shows the choice at once, the dialog has it one turn of the run loop later; nobody presses Return within that turn
        XCTAssertEqual(box.stringValue, Self.chosen)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(wait(upTo: 5) { !opened.isEmpty })
        XCTAssertEqual(opened, [Self.chosen])
    }

    /// The display answers only a stronger request and falls back slowly, later than an answer has to last: the interface must not go bright and plain for good.
    func testADisplayThatFallsSlowlyDoesNotStartEndlessRounds() {
        HDRRequestCheck.workingStep = .quiet
        defer { HDRRequestCheck.workingStep = .quiet }
        for fall in [0.05, 0.14, 0.3] {   // a hundredth of the real times: 5, 14 and 30 seconds
            HDRRequestCheck.workingStep = .quiet
            var step = HDRRequestStep.quiet, raisedUntil = Date.distantPast, asks = 0
            func live() -> Double {
                if step != .quiet { raisedUntil = Date().addingTimeInterval(fall); return 4 }
                return Date() < raisedUntil ? 4 : 1
            }
            let check = HDRRequestCheck(delay: 0.02, lasting: 0.1, read: { .init(live: live(), potential: 4, isSeen: true) }, ask: { _ = live(); step = $0; asks += 1 })
            check.begin()
            let end = Date().addingTimeInterval(2)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); check.noteReading() }
            XCTAssertLessThanOrEqual(asks, 6, "falls after \(Int(fall * 100)) s")
            XCTAssertEqual(check.outcome, .answered)
            XCTAssertEqual(HDRRequestCheck.workingStep, .whole)
            check.end()
        }
    }
}

final class HuntHDR1AlertPlaceTests: XCTestCase {
    /// A message of its own comes up on the display the person works on, whichever one that is, and never above its top.
    func testAMessageComesUpOnTheDisplayInUse() {
        let displays = [CGRect(x: 0, y: 0, width: 1512, height: 944), CGRect(x: 1512, y: -300, width: 2560, height: 1410), CGRect(x: -1920, y: 400, width: 1920, height: 1055)]
        for visible in displays {
            for size in [CGSize(width: 260, height: 180), CGSize(width: 420, height: 600)] {
                let frame = CGRect(origin: ReelAlert.place(size, in: visible), size: size)
                XCTAssertTrue(visible.contains(frame), "\(frame) in \(visible)")
                XCTAssertEqual(frame.midX, visible.midX, accuracy: 1)
                XCTAssertGreaterThan(frame.midY, visible.midY)
            }
            let tall = CGSize(width: 260, height: visible.height + 500)
            XCTAssertLessThanOrEqual(ReelAlert.place(tall, in: visible).y + tall.height, visible.maxY)
        }
    }
}
