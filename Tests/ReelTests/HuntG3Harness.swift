import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// A window that says it is the key window: the test process is not the active app, and this makes clicks and keys behave as in the app.
final class AlwaysKeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// A real playlist panel in a real window of this process, driven with NSEvents made here and sent to that window (no CGEvent, no permission).
@MainActor
final class PlaylistHarness {
    let model: PlayerModel
    let window: NSWindow
    private var number = 0

    static func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        return model
    }

    static func urls(_ count: Int, _ tag: String = "g3") -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/private/tmp/reel-\(tag)/Album \($0 / 100)/Track \(String(format: "%05d", $0)).mp4") }
    }

    init(model: PlayerModel, height: CGFloat = 500) {
        _ = NSApplication.shared
        self.model = model
        window = AlwaysKeyWindow(contentRect: NSRect(x: 100, y: 100, width: PlaylistPanel.width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlaylistPanel(model: model))
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window.orderOut(nil); window.contentView = NSView() }

    static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let t = view as? T { return t }
        for sub in view.subviews { if let t = find(type, in: sub) { return t } }
        return nil
    }

    var table: NSTableView? { Self.find(NSTableView.self, in: window.contentView) }
    var scroll: NSScrollView? { table?.enclosingScrollView }
    var offset: CGFloat { scroll?.contentView.bounds.origin.y ?? -1 }

    /// Hands queued events to the app (nothing runs NSApplication's loop in a test process) and lets the views update.
    func pause(_ ms: Int = 80) async throws {
        pump()
        try await Task.sleep(for: .milliseconds(ms))
        pump()
    }

    func pump() {
        while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
    }

    /// Waits until the list shows `rows` rows.
    func ready(rows: Int) async throws -> NSTableView {
        for _ in 0..<300 {
            if let t = table, t.numberOfRows == rows { try await pause(150); return t }
            try await pause(20)
        }
        XCTFail("the list did not appear with \(rows) rows (table rows: \(table?.numberOfRows ?? -1))")
        throw CancellationError()
    }

    func scrollTo(_ y: CGFloat) {
        guard let s = scroll else { return }
        s.contentView.scroll(to: NSPoint(x: 0, y: y)); s.reflectScrolledClipView(s.contentView)
    }

    /// The window point of the middle of a row.
    func point(row: Int, fraction: CGFloat = 0.5) -> NSPoint {
        let t = table!
        let r = t.rect(ofRow: row)
        return t.convert(NSPoint(x: r.midX, y: r.minY + r.height * fraction), to: nil)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint, _ flags: NSEvent.ModifierFlags, clicks: Int) -> NSEvent {
        number += 1
        return NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                  context: nil, eventNumber: number, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1)!
    }

    /// A click is handed to the table itself: the test process is not the active app, so the window would take the first click as an activation.
    func click(row: Int, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) async throws {
        let p = point(row: row), t = table!
        for n in 1...clicks {
            NSApp.postEvent(mouse(.leftMouseUp, p, flags, clicks: n), atStart: false)
            t.mouseDown(with: mouse(.leftMouseDown, p, flags, clicks: n))
        }
        try await pause()
    }

    /// A press and release the way the app receives them (the click itself is dropped by the inactive test window).
    func mouseDownThroughTheApp(row: Int) {
        let p = point(row: row)
        NSApp.sendEvent(mouse(.leftMouseDown, p, [], clicks: 1))
        NSApp.sendEvent(mouse(.leftMouseUp, p, [], clicks: 1))
    }

    /// The menu a right click on a row would open (not shown).
    func contextMenu(row: Int) async throws -> NSMenu? {
        let t = table!
        let menu = t.menu(for: mouse(.rightMouseDown, point(row: row), [], clicks: 1))
        if let menu { menu.delegate?.menuNeedsUpdate?(menu); menu.update() }
        try await pause()
        return menu
    }

    func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) async throws {
        func make(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        window.sendEvent(make(.keyDown))
        window.sendEvent(make(.keyUp))
        try await pause()
    }

    static func function(_ scalar: Int) -> String { String(UnicodeScalar(scalar)!) }
    func up(_ flags: NSEvent.ModifierFlags = []) async throws { try await key(126, Self.function(NSUpArrowFunctionKey), flags.union([.numericPad, .function])) }
    func down(_ flags: NSEvent.ModifierFlags = []) async throws { try await key(125, Self.function(NSDownArrowFunctionKey), flags.union([.numericPad, .function])) }
    func delete() async throws { try await key(51, "\u{7F}") }
    func returnKey() async throws { try await key(36, "\r") }

    var selectedRows: [Int] { table?.selectedRowIndexes.map { $0 } ?? [] }
    var listHasKeyboard: Bool {
        guard let t = table, let r = window.firstResponder as? NSView else { return false }
        return r === t || r.isDescendant(of: t)
    }
}

