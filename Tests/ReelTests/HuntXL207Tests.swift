import AppKit
import CoreImage
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane XL207: the pages of Xelp Streaming. Taken over from the hunter XP206 (made small) and added to.
class XL207Case: XP206Case {
    /// The wall of this many films.
    func films(_ count: Int = 300, motion: Bool = false) async throws -> (PlexWindow, PlexWallGrid, PlexCatalog) {
        try start(films: count, shows: 12, episodes: 300, motion: motion)
        let window = try await signIn()
        let (grid, films) = try await wall(window, "1", count)
        await wait("its pictures") { isFull(grid) }
        return (window, grid, films)
    }
    func ids(_ catalog: PlexCatalog) -> [String] { (0..<catalog.count).compactMap { catalog.title(at: $0)?.id.raw } }
    /// A double-click as the window hands it on: to the view under the pointer, if one takes it.
    func doubleClick(_ grid: PlexWallGrid, _ index: Int) {
        guard let window = grid.window else { return }
        let cell = grid.geometry.frame(index), point = grid.convert(NSPoint(x: cell.midX, y: cell.minY + 60), to: nil)
        for count in [1, 2] {
            guard let view = hit(grid, index), let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 0) else { continue }
            view.mouseDown(with: down)
            view.mouseUp(with: up)
        }
    }
    /// What the window's content gives a click in the middle of a poster.
    func hit(_ grid: PlexWallGrid, _ index: Int) -> NSView? {
        guard let content = grid.window?.contentView else { return nil }
        let cell = grid.geometry.frame(index)
        return content.hitTest(content.convert(grid.convert(NSPoint(x: cell.midX, y: cell.minY + 60), to: nil), from: nil))
    }
}

// MARK: Point 1

final class HuntXL207OpenTests: XL207Case {
    private func open(motion: Bool) async throws {
        let (window, grid, films) = try await films(motion: motion)
        let scroll = try XCTUnwrap(grid.enclosingScrollView), id = try XCTUnwrap(films.title(at: 8)?.id)
        grid.select(8)
        XCTAssertTrue(hit(grid, 8) === grid, "the wall takes a click before")
        window.navigation.go(to: .film(id))
        XCTAssertTrue(window.navigation.wallStays)
        // At the moment the wall is hidden, the poster is in the air (or nothing moves: then the page is there).
        var flew = false, deaf = false
        let until = Self.now() + 3
        while !scroll.isHidden, Self.now() < until {
            if window.navigation.wallStays, !(window.firstResponder === grid) { deaf = hit(grid, 8) !== grid; XCTAssertTrue(deaf, "a wall that stays takes no click") }
            try? await Task.sleep(for: .milliseconds(1))
        }
        flew = PlexFlight.shared.flying.contains(id)
        XCTAssertTrue(scroll.isHidden, "and it goes")
        XCTAssertFalse(window.navigation.wallStays)
        XCTAssertEqual(flew, motion, "the wall was not hidden before the poster flew")
        await pause(0.5)
        XCTAssertFalse(window.firstResponder === grid)
        press(Key.escape, window)
        await wait("the wall") { window.navigation.isOnWall && !scroll.isHidden }
        XCTAssertTrue(hit(grid, 8) === grid, "and takes a click again")
    }
    func testTheWallStaysUntilThePosterFlies() async throws { try await open(motion: true) }
    func testWithReduceMotionTheWallStaysUntilThePageFades() async throws { try await open(motion: false) }

    func testReturnAndASecondOpeningWhileTheWallStays() async throws {
        let (window, grid, films) = try await films(motion: true)
        grid.select(3)
        window.makeFirstResponder(grid)
        press(Key.enter, window)
        let first = try XCTUnwrap(films.title(at: 3)?.id)
        XCTAssertEqual(window.navigation.place, .film(first))
        // Another double-click and another key while the wall still stands: neither is for the wall.
        XCTAssertFalse(hit(grid, 8) === grid)
        doubleClick(grid, 8)
        XCTAssertEqual(window.navigation.place, .film(first), "a second film was opened")
        press(Key.right, window)
        XCTAssertEqual(grid.cursorIndex, 3)
        await wait("the page") { !window.navigation.wallStays }
    }

    func testBackBeforeThePageHasArrived() async throws {
        let (window, grid, films) = try await films(motion: true)
        let scroll = try XCTUnwrap(grid.enclosingScrollView)
        window.navigation.go(to: .film(try XCTUnwrap(films.title(at: 5)?.id)))
        window.navigation.back()
        XCTAssertFalse(window.navigation.wallStays)
        await pause(1)
        XCTAssertFalse(scroll.isHidden)
        XCTAssertTrue(PlexFlight.shared.flying.isEmpty)
        XCTAssertTrue(hit(grid, 8) === grid)
    }

