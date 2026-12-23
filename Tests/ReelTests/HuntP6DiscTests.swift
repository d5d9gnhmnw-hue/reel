import AppKit
import XCTest
@testable import Reel

/// A press in a disc menu may have to read the disc (a drive that has spun down takes seconds): the window does not wait for it.
@MainActor
final class HuntP6DiscTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func menuDisc() throws -> URL {
        let url = root.appendingPathComponent("Fixtures/disc/dvd-menu")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "the menu disc fixture is missing")
        return url
    }

    func testAPressAnArrowAndAHoverDoNotWaitForABusyDisc() throws {
        DiscGuard.helperExecutable = nil
        let stream = try DVDStream(source: try XCTUnwrap(DiscDetector.detect(try menuDisc())), mode: .menu(.title))
        defer { stream.close() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { buffer.deallocate() }
        for _ in 0..<60 where stream.menuState.buttons.isEmpty { _ = stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()) }
        try reelSkipUnless(!stream.menuState.buttons.isEmpty, "the disc menu did not show")
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let disc = stream
        Thread.detachNewThread { disc.holdingDisc { held.signal(); _ = release.wait(timeout: .now() + 4) } }
        XCTAssertEqual(held.wait(timeout: .now() + 2), .success)
        let began = Date()
        stream.activate(button: 1)
        stream.activate(button: 1)
        stream.moveSelection(.right)
        stream.select(button: 2)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5, "the main thread waited for the disc")
        release.signal()
        let end = Date().addingTimeInterval(5)
        while !stream.menuState.activated, Date() < end { usleep(5_000) }
        XCTAssertTrue(stream.menuState.activated, "the press still reaches the disc")
    }

    /// Real arrow keys carry the number pad and function marks.
    func testRealArrowKeysMoveInADiscMenu() throws {
        DiscGuard.helperExecutable = nil
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        defer { model.shutdown(); controller.window?.close() }
        model.open(DiscSelection.menuURL(try menuDisc(), .title))
        let end = Date().addingTimeInterval(30)
        while !model.discMenu.interactive, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        try reelSkipUnless(model.discMenu.interactive, "the disc menu did not show")
        for code: UInt16 in [123, 124, 125, 126] {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: 0, context: nil,
                                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            XCTAssertTrue(model.handleDiscMenuKey(event), "arrow \(code)")
        }
    }

    /// The last minute of the sleep timer: an arrow in the disc's menu counts as a key press, whichever key monitor the system asks first.
    func testAnArrowInADiscMenuStillBringsTheKeepWatchingOffer() throws {
        DiscGuard.helperExecutable = nil
        _ = NSApplication.shared
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { SleepTimer.shared.cancel(); model.shutdown(); window.close() }
        window.makeKeyAndOrderFront(nil)
        model.open(DiscSelection.menuURL(try menuDisc(), .title))
        let end = Date().addingTimeInterval(30)
        while !model.discMenu.interactive, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        try reelSkipUnless(model.discMenu.interactive, "the disc menu did not show")
        let text = PlaylistHarness.function(NSRightArrowFunctionKey)
        var missed: [Int] = []
        for round in 1...12 {
            SleepTimer.shared.start(.minutes(1))
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            XCTAssertFalse(SleepTimer.shared.isOffering, "nothing was pressed yet")
            XCTAssertTrue(model.discMenu.interactive)
            NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 124)!)
            if !SleepTimer.shared.isOffering { missed.append(round) }
            SleepTimer.shared.cancel()
        }
        XCTAssertEqual(missed, [])
    }
}

final class HuntP6PressQueueTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String] = []
        func add(_ s: String) { lock.lock(); kept.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return kept }
    }

    func testNothingPilesUpBehindAPressThatIsUnderWay() {
        let presses = DVDPressQueue(), log = Log()
        let release = DispatchSemaphore(value: 0)
        presses.run(press: true) { _ = release.wait(timeout: .now() + 4); log.add("press") }
        presses.run(press: true) { log.add("second press") }
        presses.run { log.add("arrow") }
        release.signal()
        let end = Date().addingTimeInterval(5)
        while log.all.isEmpty, Date() < end { usleep(5_000) }
        usleep(100_000)
        XCTAssertEqual(log.all, ["press"])
        presses.run { log.add("arrow after") }
        XCTAssertEqual(log.all, ["press", "arrow after"], "with an idle disc the call is done when it returns")
    }
}
