import AppKit
import XCTest
@testable import Reel

/// Hunt H2: the utility windows (Library, Equalizer, Video Adjustments and the rest) are let go of when they close.
@MainActor
final class HuntH2PanelTests: XCTestCase {
    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func assertReleased(_ name: String, show: () -> NSWindow?, line: UInt = #line) {
        weak var window: NSWindow?
        for _ in 0..<3 {
            autoreleasepool {
                let shown = show()
                XCTAssertNotNil(shown, "\(name): did not open", line: line)
                window = shown
                spin(0.3)
                shown?.close()
            }
            let end = Date().addingTimeInterval(5)
            while Date() < end, window != nil { autoreleasepool { spin(0.1) } }
            XCTAssertNil(window, "\(name): the closed window is still alive", line: line)
        }
    }

    func testTheLibraryWindowAndItsModelAreReleased() {
        weak var model: LibraryModel?
        assertReleased("Library") {
            LibraryWindow.show()
            model = LibraryWindow.viewModel
            return LibraryWindow.current
        }
        XCTAssertNil(model, "the Library's model is still alive")
    }

    func testTheEqualizerWindowIsReleased() {
        assertReleased("Equalizer") { EqualizerWindow.show(); return EqualizerWindow.current }
    }

    func testTheVideoAdjustmentsWindowIsReleased() {
        assertReleased("Video Adjustments") { VideoAdjustmentsWindow.show(); return VideoAdjustmentsWindow.current }
    }

    func testTheShortcutsWindowIsReleased() {
        assertReleased("Keyboard Shortcuts") { KeyboardShortcutsWindow.show(); return KeyboardShortcutsWindow.current }
    }

    func testTheNetworkWindowAndItsModelAreReleased() {
        weak var model: NetworkBrowserModel?
        assertReleased("Network") {
            NetworkBrowserWindow.show()
            model = NetworkBrowserWindow.currentModel
            return NetworkBrowserWindow.current
        }
        XCTAssertNil(model, "the network browser's model is still alive")
    }
}
