import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// A window whose scale, place in front and pointer the test says.
private final class ToldWindow: NSWindow {
    var scaleNow: CGFloat?, keyNow: Bool?, pointerNow = NSPoint(x: -100, y: -100)
    override var backingScaleFactor: CGFloat { scaleNow ?? super.backingScaleFactor }
    override var isKeyWindow: Bool { keyNow ?? super.isKeyWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointerNow }
}

/// Pictures that arrive when the test says so, each a picture of its own.
private final class HeldPictures: PlexPictureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [PlexPictureKey: CGImage] = [:]
    private var askedFor: [PlexPictureKey] = [], canceledOnes: Set<PlexPictureKey> = [], leftOnes: Set<PlexPictureKey> = [], urgentOnes: Set<PlexPictureKey> = []
    /// Whose a picture is, also after the memory has let go of it.
    private var owners: [ObjectIdentifier: (image: CGImage, key: PlexPictureKey)] = [:]
    private let delay: Double
    /// Off: nothing is ever "in memory", so whatever is asked for again is seen here.
    var remembers = true

    init(delay: Double) { self.delay = delay }

    var asked: [PlexPictureKey] { lock.withLock { askedFor } }
    var canceled: Set<PlexPictureKey> { lock.withLock { canceledOnes } }
    var left: Set<PlexPictureKey> { lock.withLock { leftOnes } }
    /// Asked for as "in view".
    var urgent: Set<PlexPictureKey> { lock.withLock { urgentOnes } }
    func owner(_ image: CGImage) -> PlexPictureKey? { lock.withLock { owners[ObjectIdentifier(image)]?.key } }
    /// What a memory may do at any time.
    func letGo() { lock.withLock { made = [:] } }
    func picture(_ key: PlexPictureKey) -> CGImage? { lock.withLock { made[key] } }
    func forget() { lock.withLock { askedFor = [] } }

    func ready(_ key: PlexPictureKey) -> CGImage? { lock.withLock { remembers ? made[key] : nil } }
    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        lock.withLock { askedFor.append(key); if urgency == .inView { urgentOnes.insert(key) } }
        // Not the sleep that can be canceled: the answer comes, wanted or not, as from a decoder that has begun.
        await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + delay * Double.random(in: 0.2...1)) { done.resume() } }
        if Task.isCancelled { lock.withLock { _ = canceledOnes.insert(key) } }
        return lock.withLock {
            if let known = made[key] { return known }
            let context = CGContext(data: nil, width: 8, height: 12, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
            made[key] = context?.makeImage()
            if let image = made[key] { owners[ObjectIdentifier(image)] = (image, key) }
            return made[key]
        }
    }
    func leave(_ key: PlexPictureKey) { lock.withLock { _ = leftOnes.insert(key) } }
}

/// A library that a test can change.
private actor ListStore: PlexTitleStoring {
    private var titles: [PlexTitle]
    init(_ titles: [PlexTitle]) { self.titles = titles }
    func set(_ new: [PlexTitle]) { titles = new }
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement {
        let left = titles.filter { title in
            switch show {
            case .everything: true
            case .unwatched: title.watched == .no
            case .inProgress: if case .partly = title.watched { true } else { false }
            }
        }
        let sorted = left.map { (title: $0, name: PlexArrangement.folded($0.sortTitle)) }.sorted {
            sort == .year ? ($1.title.year, $0.title.id.raw) < ($0.title.year, $1.title.id.raw) : ($0.name, $0.title.id.raw) < ($1.name, $1.title.id.raw)
        }.map(\.title)
        return PlexArrangement(titles: sorted, keys: sorted.map { PlexArrangement.folded($0.title) })
    }
    func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
}

/// What moves under the wall: the right pictures in the right cells, when they are asked for, and what stays where it is.
final class PlexWallPictureTests: XCTestCase {
    @MainActor @Observable fileprivate final class Search { var text = "" }
    private struct Page: View {
        let desk: PlexDesk, catalog: PlexCatalog, search: Search
        var body: some View { PlexWall(desk: desk, catalog: catalog, search: search.text) { _ in } }
    }
    @MainActor private struct Wall { let window: ToldWindow, grid: PlexWallGrid, catalog: PlexCatalog, store: ListStore, pictures: HeldPictures, search: Search }