    func testAFilmTheServerNoLongerHasLeavesNoWall() async throws {
        let (window, grid, films) = try await films()
        let scroll = try XCTUnwrap(grid.enclosingScrollView), id = try XCTUnwrap(films.title(at: 5)?.id)
        try tell("remove", ["key": id.raw])
        // (Neither the poster's arrival nor the limit of time: only that the film is gone may end the stay.)
        let waits = PlexNavigation.wallWaits
        (PlexFilmPage.posterTells, PlexNavigation.wallWaits) = (false, 60)
        defer { (PlexFilmPage.posterTells, PlexNavigation.wallWaits) = (true, waits) }
        window.navigation.go(to: .film(id))
        await wait("the wall to go", 5) { !window.navigation.wallStays && scroll.isHidden }
    }

    /// Every change of the wall's place, its inset and whether it is seen, in the order they come. The wall may not move while a person still sees it.
    private func moved(_ grid: PlexWallGrid, _ act: () -> Void) async -> CGFloat {
        guard let scroll = grid.enclosingScrollView else { return .infinity }
        let from = grid.offset, t = Self.now()
        var worst: CGFloat = 0
        func look() { if !scroll.isHidden { worst = max(worst, abs(grid.offset - from)) } }
        // (Before every drawing too.)
        let watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 3_000_000) { _, _ in MainActor.assumeIsolated { look() } }
        CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), watch, .commonModes) }
        act()
        look()
        while Self.now() - t < 0.9 { try? await Task.sleep(for: .milliseconds(2)); look() }
        return worst
    }

    func testTheWallDoesNotJumpWhileAFilmOpens() async throws {
        let (window, grid, _) = try await films(600, motion: true)
        grid.scroll(to: 3_000)
        await wait("pictures") { isFull(grid) }
        window.makeFirstResponder(grid)
        var worst: [CGFloat] = []
        for motion in [true, false] {
            PlexFlight.shared.reduceMotion = { !motion }
            grid.select(grid.visible.lowerBound + 8)
            worst.append(await moved(grid) { press(Key.enter, window) })
            worst.append(await moved(grid) { press(Key.escape, window) })
        }
        XCTAssertLessThan(worst.max() ?? 99, 2, "\(worst)")
    }

    /// Every other way out, without a window.
    func testTheWallNeverStaysForGood() async throws {
        func opened() -> PlexNavigation {
            let navigation = PlexNavigation(.library("1"))
            navigation.go(to: .film(PlexItemID("5")!))
            XCTAssertTrue(navigation.wallStays)
            return navigation
        }
        var navigation = opened(); navigation.back(); XCTAssertFalse(navigation.wallStays)
        navigation = opened(); navigation.go(to: .film(PlexItemID("6")!)); XCTAssertFalse(navigation.wallStays)
        navigation = opened(); navigation.go(to: .watch); XCTAssertFalse(navigation.wallStays)
        navigation = opened(); navigation.reset(); XCTAssertFalse(navigation.wallStays)
        navigation = opened(); navigation.search("a"); XCTAssertFalse(navigation.wallStays)
        // Forward, from the wall to the film again.
        navigation = opened(); navigation.back(); navigation.forward(); XCTAssertTrue(navigation.wallStays)
        // No page was ever laid out.
        await pause(PlexNavigation.wallWaits + 0.3)
        XCTAssertFalse(navigation.wallStays)
        // Not from Watch, a show or a search.
        for from in [PlexPlace.watch, .show(PlexItemID("9")!), .search("a")] {
            let other = PlexNavigation(from)
            other.go(to: .film(PlexItemID("5")!))
            XCTAssertFalse(other.wallStays)
        }
    }

    /// Picture by picture from the window server, as the hunter did. Set XL207_EYE: it needs a quiet Mac.
    func testEyeOpeningFilmsFromTheWall() async throws {
        guard ProcessInfo.processInfo.environment["XL207_EYE"] != nil else { return }
        for (name, way) in [("home", Self.home), ("far", Self.far)] {
            try start(films: 2_000, shows: 100, episodes: 5_000, way: way, motion: true)
            let window = try await signIn()
            let (grid, films) = try await wall(window, "1", 2_000)
            var gaps: [Int] = [], pictures: [Int] = [], firsts: [Int] = []
            for n in 0..<10 {
                grid.scroll(to: CGFloat(n) * 1_700)
                await wait("pictures") { isFull(grid) }
                grid.select(grid.visible.lowerBound + 7 + n % 5)
                await pause(0.5)
                guard let eye = await XL207Eye.open(window), let on = grid.cursorIndex.flatMap(films.title(at:)) else { say("no eye"); continue }
                let t = Self.now()
                window.navigation.go(to: .film(on.id))
                await pause(1)
                let all = await eye.close(), after = all.filter { $0.at > t }
                let back = after.last { $0.at - t < 0.6 && XL207Eye.far($0, all[0]) < 0.06 && XL207Eye.bare($0) < 0.75 }?.at ?? t
                let bare = after.filter { XL207Eye.bare($0) > 0.88 && $0.at < back }
                gaps.append(bare.isEmpty ? 0 : Int(((after.first { $0.at > bare.last!.at }?.at ?? bare.last!.at) - bare.first!.at) * 1000))
                pictures.append(bare.count)
                firsts.append(Int(((after.first { f in XL207Eye.far(f, all[0]) > 0.004 }?.at ?? t) - t) * 1000))
                if n == 5 { write(XL207Eye.strip(Array(after.prefix(24))), "xl207-\(name)-sixth") }
                window.navigation.back()
                await pause(0.6)
            }
            say("P \(name) wall to film, \(gaps.count) films: first change ms \(firsts); bare with the poster at its end already, ms \(gaps), pictures \(pictures)")
            XCTAssertEqual(gaps.max() ?? 0, 0)
            try await tearDown(); try await setUp()
        }
        try start(films: 1, shows: 0, episodes: 0)
    }
}

