import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// Round 37 (0.1.41 work): a short hunt over 0.1.40 — the display-layer clearing tokens, the menu reasons set while a menu opens, failed opens.
@MainActor
final class BugHunt37PoolTests: BugHunt36PoolCase {
    private func settle(_ pool: DisplayLayerPool) {
        spin(5) { pool.pendingReleases == 0 }
    }

    /// The engine replaced three times in a row, as fast as the main loop allows: the last file plays, nothing is left clearing, no second layer.
    func testReplacingTheEngineThreeTimesQuicklyLeavesNoClearingBehind() throws {
        let files = try (0..<4).map { try clip("bh37-q\($0).mkv", seconds: 3) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let pool = DisplayLayerPool.shared
        model.open(files[0], autoplay: false)
        spin(10) { model.status == .ready }
        let layers = pool.created
        for file in files.dropFirst() { model.open(file, autoplay: false); spin(0.02) }
        spin(10) { model.status == .ready && model.url == files[3] }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.url, files[3])
        settle(pool)
        XCTAssertEqual(pool.pendingReleases, 0, "a clearing is still counted")
        XCTAssertEqual(pool.abandonedCount, 0)
        XCTAssertLessThanOrEqual(pool.created - layers, 1, "rapid replacement made \(pool.created - layers) extra layers")
    }

    /// A window closed while its layer is still being cleared: the clearing ends, nothing stays counted, the pool keeps at most one spare.
    func testClosingAWindowWithAClearingPendingLeavesNothingBehind() throws {
        let a = try clip("bh37-c1.mkv", seconds: 3)
        var held = true
        HybridEngine.clearHook = { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        let pool = DisplayLayerPool.shared
        model.close()
        controller.window?.close()
        spin(0.2)
        XCTAssertGreaterThanOrEqual(pool.pendingReleases, 1, "the test did not catch the clearing in flight")
        held = false
        settle(pool)
        XCTAssertEqual(pool.pendingReleases, 0)
        XCTAssertEqual(pool.abandonedCount, 0)
        XCTAssertLessThanOrEqual(pool.freeCount, 1)
    }

    /// Many file changes: the counts go back to zero, the layer count stays flat, the abandoned set never grows.
    func testManyFileChangesLeaveNoTokensAndNoExtraLayers() throws {
        let files = try (0..<3).map { try clip("bh37-n\($0).mkv", seconds: 2) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let pool = DisplayLayerPool.shared
        model.open(files[0], autoplay: false)
        spin(10) { model.status == .ready }
        let layers = pool.created
        let changes = Int(ProcessInfo.processInfo.environment["REEL_BH37_CHANGES"] ?? "") ?? 60
        for i in 0..<changes {
            model.open(files[(i + 1) % 3], autoplay: false)
            spin(5) { model.status == .ready && model.url == files[(i + 1) % 3] }
            XCTAssertEqual(model.status, .ready, "change \(i)")
        }
        settle(pool)
        print("BH37 \(changes) changes: pending \(pool.pendingReleases), abandoned \(pool.abandonedCount), layers made \(pool.created - layers), free \(pool.freeCount), clearings measured \(pool.clearDurations.count)")
        XCTAssertEqual(pool.pendingReleases, 0)
        XCTAssertEqual(pool.abandonedCount, 0)
        XCTAssertLessThanOrEqual(pool.created - layers, 1)
        XCTAssertLessThanOrEqual(pool.freeCount, 1)
        XCTAssertEqual(model.closedClearingCount, 0, "the window still remembers finished clearings")
    }
}

// MARK: - Menu reasons

@MainActor
final class BugHunt37MenuTipTests: BugHunt35Case {
    private func menu(_ title: String = "Next Bookmark", tip: String? = nil, enabled: Bool = false) -> (NSMenu, NSMenuItem) {
        let main = NSMenu(title: "main")
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        let playback = NSMenu(title: "Playback")
        let sub = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: "")
        let bookmarks = NSMenu(title: "Bookmarks")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = enabled
        item.toolTip = tip
        bookmarks.addItem(item)
        sub.submenu = bookmarks
        playback.addItem(sub)
        top.submenu = playback
        main.addItem(top)
        main.autoenablesItems = false
        return (main, item)
    }

    /// A reason set for one state must not stay when the state changes to another reason: the item shows the reason that is true now.
    func testAReasonThatNoLongerHoldsIsReplacedNotKept() throws {
        let file = try clip("bh37-tip.mkv", seconds: 2)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        model.open(file, autoplay: false)
        spin(10) { model.status == .ready }
        let (main, item) = menu()
        MenuToolTips.apply(to: main, model: model)
        XCTAssertEqual(item.toolTip, MenuReasons.noBookmarks)
        // The state changes while the reason is still on the item: a sheet is up now (the item is still off, for another reason).
        model.bookmarks = [Bookmark(time: 1, name: nil)]
        model.isPresentingSheet = true
        MenuToolTips.apply(to: main, model: model)
        XCTAssertEqual(item.toolTip, MenuReasons.busy, "the old reason \"\(MenuReasons.noBookmarks)\" stayed on the item")
        model.isPresentingSheet = false
        model.close()
        MenuToolTips.apply(to: main, model: model)
        XCTAssertEqual(item.toolTip, MenuReasons.noVideo, "the item kept a reason of the file that is gone")
    }

    /// A reason the app did not set (SwiftUI's own help text) is never touched.
    func testAHelpTextOfTheItemIsLeftAlone() {
        let (main, item) = menu(tip: "Jumps to the next bookmark")
        MenuToolTips.apply(to: main, model: nil)
        XCTAssertEqual(item.toolTip, "Jumps to the next bookmark")
    }

    /// The cost of filling in the reasons on every menu open, over the real main menu of the running app (0.1.40 did this walk every time).
    func testTheWalkOverTheWholeMenuBarIsCheap() throws {
        let main = NSMenu(title: "main")
        for t in 0..<8 {
            let top = NSMenuItem(title: "Top\(t)", action: nil, keyEquivalent: "")
            let menu = NSMenu(title: "Top\(t)")
            for g in 0..<6 {
                let sub = NSMenuItem(title: "Group\(g)", action: nil, keyEquivalent: "")
                let inner = NSMenu(title: "Group\(g)")
                for i in 0..<10 { let it = NSMenuItem(title: "Item \(i)", action: nil, keyEquivalent: ""); it.isEnabled = i % 2 == 0; inner.addItem(it) }
                sub.submenu = inner
                menu.addItem(sub)
            }
            top.submenu = menu
            main.addItem(top)
        }
        main.autoenablesItems = false
        let begun = Date()
        for _ in 0..<50 { MenuToolTips.apply(to: main, model: nil) }
        let per = Date().timeIntervalSince(begun) / 50
        print("BH37 reasons walk over \(8 * 6 * 10) items: \(String(format: "%.3f", per * 1000)) ms per menu open")
        XCTAssertLessThan(per, 0.005, "filling in the reasons costs \(per * 1000) ms on every menu open")
    }
}

// MARK: - Failed opens

@MainActor
final class BugHunt37FailedOpenTests: BugHunt36PoolCase {
    private func badFile(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bh37-\(UUID().uuidString)-\(name)")
        try Data("this is plain text, not a video".utf8).write(to: url)
        return url
    }

