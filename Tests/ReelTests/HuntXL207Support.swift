import AppKit
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane XP206: the pages of Xelp Streaming in their real window, with the stand-in server behind them. What is measured is what the WINDOW shows, and when.
@MainActor
class XP206Case: XCTestCase {
    var standIn: PlexStandIn!
    var other: PlexStandIn?
    private var transport: PlexURLTransport!
    private var secrets: PlexMemorySecrets!
    private var saved: PlexHouseServices!
    private var savedHDR = InterfaceHDRStrength.off
    private var keepsWindows: (() -> Bool)!
    let house = PlexHouse.shared

    static let home = (rtt: 5, bits: 400_000_000), far = (rtt: 60, bits: 20_000_000)

    override func setUp() async throws {
        _ = NSApplication.shared
        PlexFeature.forced = true
        savedHDR = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .off
        saved = house.services
        keepsWindows = PlexRestoration.systemKeepsWindows
        PlexRestoration.systemKeepsWindows = { false }
        StateIsolation.defaults.removeObject(forKey: "plexPosterSize")
    }

    /// The server with this many titles, behind a way of this kind.
    func start(films: Int = 20_000, shows: Int = 400, episodes: Int = 50_000, season: Int = 50, way: (rtt: Int, bits: Int) = XP206Case.home, motion: Bool = false) throws {
        PlexFlight.shared.reduceMotion = { !motion }
        for (name, value) in [("XP206_FILMS", films), ("XP206_SHOWS", shows), ("XP206_EPISODES", episodes), ("XP206_SEASON", season)] { setenv(name, "\(value)", 1) }
        var options = PlexStandIn.Options()
        options.media = [try PXSeam.fixture("chapters-titled.mkv")]
        options.realDurations = true
        options.seconds = 900
        let standIn = try PlexStandIn(options), transport = PlexURLTransport(), secrets = PlexMemorySecrets()
        (self.standIn, self.transport, self.secrets) = (standIn, transport, secrets)
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        house.services = PlexHouseServices(
            account: account,
            client: { server, justSignedIn in await PlexNet.client(for: server, justSignedIn: justSignedIn, transport: transport, secrets: secrets, account: account) },
            desk: saved.desk,
            browse: { _ in try? standIn.claim() },
            retryWaits: [0.3, 0.3])
        try link(way)
    }

    func link(_ way: (rtt: Int, bits: Int), hole: Double? = nil) throws {
        _ = try standIn.get("/stand-in/link?rtt=\(way.rtt)&bits=\(way.bits)" + (hole.map { "&hole=\($0)" } ?? ""), tv: true)
    }
    func tell(_ path: String, _ query: [String: String]) throws {
        var c = URLComponents()
        c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        let a = try standIn.get("/stand-in/\(path)?" + (c.percentEncodedQuery ?? ""), tv: true)
        XCTAssertEqual(a.status, 200, path)
    }
    /// As another device does it.
    func elsewhere(stoppedAt seconds: Int, _ key: String) throws {
        let a = try standIn.get("/:/timeline?ratingKey=\(key)&key=/library/metadata/\(key)&state=stopped&time=\(seconds * 1000)&duration=6000000", method: "POST", headers: ["X-Plex-Client-Identifier": "another-device"])
        XCTAssertEqual(a.status, 200)
    }
    func elsewhere(watched key: String) throws {
        let a = try standIn.get("/:/scrobble?key=\(key)&identifier=com.plexapp.plugins.library", headers: ["X-Plex-Client-Identifier": "another-device"])
        XCTAssertEqual(a.status, 200)
    }

    override func tearDown() async throws {
        WindowManager.shared.controllers.forEach { $0.window?.close() }
        house.windows.forEach { $0.close() }
        house.forget()
        await house.hasLeft()
        PlexRestoration.reset()
        PlexRestoration.house = { .shared }
        PlexRestoration.systemKeepsWindows = keepsWindows
        PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        house.services = saved
        transport?.close()
        standIn?.stop()
        other?.stop()
        (standIn, other, transport, secrets) = (nil, nil, nil, nil)
        Preferences.shared.interfaceHDR = savedHDR
        PlexPage.off = []
        PlexFeature.forced = nil
        for name in ["XP206_FILMS", "XP206_SHOWS", "XP206_EPISODES", "XP206_SEASON", "XP206_MACHINE", "XP206_NAME"] { unsetenv(name) }
        PlexDisk.shared.forgetAllXP206()
    }

    // MARK: Tools

