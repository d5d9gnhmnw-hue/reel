import AppKit
import XCTest
@testable import Reel

/// A link or a continuation that is refused says why, and a link with a time goes straight there.
@MainActor
final class HuntW14LinkTests: HuntO6Case {
    private func refusing() throws -> (ExternalControl, PlayerModel) {
        let home = drive.folder
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        drive.wake()
        let control = ExternalControl(), front = model()
        control.frontModel = { front }
        control.home = home.path
        control.extraTrustedFolders = { [] }
        return (control, front)
    }

    func testARefusedLinkSaysWhy() async throws {
        let (control, front) = try refusing()
        let gone = drive.folder.appendingPathComponent("Movies/gone.mkv").path
        var link = URLComponents(string: "reel://open")!
        link.queryItems = [URLQueryItem(name: "file", value: gone)]
        let outcome = control.openLink(link.url!)
        XCTAssertFalse(outcome.succeeded)
        await wait(3) { front.hud != nil }
        XCTAssertEqual(front.hud?.text, outcome.message)
        XCTAssertEqual(front.hud?.symbol, "exclamationmark.triangle")
    }

    func testARefusedContinuationSaysWhy() async throws {
        let (control, front) = try refusing()
        let outcome = control.continueActivity(["path": "/etc/hosts"])
        XCTAssertFalse(outcome.succeeded)
        await wait(3) { front.hud != nil }
        XCTAssertEqual(front.hud?.symbol, "exclamationmark.triangle")
    }

    func testAScriptGetsTheSentenceBackAndTheWindowSaysNothing() throws {
        let (control, front) = try refusing()
        XCTAssertFalse(control.open("/nonexistent/a.mkv", policy: .automation, via: .script).succeeded)
        XCTAssertNil(front.hud)
    }

    private func linkTime(_ seconds: Double, _ name: String) async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 40)
        Preferences.shared.savePosition(20, for: url, duration: 40)
        defer { Preferences.shared.savePosition(nil, for: url) }
        ExternalControl().openAtTime(url, seconds)
        let model = try XCTUnwrap(WindowManager.shared.current)
        model.isMuted = true
        model.pause()
        var said: [String] = []
        await wait(15) { if let text = model.hud?.text { said.append(text) }; return model.status == .ready }
        await wait(1)
        if let text = model.hud?.text { said.append(text) }
        XCTAssertFalse(said.contains { $0.hasPrefix("Resumed at") }, "\(said.last ?? "")")
        XCTAssertEqual(model.currentTime, seconds, accuracy: 1.5)
        model.shutdown()
    }

    func testALinkWithATimeDoesNotSayResumed() async throws { try await linkTime(12, "w14-link-12.mp4") }
    func testALinkToTheStartDoesNotSayResumed() async throws { try await linkTime(0, "w14-link-0.mp4") }
}