/// Every picture the window server shows of a window, small, with its time.
final class XL207Eye: NSObject, SCStreamOutput, @unchecked Sendable {
    struct Frame { let at: Double, pixels: [UInt8] }
    static let w = 310, h = 200
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "xl207.eye")

    /// (The system's service does not always answer: then no eye, but the test goes on.)
    @MainActor static func open(_ window: NSWindow) async -> XL207Eye? {
        await withCheckedContinuation { (answer: CheckedContinuation<XL207Eye?, Never>) in
            var open = true
            let end: @MainActor (XL207Eye?) -> Void = { if open { open = false; answer.resume(returning: $0) } }
            Task { end(await made(window)) }
            Task { try? await Task.sleep(for: .seconds(6)); end(nil) }
        }
    }
    @MainActor private static func made(_ window: NSWindow) async -> XL207Eye? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let id = CGWindowID(window.windowNumber)
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false), let sc = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let config = SCStreamConfiguration()
        (config.width, config.height, config.showsCursor) = (w, h, false)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 8
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let eye = XL207Eye(), stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: sc), configuration: config, delegate: nil)
        try? stream.addStreamOutput(eye, type: .screen, sampleHandlerQueue: eye.queue)
        guard (try? await stream.startCapture()) != nil else { return nil }
        eye.stream = stream
        try? await Task.sleep(for: .seconds(0.3))
        return eye
    }
    @MainActor func close() async -> [Frame] {
        try? await stream?.stopCapture()
        stream = nil
        return lock.withLock { frames }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let image = buffer.imageBuffer, let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete, let ticks = info[.displayTime] as? UInt64 else { return }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let at = Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let raw = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(image)
        var pixels = [UInt8](repeating: 0, count: Self.w * Self.h * 4)
        for y in 0..<min(Self.h, CVPixelBufferGetHeight(image)) { pixels.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: y * Self.w * 4).update(from: raw.advanced(by: y * row), count: Self.w * 4) } }
        lock.withLock { frames.append(Frame(at: at, pixels: pixels)) }
    }

    /// How far two pictures are from each other, in the page (right of the sidebar, below the toolbar): 0 the same, 1 black and white.
    static func far(_ a: Frame, _ b: Frame) -> Double {
        var sum = 0, n = 0
        for y in stride(from: 16, to: h, by: 2) { for x in stride(from: 58, to: w, by: 2) { for c in 0..<3 { sum += abs(Int(a.pixels[(y * w + x) * 4 + c]) - Int(b.pixels[(y * w + x) * 4 + c])); n += 1 } } }
        return Double(sum) / Double(n) / 255
    }
    /// The share of the page that is the window's own dark color.
    static func bare(_ a: Frame) -> Double {
        var dark = 0, n = 0
        for y in stride(from: 16, to: h, by: 2) { for x in stride(from: 58, to: w, by: 2) { let i = (y * w + x) * 4; if a.pixels[i] < 48, a.pixels[i + 1] < 48, a.pixels[i + 2] < 48 { dark += 1 }; n += 1 } }
        return Double(dark) / Double(n)
    }
    /// Several pictures side by side.
    static func strip(_ frames: [Frame]) -> CGImage? {
        let columns = min(6, max(1, frames.count)), rows = (frames.count + columns - 1) / columns
        guard rows > 0, let context = CGContext(data: nil, width: columns * (w + 4), height: rows * (h + 4), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        for (n, one) in frames.enumerated() {
            let image = one.pixels.withUnsafeBytes { raw in
                CGContext(data: UnsafeMutableRawPointer(mutating: raw.baseAddress!), width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
            }
            if let image { context.draw(image, in: CGRect(x: (n % columns) * (w + 4), y: (rows - 1 - n / columns) * (h + 4), width: w, height: h)) }
        }
        return context.makeImage()
    }
}


// MARK: Points 2, 3, 7, 8, 9, 6

final class HuntXL207PlaceTests: XL207Case {
    func testWatchComesBackWhereItWas() async throws {
        try start(films: 300, shows: 30, episodes: 900)
        for day in [1, 2, 3, 5, 9, 12] { try standIn.add("movie", title: "Arrival \(day)", days: day, count: 6) }
        let window = try await signIn()
        let page = PlexWatchPages.model(for: window.navigation, desk: try XCTUnwrap(house.desk))
        await wait("Watch") { page.isShown && !page.groups.isEmpty }
        await pause(0.8)
        let titles = page.groups.flatMap(\.titles)
        let view = try XCTUnwrap(pageScroll(window))
        scroll(view, to: 900)
        await pause(0.4)
        let chosen = try XCTUnwrap(titles.last)
        page.selection = .poster(chosen.id)
        await pause(0.3)
        let before = top(pageScroll(window))
        XCTAssertGreaterThan(before, 200)
        window.navigation.go(to: chosen.kind == .show ? .show(chosen.id) : .film(chosen.id))
        await wait("its page") { window.title == chosen.title }
        await pause(0.6)
        press(Key.escape, window)
        await wait("Watch again") { window.navigation.place == .watch }
        await wait("the place", 3, fails: false) { abs(top(pageScroll(window)) - before) < 60 }
        await pause(0.3)
        XCTAssertEqual(top(pageScroll(window)), before, accuracy: 2)
    }

    func testAWallComesBackWhereItWas() async throws {
        let (window, grid, films) = try await films(600)
        grid.scroll(to: grid.geometry.frame(400).minY - 100)
        await pause(0.3)
        grid.select(400)
        let id = films.title(at: 400)?.id, offset = grid.offset
        for (name, away) in [("Watch", PlexPlace.watch), ("Shows", .library("2"))] {
            for how in ["sidebar", "back"] {
                window.navigation.go(to: away)
                await pause(0.6)
                if how == "sidebar" { window.navigation.go(to: .library("1")) } else { press((33, "["), window, command: true) }
                await wait("the films again") { window.navigation.place == .library("1") && window.wall?.catalog.count == 600 }
                await pause(0.4)
                XCTAssertEqual(window.wall?.offset ?? -1, offset, accuracy: 2, "\(name), \(how)")
                XCTAssertEqual(window.wall?.selection.cursor, id, "\(name), \(how)")
                XCTAssertEqual(window.wall?.selection.ids.count, 1, "\(name), \(how)")
            }
        }
        // Over a film's page: the arrows there went on, and the wall with them.
        window.navigation.go(to: .film(try XCTUnwrap(id)))
        await pause(0.8)
        window.navigation.go(to: .watch)
        await pause(0.5)
        window.navigation.go(to: .library("1"))
        await wait("the films again") { window.wall?.catalog.count == 600 && window.navigation.isOnWall }
        await pause(0.4)
        XCTAssertEqual(window.wall?.offset ?? -1, offset, accuracy: 2, "film, Watch, Films")
    }

    func testAnotherOrderBeginsAtTheTopAndAGoneTitleGivesItsPlaceToTheNext() async throws {
        let (window, grid, films) = try await films(600)
        grid.scroll(to: grid.geometry.frame(400).minY - 20)
        await pause(0.3)
        let first = grid.visible.lowerBound
        let second = films.title(at: first + 1)?.id, gone = try XCTUnwrap(films.title(at: first)?.id)
        // The first title in view is gone meanwhile: the next one stands where it stood.
        window.navigation.go(to: .watch)
        await pause(0.5)
        try tell("remove", ["key": gone.raw])
        films.check()
        await wait("the list without it", 8) { films.count == 599 }
        window.navigation.go(to: .library("1"))
        await wait("the films again") { window.wall?.geometry.count == films.count && window.navigation.isOnWall }
        await pause(0.4)
        let now = try XCTUnwrap(window.wall)
        XCTAssertGreaterThan(now.offset, 1_000)
        XCTAssertTrue(now.visible.contains { films.title(at: $0)?.id == second }, "still the same place")
        // Another order chosen while away.
        window.navigation.go(to: .watch)
        await pause(0.5)
        films.arrange(.added, show: .everything)
        await pause(0.5)
        window.navigation.go(to: .library("1"))
        await wait("the films again") { window.wall?.geometry.count == films.count && window.navigation.isOnWall }
        await pause(0.4)
        XCTAssertLessThanOrEqual(window.wall?.offset ?? 100, 1)
    }

    func testTheResultsComeBackWhereTheyWere() async throws {
        try start(films: 2_000)
        let window = try await signIn()
        await pause(0.5)
        window.bar.typed("harbor")
        await wait("results") { PlexFind.model(of: window.navigation).map { !$0.flat.isEmpty && !$0.isAsking } ?? false }
        await pause(0.8)
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation))
        guard case .title(let one)? = model.flat.dropFirst(8).first else { return XCTFail("few results: \(model.flat.count)") }
        model.choose(model.flat[8])
        let chosen = model.chosen
        if let view = pageScroll(window) { scroll(view, to: 300) }
        await pause(0.4)
        let before = top(pageScroll(window))
        XCTAssertGreaterThan(before, 100)
        window.navigation.go(to: one.kind == .show ? .show(one.id) : .film(one.id))
        await wait("its page") { window.title == one.title }
        await pause(0.6)
        press(Key.escape, window)
        await wait("the results' page") { if case .search = window.navigation.place { true } else { false } }
        await pause(1)
        XCTAssertEqual(PlexFind.model(of: window.navigation)?.chosen, chosen)
        XCTAssertTrue(PlexFind.model(of: window.navigation) === model)
        XCTAssertEqual(top(pageScroll(window)), before, accuracy: 30)
        // A new search is a new one, also with the same words.
        window.bar.typed("")
        await pause(0.3)
        window.bar.typed("harbor")
        await wait("results again") { PlexFind.model(of: window.navigation).map { $0 !== model && !$0.flat.isEmpty && !$0.isAsking } ?? false }
        XCTAssertFalse(PlexFind.model(of: window.navigation) === model)
        XCTAssertNil(PlexFind.model(of: window.navigation)?.chosen)
    }

    func testTheOrderIsRememberedAndTheFilterIsNot() async throws {
        defer { StateIsolation.defaults.removeObject(forKey: "xelpOrder-movie"); StateIsolation.defaults.removeObject(forKey: "xelpOrder-show") }
        let (window, _, films) = try await films(120)
        films.arrange(.added, show: .unwatched)
        films.keepOrder(.added)     // (what the menu does beside it)
        await wait("the order") { films.sort == .added }
        window.close()
        await pause(0.4)
        house.show(.library("1"))
        let second = try XCTUnwrap(house.windows.last)
        second.orderBack(nil)
        await wait("the wall") { (wallNow(second)?.geometry.count ?? 0) > 0 }
        second.close()
        PlexRestoration.save()
        let next = PlexHouse()
        defer { next.windows.forEach { $0.close() } }
        next.services = house.services
        next.show(.library("1"))
        let third = try XCTUnwrap(next.windows.last)
        third.orderBack(nil)
        await wait("the server", 25) { next.showsServer && !next.libraries.isEmpty }
        await wait("the wall", 15) { (PlexCommands.catalog(third)?.count ?? 0) > 0 }
        XCTAssertEqual(PlexCommands.catalog(third)?.sort, .added)
        XCTAssertEqual(PlexCommands.catalog(third)?.show, .everything)
        XCTAssertFalse("\(StateIsolation.defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("xelpOrder") })".contains(standIn.machineIdentifier))
    }

    func testAnOrderNobodyKnowsIsByTitle() async throws {
        StateIsolation.defaults.set("bySmell", forKey: "xelpOrder-movie")
        defer { StateIsolation.defaults.removeObject(forKey: "xelpOrder-movie") }
        let (_, _, films) = try await films(40)
        XCTAssertEqual(films.sort, .title)
    }

    func testTheArrowsGoOnBesideTheTitleThatWasMarked() async throws {
        let (window, grid, films) = try await films(600)
        films.arrange(.title, show: .unwatched)
        await wait("the unwatched") { films.count < 600 && grid.geometry.count == films.count }
        grid.scroll(to: grid.geometry.frame(200).minY - 60)
        await wait("pictures") { isFull(grid) }
        window.makeFirstResponder(grid)
        for (key, step) in [(Key.right, 0), (Key.left, -1)] {
            let count = films.count
            grid.select(208)
            let next = films.title(at: 209)?.id, before = films.title(at: 207)?.id
            PlexCommands.mark(window, watched: true)
            await wait("it leaves") { films.count == count - 1 && grid.geometry.count == films.count }
            press(key, window)
            XCTAssertEqual(grid.cursorIndex, 208 + step)
            XCTAssertEqual(films.title(at: 208 + step)?.id, step == 0 ? next : before)
        }
    }

    /// Several marked at once, in both directions from the chosen one: the next arrow goes to what stands beside them.
    func testTheArrowAfterSeveralWereMarked() async throws {
        let (window, grid, films) = try await films(600)
        films.arrange(.title, show: .unwatched)
        await wait("the unwatched") { films.count < 600 && grid.geometry.count == films.count }
        grid.scroll(to: grid.geometry.frame(200).minY - 60)
        await wait("pictures") { isFull(grid) }
        window.makeFirstResponder(grid)
        for (from, to) in [(205, 208), (208, 205)] {
            let count = films.count
            grid.select(from)
            grid.select(to, shift: true)
            let next = films.title(at: 209)?.id, before = films.title(at: 204)?.id
            PlexCommands.mark(window, watched: true)
            await wait("they leave") { films.count == count - 4 && grid.geometry.count == films.count }
            press(from < to ? Key.right : Key.left, window)
            XCTAssertEqual(grid.cursorIndex.flatMap(films.title(at:))?.id, from < to ? next : before, "\(from) to \(to)")
        }
    }

    /// The server was away when the words were typed, and is back when the person comes back from a result: the page asks then.
    func testResultsKeptFromAnOutageAreAskedForAgain() async throws {
        try start(films: 300, shows: 30, episodes: 900)
        let window = try await signIn()
        _ = try await wall(window, "1", 300)
        window.navigation.go(to: .watch)
        await pause(0.8)
        try standIn.fault("status", ["code": "500", "path": "/hubs/search"])
        window.bar.typed("harbor")
        await wait("the results of this Mac") { PlexFind.model(of: window.navigation).map { !$0.flat.isEmpty && !$0.isAsking } ?? false }
        await pause(0.5)
        let first = try XCTUnwrap(PlexFind.model(of: window.navigation))
        XCTAssertNotNil(first.error)
        let without = first.flat.count
        guard case .title(let one)? = first.flat.first(where: { if case .title(let t) = $0 { t.kind == .movie } else { false } }) else { return XCTFail("no film") }
        window.navigation.go(to: .film(one.id))
        await wait("its page") { window.title == one.title }
        try standIn.faultsOff()
        await house.refresh()
        window.navigation.back()
        await wait("the results, asked anew") { PlexFind.model(of: window.navigation).map { $0.error == nil && !$0.isAsking && $0.flat.count > without } ?? false }
    }

    func testTypeAheadFindsNumbersAndSigns() async throws {
        try start(films: 300, shows: 6, episodes: 60)
        let names = ["8 Mile", "9", "10 Things", "12 Angry Men", "21 Grams", "300", "1917", "2001: A Space Odyssey", "2012", "(500) Days", "...And Justice", "#Alive", "Æon Flux", "Élan", "Ōkami", "Zulu", "Сталкер", "אושפיזין", "Up", "It", "M"]
        for name in names { try standIn.add("movie", title: name, days: 40) }
        let window = try await signIn()
        let (grid, films) = try await wall(window, "1", 300 + names.count)
        await pause(0.5)
        window.makeFirstResponder(grid)
        var wrong: [String] = []
        for name in names {
            let word = String(name.prefix(5)).lowercased()
            grid.scroll(to: 0)
            // (Longer than the second in which letters are one word.)
            grid.select(0)
            var typing = PlexTypeAhead()
            let to = PlexTypeAhead.index(of: typing.add(word, at: 0), count: films.count) { films.title(at: $0)?.sortTitle }
            let found = to.flatMap(films.title(at:))?.title ?? "nothing"
            if !found.lowercased().hasPrefix(word) { wrong.append("\(name) -> \(found)") }
        }
        XCTAssertEqual(wrong, [])
        // Once through the keyboard, letter by letter.
        type("1917", window)
        XCTAssertEqual(grid.cursorIndex.flatMap(films.title(at:))?.title, "1917")
    }
}

