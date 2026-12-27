import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The wall of posters: places by arithmetic, selecting, the words in its layers, and what it leaves alone while nobody asks.
final class PlexWallTests: XCTestCase {
    private func geometry(_ count: Int = 20_000, width: CGFloat = 1020, size: PlexWallSize = .standard) -> PlexWallGeometry {
        PlexWallGeometry(count: count, width: width, size: size)
    }

    // MARK: Places

    func testThePostersFillTheWidth() {
        // The standard window beside its sidebar, and the whole of a 2560-point display.
        XCTAssertEqual(geometry().columns, 6)
        XCTAssertEqual(geometry().posterWidth, 144)
        XCTAssertEqual(geometry().posterHeight, 216)
        XCTAssertEqual(geometry(width: 2340).columns, 14)
        XCTAssertEqual(geometry(width: 2340, size: .huge).columns, 8)
        let wide = geometry(width: 1234)
        XCTAssertEqual(wide.frame(wide.columns - 1).maxX, 1234 - PlexWallGeometry.margin, accuracy: CGFloat(wide.columns))
    }

    func testPlacesOfTwentyThousandTitlesAreArithmetic() {
        let wall = geometry()
        XCTAssertEqual(wall.rows, 3_334)
        XCTAssertEqual(wall.contentHeight, 3_334 * 280 - 24 + 56)
        XCTAssertEqual(wall.frame(7), CGRect(x: 28 + 164, y: 28 + 280, width: 144, height: 256))
        XCTAssertEqual(wall.index(at: CGPoint(x: wall.frame(19_999).midX, y: wall.frame(19_999).midY)), 19_999)
        XCTAssertNil(wall.index(at: CGPoint(x: 28 + 150, y: 100)), "a gap is no title")
        XCTAssertNil(wall.index(at: CGPoint(x: 5, y: 100)), "a margin is no title")
        let seen = wall.range(top: 100_000, bottom: 100_800)
        XCTAssertLessThanOrEqual(seen.count, 5 * 6)
        XCTAssertTrue((0..<wall.count).filter { wall.frame($0).maxY > 100_000 && wall.frame($0).minY < 100_800 }.allSatisfy(seen.contains))
        XCTAssertEqual(wall.indexes(in: CGRect(x: 0, y: 0, width: 200, height: 400)), [0, 1, 6, 7])
        XCTAssertEqual(geometry(0).range(top: 0, bottom: 800), 0..<0)
        XCTAssertEqual(geometry(0).contentHeight, 0)
    }

    func testThePosterUnderTheFingersStaysThereAtAnotherSize() {
        let before = geometry(), after = geometry(size: .large)
        let index = 1_234, top: CGFloat = before.frame(index).minY - 300
        let fromTop = before.frame(index).midY - top, inCell = (before.frame(index).midY - before.frame(index).minY) / before.cellHeight
        let offset = after.offset(holding: index, inCell: inCell, fromTop: fromTop, viewport: 800)
        XCTAssertEqual(after.frame(index).minY + inCell * after.cellHeight - offset, fromTop, accuracy: 0.001)
        XCTAssertEqual(after.offset(holding: 0, inCell: 0, fromTop: 500, viewport: 800), 0, "not above the top")
    }

    func testACellIsRevealedByTheShortestWay() {
        let wall = geometry()
        XCTAssertNil(wall.offset(revealing: 1, from: 0, viewport: 800))
        XCTAssertEqual(wall.offset(revealing: 30, from: 0, viewport: 800), wall.frame(30).maxY + 24 - 800)
        XCTAssertEqual(wall.offset(revealing: 0, from: 5_000, viewport: 800), 0)
    }

