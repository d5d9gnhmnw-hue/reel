import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane E204, point 4: a reading of qualities that broke off after some shows says so, and covers nothing.
@MainActor
final class HuntE204WallTests: XCTestCase {
    private func wall(_ catalog: PlexCatalog, _ desk: PlexDesk) async -> (NSWindow, () -> CGFloat) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PlexWall(desk: desk, catalog: catalog, open: { _ in }))
        window.contentView = host
        window.orderBack(nil)
        try? await Task.sleep(for: .milliseconds(300))
        func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first }
        return (window, { host.layoutSubtreeIfNeeded(); return scroll(host)?.frame.height ?? -1 })
    }

    private func catalog(_ qualities: PlexArrangement.Qualities) async throws -> (PlexCatalog, PlexDesk) {
        let titles = (1...4).map { PlexTitle(id: PlexSample.id($0), kind: .show, title: "Show \($0)", sortTitle: "Show \($0)", duration: 0) }
        let store = E204Store(titles, qualities)
        let catalog = PlexCatalog(store: store)
        let desk = PlexDesk(server: PlexSample.server, queries: PlexSampleQueries(films: 3), pictures: PlexSamplePictures(), reports: PlexSampleReports()) { _ in store }
        catalog.arrange(.title, show: .everything, quality: .uhd)
        let end = Date().addingTimeInterval(5)
        while catalog.version == 0, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(catalog.count, 4)
        return (catalog, desk)
    }

    func testTheWallSaysThatSomeAreMissing() async throws {
        let (known, knownDesk) = try await catalog(.known)
        let (window, height) = await wall(known, knownDesk)
        let whole = height()
        window.close()
        let (broken, brokenDesk) = try await catalog(.unknown)
        let (second, lower) = await wall(broken, brokenDesk)
        defer { second.close() }
        if let folder = ProcessInfo.processInfo.environment["E204_CAPTURES"], let host = second.contentView, let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: picture)
            try? picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("wall-broken-off.png"))
        }
        XCTAssertGreaterThan(whole, 390)
        XCTAssertLessThan(lower(), whole - 20, "no room was made for the words")
        XCTAssertGreaterThan(lower(), whole - 80)
    }

    func testTheWordsAreThoseOfAnEmptyWall() {
        let words = PlexWallWords.nothing(.everything, quality: .uhd, known: .unknown)
        XCTAssertEqual(PlexWallWords.brokenOff(count: 4, sort: .title, quality: .uhd, known: .unknown), words)
        XCTAssertNotNil(PlexWallWords.brokenOff(count: 4, sort: .quality, quality: nil, known: .unknown))
        XCTAssertNil(PlexWallWords.brokenOff(count: 0, sort: .title, quality: .uhd, known: .unknown), "the empty wall says it")
        XCTAssertNil(PlexWallWords.brokenOff(count: 4, sort: .title, quality: nil, known: .unknown))
        XCTAssertNil(PlexWallWords.brokenOff(count: 4, sort: .title, quality: .uhd, known: .known))
        XCTAssertNil(PlexWallWords.brokenOff(count: 4, sort: .title, quality: .uhd, known: .looking))
    }
}

private actor E204Store: PlexTitleStoring {
    private let titles: [PlexTitle], qualities: PlexArrangement.Qualities
    init(_ titles: [PlexTitle], _ qualities: PlexArrangement.Qualities) { (self.titles, self.qualities) = (titles, qualities) }
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement { await arranged(sort, show: show, quality: nil) }
    func arranged(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) async -> PlexArrangement {
        var made = PlexArrangement(titles: titles, keys: titles.map { PlexArrangement.folded($0.title) })
        made.qualities = qualities
        return made
    }
    func changes() async -> AsyncStream<Void> { AsyncStream { _ in } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
}
