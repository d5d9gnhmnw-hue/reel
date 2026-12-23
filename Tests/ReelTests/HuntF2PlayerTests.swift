import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Audit findings 4 (online subtitles and the next video), 5 (the pointer), 7 (opening screen), 15 (control bar after a sheet).
@MainActor
final class HuntF2PlayerTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func clip(_ name: String, seconds: Double = 30) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make(name, ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    // MARK: 4

    private func onlineModel() throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.preferences.resumePlayback = false
        model.onlineEnv.credentials = OpenSubtitlesCredentials(store: MemorySecretStore())
        model.onlineEnv.credentials.save(apiKey: "K", username: "u", password: "p")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("huntf2-online-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        model.onlineEnv.store = OnlineSubtitleStore(directory: dir)
        model.onlineEnv.makeClient = { OpenSubtitlesClient(apiKey: $0, session: OpenSubtitlesClient.makeSession(protocolClasses: [StubSubtitleProtocol.self]), userAgent: "Reel v9.9") }
        model.preferences.defaults.set(true, forKey: PlayerModel.onlineConsentKey)
        return model
    }

    private let result = OnlineSubtitleResult(fileID: 5, fileName: "x.srt", language: "en", release: "Rel", downloadCount: 1, hearingImpaired: false, fromTrusted: false, hashMatch: false)

    func testTheSheetClosesAndARunningDownloadIsDroppedWhenAnotherVideoOpens() throws {
        let first = try clip("huntf2-ep1.mp4"), second = try clip("huntf2-ep2.mp4")
        let model = try onlineModel()
        defer { model.shutdown() }
        model.open(first, autoplay: false)
        spin(20) { model.status == .ready }
        StubSubtitleProtocol.reset { r in
            switch r.url?.path {
            case "/api/v1/login": Thread.sleep(forTimeInterval: 1); return (200, [:], try! JSONSerialization.data(withJSONObject: ["token": "T"]))
            case "/api/v1/download": return (200, [:], try! JSONSerialization.data(withJSONObject: ["link": "https://www.opensubtitles.com/d/x.srt"]))
            case "/api/v1/subtitles": return (200, [:], try! JSONSerialization.data(withJSONObject: ["data": []]))
            default: return (200, [:], Data("1\n00:00:01,000 --> 00:00:02,000\nEpisode one\n\n".utf8))
            }
        }
        model.openOnlineSearch()
        spin(5) { model.online.phase == .results }
        model.downloadOnlineSubtitle(result)
        model.open(second, autoplay: false)
        XCTAssertFalse(model.showsOnlineSearch, "the sheet belongs to the video it was opened for")
        spin(20) { model.status == .ready }
        spin(3)
        XCTAssertEqual(model.externalSubtitles.map(\.url.lastPathComponent), [], "the other video's subtitle was loaded into this one")
    }

    // MARK: 5

    /// A sheet (or Command-Tab) takes the keyboard and gives it back with the controls still hidden: the pointer goes away again.
    func testThePointerIsHiddenAgainWhenTheWindowGetsTheKeyboardBack() throws {
        let video = try clip("huntf2-pointer.mp4")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(video, autoplay: false)
        spin(20) { model.status == .ready }
        let controller = PlayerWindowController(model: model)
        let current = WindowManager.shared.current
        defer { controller.window?.close(); model.shutdown(); WindowManager.shared.current = current }
        var hidden: [Bool] = []
        controller.setPointerHidden = { hidden.append($0) }
        controller.isFullScreenForFitting = { true }
        controller.isKeyForPointer = { true }
        controller.pointerIsInWindow = { true }
        model.controlsVisible = false
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertEqual(hidden.last, true)
    }

    func testThePointerIsOnlyHiddenOverTheKeyPlayerWindow() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        defer { controller.window?.close() }
        var hidden: [Bool] = []
        var key = true, inside = true
        controller.setPointerHidden = { hidden.append($0) }
        controller.isFullScreenForFitting = { true }
        controller.isKeyForPointer = { key }
        controller.pointerIsInWindow = { inside }
        for (k, i) in [(true, true), (false, true), (true, false), (false, false)] {
            key = k; inside = i; hidden = []
            controller.updatePointer(controlsShown: false)
            XCTAssertEqual(hidden.last ?? false, k && i, "key \(k), pointer inside \(i)")
            hidden = []
            controller.updatePointer(controlsShown: true)
            XCTAssertFalse(hidden.contains(true))
        }
        key = true; inside = true; hidden = []
        controller.updatePointer(controlsShown: false)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertEqual(hidden.last, false, "another window takes over: the pointer is back")
    }

    // MARK: 7

    /// Pixels that are clearly not black outside the middle of the window (where the spinner is).
    private func litPixels(_ model: PlayerModel) throws -> Int {
        let size = NSSize(width: 960, height: 600)
        let host = NSHostingView(rootView: PlayerRootView(model: model).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var lit = 0
        let w = rep.pixelsWide, h = rep.pixelsHigh
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) where !(abs(x - w / 2) < w / 8 && abs(y - h / 2) < h / 8) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), max(c.redComponent, c.greenComponent, c.blueComponent) > 0.25 { lit += 1 }
            }
        }
        return lit
    }

    func testOpeningShowsBlackAndASpinnerNotTheWelcomeScreen() throws {
        let video = try clip("huntf2-opening.mp4")
        let empty = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertGreaterThan(try litPixels(empty), 50, "the check can see the welcome screen")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(video, autoplay: false)
        defer { model.shutdown() }
        XCTAssertEqual(model.status, .loading)
        XCTAssertFalse(model.hasMedia)
        XCTAssertEqual(try litPixels(model), 0, "the welcome screen shows while the video is opening")
    }

    // MARK: 15

    func testTheControlBarHidesAgainAfterASheetClosesWithTheKeyboard() throws {
        let video = try clip("huntf2-sheet.mp4")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.controlsHideDelay = 1
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(video)
        spin(20) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        model.isPresentingSheet = true
        model.noteActivity()
        spin(1.6)
        XCTAssertTrue(model.controlsVisible, "the bar stays while the sheet is up")
        model.isPresentingSheet = false
        spin(3) { !model.controlsVisible }
        XCTAssertFalse(model.controlsVisible, "the bar never goes away again")
    }

    /// Bug hunt: one sheet hands over to another (Find Subtitles Online ▸ Sync to Sound); the "a sheet is up" flag must stay on.
    func testHandingOverFromOneSheetToAnotherKeepsTheSheetFlag() throws {
        let video = try clip("huntf2-handover.mp4")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(video, autoplay: false)
        spin(20) { model.status == .ready }
        let host = NSHostingView(rootView: PlayerRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        spin(1)
        for (from, to) in [(\PlayerModel.showsOnlineSearch, \PlayerModel.showsSyncSheet), (\PlayerModel.showsSyncSheet, \PlayerModel.showsOnlineSearch)] {
            model[keyPath: from] = true
            spin(3) { model.isPresentingSheet }
            XCTAssertTrue(model.isPresentingSheet, "\(from) up")
            model[keyPath: from] = false
            model[keyPath: to] = true
            spin(3)
            XCTAssertTrue(model.isPresentingSheet, "a sheet is still up after \(to)")
            model[keyPath: to] = false
            spin(1.5) { !model.isPresentingSheet }
            XCTAssertFalse(model.isPresentingSheet)
            spin(1.5)   // let the sheet finish leaving before the next round
        }
    }
}