    func testPicturesAreAskedTwoScreensAheadAndOneBehind() {
        let wall = geometry()
        let down = wall.around(top: 10_000, viewport: 800, down: true), up = wall.around(top: 10_000, viewport: 800, down: false)
        let seen = wall.range(top: 10_000, bottom: 10_800)
        XCTAssertFalse(down.ahead.overlaps(seen) || down.behind.overlaps(seen) || up.ahead.overlaps(seen) || up.behind.overlaps(seen))
        XCTAssertEqual(down.ahead.lowerBound, seen.upperBound)
        XCTAssertEqual(down.behind.upperBound, seen.lowerBound)
        XCTAssertGreaterThan(down.ahead.count, down.behind.count)
        XCTAssertEqual(up.ahead.upperBound, seen.lowerBound)
        XCTAssertGreaterThan(up.ahead.count, up.behind.count)
        XCTAssertEqual(wall.around(top: 0, viewport: 800, down: false).ahead.count, 0)
    }

    // MARK: Selecting

    private func id(_ index: Int) -> PlexItemID? { PlexSample.id(index) }
    private func place(_ id: PlexItemID) -> Int? { Int(id.raw) }

    func testClickCommandAndShift() {
        var selection = PlexWallSelection()
        selection.select(3, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids, [PlexSample.id(3)])
        selection.select(9, command: true, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids.count, 2)
        selection.select(9, command: true, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids, [PlexSample.id(3)])
        selection.select(5, count: 100, id: id, place: place)
        selection.select(8, shift: true, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids, Set((5...8).map(PlexSample.id)))
        selection.select(2, shift: true, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids, Set((2...5).map(PlexSample.id)), "a Shift range starts at the anchor, both ways")
        selection.select(100, count: 100, id: id, place: place)
        XCTAssertEqual(selection.ids.count, 4, "no title there")
        selection.frame([20, 21], keeping: [PlexSample.id(1)], id: id)
        XCTAssertEqual(selection.ids, Set([1, 20, 21].map(PlexSample.id)))
        selection.keep { $0 != PlexSample.id(21) }
        XCTAssertEqual(selection.ids, Set([1, 20].map(PlexSample.id)))
        XCTAssertNil(selection.cursor)
    }

    func testTheArrowsGoThroughTheWall() {
        let selection = PlexWallSelection()
        func to(_ move: PlexWallSelection.Move, _ from: Int?) -> Int? { selection.target(move, from: from, count: 20, columns: 6, page: 2, firstVisible: 6) }
        XCTAssertEqual(to(.right, nil), 6, "the first key takes the first title in view")
        XCTAssertEqual(to(.left, 0), 0)
        XCTAssertEqual(to(.right, 19), 19)
        XCTAssertEqual(to(.up, 3), 3)
        XCTAssertEqual(to(.up, 9), 3)
        XCTAssertEqual(to(.down, 9), 15)
        XCTAssertEqual(to(.down, 14), 19, "into a shorter last row")
        XCTAssertEqual(to(.down, 19), 19)
        XCTAssertEqual(to(.pageDown, 1), 13)
        XCTAssertEqual(to(.pageUp, 13), 1)
        XCTAssertEqual(to(.pageUp, 7), 1)
        XCTAssertEqual(to(.end, 3), 19)
        XCTAssertEqual(to(.home, 3), 0)
        XCTAssertNil(selection.target(.down, from: nil, count: 0, columns: 6, page: 1, firstVisible: 0))
    }

    func testLettersJumpToATitle() {
        let names = ["Alpha", "Bravo", "Brûlée", "Charlie", "Delta"]
        var typing = PlexTypeAhead()
        func find(_ letters: String, _ time: Double) -> Int? { PlexTypeAhead.index(of: typing.add(letters, at: time), count: names.count) { names[$0] } }
        XCTAssertEqual(find("b", 10), 1)
        XCTAssertEqual(find("r", 10.3), 1)
        XCTAssertEqual(find("u", 10.6), 2, "without its accents")
        XCTAssertEqual(find("d", 12), 4, "a second later a new word starts")
        XCTAssertEqual(find("z", 20), 4)
        XCTAssertNil(PlexTypeAhead.index(of: "a", count: 0) { _ in nil })
    }

