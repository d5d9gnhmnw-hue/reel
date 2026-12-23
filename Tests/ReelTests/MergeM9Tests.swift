import AVFoundation
import XCTest
@testable import Reel

/// Guards for the merge of the design/hunt copy (D1) and the docs/smoke copy (H2) into 0.1.47.
@MainActor
final class MergeM9Tests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static func source(_ relative: String) throws -> String { try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) }

    private func sources(under folder: String) throws -> [String] {
        let base = Self.root.appendingPathComponent(folder)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" }.map { try String(contentsOf: $0, encoding: .utf8) }
    }

    private func flags(in text: String) throws -> Set<String> {
        let regex = try NSRegularExpression(pattern: #""(--[a-z0-9-]+)""#)
        var found = Set<String>()
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(match.range(at: 1), in: text) { found.insert(String(text[r])) }
        }
        return found
    }

    /// Every report/test/info/probe flag of every debug source file, both sides' alike, runs on scratch settings.
    func testStateIsolationListsEveryReportFlagOfBothSides() throws {
        let isolation = try Self.source("Sources/Reel/Services/StateIsolation.swift")
        var all = Set<String>()
        for text in try sources(under: "Sources/Reel/Debug") + sources(under: "Sources/Reel/Diagnostics") { all.formUnion(try flags(in: text)) }
        let missing = all.filter { ($0.hasSuffix("-report") || $0.hasSuffix("-test") || $0.hasSuffix("-info") || $0.hasSuffix("-probe") || $0.hasSuffix("-snapshot")) && !isolation.contains("\"\($0)\"") }
        XCTAssertTrue(missing.isEmpty, "not in StateIsolation: \(missing.sorted())")
        // The design pass's capture options ride on --snapshot; --look is listed on its own for the library and music captures.
        for flag in ["--snapshot", "--look", "--info-report", "--menus", "--shortcuts"] {
            XCTAssertTrue(isolation.contains("\"\(flag)\""), "\(flag) must be isolated")
        }
        XCTAssertTrue(try Self.source("Sources/Reel/Debug/DesignD1Snapshot.swift").contains("--scene"))
    }

    /// Every flag tools/smoke.sh gives the debug binary is one the app knows and isolates (or a plain read-only listing).
    func testEveryFlagTheSmokeScriptUsesIsKnownAndIsolated() throws {
        let smoke = try String(contentsOf: Self.root.appendingPathComponent("tools/smoke.sh"), encoding: .utf8)
        let isolation = try Self.source("Sources/Reel/Services/StateIsolation.swift")
        let regex = try NSRegularExpression(pattern: #"(?:capreel[ ]+\S+[ ]+\S+|[^a-z]reel[ ]+\S+)[ ]+(--[a-z0-9-]+)"#)
        var used = Set<String>()
        for match in regex.matches(in: smoke, range: NSRange(smoke.startIndex..., in: smoke)) {
            if let r = Range(match.range(at: 1), in: smoke) { used.insert(String(smoke[r])) }
        }
        XCTAssertGreaterThan(used.count, 10, "the scan found too few flags to mean anything")
        let missing = used.filter { $0 != "--flag" && !isolation.contains("\"\($0)\"") }
        XCTAssertTrue(missing.isEmpty, "smoke.sh uses flags that are not isolated: \(missing.sorted())")
    }

    // MARK: - Viewer pause (hunt X7) against the end-of-file settings of the other lanes

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private enum EndSetting: CaseIterable { case none, loop, repeatOne, repeatAllTwo, abLoopToTheEnd }

    @MainActor private func openPlaying(_ setting: EndSetting) throws -> (PlayerModel, NativeEngine, AVPlayerItem) {
        let model = makeModel()
        model.volume = 0
        let url = try Self.fixtureURL("spatial-mvhevc.mov")
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == .native, "the fixture did not open on the native engine")
        switch setting {
        case .none: break
        case .loop: model.loopEnabled = true
        case .repeatOne: model.playlist.repeatMode = .one
        case .repeatAllTwo:
            model.playlist = Playlist.explicit([url, url])
            model.playlist.repeatMode = .all
        case .abLoopToTheEnd: model.abLoop = ABLoop(a: 0.5, b: model.duration)
        }
        model.play()
        spin(3) { model.currentTime > 0.3 }
        let native = try XCTUnwrap(model.engine as? NativeEngine)
        return (model, native, try XCTUnwrap(native.item))
    }

    private static func fixtureURL(_ name: String) throws -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// A pause that lands after the end was announced stays a pause with Loop, Repeat One, Repeat All, an A-B loop reaching the end: all of them
    /// (and the gapless advance, the sleep timer and the end-of-playlist action, which sit after this point) are reached only through engineDidReachEnd.
    func testAPauseJustBeforeTheEndStaysPausedWhateverTheEndSettingIs() throws {
        for setting in EndSetting.allCases {
            let (model, native, item) = try openPlaying(setting)
            DispatchQueue.main.async { NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item) }
            model.pause()
            spin(0.8)
            XCTAssertFalse(native.isPlaying, "\(setting): the pause was taken back")
            XCTAssertEqual(native.player.rate, 0, "\(setting): the player runs again after the pause")
            XCTAssertFalse(model.reachedEnd, "\(setting): the end was handled after the pause")
            model.shutdown()
        }
    }

    /// Playing again clears the memory: the end that follows is handled as before.
    func testPlayingAgainAfterAPauseHandlesTheNextEnd() throws {
        let (model, native, item) = try openPlaying(.none)
        model.pause()
        model.play()
        spin(2) { native.isPlaying }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        spin(2) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd, "an end after the viewer played again was swallowed by the pause memory")
        model.shutdown()
    }

    /// The music hand-over starts a prepared engine at a host time without going through play(): it must clear the memory too.
    func testTheHostTimeStartClearsTheViewerPauseMemory() throws {
        let source = try Self.source("Sources/Reel/Engine/NativeEngine.swift")
        let start = try XCTUnwrap(source.range(of: "func startPlaying(atHostTime"))
        let body = String(source[start.lowerBound...].prefix(400))
        XCTAssertTrue(body.contains("pausedByViewer = false"))
    }

    // MARK: - Playlist search cache

    func testThePlaylistSearchCacheFollowsEveryKindOfPlaylistEdit() throws {
        let model = makeModel()
        let urls = (0..<30).map { URL(fileURLWithPath: "/private/tmp/reel-m9/Track \($0).mp4") }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "track 1"
        // The search matches a digit anywhere in the title; the expected rows follow the same list, in the list's own order.
        func expected(_ list: [URL]) -> [URL] { list.filter { $0.deletingPathExtension().lastPathComponent.dropFirst(6).contains("1") } }
        func check(_ list: [URL], _ why: String) {
            model.playlist = Playlist.explicit(list)
            XCTAssertEqual(model.visiblePlaylistItems, expected(list), why)
        }
        check(urls, "first list")
        check(urls.reversed(), "same members in another order must not return the old order")
        check(Array(urls.reversed().dropFirst(15)), "a removal")
        check(Array(urls.reversed().dropFirst(15)) + [URL(fileURLWithPath: "/private/tmp/reel-m9/Track 100.mp4")], "an addition (Library add to playlist appends)")
        check(urls.shuffled(), "a shuffle")
    }

}
