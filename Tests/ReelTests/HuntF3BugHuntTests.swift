import AppKit
import XCTest
@testable import Reel

// Lane F3, bug hunt over the Mini Video Player, Picture in Picture and the converting, GIF and Edit Details sheets.

/// A reading of one file that finishes when the test says.
private final class SlowRead: @unchecked Sendable { let go = DispatchSemaphore(value: 0) }

@MainActor
final class HuntF3BugHuntTests: XCTestCase {
    private func video(_ name: String, seconds: Double = 4) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    /// A Convert sheet is open over one window; Convert in another window brings it forward and must not leave that window "behind a sheet".
    func testConvertInASecondWindowDoesNotLeaveItStuck() async throws {
        let url = try video("f3-stuck.mkv")
        let first = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let second = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.orderFrontRegardless()
        defer { ConvertSheetPresenter.dismiss(); host.close(); first.shutdown(); second.shutdown() }
        first.open(url, autoplay: false); second.open(url, autoplay: false)
        await waitFor("ready") { first.status == .ready && second.status == .ready }
        first.isPresentingSheet = true
        ConvertSheetPresenter.present(mode: .convert, source: url, over: host) { first.isPresentingSheet = false }
        second.showConvertSheet(.clip)
        XCTAssertFalse(second.isPresentingSheet, "no sheet opened over this window, so its keys must stay on")
        XCTAssertTrue(first.isPresentingSheet)
    }

    /// Choose File… while the first file is still being read: the older answer must not describe the newer file.
    func testASlowReadingOfTheFileChosenBeforeDoesNotReplaceTheNewOne() async throws {
        let one = try video("f3-old.mkv", seconds: 3), two = try video("f3-new.mkv", seconds: 6)
        let model = ConvertSheetModel(mode: .convert, source: one)
        let slow = SlowRead()
        let real = model.read
        model.read = { url, captions in
            if url == one { slow.go.wait() }
            return real(url, captions)
        }
        let first = Task { await model.probe() }
        await Task.yield()
        await model.choose(source: two)
        XCTAssertEqual(model.info?.url, two)
        slow.go.signal()
        await first.value
        XCTAssertEqual(model.info?.url, two, "the tracks and length shown belong to the file that will be converted")
        XCTAssertFalse(model.isProbing)
    }
}