    // MARK: Words

    private func title(_ watched: PlexWatched = .no, kind: PlexKind = .movie, place: Float = 0) -> PlexTitle {
        PlexTitle(id: PlexSample.id(1), kind: kind, title: "The Harbor", sortTitle: "Harbor", year: 1998, addedAt: 1_709_300_000, duration: 7_000, place: place, watched: watched)
    }

    func testASearchThatFindsNothingSaysSo() {
        XCTAssertEqual(PlexWallWords.nothing(.everything), "This library is empty.")
        for show in PlexShow.allCases { XCTAssertEqual(PlexWallWords.nothing(show, search: "harbor"), "Nothing found.") }
    }

    func testWhatIsSaidUnderAPoster() {
        XCTAssertEqual(PlexWallWords.second(title()), "1998")
        XCTAssertEqual(PlexWallWords.second(title(.yes)), "1998  ✓")
        XCTAssertEqual(PlexWallWords.second(title(.partly(left: 12), kind: .show)), "12 unwatched")
        XCTAssertEqual(PlexWallWords.progress(title(.partly(left: 0), place: 3_500)), 0.5)
        XCTAssertNil(PlexWallWords.progress(title(.yes, place: 3_500)))
        XCTAssertNil(PlexWallWords.progress(title(.partly(left: 3), kind: .show, place: 3)))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(PlexWallWords.label(title(), sort: .title), "H")
        XCTAssertEqual(PlexWallWords.label(title(), sort: .year), "1998")
        XCTAssertEqual(PlexWallWords.label(title(), sort: .added, calendar: utc), "March 2024")
        XCTAssertEqual(PlexWallWords.label(title(), sort: .duration), "1 h 56 min")
    }

    // MARK: The wall in a window

    @MainActor private final class Opened { var titles: [PlexTitle] = [] }