    /// Opening the next file of a list that cannot be opened moves on to the one after it, and says so.
    func testAFailedFileReachedByNextIsSkipped() throws {
        let good1 = try clip("bh37-g1.mkv", seconds: 3), good2 = try clip("bh37-g2.mkv", seconds: 3)
        let bad = try badFile("broken.mkv")
        defer { try? FileManager.default.removeItem(at: bad) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        model.open(good1, playlist: Playlist.explicit([good1, bad, good2]), autoplay: false)
        spin(10) { model.status == .ready }
        model.openNext()
        spin(15) { model.url == good2 && model.status == .ready }
        XCTAssertEqual(model.url, good2, "the failed file stopped the list")
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.hud?.text?.contains("Skipped"), true, "the skip was not announced: \(model.hud?.text ?? "nil")")
    }

    /// Several failed files in a row are all skipped; a list of only failed files ends on the last one's card, not in a loop.
    func testSeveralFailedFilesAreSkippedAndAListOfOnlyFailuresStops() throws {
        let good1 = try clip("bh37-s1.mkv", seconds: 3), good2 = try clip("bh37-s2.mkv", seconds: 3)
        let bads = try (0..<3).map { try badFile("b\($0).mkv") }
        defer { bads.forEach { try? FileManager.default.removeItem(at: $0) } }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        model.open(good1, playlist: Playlist.explicit([good1] + bads + [good2]), autoplay: false)
        spin(10) { model.status == .ready }
        model.openNext()
        spin(20) { model.url == good2 && model.status == .ready }
        XCTAssertEqual(model.url, good2)
        // Only failures after the playing file: it rests on the last failure card.
        model.open(good2, playlist: Playlist.explicit([good2] + bads), autoplay: false)
        spin(10) { model.status == .ready }
        model.openNext()
        spin(10) { model.url == bads[2] && { if case .failed = model.status { return true }; return false }() }
        XCTAssertEqual(model.url, bads[2])
        if case .failed = model.status {} else { XCTFail("not on the last card: \(model.status)") }
        // A list of only failures with Repeat All: each file is tried once, then it rests (no endless hopping).
        var list = Playlist.explicit([bads[0], bads[1]])
        list.repeatMode = .all
        model.open(bads[0], playlist: list, autoplay: false)
        spin(5) { if case .failed = model.status { return true }; return false }
        model.openNext()
        spin(5)
        let stable = model.url
        spin(1.5)
        XCTAssertEqual(model.url, stable, "it kept hopping over a list that has nothing to play")
        if case .failed = model.status {} else { XCTFail("not on a card: \(model.status)") }
    }

    /// A file the viewer opens on purpose that fails stays on its card (nothing moves on by itself).
    func testAFileOpenedOnPurposeKeepsItsFailureCard() throws {
        let bad = try badFile("on-purpose.mkv")
        let good = try clip("bh37-p.mkv", seconds: 3)
        defer { try? FileManager.default.removeItem(at: bad) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        model.open(bad, playlist: Playlist.explicit([bad, good]), autoplay: false)
        spin(10) { if case .failed = model.status { return true }; return false }
        spin(1.5)
        XCTAssertEqual(model.url, bad)
        if case .failed = model.status {} else { XCTFail("the failed file was left by itself: \(model.status)") }
    }

    /// Open Another… and then Cancel in the panel does nothing: the window keeps its failure card (the panel's completion ignores anything but OK).
    func testCancellingTheOpenPanelOpensNothing() throws {
        let manager = WindowManager.shared
        let controller = manager.newWindow()
        controller.window?.orderBack(nil)
        defer { manager.controllers.map { $0 }.forEach { $0.window?.close() } }
        controller.model.open(URL(fileURLWithPath: "/nonexistent/bh37-gone.mkv"), autoplay: true)
        spin(10) { if case .failed = controller.model.status { return true }; return false }
        let count = manager.controllers.count
        manager.openPanelFinished(accepted: false, urls: [])
        XCTAssertEqual(manager.controllers.count, count)
        if case .failed = controller.model.status {} else { XCTFail("the card went away after Cancel: \(controller.model.status)") }
        XCTAssertNotNil(controller.model.url)
    }
}