// MARK: Points 4, 5, 10

final class HuntXL207BackTests: XL207Case {
    private func outage(_ during: () async -> Void, over: () -> Void = {}) async throws {
        try standIn.fault("status", ["code": "503", "path": "/photo/:/transcode"])
        await during()
        try standIn.fault("gone")
        await house.refresh()
        await wait("the notice") { house.notice != nil }
        over()
        try standIn.faultsOff()
        await wait("no notice", 20) { house.notice == nil && !house.isStale }
    }

    func testThePostersOfTheWallComeAfterAnOutage() async throws {
        let (window, grid, _) = try await films(600)
        _ = window
        try await outage {
            grid.scroll(to: 8_000)
            await pause(0.6)
            XCTAssertGreaterThan(grid.missingPictures, 0)
        }
        await wait("the pictures by themselves", 8) { isFull(grid) }
    }

    /// The pictures of Watch, a show's page and the results page: asked again once when the server is back, and not without end while it fails.
    private func pictures(after places: [(String, PlexPlace)]) async throws {
        try start(films: 300, shows: 30, episodes: 900)
        let window = try await signIn()
        await wait("Watch") { house.desk.map { PlexWatchPages.model(for: window.navigation, desk: $0).isShown } ?? false }
        _ = try await wall(window, "1", 300)
        let desk = try XCTUnwrap(house.desk)
        let pictures = try XCTUnwrap(desk.pictures as? PlexPictures)
        func asked() throws -> Int { try standIn.counts().kinds["photo"] ?? 0 }
        for (name, place) in places {
            pictures.forgetMemory()
            try? FileManager.default.removeItem(at: PlexDisk.shared.root)
            // (Unpacked while the server refused every picture: none but previews of files.)
            var during = 0, decoded = 0
            try await outage {
                if case .search(let words) = place { window.bar.typed(words) } else { window.navigation.go(to: place) }
                await pause(0.8)
                during = (try? asked()) ?? 0
                await pause(1)
                XCTAssertEqual((try? asked()) ?? -1, during, "\(name): no loop while it fails")
            } over: { decoded = pictures.counts.decoded }
            await wait("\(name): its pictures", 8, fails: false) { pictures.counts.decoded > decoded + (name == "film" ? 0 : 3) }
            await pause(0.6)
            let after = try asked()
            await pause(0.8)
            XCTAssertEqual(try asked(), after, "\(name): once")
            say("\(name): \(during) asked before, \(pictures.counts.decoded - decoded) pictures came after the outage")
            XCTAssertGreaterThan(pictures.counts.decoded - decoded, name == "film" ? 0 : 3, "\(name): the pictures come by themselves")
            window.bar.typed("")
        }
    }