    @MainActor private func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(for: .seconds(seconds)) }

    @MainActor private func wall(_ count: Int, _ opened: Opened) async throws -> (NSWindow, PlexWallGrid, PlexCatalog) {
        StateIsolation.defaults.removeObject(forKey: "plexPosterSize")
        let desk = PlexSample.desk(films: count)
        let catalog = desk.catalog(PlexSample.films)
        catalog.arrange(.title, show: .everything)
        let hosting = NSHostingController(rootView: PlexWall(desk: desk, catalog: catalog) { opened.titles.append($0) }.reelA11yEnvironment().reelHDREnvironment())
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 1020, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1020, height: 700))
        window.orderFront(nil)
        func find(_ view: NSView) -> PlexWallGrid? { view as? PlexWallGrid ?? view.subviews.lazy.compactMap(find).first }
        var grid: PlexWallGrid?
        for _ in 0..<50 where grid == nil || grid?.cells.isEmpty == true {
            await pause(0.1)
            grid = window.contentView.flatMap(find)
        }
        return (window, try XCTUnwrap(grid), catalog)
    }

    @MainActor private func key(_ grid: PlexWallGrid, _ letters: String, _ flags: NSEvent.ModifierFlags = []) {
        grid.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: grid.window!.windowNumber,
                                            context: nil, characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: 0)!)
    }

    private func function(_ code: Int) -> String { String(UnicodeScalar(code)!) }

    @MainActor private func click(_ grid: PlexWallGrid, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) {
        grid.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: grid.convert(point, to: nil), modifierFlags: flags, timestamp: 0, windowNumber: grid.window!.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: count, pressure: 1)!)
    }

    @MainActor private func middle(_ grid: PlexWallGrid, _ index: Int) -> CGPoint { CGPoint(x: grid.geometry.frame(index).midX, y: grid.geometry.frame(index).midY) }

    @MainActor func testTheWallOfTwentyThousandTitles() async throws {
        let opened = Opened()
        let (window, grid, catalog) = try await wall(20_000, opened)
        defer { window.close() }
        XCTAssertEqual(catalog.count, 20_000)
        XCTAssertEqual(grid.geometry.count, 20_000)
        XCTAssertLessThan(grid.cells.count, 120, "cells for what is in view and a screen around it, not for the library")

        // Clicks and keys.
        click(grid, middle(grid, 1))
        XCTAssertEqual(grid.cursorIndex, 1)
        click(grid, middle(grid, 3), .shift)
        XCTAssertEqual(grid.selection.ids.count, 3)
        click(grid, middle(grid, 8), .command)
        XCTAssertEqual(grid.selection.ids.count, 4)
        click(grid, middle(grid, 2), count: 2)
        XCTAssertEqual(opened.titles.map(\.id), [catalog.title(at: 2)!.id])
        key(grid, function(NSDownArrowFunctionKey))
        XCTAssertEqual(grid.cursorIndex, 8 + grid.geometry.columns)
        XCTAssertEqual(grid.selection.ids.count, 1)
        key(grid, function(NSRightArrowFunctionKey), .shift)
        XCTAssertEqual(grid.selection.ids.count, 2)
        key(grid, "\r")
        XCTAssertEqual(opened.titles.count, 2)
        key(grid, function(NSEndFunctionKey))
        await pause()
        XCTAssertEqual(grid.cursorIndex, 19_999)
        XCTAssertTrue(grid.visible.contains(19_999), "the wall follows the keys")
        key(grid, function(NSHomeFunctionKey))
        XCTAssertEqual(grid.offset, 0, accuracy: 60)
        for letter in "old" { key(grid, String(letter)) }
        await pause()
        let jumped = try XCTUnwrap(grid.cursorIndex)
        XCTAssertTrue(catalog.title(at: jumped)!.sortTitle.hasPrefix("Old"), catalog.title(at: jumped)!.sortTitle)
        XCTAssertFalse(catalog.title(at: jumped - 1)!.sortTitle.hasPrefix("Old"))
        key(grid, "a", .command)
        XCTAssertEqual(grid.selection.ids.count, 20_000)

        // A frame from a gap over two columns and two rows.
        grid.scroll(to: 0)
        await pause()
        click(grid, CGPoint(x: 10, y: 10))
        XCTAssertEqual(grid.selection.ids.count, 0)
        grid.drag(to: CGPoint(x: grid.geometry.frame(1).midX, y: grid.geometry.frame(grid.geometry.columns).midY))
        XCTAssertEqual(grid.selection.ids.count, 4)
        grid.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!)
    }

    @MainActor func testSizesMarksAndTheOnePlayButton() async throws {
        let (window, grid, catalog) = try await wall(2_000, Opened())
        defer { window.close() }
        // Nothing changes its size: selected and under the pointer are colors and an outline inside the same box.
        let cell = try XCTUnwrap(grid.cells[1])
        func places() -> [CGRect] { [cell.box.frame, cell.picture.frame, cell.outline.frame, cell.words.frame] }
        let frames = places()
        let plain = cell.lines?.titleColor, idle = cell.outline.borderColor
        grid.hover(at: middle(grid, 1))
        XCTAssertEqual(grid.hovered, 1)
        XCTAssertNotEqual(cell.lines?.titleColor, plain, "only the title under the pointer is in full white")
        XCTAssertFalse(cell.needsWords, "drawn at once: the pointer is there now")
        let button = try XCTUnwrap(grid.playButton)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.frame.size, NSSize(width: 32, height: 32))
        XCTAssertTrue(grid.geometry.frame(1).contains(button.frame))
        grid.hover(at: middle(grid, 4))
        XCTAssertTrue(grid.playButton === button, "one button for the whole wall")
        XCTAssertTrue(grid.geometry.frame(4).contains(button.frame))
        XCTAssertEqual(cell.lines?.titleColor, plain)
        grid.hover(at: nil)
        XCTAssertTrue(button.isHidden)
        grid.select(1)
        XCTAssertNotEqual(cell.outline.borderColor, idle)
        XCTAssertEqual(cell.outline.borderWidth, 3)
        XCTAssertEqual(places(), frames)

        // The pinch: the poster under the fingers stays where it is.
        grid.scroll(to: 5_000)
        await pause()
        let held = try XCTUnwrap(grid.geometry.nearest(to: CGPoint(x: 500, y: grid.offset + 350)))
        let point = middle(grid, held), before = point.y - grid.offset
        grid.pinch(by: 0.1, at: point)
        XCTAssertEqual(grid.size, .standard, "not yet")
        grid.pinch(by: 0.2, at: point)
        await pause()
        XCTAssertEqual(grid.size, .large)
        XCTAssertEqual(middle(grid, held).y - grid.offset, before, accuracy: 2)
        XCTAssertLessThan(grid.cells.count, 120)
        key(grid, "-", .command)
        XCTAssertEqual(grid.size, .standard)
        key(grid, "=", .command)
        XCTAssertEqual(grid.size, .large)
        XCTAssertEqual(StateIsolation.defaults.object(forKey: "plexPosterSize") as? Int, PlexWallSize.large.rawValue)

        // Another order begins at the top and keeps what is selected.
        let chosen = grid.selection.ids
        catalog.arrange(.year, show: .everything)
        await pause(0.6)
        XCTAssertEqual(grid.offset, 0, accuracy: 60)
        XCTAssertEqual(grid.selection.ids, chosen)
        catalog.arrange(.year, show: .unwatched)
        await pause(0.6)
        XCTAssertEqual(grid.geometry.count, catalog.count)
        XCTAssertLessThan(catalog.count, 2_000)
    }

    @MainActor func testTheStatisticsPanelMeasuresOnlyWhileItIsOpen() async throws {
        let (window, grid, _) = try await wall(200, Opened())
        defer { window.close() }
        XCTAssertNil(grid.meter)
        key(grid, "1", .command)
        let meter = try XCTUnwrap(grid.meter)
        XCTAssertTrue(meter.isRunning)
        XCTAssertEqual(grid.statistics().map(\.0), ["TITLES", "PICTURES", "MEMORY", "DRAWING"])
        key(grid, "1", .command)
        XCTAssertNil(grid.meter)
        XCTAssertFalse(meter.isRunning)
        key(grid, "1", .command)
        let second = try XCTUnwrap(grid.meter)
        window.contentViewController = nil
        await pause()
        XCTAssertFalse(second.isRunning, "a wall that left its window measures nothing")
    }

    /// The words of a cell are a picture: read back the way the window server composites it, they are as bright as SwiftUI text of the same style.
    @MainActor func testWordsInACellAreAsBrightAsTextBesideThem() throws {
        for peak in [1.0, 2.5] {
            var environment = EnvironmentValues()
            environment.hdrInterface = HDRInterface(peak: peak)
            let style = PlexWallStyle.make(environment)
            for (color, shape) in [(style.primary, HDRForeground.hdrPrimary), (style.secondary, .hdrSecondary), (style.tertiary, .hdrTertiary)] {
                func window(_ view: NSView) -> NSWindow {
                    let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 160, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: .darkAqua)
                    window.backgroundColor = .black
                    window.contentView = view
                    window.orderFront(nil)
                    return window
                }
                let cell = PlexWallCell(scale: 1)
                cell.show(PlexTitle(id: PlexSample.id(1), title: "MMMMMM", sortTitle: ""), style: style)
                cell.set(.init(front: true))
                cell.place(CGRect(x: 0, y: 0, width: 144, height: 256))
                var lines = try XCTUnwrap(cell.lines)
                lines.titleColor = color
                let image = try XCTUnwrap(lines.draw())
                if peak > 1 { XCTAssertEqual(image.contentHeadroom, 0, "the system leaves the brightness of an image alone only when it is not told how bright it is") }
                let holder = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 60))
                holder.wantsLayer = true
                let words = cell.words
                words.removeFromSuperlayer()
                words.contents = image
                words.frame = CGRect(x: 8, y: 14, width: 144, height: PlexWallLines.height)
                holder.layer?.addSublayer(words)
                let layered = window(holder)
                defer { layered.close() }
                let text = window(NSHostingView(rootView: Text("MMMMMM").font(.system(size: 12)).foregroundStyle(shape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).environment(\.hdrInterface, HDRInterface(peak: peak))))   // HDR-exempt: the test hands it in
                defer { text.close() }
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                func light(_ window: NSWindow) throws -> (most: Float, all: Float) {
                    let values = try HDR1Light.read(window).pixels.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
                    return (values.max()!, values.reduce(0, +))
                }
                let (inLayer, allInLayer) = try light(layered), (inText, allInText) = try light(text)
                HDR1Light.note("wall words, peak \(peak): layer \(inLayer), text \(inText); all their light \(allInLayer), \(allInText)")
                XCTAssertEqual(inLayer, inText, accuracy: inText * 0.12, "peak \(peak): words in a layer \(inLayer), SwiftUI text \(inText)")
                XCTAssertEqual(allInLayer, allInText, accuracy: allInText * 0.12, "peak \(peak): the strokes are as thick")
                if peak > 1, color == style.primary { XCTAssertGreaterThan(inLayer, 1.5, "above normal white") }
            }
        }
    }

    /// A title with a line break shows its first line, and nothing of it lies on the year.
    @MainActor func testATitleKeepsToItsLine() throws {
        let style = PlexWallStyle.make(EnvironmentValues())
        func rows(_ title: String) throws -> [Bool] {
            let image = try XCTUnwrap(PlexWallLines(title: title, titleColor: style.primary, secondColor: style.tertiary, width: 144, scale: 1, raised: false).draw())
            let data = try XCTUnwrap(image.dataProvider?.data) as Data
            return (0..<image.height).map { row in data[(row * image.bytesPerRow)..<((row + 1) * image.bytesPerRow)].contains { $0 != 0 } }
        }
        let one = try rows("Two"), both = try rows("Two\nlines")
        XCTAssertTrue(one.prefix(16).contains(true))
        XCTAssertFalse(both.dropFirst(16).contains(true), "rows with ink: \(both.indices.filter { both[$0] })")
        XCTAssertEqual(both, one)
        XCTAssertFalse(try rows(String(repeating: "A long title ", count: 60)).dropFirst(16).contains(true))
    }

    /// The reader of the display's brightness wakes a window once a second. With the setting Off there is nothing it could change.
    @MainActor func testTheBrightnessReaderRestsWhileTheSettingIsOff() async throws {
        let before = Preferences.shared.interfaceHDR
        defer { Preferences.shared.interfaceHDR = before }
        Preferences.shared.interfaceHDR = .off
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.black.reelHDREnvironment())
        window.orderFront(nil)
        defer { window.close() }
        func watcher() -> HDRDisplayWatcher? { HDRDisplayWatcher.open.first { $0.window === window } }
        for _ in 0..<30 where watcher() == nil { await pause(0.1) }
        let found = try XCTUnwrap(watcher())
        XCTAssertFalse(found.isPolling, "Off: nothing wakes")
        Preferences.shared.interfaceHDR = .bright
        for _ in 0..<30 where !found.isPolling { await pause(0.1) }
        XCTAssertTrue(found.isPolling, "switched on again")
        Preferences.shared.interfaceHDR = .off
        for _ in 0..<30 where found.isPolling { await pause(0.1) }
        XCTAssertFalse(found.isPolling)
    }
}