    @MainActor private func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(for: .seconds(seconds)) }
    @MainActor private func wait(_ seconds: Double = 5, until: @MainActor () -> Bool) async { for _ in 0..<Int(seconds / 0.05) where !until() { await pause(0.05) } }

    @MainActor private func find(_ view: NSView?) -> PlexWallGrid? { view as? PlexWallGrid ?? view?.subviews.lazy.compactMap { self.find($0) }.first }

    @MainActor private func wall(_ count: Int, delay: Double = 0.01, size: NSSize = NSSize(width: 1020, height: 700)) async throws -> Wall {
        try await wall((0..<count).map(PlexSample.film), delay: delay, size: size)
    }

    @MainActor private func wall(_ titles: [PlexTitle], delay: Double = 0.01, size: NSSize = NSSize(width: 1020, height: 700)) async throws -> Wall {
        StateIsolation.defaults.removeObject(forKey: "plexPosterSize")
        let store = ListStore(titles), pictures = HeldPictures(delay: delay), search = Search()
        let sample = PlexSample.desk(films: 1)
        let desk = PlexDesk(server: sample.server, queries: sample.queries, pictures: pictures, reports: sample.reports) { _ in store }
        let catalog = desk.catalog(PlexSample.films)
        catalog.arrange(.title, show: .everything)
        let hosting = NSHostingController(rootView: Page(desk: desk, catalog: catalog, search: search).reelA11yEnvironment().reelHDREnvironment())
        hosting.sizingOptions = []
        let window = ToldWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.setContentSize(size)
        window.orderFront(nil)
        await wait { self.find(window.contentView)?.cells.isEmpty == false }
        return Wall(window: window, grid: try XCTUnwrap(find(window.contentView)), catalog: catalog, store: store, pictures: pictures, search: search)
    }

    /// Everything around what is in view has been asked for and has come, and all the cells are made.
    @MainActor private func rest(_ wall: Wall) async {
        await pause(0.25)
        var calm = 0
        await wait(10) { calm = wall.grid.loads.isEmpty && wall.grid.missingPictures == 0 ? calm + 1 : 0; return calm > 3 }
    }

    private func bytes(_ image: CGImage?) -> Data? { image?.dataProvider?.data as Data? }

    /// Everything a cell shows, against what the catalog, the selection and the style say it should show. `there`: words and pictures have had their time, also out of view.
    @MainActor private func wrong(_ wall: Wall, there: Bool = false) -> [String] {
        let grid = wall.grid, scale = wall.window.backingScaleFactor, front = wall.window.isKeyWindow
        guard let style = grid.style else { return ["no style"] }
        var out: [String] = []
        for (at, cell) in grid.cells {
            func say(_ what: String) { out.append("cell \(at)\(grid.visible.contains(at) ? "" : " (ahead)"): \(what)") }
            guard let title = wall.catalog.title(at: at) else { say("no title there"); continue }
            guard cell.title == title else { say("title \(cell.title?.title ?? "nil") for \(title.title)"); continue }
            if cell.box.frame != grid.geometry.frame(at) || cell.box.isHidden { say("at another place") }
            let selected = grid.selection.ids.contains(title.id), hovered = grid.hovered == at, seen = grid.visible.contains(at)
            let lines = PlexWallLines(title: title.title, second: PlexWallWords.second(title, quality: wall.catalog.sort == .quality), titleColor: selected || hovered || style.raised ? style.primary : style.secondary,
                                      secondColor: style.raised ? style.secondary : style.tertiary,   // (with a brightness chosen both lines are ordinary text)
                                      width: grid.geometry.posterWidth, scale: scale, raised: style.raised)
            if cell.lines != lines { say("words \(cell.lines?.title ?? "nil"), or their color, width or scale") }
            if there || seen {
                if cell.needsWords { say("words not drawn") } else if bytes(cell.words.contents.map { $0 as! CGImage }) != bytes(lines.draw()) { say("other words are drawn") }
            }
            if cell.words.contentsScale != scale { say("scale of the words") }
            let border = selected ? (front ? style.selected : style.selectedBehind) : hovered ? style.hover : style.idle
            if cell.outline.borderWidth != (selected ? 3 : 1) || cell.outline.borderColor != border { say("outline") }
            if cell.words.preferredDynamicRange != (style.raised ? .high : .standard) { say("dynamic range") }
            let ground = cell.picture.sublayers![0], bar = ground.sublayers![0], progress = PlexWallWords.progress(title)
            if ground.isHidden != (progress == nil) { say("bar missing or too many") }
            if let progress, abs(bar.frame.width - grid.geometry.posterWidth * progress) > 0.01 || abs(ground.frame.maxY - grid.geometry.posterHeight) > 0.01 { say("bar at another place") }
            let color = title.ground
            let box = color == 0 ? style.box : CGColor(srgbRed: CGFloat(color >> 16 & 0xFF) / 255, green: CGFloat(color >> 8 & 0xFF) / 255, blue: CGFloat(color & 0xFF) / 255, alpha: 1)
            if cell.picture.backgroundColor != box { say("color of the box") }
            let key = title.picture.map { PlexPictureKey(server: grid.server, path: $0, size: grid.size.picture(scale: scale)) }
            if cell.key != key { say("key") }
            if let contents = cell.picture.contents {
                // (While it waits for another size it shows the same poster in the old one.)
                let owner = wall.pictures.owner(contents as! CGImage)
                if owner == nil || owner?.path != title.picture { say("picture of \(owner?.path ?? "nobody")") }
                if there, owner?.size != key?.size { say("picture in the old size") }
            } else if there, seen, key != nil { say("no picture") }
        }
        if let cell = grid.spare.first(where: { !$0.box.isHidden }) { out.append("a cell of the pool is in sight at \(cell.box.frame)") }
        for at in grid.visible where grid.cells[at] == nil { out.append("cell \(at): none in view") }
        for (key, load) in grid.loads where wall.catalog.title(at: load.index)?.picture != key.path { out.append("a picture is loading for \(load.index), where another title is") }
        return out
    }

    // MARK: Pictures in cells

    @MainActor func testNoCellEverShowsAnotherPicture() async throws {
        let wall = try await wall(3_000, delay: 0.2)
        defer { wall.window.close() }
        var problems: [String] = []
        for round in 0..<120 {
            wall.grid.scroll(to: max(0, wall.grid.offset + (round % 10 == 9 ? CGFloat.random(in: -30_000...30_000) : CGFloat.random(in: -500...900))))
            if round % 17 == 5 { wall.grid.pinch(by: round % 2 == 0 ? 0.3 : -0.3, at: CGPoint(x: 300, y: wall.grid.offset + 200)) }
            // (A new order is in the catalog a moment before the wall has heard of it: looked at only after that.)
            if round % 40 == 20 { wall.catalog.arrange(round % 80 == 20 ? .year : .title, show: .everything); await pause(0.2) } else { await pause(0.03) }
            problems += wrong(wall)
        }
        await rest(wall)
        problems += wrong(wall)
        XCTAssertEqual(problems, [])
        XCTAssertEqual(wall.grid.missingPictures, 0, "all there once it stands")
        XCTAssertEqual(wall.grid.cells.filter { $0.value.needsWords }.map(\.key), [], "and all the words are drawn")
        let keys = Set(wall.grid.cells.values.compactMap(\.key))
        XCTAssertTrue(wall.grid.cells.values.allSatisfy { $0.key == nil || $0.picture.contents as! CGImage? === wall.pictures.picture($0.key!) }, "each in the size that belongs there")
        XCTAssertGreaterThan(keys.count, 20)
    }

    @MainActor func testWhatIsLeftIsCanceled() async throws {
        let wall = try await wall(3_000, delay: 1)
        defer { wall.window.close() }
        await wait { wall.pictures.asked.count > 40 }
        let first = Set(wall.pictures.asked)
        XCTAssertGreaterThan(first.count, 20)
        wall.grid.scroll(to: 60_000)
        await pause(1.5)
        XCTAssertGreaterThan(Double(first.intersection(wall.pictures.canceled).count), Double(first.count) * 0.6)
        XCTAssertGreaterThan(Double(first.intersection(wall.pictures.left).count), Double(first.count) * 0.6, "and the source is told")
    }

    @MainActor func testNothingGrows() async throws {
        let wall = try await wall(5_000)
        defer { wall.window.close() }
        var most = 0
        for _ in 0..<10 {
            for step in Array(0..<40) + (0..<40).reversed() { wall.grid.scroll(to: CGFloat(step) * 400); await pause(0.01) }
            await rest(wall)
            most = max(most, wall.grid.floor.sublayers?.count ?? 0)
            XCTAssertEqual(wall.grid.floor.sublayers?.count, wall.grid.cells.count + wall.grid.spare.count, "no layer is left lying there")
        }
        XCTAssertLessThan(most, 120, "cells in the pool, at work or not")
        XCTAssertLessThan(wall.grid.subviews.count, 5, "a poster is no view")
        XCTAssertLessThan(wall.grid.loads.count, 5)
    }

    /// Everything that can happen to a wall, at random (the same every time): no cell ever shows anything that is not its own.
    @MainActor func testWhateverHappensEveryCellShowsItsOwn() async throws {
        let before = Preferences.shared.interfaceHDR
        defer { Preferences.shared.interfaceHDR = before; HDRInterface.simulatedHeadroom = nil }
        HDRInterface.simulatedHeadroom = 4
        let all = (0..<3_000).map { n in
            var film = PlexSample.film(n)
            if n % 11 == 0 { film.title = String(repeating: "A long title \(n) ", count: 6) }
            if n % 13 == 0 { film.picture = nil }
            if n % 17 == 0 { film.ground = 0 }
            if n % 19 == 0 { film.year = 0 }
            return film
        }
        let wall = try await wall(all, delay: 0.05), grid = wall.grid, window = wall.window
        defer { window.close() }
        srand48(7)
        func random(_ n: Int) -> Int { Int(drand48() * Double(n)) }
        func one<T>(of some: [T]) -> T { some[random(some.count)] }
        var problems: [String: Int] = [:]
        func look(_ after: String, there: Bool = false) {
            for problem in wrong(wall, there: there) { problems["after \(after): \(problem.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression))", default: 0] += 1 }
        }
        for round in 1...150 {
            var name = "", wait = 0.02
            switch random(20) {
            case 0...6: name = "scroll"; grid.scroll(to: grid.offset + CGFloat(random(1_400) - 500))
            case 7: name = "jump"; grid.scroll(to: CGFloat(random(Int(max(1, grid.geometry.contentHeight)))))
            case 8: name = "key"; grid.go(one(of: [.home, .end, .pageDown, .pageUp, .down, .up, .left, .right]), shift: random(3) == 0)
            case 9: name = "pinch"; grid.pinch(by: one(of: [0.3, -0.3]), at: CGPoint(x: 300, y: grid.offset + 200))
            case 10: name = "order"; wall.catalog.arrange(one(of: [.year, .title, .quality]), show: one(of: [.everything, .everything, .unwatched, .inProgress]), quality: one(of: [nil, nil, .uhd])); wait = 0.25
            case 11: name = "search"; let text = one(of: ["", "", "harbor", "12", "nothing at all"]); wall.catalog.narrow(text); wall.search.text = text; wait = 0.08
            case 12: name = "resize"; window.setContentSize(NSSize(width: 700 + random(700), height: 400 + random(500)))
            case 13: name = "display"; window.scaleNow = one(of: [1, 2]); tellScale(window)
            case 14: name = "brightness"; Preferences.shared.interfaceHDR = one(of: [.off, .subtle, .bright, .maximum]); wait = 0.08
            case 15: name = "click"; if !grid.visible.isEmpty { grid.select(one(of: Array(grid.visible)), command: random(2) == 0, shift: random(3) == 0) }
            case 16: name = "hover"; if !grid.visible.isEmpty { grid.hover(at: middle(grid, one(of: Array(grid.visible)))) }
            case 17: name = "front"; bring(window, toFront: random(2) == 0)
            case 18: name = "away"; if window.isVisible { window.orderOut(nil) } else { window.orderFront(nil) }
            default:
                name = "titles"
                var new = all
                for _ in 0..<40 { let n = random(new.count); new[n].watched = one(of: [.yes, .no, .partly(left: 0)]); new[n].place = new[n].duration * Float(drand48()) }
                if random(2) == 0 { new.removeSubrange(0..<random(200)) }
                await wall.store.set(new)
                wall.catalog.arrange(wall.catalog.sort, show: wall.catalog.show); wait = 0.25
            }
            await pause(wait)
            look(name)
            guard round % 30 == 0 else { continue }
            await self.wait(6) { grid.loads.isEmpty && self.wrong(wall, there: true).isEmpty }
            look("\(name), at rest", there: true)
        }
        XCTAssertEqual(problems, [:])
    }

    @MainActor private func middle(_ grid: PlexWallGrid, _ index: Int) -> CGPoint { CGPoint(x: grid.geometry.frame(index).midX, y: grid.geometry.frame(index).midY) }
    @MainActor private func tellScale(_ window: NSWindow) {
        func tell(_ view: NSView) { view.viewDidChangeBackingProperties(); view.subviews.forEach(tell) }
        window.contentView.map(tell)
    }
    @MainActor private func bring(_ window: ToldWindow, toFront front: Bool) {
        window.keyNow = front
        NotificationCenter.default.post(name: front ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: window)
    }

    // MARK: When they are asked for

    /// The way back over a place that was seen: titles are asked for two screens ahead while their pictures are in memory, and the memory may let go of them before their cells are made.
    @MainActor func testPicturesThatLeftTheMemoryAreAskedForAgain() async throws {
        let wall = try await wall(5_000, delay: 0.02), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        for _ in 0..<60 { grid.scroll(to: grid.offset + 12); await pause(0.0167) }
        wall.pictures.letGo()
        var boxes = 0, most = 0
        for _ in 0..<150 {
            grid.scroll(to: grid.offset + 12)
            boxes += grid.missingPictures > 0 ? 1 : 0
            most = max(most, grid.missingPictures)
            await pause(0.0167)
        }
        XCTAssertEqual(boxes, 0, "frames of 150 with an empty poster, at most \(most) of \(grid.visible.count) at once")
    }

    /// While a library is being read, every page is another version of the list. Here they come faster than any picture.
    @MainActor func testPicturesArriveWhileTheLibraryIsRead() async throws {
        let wall = try await wall(3_000, delay: 1), grid = wall.grid
        defer { wall.window.close() }
        grid.scroll(to: 30_000)
        for _ in 0..<25 { wall.catalog.narrow(""); await pause(0.08); XCTAssertEqual(wrong(wall), []) }
        XCTAssertEqual(grid.missingPictures, 0, "of \(grid.visible.count) posters in view, after two seconds with a picture in at most one")
        let here = wall.pictures.asked.filter { key in grid.cells.values.contains { $0.key == key } }
        XCTAssertGreaterThan(here.count, 12)
        XCTAssertEqual(here.count, Set(here).count, "each is asked for once")
        // A page that puts titles above: what is on its way goes on, at its new place, and is left when that is no longer near.
        grid.scroll(to: 60_000)
        await wait { grid.loads.count > 12 }
        let before = Set(grid.loads.keys)
        var more = (0..<3_000).map(PlexSample.film)
        for n in 0..<(10 * grid.geometry.columns) { var title = PlexSample.film(9_000 + n); title.sortTitle = "AAA \(n)"; more.append(title) }
        await wall.store.set(more)
        wall.catalog.arrange(.title, show: .everything)
        await wait { grid.geometry.count == more.count }
        XCTAssertEqual(grid.geometry.count, more.count)
        let still = before.filter { wall.pictures.picture($0) == nil }
        XCTAssertGreaterThan(still.count, 5)
        XCTAssertEqual(still.subtracting(grid.loads.keys), [], "still on their way")
        XCTAssertEqual(before.intersection(wall.pictures.left), [])
        XCTAssertEqual(wrong(wall), [])
        grid.scroll(to: 0)
        await pause(0.3)
        XCTAssertEqual(before.intersection(grid.loads.keys), [], "nobody waits for them any more")
    }

    /// With a list that is only partly here, titles that come into view without a scroll would stay without their names.
    @MainActor func testTheCatalogIsToldWhatCameIntoView() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        let ways: [(String, @MainActor () -> Void)] = [("a taller window", { wall.window.setContentSize(NSSize(width: 1020, height: 900)) }),
            ("a wider window", { wall.window.setContentSize(NSSize(width: 1300, height: 900)) }), ("a pinch", { grid.pinch(by: -0.3, at: CGPoint(x: 300, y: 200)) }),
            ("a jump", { grid.scroll(to: 9_000) })]
        for (name, go) in ways {
            let before = grid.visible
            go()
            await wait(3) { grid.visible != before && grid.told?.visible == grid.visible && grid.told?.velocity == 0 }
            XCTAssertNotEqual(grid.visible, before, name)
            XCTAssertEqual(grid.told?.visible, grid.visible, name)
            XCTAssertEqual(grid.told?.velocity, 0, "\(name): it stands")
        }
    }

    /// After a fling: not when the wall stands, but as soon as it is slow enough to see something.
    @MainActor func testAFlingAsksAsSoonAsItIsSlow() async throws {
        let wall = try await wall(20_000, delay: 0.3), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        var tried = false
        // (On a busy Mac a pause can be so long that the wall has settled in between: then once more.)
        for _ in 0..<20 where !tried {
            for _ in 0..<5 { grid.scroll(to: grid.offset + 3_000); await pause(0.02) }
            guard grid.isFlying else { continue }
            XCTAssertTrue(grid.missingPictures > 0 && grid.visible.allSatisfy { index in !grid.loads.values.contains { $0.index == index } }, "nothing is asked for while it flies")
            grid.scroll(to: grid.offset + 3)
            tried = true
            XCTAssertFalse(grid.isFlying)
            let asked = Set(grid.loads.values.map(\.index))
            XCTAssertTrue(grid.visible.allSatisfy(asked.contains), "in view \(grid.visible), asked for \(asked.sorted())")
        }
        XCTAssertTrue(tried)
        await rest(wall)
        XCTAssertEqual(wall.grid.missingPictures, 0)
    }

    @MainActor func testPicturesComeAheadWhileItScrolls() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        for _ in 0..<3 {
            let last = grid.geometry.range(top: grid.offset, bottom: grid.offset + 3 * 700).upperBound
            await pause(0.6)
            XCTAssertTrue(grid.loads.isEmpty)
            grid.scroll(to: grid.offset + grid.geometry.pitch)
            // In the same turn, not once the wall stands.
            XCTAssertFalse(grid.isFlying)
            XCTAssertTrue(grid.loads.values.contains { $0.index >= last - grid.geometry.columns }, "two screens ahead: \(grid.loads.values.map(\.index).sorted())")
            await rest(wall)
        }
        // A jump: what is in view now goes before what is only near.
        await pause(0.6)
        grid.scroll(to: 60_000)
        XCTAssertFalse(grid.isFlying)
        await rest(wall)
        XCTAssertEqual(grid.visible.filter { grid.cells[$0]?.key.map(wall.pictures.urgent.contains) != true }, [], "asked for as if they were out of view")
    }

    /// A source that takes up to 0.3 s for a picture: two screens ahead are enough for it at a reading speed.
    @MainActor func testASlowSourceKeepsUpWithASteadyScroll() async throws {
        let wall = try await wall(5_000, delay: 0.3), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        var frames = 0, boxes = 0
        for _ in 0..<240 {
            grid.scroll(to: grid.offset + 12)
            frames += 1
            if grid.missingPictures > 0 { boxes += 1 }
            await pause(0.0167)
        }
        HDR1Light.note("wall, steady scroll with a slow source: boxes in \(boxes) of \(frames) frames")
        XCTAssertGreaterThan(grid.offset, 2_500)
        XCTAssertLessThan(boxes, frames / 10, "boxes in \(boxes) of \(frames) frames")
    }

    /// The window's edge is dragged: nothing is asked for at any width in between, the pictures stay, and at the end all are there.
    @MainActor func testAResizeAsksForNothingUntilItStands() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        wall.pictures.remembers = false
        wall.pictures.forget()
        var before = Set(grid.visible), columns: Set<Int> = []
        for step in 1...20 {
            wall.window.setContentSize(NSSize(width: 1020 + CGFloat(step) * 12, height: 700))
            wall.window.contentView?.layoutSubtreeIfNeeded()
            guard grid.isResizing else { continue }   // (Settled in between: a busy Mac.)
            XCTAssertTrue(grid.loads.isEmpty, "asked for at a width that is gone in a moment")
            let now = Set(grid.visible)
            XCTAssertEqual(before.intersection(now).filter { grid.cells[$0]?.hasPicture != true }, [], "a picture that was there is stretched, not thrown away")
            columns.insert(grid.geometry.columns)
            before = now.filter { grid.cells[$0]?.hasPicture == true }
        }
        XCTAssertGreaterThan(columns.count, 1, "it went through more than one number of columns")
        await rest(wall)
        XCTAssertFalse(grid.isResizing)
        XCTAssertEqual(grid.missingPictures, 0)
        XCTAssertEqual(wrong(wall), [])
    }

    @MainActor func testAnotherSizeKeepsTheOldPictureUntilTheNewOneIsThere() async throws {
        let wall = try await wall(2_000, delay: 0.4), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        let before = Set(grid.visible)
        grid.pinch(by: 0.3, at: CGPoint(x: 300, y: 200))
        XCTAssertEqual(grid.size, .large)
        let still = before.intersection(grid.visible)
        XCTAssertGreaterThan(still.count, 5)
        XCTAssertEqual(still.filter { grid.cells[$0]?.hasPicture != true || grid.cells[$0]?.waits != true }, [], "the old picture is there and the new one on its way")
        await rest(wall)
        await wait { grid.visible.allSatisfy { grid.cells[$0]?.waits == false } }
        for index in grid.visible {
            let cell = try XCTUnwrap(grid.cells[index]), key = try XCTUnwrap(cell.key)
            XCTAssertEqual(key.size.pixels.width, PlexWallSize.large.picture(scale: wall.window.backingScaleFactor).pixels.width)
            XCTAssertTrue(cell.picture.contents as! CGImage? === wall.pictures.picture(key))
        }
    }

    // MARK: Cells

    /// A whole row in one frame was what made `NSCollectionView` miss the limit in a wide window.
    @MainActor func testNoFrameMakesAWholeRow() async throws {
        for width in stride(from: CGFloat(700), through: 2_600, by: 50) {
            let geometry = PlexWallGeometry(count: 5_000, width: width, size: .standard)
            for step in stride(from: CGFloat(0), through: 400, by: 10) {
                let share = PlexWallGrid.share(step: step, geometry: geometry)
                XCTAssertLessThan(share, geometry.columns, "\(geometry.columns) columns, a step of \(step)")
                XCTAssertGreaterThanOrEqual(share, 2)
            }
            XCTAssertGreaterThan(CGFloat(PlexWallGrid.share(step: 64, geometry: geometry)), CGFloat(geometry.columns) * 64 / geometry.pitch, "more than a scroll uses up")
        }
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        for _ in 0..<12 {
            await pause(0.02)
            let known = Set(grid.cells.keys)
            grid.scroll(to: grid.offset + 90)
            XCTAssertLessThan(Set(grid.cells.keys).subtracting(known).count, grid.geometry.columns)
            XCTAssertTrue(grid.visible.allSatisfy { grid.cells[$0] != nil }, "and nothing in view is without its cell")
        }
    }

    /// Before the window has given it a width, a wall one point wide would have 20,000 rows of one, all of them in view.
    @MainActor func testAWallWithoutAWidthHasNoCells() async throws {
        let store = ListStore((0..<20_000).map(PlexSample.film)), sample = PlexSample.desk(films: 1), catalog = PlexCatalog(store: store)
        catalog.arrange(.title, show: .everything)
        await wait { catalog.count == 20_000 }
        let grid = PlexWallGrid(catalog: catalog, server: sample.server.id, pictures: HeldPictures(delay: 0.01)), scroll = grid.scroller()
        for width in [CGFloat(0), 1, 299] {
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            grid.show(catalog, server: sample.server.id, pictures: HeldPictures(delay: 0.01), environment: EnvironmentValues())
            XCTAssertEqual(grid.geometry.count, 0, "\(width) points")
            XCTAssertEqual(grid.cells.count, 0)
        }
        scroll.frame = NSRect(x: 0, y: 0, width: 1020, height: 700)
        XCTAssertEqual(grid.geometry.count, 20_000)
        XCTAssertGreaterThan(grid.cells.count, 10)
        XCTAssertLessThan(grid.cells.count, 90)
    }

    /// Words are drawn on another thread; a cell that gets another title meanwhile must not stay without its own.
    @MainActor func testACellUsedAgainWhileItsWordsAreDrawnGetsTheNewOnes() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        // (All in one turn, so nothing that was drawn has come back.)
        for y in [CGFloat(3_000), 30_000] { grid.scroll(to: y); for _ in 0..<40 { grid.settled() } }
        XCTAssertTrue(grid.cells.values.contains { $0.needsWords })
        await wait { !grid.cells.values.contains { $0.needsWords } }
        XCTAssertEqual(grid.cells.filter { $0.value.needsWords }.map(\.key).sorted(), [])
        XCTAssertEqual(wrong(wall), [])
    }

    /// The pool: what waits in it is out of sight, on any display, and after a wall of many small posters it does not keep all their cells.
    @MainActor func testThePoolIsOutOfSightAndGetsSmallerAgain() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        grid.pinch(by: -0.3, at: CGPoint(x: 300, y: 200))
        await rest(wall)
        let many = grid.cells.count
        for _ in 0..<3 { grid.pinch(by: 0.3, at: CGPoint(x: 300, y: 200)) }
        XCTAssertEqual(grid.size, .huge)
        XCTAssertGreaterThan(grid.spare.count, grid.geometry.columns)
        XCTAssertTrue(grid.spare.allSatisfy(\.box.isHidden), "their posters would stay on the wall")
        for scale in [CGFloat(2), 1] {
            wall.window.scaleNow = scale
            tellScale(wall.window)
            XCTAssertTrue((Array(grid.cells.values) + grid.spare).allSatisfy { $0.words.contentsScale == scale }, "words of another display's scale are blurred or too large")
            await rest(wall)
            await wait { self.wrong(wall, there: true).isEmpty }
            XCTAssertEqual(wrong(wall, there: true), [])
        }
        await wait { grid.spare.count <= grid.geometry.columns }
        XCTAssertLessThanOrEqual(grid.spare.count, grid.geometry.columns, "of \(many) cells")
        XCTAssertEqual(grid.floor.sublayers?.count, grid.cells.count + grid.spare.count)
    }

    /// AppKit scrolls ahead of the main thread. It gets only what has its cells, or the wall would be empty there.
    @MainActor func testAppKitScrollsAheadOnlyIntoWhatHasItsCells() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        for y in [CGFloat(20_000), 60_000] {
            await rest(wall)
            for moved in [false, true] {
                if moved { grid.scroll(to: y) }   // (Only what is in view has its cells now.)
                grid.prepareContent(in: grid.visibleRect.insetBy(dx: 0, dy: -5_000).intersection(grid.bounds))
                let ahead = grid.preparedContentRect
                XCTAssertTrue(ahead.contains(grid.visibleRect), "\(ahead)")
                XCTAssertEqual(grid.geometry.range(top: ahead.minY, bottom: ahead.maxY).filter { grid.cells[$0] == nil }, [], "moved \(moved), \(ahead)")
            }
        }
    }

    /// Words are drawn on another thread and may come when the cell has another title.
    @MainActor func testLateWordsOfAnotherTitleAreRefused() throws {
        let style = PlexWallStyle.make(EnvironmentValues()), cell = PlexWallCell(scale: 1)
        cell.place(CGRect(x: 0, y: 0, width: 144, height: 256))
        cell.show(PlexSample.film(1), style: style)
        cell.set(.init())
        let first = try XCTUnwrap(cell.lines), late = first.draw()
        cell.show(PlexSample.film(2), style: style)
        cell.take(late, for: first)
        XCTAssertNil(cell.words.contents)
        XCTAssertTrue(cell.needsWords)
        let second = try XCTUnwrap(cell.lines)
        cell.take(second.draw(), for: second)
        XCTAssertNotNil(cell.words.contents)
        XCTAssertFalse(cell.needsWords)
    }

    // MARK: The pointer, the window in front, and nothing that moves by itself

    /// A hand on the wheel moves the mouse a little too. Glass that moves while something scrolls costs frames, so the button stays away until the wall stands.
    @MainActor func testThePlayButtonStaysAwayWhileTheWallScrolls() async throws {
        let wall = try await wall(3_000), grid = wall.grid
        defer { wall.window.close() }
        bring(wall.window, toFront: true)
        await rest(wall)
        func move(_ x: CGFloat) throws {
            wall.window.pointerNow = NSPoint(x: x, y: 330)
            grid.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: wall.window.pointerNow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                   windowNumber: wall.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        }
        func over() -> Int? { grid.geometry.index(at: grid.convert(wall.window.pointerNow, from: nil)) }
        try move(100)
        XCTAssertEqual(grid.playButton?.isHidden, false, "it stands: at once")
        for step in 0..<60 {
            grid.scroll(to: grid.offset + 12)
            XCTAssertEqual(grid.playButton?.isHidden, true, "step \(step)")
            try move(100 + CGFloat(step % 5))
            XCTAssertEqual(grid.playButton?.isHidden, true, "step \(step), and the pointer moves")
            XCTAssertNil(grid.hovered)
            await pause(0.0167)
        }
        for _ in 0..<40 where over() == nil { grid.scroll(to: grid.offset + 12) }
        await wait(3) { grid.playButton?.isHidden == false }
        let button = try XCTUnwrap(grid.playButton)
        XCTAssertFalse(button.isHidden, "without another movement")
        XCTAssertEqual(grid.hovered, over())
        XCTAssertTrue(grid.geometry.frame(try XCTUnwrap(over())).contains(button.frame))
        try move(100 + grid.geometry.posterWidth + PlexWallGeometry.gap)
        XCTAssertEqual(grid.hovered, over())
        XCTAssertTrue(grid.geometry.frame(try XCTUnwrap(over())).contains(button.frame), "and it follows the pointer again")
    }

    @MainActor func testTheOutlineSaysWhetherTheWindowIsInFront() async throws {
        let wall = try await wall(200), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        bring(wall.window, toFront: true)
        grid.select(1)
        grid.hover(at: middle(grid, 2))
        let style = try XCTUnwrap(grid.style), cell = try XCTUnwrap(grid.cells[1])
        XCTAssertNotEqual(style.selected, style.selectedBehind)
        XCTAssertEqual(cell.outline.borderColor, style.selected)
        XCTAssertEqual(grid.playButton?.isHidden, false)
        bring(wall.window, toFront: false)
        XCTAssertEqual(cell.outline.borderColor, style.selectedBehind)
        XCTAssertEqual(grid.playButton?.isHidden, true, "nothing for the pointer in a window behind")
        bring(wall.window, toFront: true)
        XCTAssertEqual(cell.outline.borderColor, style.selected)
    }

    /// Core Animation fades and moves whatever is changed, unless it is told not to. Only a picture that came late may fade in, and the play button.
    @MainActor func testNothingFliesOrFadesByItself() async throws {
        let wall = try await wall(3_000), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        func moving() -> Set<String> {
            var out: Set<String> = []
            func look(_ layer: CALayer, _ name: String) { for key in layer.animationKeys() ?? [] where key != "arrive" { out.insert("\(name).\(key)") } }
            look(grid.floor, "floor")
            for cell in Array(grid.cells.values) + grid.spare {
                let ground = cell.picture.sublayers![0]
                for (name, layer) in [("box", cell.box), ("picture", cell.picture), ("words", cell.words), ("outline", cell.outline), ("ground", ground), ("bar", ground.sublayers![0])] { look(layer, name) }
            }
            return out
        }
        let steps: [(String, @MainActor () -> Void)] = [("scroll", { grid.scroll(to: 200) }), ("hover", { grid.hover(at: self.middle(grid, 8)) }), ("scroll with a hover", { grid.scroll(to: 260) }),
            ("select", { grid.select(9) }), ("jump", { grid.scroll(to: 9_000) }), ("pinch", { grid.pinch(by: 0.3, at: CGPoint(x: 100, y: 9_100)) }), ("order", { wall.catalog.arrange(.year, show: .everything) }),
            ("resize", { wall.window.setContentSize(NSSize(width: 1_100, height: 700)) }), ("front", { self.bring(wall.window, toFront: true) }), ("display", { wall.window.scaleNow = 2; self.tellScale(wall.window) })]
        for (name, go) in steps {
            go()
            CATransaction.flush()
            XCTAssertEqual(moving(), [], name)
            await pause(0.03)
            XCTAssertEqual(moving(), [], "\(name), a moment later")
            await pause(0.2)
            XCTAssertEqual(moving(), [], "\(name), once it stands")
        }
    }

    // MARK: What stays, and where it begins

    @MainActor func testASearchBeginsWithItsFirstResult() async throws {
        let wall = try await wall(20_000), grid = wall.grid
        defer { wall.window.close() }
        for words in ["harbor", ""] {
            grid.scroll(to: words.isEmpty ? 3_000 : 400_000)
            await pause()
            XCTAssertGreaterThan(grid.visible.lowerBound, 0)
            wall.catalog.narrow(words)
            wall.search.text = words
            await wait { grid.geometry.count == wall.catalog.count && grid.offset <= 0 }
            XCTAssertEqual(grid.visible.lowerBound, 0, "\(wall.catalog.count) titles for \"\(words)\"")
            XCTAssertEqual(wrong(wall), [])
        }
        XCTAssertEqual(wall.catalog.count, 20_000)
        // A page that does not hand its words in: most of what was in view is gone, so this is another list. (By year: by title the results can lie side by side.)
        wall.catalog.arrange(.year, show: .everything)
        await pause(0.6)
        grid.scroll(to: 400_000)
        await pause()
        wall.catalog.narrow("harbor")
        await wait { grid.geometry.count == wall.catalog.count && grid.offset <= 0 }
        XCTAssertEqual(grid.visible.lowerBound, 0)
    }

    @MainActor func testTitlesAddedAboveLeaveTheViewAndTheSelectionAlone() async throws {
        let wall = try await wall(5_000), grid = wall.grid
        defer { wall.window.close() }
        grid.scroll(to: 50_000)
        await pause()
        grid.select(grid.visible.lowerBound + 8)
        let chosen = try XCTUnwrap(grid.selection.cursor), gone = try XCTUnwrap(wall.catalog.title(at: 4_990)?.id)
        grid.select(4_990, command: true)
        grid.select(try XCTUnwrap(place(chosen, wall)), command: true)
        grid.select(try XCTUnwrap(place(chosen, wall)), command: true)
        XCTAssertEqual(grid.selection.ids, [chosen, gone])
        func height() throws -> CGFloat { grid.geometry.frame(try XCTUnwrap(place(chosen, wall))).minY - grid.offset }
        let before = try height()
        // 21 titles come at the front (three and a half rows), and one of the two selected is taken away.
        var more = (0..<5_000).map(PlexSample.film).filter { $0.id != gone }
        for n in 0..<21 { var title = PlexSample.film(9_000 + n); title.sortTitle = "AAA \(n)"; more.append(title) }
        await wall.store.set(more)
        wall.catalog.arrange(.title, show: .everything)
        await wait { grid.geometry.count == 5_020 }
        XCTAssertEqual(grid.geometry.count, 5_020)
        XCTAssertEqual(try height(), before, accuracy: grid.geometry.pitch + 1, "the title is in the same row, or in the one beside it")
        XCTAssertTrue(grid.visible.contains(try XCTUnwrap(place(chosen, wall))))
        XCTAssertEqual(grid.selection.ids, [chosen], "what is still there stays selected, what is gone does not")
        XCTAssertEqual(grid.selection.cursor, chosen)
        XCTAssertEqual(wrong(wall), [])
        // A whole number of rows: nothing moves at all.
        for n in 0..<(3 * grid.geometry.columns) { var title = PlexSample.film(9_100 + n); title.sortTitle = "AAB \(n)"; more.append(title) }
        let exact = try height()
        await wall.store.set(more)
        wall.catalog.arrange(.title, show: .everything)
        await wait { grid.geometry.count == more.count }
        XCTAssertEqual(try height(), exact, accuracy: 1)
    }
    @MainActor private func place(_ id: PlexItemID, _ wall: Wall) -> Int? { (0..<wall.catalog.count).first { wall.catalog.title(at: $0)?.id == id } }

    @MainActor func testNothingIsRevealedUnderAToolbar() async throws {
        let wall = try await wall(2_000), grid = wall.grid
        defer { wall.window.close() }
        let scroll = try XCTUnwrap(grid.enclosingScrollView)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 52, left: 0, bottom: 0, right: 0)
        let row = 10 * grid.geometry.columns
        grid.scroll(to: grid.geometry.frame(row).maxY - 30)
        XCTAssertEqual(grid.visible.lowerBound, row + grid.geometry.columns, "a row of which only the end is there, under the toolbar, is not in view")
        grid.select((grid.visible.lowerBound / grid.geometry.columns + 2) * grid.geometry.columns)
        for _ in 0..<4 {
            grid.go(.up, shift: false)
            let cell = grid.geometry.frame(try XCTUnwrap(grid.cursorIndex))
            XCTAssertGreaterThanOrEqual(cell.minY - grid.offset, 52, "the selected poster lies under the toolbar")
            XCTAssertLessThanOrEqual(cell.maxY - grid.offset, 700)
        }
        grid.go(.home, shift: false)
        XCTAssertEqual(grid.offset, -52, "the first row begins below the toolbar")
    }

    // MARK: Brightness and statistics

    @MainActor func testThePlayButtonAndTheWordsGetTheNewBrightness() async throws {
        let before = Preferences.shared.interfaceHDR
        defer { Preferences.shared.interfaceHDR = before; HDRInterface.simulatedHeadroom = nil }
        HDRInterface.simulatedHeadroom = 4
        Preferences.shared.interfaceHDR = .off
        let wall = try await wall(500), grid = wall.grid
        defer { wall.window.close() }
        await rest(wall)
        grid.hover(at: CGPoint(x: grid.geometry.frame(1).midX, y: grid.geometry.frame(1).midY))
        let button = try XCTUnwrap(grid.playButton), cell = try XCTUnwrap(grid.cells[1])
        XCTAssertFalse(button.rootView.hdr.isActive)
        XCTAssertEqual(cell.lines?.raised, false)
        Preferences.shared.interfaceHDR = .bright
        await wait { button.rootView.hdr.isActive }
        XCTAssertTrue(button.rootView.hdr.isActive, "without another movement of the pointer")
        XCTAssertGreaterThan(button.rootView.hdr.peak, 1.5)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(cell.lines?.raised, true)
        XCTAssertFalse(cell.needsWords)
        XCTAssertEqual(cell.words.preferredDynamicRange, .high)
    }

    /// The real window of the feature. The menu item (App/Commands.swift) only switches the window's own state.
    @MainActor func testTheMenuOpensAndClosesTheStatistics() async throws {
        PlexFeature.forced = true
        PlexHouse.shared.desk = PlexSample.desk(films: 500)
        PlexHouse.shared.libraries = PlexSample.libraries
        PlexHouse.shared.show(.library("1"))
        let window = try XCTUnwrap(PlexHouse.shared.windows.first)
        defer { window.close(); PlexHouse.shared.desk = nil; PlexHouse.shared.libraries = []; PlexFeature.forced = nil }
        await wait { self.find(window.contentView)?.cells.isEmpty == false }
        let grid = try XCTUnwrap(find(window.contentView))
        for open in [true, false] {
            window.showsStatistics.toggle()
            window.update()   // (What the app does after every event.)
            XCTAssertEqual(window.showsStatistics, open)
            XCTAssertEqual(grid.meter != nil, open, "the menu")
        }
        for open in [true, false, true] {
            grid.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                               characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 0)))
            XCTAssertEqual(grid.meter != nil, open, "the key")
            XCTAssertEqual(window.showsStatistics, open, "the menu's words follow the key")
        }
    }
}
