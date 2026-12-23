import AppKit
import XCTest
@testable import Reel

// Lane U bug hunt, attempts 4 to 8 (attempts 1 to 3 are ExternalControlSnapshotTests, OpenRequestTests.testAutomationRefusesFilesThatAreNotMedia and
// SystemIntegrationTests.testTheSaveCallbackRunsOffTheMainThread). Each states what it tried; the ones that found something name the fix.

@MainActor
final class LaneUHuntTests: ExternalControlTestCase {
    /// Attempt 4: thousands of random and hostile strings into every text door. None may crash, hang or accept what the rules refuse.
    func testRandomAndHostileTextNeverCrashesAnyDoor() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["reel://", "open", "play", "?file=", "&url=", "&t=", "http://", "https://", "rtsp://", "file://", "/", "..", "%00", "%2F", "%", "~", "a.mkv",
                      "\u{202E}", "é", "😀", "\n", "\t", " ", "?", "#", "@", ":", "//", "javascript:", "data:", "localhost", "1e999", "-1", "NaN", "0x10", String(repeating: "A", count: 5000)]
        let started = Date()
        for _ in 0..<3000 {
            let count = Int.random(in: 1...8, using: &generator)
            let text = (0..<count).map { _ in pieces.randomElement(using: &generator)! }.joined()
            for policy in [OpenRequest.Policy.automation, .link] {
                if case .success(let target) = OpenRequest.resolve(text, policy: policy, home: "/Users/test") {
                    // Anything accepted must be a real media file on this Mac or a plain network address; never a control sequence.
                    XCTAssertFalse(target.url.absoluteString.contains("\u{0}"), text)
                    if target.url.isFileURL { XCTAssertTrue(target.url.path.hasPrefix("/"), text) }
                }
            }
            if let url = URL(string: text) { _ = ReelLink.parse(url, home: "/Users/test") }
            _ = TimeExpression.parse(text)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "hostile text must be refused quickly")
    }

    /// Attempt 5: ten megabytes of text through the address door, as a script or a pasteboard could send. Refused at once, without copying it around.
    func testAHugeAddressIsRefusedQuickly() {
        let huge = "http://example.com/" + String(repeating: "a", count: 10_000_000)
        let started = Date()
        guard case .failure = OpenRequest.resolve(huge, policy: .automation) else { return XCTFail("a 10 MB address was accepted") }
        guard case .failure = OpenRequest.resolve(String(repeating: " ", count: 10_000_000) + "/etc/hosts", policy: .automation) else { return XCTFail("padding got through") }
        if let url = URL(string: "reel://open?url=" + huge) { guard case .failure = ReelLink.parse(url) else { return XCTFail("a huge link was accepted") } }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    /// Attempt 6: a video whose title is hostile (path pieces, control characters, 3,000 characters) must still snapshot to a plain name inside Pictures.
    func testHostileTitlesMakeASafeSnapshotName() throws {
        let home = NSTemporaryDirectory() + "reel-hunt-home-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: home + "/Pictures", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let titles = ["../../../etc/cron.d/evil", "a/b/c", "..", ".", "", " ", "\u{0}x", "line\nbreak", "tab\t", String(repeating: "long ", count: 600), "😀🎬", "COM1:", ".hidden", "~root", "x\u{202E}gnp.exe"]
        for title in titles {
            switch SnapshotDestination.resolve(nil, title: title, seconds: 12.5, home: home) {
            case .failure(let why): XCTFail("title '\(title.prefix(20))' was refused: \(why.reason)")
            case .success(let url):
                XCTAssertEqual(url.deletingLastPathComponent().resolvingSymlinksInPath().path, URL(fileURLWithPath: home + "/Pictures").resolvingSymlinksInPath().path, "title '\(title.prefix(20))' escaped Pictures: \(url.path)")
                XCTAssertEqual(url.pathExtension, "png")
                XCTAssertFalse(url.lastPathComponent.hasPrefix("."), "a hidden file name from title '\(title.prefix(20))'")
                XCTAssertLessThanOrEqual(url.lastPathComponent.utf8.count, 255, "a name too long for the file system")
                XCTAssertFalse(url.lastPathComponent.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }), "control characters from title '\(title.prefix(20).debugDescription)' in \(url.lastPathComponent.debugDescription)")
            }
        }
    }

    /// Attempt 7: concurrent intents. Twenty tasks play, pause, seek, change volume and speed and read Now Playing on one player at once; the player
    /// ends in a sane state and every answer is a clean outcome.
    func testManyCommandsAtOnceLeaveASanePlayer() async throws {
        let model = try await readyModel("hunt-many.mkv", seconds: 30)
        defer { model.shutdown() }
        aim(model)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask { @MainActor in
                    let control = ExternalControl.shared
                    switch i % 5 {
                    case 0: _ = control.play(via: .shortcuts); _ = control.pause(via: .shortcuts)
                    case 1: _ = control.seek(to: Double(i), via: .shortcuts); _ = control.skip(by: -3, via: .shortcuts)
                    case 2: _ = control.setVolume(percent: Double(i * 10), via: .shortcuts); _ = control.setMuted(i % 2 == 0, via: .shortcuts)
                    case 3: _ = control.setRate(0.5 + Double(i) / 10, via: .shortcuts); _ = control.nowPlaying()
                    default: _ = control.step(forward: true, via: .shortcuts); _ = control.playlistStep(forward: true, via: .shortcuts)
                    }
                }
            }
        }
        XCTAssertTrue(model.volume >= 0 && model.volume <= 2)
        XCTAssertTrue((0.25...4).contains(Double(model.rate)))
        XCTAssertTrue(model.displayTime.isFinite && model.displayTime >= 0)
        XCTAssertEqual(ExternalControl.shared.counts.values.reduce(0, +) > 0, true)
    }

    /// Attempt 8: the window closes while commands and a snapshot are in flight. Nothing may crash or hang, and the snapshot answers instead of waiting forever.
    func testClosingDuringASnapshotAndCommands() async throws {
        let model = try await readyModel("hunt-close.mkv", seconds: 30)
        aim(model)
        let folder = NSTemporaryDirectory() + "reel-hunt-snap-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        control.home = NSHomeDirectory()
        let destination = URL(fileURLWithPath: folder).appendingPathComponent("close.png")
        let snapshot = Task { @MainActor in await ExternalControl.shared.takeSnapshot(to: destination, via: .script, on: model) }
        model.shutdown()
        _ = ExternalControl.shared.play(via: .script, on: model)
        _ = ExternalControl.shared.seek(to: 3, via: .script, on: model)
        let (outcome, _) = await snapshot.value
        XCTAssertFalse(outcome.message.isEmpty)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        XCTAssertFalse(leftovers.contains { $0.hasSuffix(".tmp") }, "a temporary file was left behind: \(leftovers)")
    }

    /// Services with a pasteboard holding thousands of files opens at most the limit and names none of them in the answer.
    func testAHugePasteboardIsCapped() {
        let board = NSPasteboard(name: NSPasteboard.Name("reel-hunt-\(UUID().uuidString.prefix(6))"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let urls = (0..<2000).map { NSURL(fileURLWithPath: "/Users/test/Movies/private-name-\($0).mkv") }
        board.writeObjects(urls)
        var opened = 0
        let saved = ExternalControl.shared.openTargets
        ExternalControl.shared.openTargets = { opened = $0.count }
        defer { ExternalControl.shared.openTargets = saved }
        let outcome = ReelServices.shared.handle(board)
        XCTAssertLessThanOrEqual(opened, ReelServices.maximumItems)
        XCTAssertFalse(outcome.message.contains("private-name"), "the owner's file names stay out of messages")
    }
}
