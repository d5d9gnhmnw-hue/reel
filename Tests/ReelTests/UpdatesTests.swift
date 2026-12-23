import XCTest
@testable import Reel

@MainActor
final class UpdatesTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32).base64EncodedString()
    private func info(feed: String = "https://github.com/o/r/releases/latest/download/appcast.xml", key: String? = nil, signed: Bool = true) -> [String: Any] {
        ["SUFeedURL": feed, "SUPublicEDKey": key ?? self.key, "SURequireSignedFeed": signed, "SUVerifyUpdateBeforeExtraction": true]
    }

    func testConfigurationNeedsAFeedAKeyAndSigning() {
        XCTAssertNotNil(UpdateConfiguration(info: info()))
        XCTAssertNil(UpdateConfiguration(info: [:]))
        XCTAssertNil(UpdateConfiguration(info: info(feed: "")))
        XCTAssertNil(UpdateConfiguration(info: info(feed: "http://github.com/o/r/appcast.xml")))
        XCTAssertNil(UpdateConfiguration(info: info(feed: "http://127.0.0.1:1/appcast.xml")))
        XCTAssertNil(UpdateConfiguration(info: info(feed: "https://github.com.example.org/appcast.xml")))
        XCTAssertNil(UpdateConfiguration(info: info(key: "")))
        XCTAssertNil(UpdateConfiguration(info: info(key: Data(repeating: 7, count: 31).base64EncodedString())))
        XCTAssertNil(UpdateConfiguration(info: info(signed: false)))
    }

    func testNoUpdaterUnderTests() {
        XCTAssertNil(UpdateController.make(info: info(), isolated: true))
        XCTAssertNil(UpdateController.shared)
    }

    func testBusyReasons() {
        XCTAssertNil(UpdateBusy().reason)
        var busy = UpdateBusy()
        busy.hasUnsavedSheet = { true }
        XCTAssertEqual(busy.reason, "has a dialog open that is not finished")
        busy.isEditing = { true }
        XCTAssertEqual(busy.reason, "is still saving changes to a file")
        busy.isSending = { true }
        XCTAssertEqual(busy.reason, "is still casting or streaming")
        busy.isConverting = { true }
        XCTAssertEqual(busy.reason, "is still converting")
        busy.isRecording = { true }
        XCTAssertEqual(busy.reason, "is still recording")
    }

    func testInstallWaitsWhileBusyAndRunsOnce() {
        let controller = UpdateController()
        var recording = true, installs = 0, told: [String] = []
        controller.busy.isRecording = { recording }
        controller.tell = { told.append($0) }
        XCTAssertTrue(controller.postponeIfBusy { installs += 1 })
        XCTAssertEqual(told.count, 1)
        controller.installWaitingUpdate()
        XCTAssertEqual(installs, 0)
        recording = false
        XCTAssertEqual(installs, 0, "nothing restarts Reel by itself")
        controller.installWaitingUpdate()
        controller.installWaitingUpdate()
        XCTAssertEqual(installs, 1)
        XCTAssertFalse(controller.isInstallWaiting)
        XCTAssertFalse(controller.postponeIfBusy {})
    }

    func testScheduledWindowNeverComesOverAFilm() {
        let controller = UpdateController()
        XCTAssertTrue(controller.mayShowScheduled(immediateFocus: true))
        XCTAssertFalse(controller.mayShowScheduled(immediateFocus: false))
        controller.isPlaying = { true }
        XCTAssertFalse(controller.mayShowScheduled(immediateFocus: true))
    }

    func testMenuTitles() {
        XCTAssertEqual(UpdateMenuItem.title(waitingVersion: nil, isInstallWaiting: false), "Check for Updates…")
        XCTAssertEqual(UpdateMenuItem.title(waitingVersion: "1.0.6", isInstallWaiting: false), "Update to Reel 1.0.6…")
        XCTAssertEqual(UpdateMenuItem.title(waitingVersion: "1.0.6", isInstallWaiting: true), "Install Update and Reopen")
    }

    /// What may stand in Resources/updates.conf: nothing (updates off), or a repository and a public key together.
    private func isWholeConfiguration(_ text: String) -> Bool {
        return text == "REPOSITORY=\nPUBLIC_KEY=\n" ||
            text.range(of: "^REPOSITORY=[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+\nPUBLIC_KEY=[A-Za-z0-9+/]{43}=\n$", options: .regularExpression) != nil
    }

    func testAHalfFilledConfigurationIsRefused() {
        XCTAssertTrue(isWholeConfiguration("REPOSITORY=\nPUBLIC_KEY=\n"))
        XCTAssertTrue(isWholeConfiguration("REPOSITORY=owner/reel\nPUBLIC_KEY=\(key)\n"))
        for half in ["REPOSITORY=owner/reel\nPUBLIC_KEY=\n", "REPOSITORY=\nPUBLIC_KEY=\(key)\n", "REPOSITORY=owner\nPUBLIC_KEY=\(key)\n",
                     "REPOSITORY=owner/reel\nPUBLIC_KEY=short=\n", ""] {
            XCTAssertFalse(isWholeConfiguration(half), half)
        }
    }

    func testTheShippedConfigurationIsWholeAndOnlyOneFileMakesAnUpdater() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let shipped = try String(contentsOf: root.appendingPathComponent("Resources/updates.conf"), encoding: .utf8)
        XCTAssertTrue(isWholeConfiguration(shipped), "Resources/updates.conf is half filled in: " + shipped)
        let sources = root.appendingPathComponent("Sources/Reel")
        let makers = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && (try? String(contentsOf: $0, encoding: .utf8))?.contains("SPUUpdater(") == true }
        XCTAssertEqual(makers.map(\.lastPathComponent), ["UpdateController.swift"])
    }
}
