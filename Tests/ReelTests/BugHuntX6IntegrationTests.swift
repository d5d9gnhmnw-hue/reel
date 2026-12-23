import XCTest
@testable import Reel

/// Hunt X6, area 3: what is donated to Spotlight and Handoff, and the other doors (Services, scripting, App Intents) with hostile input.
@MainActor
final class BugHuntX6IntegrationTests: XCTestCase {
    /// A file in a hidden folder is refused when the activity is continued, so it must not be donated (its name would sit in Spotlight for nothing).
    func testFilesInHiddenFoldersAreNeverDonated() {
        for path in ["/Users/x/.private/a.mkv", "/Users/x/Movies/.hidden/a.mkv", "/Users/x/Movies/.a.mkv", "/Volumes/Disk/.Trashes/501/a.mkv"] {
            XCTAssertNil(ActivityDonation.payload(url: URL(fileURLWithPath: path), title: "A", position: 5, duration: 100, isLive: false), path)
        }
        XCTAssertNotNil(ActivityDonation.payload(url: URL(fileURLWithPath: "/Users/x/Movies/a.mkv"), title: "A", position: 5, duration: 100, isLive: false))
    }

    /// Hostile activity contents never trap and are refused or accepted under the link rules.
    func testHostileActivityContentsNeverTrap() {
        let weird: [Any] = [NSNull(), "", String(repeating: "a", count: 100_000), NSNumber(value: Double.infinity), [1, 2], ["x": 1], Data([1]), Date(), NSNumber(value: Int64.max), "/\u{0}/a.mkv", "/Users/../../etc/a.mkv", "file:///etc/passwd", "~/a.mkv"]
        for a in weird { for b in weird {
            _ = ActivityDonation.request(from: ["path": a, "position": b], home: NSHomeDirectory())
            _ = ActivityDonation.request(from: [AnyHashable(1): a, "path": b], home: NSHomeDirectory())
        } }
    }

    /// A pasteboard with hundreds of files, a gigantic text, a null byte, or nothing at all never traps and never opens more than the cap.
    func testServicesWithHostilePasteboards() {
        let control = ExternalControl()
        var opened: [URL] = []
        control.openTargets = { opened = $0 }
        let home = NSTemporaryDirectory()
        control.home = home
        let board = NSPasteboard(name: NSPasteboard.Name("x6-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        XCTAssertFalse(ReelServices.shared.handle(board, control: control).succeeded)
        board.clearContents(); board.setString(String(repeating: "x", count: 5_000_000), forType: .string)
        XCTAssertFalse(ReelServices.shared.handle(board, control: control).succeeded)
        board.clearContents(); board.setString("/etc/passwd\u{0}", forType: .string)
        XCTAssertFalse(ReelServices.shared.handle(board, control: control).succeeded)
        board.clearContents(); board.setString("https://user:pw@example.com/a.m3u8", forType: .string)
        let outcome = ReelServices.shared.handle(board, control: control)
        XCTAssertFalse(outcome.message.contains("pw"), outcome.message)
        board.clearContents()
        board.writeObjects((0..<400).map { URL(fileURLWithPath: "/etc/hosts-\($0).mkv") as NSURL })
        _ = ReelServices.shared.handle(board, control: control)
        XCTAssertLessThanOrEqual(opened.count, ReelServices.maximumItems)
    }
}

/// The doors every intent and AppleScript command goes through, hit with hostile numbers and text, with and without a video open.
@MainActor
final class BugHuntX6ControlTests: ExternalControlTestCase {
    func testHostileValuesNeverTrapWithOrWithoutAVideo() async throws {
        let numbers: [Double] = [.nan, .infinity, -.infinity, 0, -0.0, 1, -1, 1e300, -1e300, Double.leastNonzeroMagnitude, Double(Int.max), 4.0000001, 0.2499999, 200.0000001]
        var strings = ["", " ", "NaN", "inf", "-inf", "1e999", "99999999999999999999999", "+", "-", ":", "::", "1:2:3:4:5", "-1:00", "+1h", "1h23m45s67ms", "\u{0}", "٣:٢٠", String(repeating: "9", count: 100_000), String(repeating: ":", count: 5000), "0x10", "1,5"]
        var g = SystemRandomNumberGenerator()
        for _ in 0..<500 { strings.append(String((0..<Int.random(in: 1...30, using: &g)).map { _ in "0123456789:.+-hms ".randomElement(using: &g)! })) }
        func storm(_ target: PlayerModel?) {
            aim(target)
            for n in numbers {
                _ = control.seek(to: n, via: .shortcuts); _ = control.skip(by: n, via: .shortcuts)
                _ = control.setVolume(percent: n, via: .shortcuts); _ = control.setRate(n, via: .shortcuts)
            }
            for t in strings {
                _ = control.seek(toText: t, via: .shortcuts); _ = control.chooseAudioTrack(named: t, via: .shortcuts); _ = control.chooseSubtitleTrack(named: t, via: .shortcuts)
            }
        }
        control.openTargets = { _ in }; ExternalControl.shared.openTargets = { _ in }
        storm(nil)
        let model = try await readyModel("x6-control.mkv", seconds: 20)
        defer { model.shutdown() }
        storm(model)
        XCTAssertTrue(model.volume.isFinite && Double(model.volume) >= 0 && Double(model.volume) <= PlayerModel.maxVolume + 0.001, "volume \(model.volume)")
        XCTAssertTrue(model.rate.isFinite && model.rate >= 0.25 && model.rate <= 4)
        XCTAssertTrue(model.displayTime.isFinite && model.displayTime >= 0)
    }
}