    func testThePicturesOfWatchAndOfAShowComeAfterAnOutage() async throws {
        try await pictures(after: [("watch", .watch), ("show", .show(PlexItemID("200003")!))])
    }
    func testThePicturesOfTheResultsAndOfAFilmComeAfterAnOutage() async throws {
        try await pictures(after: [("search", .search("harbor")), ("film", .film(PlexItemID("100007")!))])
    }

    /// A server that goes on refusing pictures: no loop of questions. Set XL207_LONG (60 s).
    func testLongNoLoopWhileThePicturesFail() async throws {
        guard ProcessInfo.processInfo.environment["XL207_LONG"] != nil else { return }
        let (_, grid, _) = try await films(600)
        func asked() throws -> Int { try standIn.counts().kinds["photo"] ?? 0 }
        try standIn.fault("status", ["code": "503", "path": "/photo/:/transcode"])
        grid.scroll(to: 8_000)
        await pause(3)
        let first = try asked()
        await house.refresh()     // the server answers: the wall asks once more
        await pause(3)
        let second = try asked()
        await pause(57)
        say("503 for pictures: \(first) asked at first, \(second - first) after one look for news, \(try asked() - second) in the 57 s after")
        XCTAssertEqual(try asked(), second)
    }

    /// A picture that let its whole time pass rests; when the server is back after an error it gets its turn again.
    func testAPictureThatRestsIsAskedAgainWhenTheServerIsBack() async throws {
        try start(films: 60, shows: 6, episodes: 60)
        let services = house.services
        house.services.desk = { server, client in
            let made = services.desk(server, client)
            return PlexDesk(server: server, queries: made.queries, pictures: PlexPictures(client: client, patience: 0.6, rests: 60), reports: made.reports) { PlexTitleStore(library: $0, client: client, disk: .shared) }
        }
        let window = try await signIn()
        let (_, films) = try await wall(window, "1", 60)
        let desk = try XCTUnwrap(house.desk)
        let path = try XCTUnwrap((0..<60).lazy.compactMap { films.title(at: $0)?.picture }.first)
        // (A size the wall does not use: not in memory.)
        let key = PlexPictureKey(server: desk.server.id, path: path, size: .large)
        try standIn.fault("silent", ["seconds": "600", "path": "/photo/:/transcode"])
        let first = await desk.pictures.load(key, urgency: .inView)
        XCTAssertNil(first)
        try standIn.faultsOff()
        let resting = await desk.pictures.load(key, urgency: .inView)
        XCTAssertNil(resting, "it rests")
        try standIn.fault("gone")
        await house.refresh()
        await wait("the notice") { house.notice != nil }
        try standIn.faultsOff()
        await wait("no notice", 20) { house.notice == nil && !house.isStale }
        let after = await desk.pictures.load(key, urgency: .inView)
        XCTAssertNotNil(after, "the server is back")
    }