    nonisolated static let folder = X5.root.deletingLastPathComponent().appendingPathComponent("out")
    func say(_ text: String) { print("XP206 " + text) }
    nonisolated static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }

    /// How long until it is so; nil: never within `seconds`.
    @discardableResult
    func wait(_ what: String, _ seconds: Double = 15, fails: Bool = true, line: UInt = #line, _ done: () -> Bool) async -> Double? {
        let began = Self.now()
        while !done(), Self.now() < began + seconds { try? await Task.sleep(for: .milliseconds(4)) }
        let isDone = done()
        if fails { XCTAssertTrue(isDone, "waited for \(what)", line: line) }
        return isDone ? Self.now() - began : nil
    }
    func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// Signed in, and the window behind everything else.
    func signIn(size: NSSize? = nil) async throws -> PlexWindow {
        if house.windows.isEmpty { house.show() }
        let window = try XCTUnwrap(house.windows.first)
        window.orderBack(nil)
        if let size { window.setContentSize(size) }
        await wait("the first page") { house.entry == .signIn(nil) }
        house.startSignIn()
        await wait("the question about encryption, or the server", 40) { if case .unencrypted = house.entry { true } else { house.showsServer && !house.libraries.isEmpty } }
        if case .unencrypted(let server) = house.entry { house.allowUnencrypted(server) }
        await wait("the server", 40) { house.showsServer && !house.libraries.isEmpty }
        return window
    }

    func wall(_ window: PlexWindow, _ library: String = "1", _ count: Int = 20_000, seconds: Double = 60) async throws -> (PlexWallGrid, PlexCatalog) {
        window.navigation.go(to: .library(library))
        await wait("the wall of \(count)", seconds) { PlexCommands.catalog(window)?.count == count && window.wall?.geometry.count == count }
        return (try XCTUnwrap(window.wall), try XCTUnwrap(PlexCommands.catalog(window)))
    }

    /// The wall of the library that is in front now (the one before it is there for a moment too).
    func wallNow(_ window: PlexWindow) -> PlexWallGrid? {
        guard window.navigation.isOnWall, let catalog = PlexCommands.catalog(window) else { return nil }
        return PlexCommands.wall(in: window.contentView, of: catalog)
    }

    /// Every poster in view shows its own picture (or has none to show).
    func isFull(_ grid: PlexWallGrid) -> Bool {
        let seen = grid.visible
        return !seen.isEmpty && seen.allSatisfy { at in
            guard let cell = grid.cells[at], let title = cell.title, title.id == grid.catalog.title(at: at)?.id else { return false }
            return title.picture == nil || cell.hasPicture && !cell.waits
        }
    }

    enum Key {
        static let enter = (UInt16(36), "\r"), space = (UInt16(49), " "), escape = (UInt16(53), "\u{1B}"), right = (UInt16(124), "\u{F703}"), left = (UInt16(123), "\u{F702}")
        static let down = (UInt16(125), "\u{F701}"), up = (UInt16(126), "\u{F700}"), pageDown = (UInt16(121), "\u{F72D}"), pageUp = (UInt16(116), "\u{F72C}"), end = (UInt16(119), "\u{F72B}"), home = (UInt16(115), "\u{F729}")
    }
    /// As from the keyboard, to the window.
    func press(_ key: (UInt16, String), _ window: NSWindow, command: Bool = false, line: UInt = #line) {
        var flags: NSEvent.ModifierFlags = [115, 116, 119, 121, 123, 124, 125, 126].contains(key.0) ? [.numericPad, .function] : []
        if command { flags.insert(.command) }
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                               characters: key.1, charactersIgnoringModifiers: key.1, isARepeat: false, keyCode: key.0) else { return XCTFail("no event", line: line) }
            if command, kind == .keyDown, window.performKeyEquivalent(with: event) { continue }
            window.sendEvent(event)
        }
    }
    func type(_ word: String, _ window: NSWindow) { for letter in word { press((0, String(letter)), window) } }

    /// The scroll views of the page (not the sidebar's and not the wall's).
    func scrolls(_ window: PlexWindow) -> [NSScrollView] {
        guard let page = window.split.splitViewItems.last?.viewController.view else { return [] }
        var found: [NSScrollView] = []
        func look(_ view: NSView) {
            if let s = view as? NSScrollView, !(s.documentView is PlexWallGrid), !s.isHiddenOrHasHiddenAncestor { found.append(s) }
            view.subviews.forEach(look)
        }
        look(page)
        return found
    }
    /// The one that scrolls up and down.
    func pageScroll(_ window: PlexWindow) -> NSScrollView? {
        scrolls(window).filter { $0.frame.width > 300 && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1 && $0.frame.height > 200 }.max { $0.frame.height < $1.frame.height }
    }
    func scroll(_ view: NSScrollView, to y: CGFloat) {
        let limit = (view.documentView?.frame.height ?? 0) - view.contentView.bounds.height + view.contentInsets.bottom
        view.contentView.scroll(to: NSPoint(x: 0, y: min(y, limit)))
        view.reflectScrolledClipView(view.contentView)
    }
    func top(_ view: NSScrollView?) -> Double { view.map { Double($0.contentView.bounds.minY + $0.contentInsets.top) } ?? .nan }

    /// What the window server shows of the window (the system has to have allowed it already: nothing is asked).
    /// (The system's service has not answered once in ten minutes: no picture then, but the test goes on.)
    func capture(_ window: NSWindow) async -> CGImage? {
        await withCheckedContinuation { (answer: CheckedContinuation<CGImage?, Never>) in
            var open = true
            let end: @MainActor (CGImage?) -> Void = { if open { open = false; answer.resume(returning: $0) } }
            Task { end(await picture(window)) }
            Task { try? await Task.sleep(for: .seconds(6)); end(nil) }
        }
    }
    private func picture(_ window: NSWindow) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let id = CGWindowID(window.windowNumber), scale = window.backingScaleFactor
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let sc = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(sc.frame.width * scale); config.height = Int(sc.frame.height * scale); config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sc), configuration: config)
    }
    func shot(_ window: NSWindow, _ name: String) async { write(await capture(window), name) }
    func write(_ image: CGImage?, _ name: String) {
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { say("no picture for \(name)"); return }
        let out = Self.folder.appendingPathComponent("shots")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? data.write(to: out.appendingPathComponent(name + ".jpg"))
    }

    /// Wheel or trackpad, as an event to the scroll view.
    func wheel(_ view: NSScrollView, down: Double) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-down), wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg) else { return }
        view.scrollWheel(with: event)
    }

    func player() -> PlayerModel {
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        return model
    }
    func item(_ id: String) throws -> [String: Any] { try XCTUnwrap(standIn.get("/library/metadata/\(id)").items.first) }
}

private extension PlexDisk {
    /// Only the folder of this test process.
    func forgetAllXP206() {
        guard root.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return }
        for one in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: one) }
    }
}