/// A drag as the table's data source sees it: the pasteboard, the source and the place. There is no drag session of the window server; the table's
/// own data source methods (the ones AppKit calls for a real drag) are called directly.
final class FakeDrag: NSObject, NSDraggingInfo {
    let pasteboard: NSPasteboard
    let source: Any?
    weak var window: NSWindow?
    var location = NSPoint.zero
    init(pasteboard: NSPasteboard, source: Any?, window: NSWindow) { self.pasteboard = pasteboard; self.source = source; self.window = window }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { source == nil ? [.copy, .link, .generic] : [.move, .copy, .generic] }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        let objects = pasteboard.readObjects(forClasses: classArray, options: searchOptions) ?? []
        var stop = ObjCBool(false)
        for (i, object) in objects.enumerated() where !stop.boolValue {
            if let writer = object as? NSPasteboardWriting { block(NSDraggingItem(pasteboardWriter: writer), i, &stop) }
        }
    }
}

extension PlaylistHarness {
    var outline: NSOutlineView { table as! NSOutlineView }

    /// Drops what `writers` put on a private pasteboard before row `index`. `fromList` says the drag started in this list (a reorder).
    @discardableResult
    func drop(_ writers: [NSPasteboardWriting], at index: Int, fromList: Bool) async throws -> NSDragOperation {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ReelTest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects(writers))
        let before = PlaylistImport.dragPasteboard
        PlaylistImport.dragPasteboard = pasteboard
        defer { PlaylistImport.dragPasteboard = before }
        let info = FakeDrag(pasteboard: pasteboard, source: fromList ? outline : nil, window: window)
        let dataSource = outline.dataSource!
        let operation = dataSource.outlineView?(outline, validateDrop: info, proposedItem: nil, proposedChildIndex: index) ?? []
        if operation != [] { _ = dataSource.outlineView?(outline, acceptDrop: info, item: nil, childIndex: index) }
        for _ in 0..<15 { try await pause(30) }
        return operation
    }

    /// The table tells its data source that a drag starts; there is no dragging session to hand over, which the data source takes as given.
    func willBeginDragging(_ rows: [Int]) {
        let selector = NSSelectorFromString("outlineView:draggingSession:willBeginAtPoint:forItems:")
        guard let source = outline.dataSource as? NSObject, let session = (NSClassFromString("NSDraggingSession") as? NSObject.Type)?.init(),
              let method = source.method(for: selector) else { return }
        typealias Begin = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject, NSPoint, NSArray) -> Void
        let items = rows.compactMap { outline.item(atRow: $0) } as NSArray
        unsafeBitCast(method, to: Begin.self)(source, selector, outline, session, .zero, items)
    }

    /// Drags rows of the list to before row `destination` the way the table starts a drag: it asks for a pasteboard writer for every dragged row.
    @discardableResult
    func reorder(rows: [Int], to destination: Int) async throws -> NSDragOperation {
        let writers = rows.compactMap { outline.dataSource!.outlineView?(outline, pasteboardWriterForItem: outline.item(atRow: $0)!) }
        XCTAssertEqual(writers.count, rows.count, "every dragged row gave something to drag")
        willBeginDragging(rows)
        return try await drop(writers, at: destination, fromList: true)
    }
}