    func testAFilmPlayedInReelIsInProgressOnTheWall() async throws {
        let (window, _, films) = try await films(600)
        films.arrange(.title, show: .inProgress)
        await wait("the started ones") { films.show == .inProgress && films.count > 0 && films.count < 100 }
        window.navigation.go(to: .watch)
        await pause(0.5)
        let desk = try XCTUnwrap(house.desk)
        let started = Set(ids(films))
        let id = try XCTUnwrap((100_000..<100_600).map(String.init).first { !started.contains($0) && (try? item($0))?["viewCount"] == nil }.flatMap(PlexItemID.init))
        let screen = player()
        let details = try await desk.queries.details(id)
        PlexPlayer.play([PlexWords.playable(details)], from: .beginning, server: desk.server.id)
        await wait("the film", 25) { screen.isPlaying && screen.currentTime > 0.3 || PXSeam.failure(screen) != nil }
        screen.seek(to: screen.duration * 0.5)
        await pause(1.2)
        screen.windowController?.window?.close()
        await wait("In Progress has it", 8) { ids(films).contains(id.raw) }
    }

    func testAShowWithAnEpisodeSeenInReelIsInProgress() async throws {
        try start(films: 20, shows: 12, episodes: 300)
        let window = try await signIn()
        let (_, shows) = try await wall(window, "2", 12)
        shows.arrange(.title, show: .inProgress)
        await wait("the started ones") { shows.show == .inProgress }
        await pause(0.5)
        let desk = try XCTUnwrap(house.desk)
        let started = Set(ids(shows))
        let show = try XCTUnwrap((200_000..<200_012).map(String.init).first { !started.contains($0) && (try? item($0))?["viewedLeafCount"] as? Int == 0 && ((try? item($0))?["leafCount"] as? Int ?? 0) > 1 }.flatMap(PlexItemID.init))
        let all = try await desk.queries.episodes(of: show)
        say("show \(show.raw): \(all.count) episodes")
        let episode = try XCTUnwrap(all.first)
        let screen = player()
        PlexPlayer.play([PlexWords.playable(episode)], from: .beginning, server: desk.server.id)
        await wait("the episode", 25) { screen.isPlaying && screen.currentTime > 0.3 || PXSeam.failure(screen) != nil }
        screen.seek(to: screen.duration - 1.5)
        await pause(4)
        screen.windowController?.window?.close()
        await wait("In Progress has the show", 8) { ids(shows).contains(show.raw) }
    }

    /// A page opened while the server says nothing: words after a few seconds (read from the picture of the window). Set XL207_EYE.
    func testEyeASilentServerIsSaid() async throws {
        guard ProcessInfo.processInfo.environment["XL207_EYE"] != nil else { return }
        let (window, _, films) = try await films(40)
        let id = try XCTUnwrap(films.title(at: 20)?.id)
        try standIn.fault("slow", ["delay": "20000"])
        window.navigation.go(to: .film(id))
        await pause(PlexFilmPage.slowAfter + 1.5)
        await shot(window, "xl207-silent-film")
    }
}
