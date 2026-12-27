import AppKit
import SwiftUI

/// Titles dragged into a player window or its playlist (design 4.3). What travels is the item address only: no token, no server's address. Outside Reel it is refused.
@MainActor
enum PlexDrag {
    /// As far as the pointer moves before it is a drag.
    static let slack = 4.0

    static let source = PlexDragSource()
    private static var monitor: Any?
    private static var pending: (grid: PlexWallGrid, index: Int, start: NSPoint, ids: Set<PlexItemID>)?
    /// (Tests: a real drag needs a real mouse.)
    static var start: (PlexWallGrid, [NSDraggingItem], NSEvent) -> Void = { $0.beginDraggingSession(with: $1, event: $2, source: source) }

    /// Once: the wall has no drag of its own, so the mouse is watched in the windows of the feature. Nothing happens while no button is down.
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            // (The monitor runs on the main thread; the event goes in and out of the isolated part untouched.)
            nonisolated(unsafe) let came = event
            nonisolated(unsafe) var goes: NSEvent?
            MainActor.assumeIsolated { goes = handle(came) }
            return goes
        }
    }

    static var isInstalled: Bool { monitor != nil }

    /// (Tests.)
    static func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// nil: the event was the start of a drag, and the view does not get it.
    static func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown: pending = press(event)
        case .leftMouseDragged:
            guard let held = pending, held.grid.window === event.window else { return event }
            if hypot(event.locationInWindow.x - held.start.x, event.locationInWindow.y - held.start.y) < slack { return nil }
            pending = nil
            return begin(held.grid, index: held.index, ids: held.ids, event: event) ? nil : event
        default: pending = nil
        }
        return event
    }

    private static func press(_ event: NSEvent) -> (PlexWallGrid, Int, NSPoint, Set<PlexItemID>)? {
        guard event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty,
              let window = event.window as? PlexWindow, let grid = window.contentView?.hitTest(event.locationInWindow) as? PlexWallGrid,
              let index = grid.geometry.index(at: grid.convert(event.locationInWindow, from: nil)), let title = grid.catalog.title(at: index),
              title.kind == .movie || title.kind == .episode else { return nil }
        // (Asked before the wall sees the press: it would select this one alone.)
        let chosen = grid.selection.ids.contains(title.id) ? grid.selection.ids : [title.id]
        return (grid, index, event.locationInWindow, chosen)
    }

    /// The titles of a drag, in the order of the wall: of more than a player's list takes, the first ones, as with Play.
    static func titles(_ ids: Set<PlexItemID>, in catalog: PlexCatalog) -> [PlexTitle] {
        Array(PlexCommands.titles(ids, in: catalog).lazy.filter { $0.kind == .movie || $0.kind == .episode }.prefix(PlexPlayer.longestList))
    }

    private static func begin(_ grid: PlexWallGrid, index: Int, ids: Set<PlexItemID>, event: NSEvent) -> Bool {
        guard let window = grid.window as? PlexWindow else { return false }
        let titles = titles(ids, in: grid.catalog)
        let urls = offer(titles, house: window.house)
        keep(ids, in: grid)
        guard !urls.isEmpty else { return false }
        let items = zip(titles, urls).map { title, url in
            let item = NSDraggingItem(pasteboardWriter: pasteboardItem(url))
            let size = CGSize(width: 80, height: 120), point = grid.convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
                                  contents: picture(title, pictures: grid.pictures, server: grid.server) ?? placeholder(size))
            return item
        }
        start(grid, items, event)
        return true
    }

    /// The press selected one poster; what was selected stays selected.
    private static func keep(_ ids: Set<PlexItemID>, in grid: PlexWallGrid) {
        guard ids.count > 1 else { return }
        // (Run by run, as with Shift: every step draws all marks anew, and the whole wall can be selected.)
        let count = grid.catalog.count
        func isMeant(_ index: Int) -> Bool { grid.catalog.title(at: index).map { ids.contains($0.id) } ?? false }
        var index = 0
        while index < count {
            guard isMeant(index) else { index += 1; continue }
            let first = index
            while index + 1 < count, isMeant(index + 1) { index += 1 }
            // (Alone, the one that was pressed is selected already, and would be taken out.)
            if index > first || grid.catalog.title(at: first).map({ grid.selection.ids.contains($0.id) }) == false {
                grid.select(first, command: true)
                if index > first { grid.select(index, command: true, shift: true) }
            }
            index += 1
        }
    }

    static func pasteboardItem(_ url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .URL)
        return item
    }

    private static func picture(_ title: PlexTitle, pictures: any PlexPictureSource, server: PlexServerKey) -> NSImage? {
        guard let path = title.picture else { return nil }
        for size in [PlexPictureSize.standard, .small, .large] {
            if let image = pictures.ready(PlexPictureKey(server: server, path: path, size: size)) { return NSImage(cgImage: image, size: NSSize(width: 80, height: 120)) }
        }
        return nil
    }

    private static func placeholder(_ size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor(white: 0.25, alpha: 1).setFill()   // HDR-exempt: the picture that follows the pointer
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            return true
        }
    }

    /// The addresses of titles, known to the player's source, so that a drop can open them. Empty when there is no way to this server.
    static func offer(_ titles: [PlexTitle], house: PlexHouse) -> [URL] {
        let provider = PlexPlayer.provider
        guard let server = house.desk?.server.id, !titles.isEmpty, PlexPlayer.connect(server, provider, house: house) else { return [] }
        let playable = titles.filter { $0.kind == .movie || $0.kind == .episode }.map(PlexCommands.playable)
        let offered = provider.offer(Array(playable.prefix(PlexPlayer.longestList)), server: server, start: .resume)
        SourceItems.register(provider)
        PlaylistMetadata.shared.declare(Dictionary(offered.map { ($0.url, PlaylistMetadata.Declared(title: $0.title.title, duration: $0.title.duration > 0 ? $0.title.duration : nil)) },
                                                   uniquingKeysWith: { a, _ in a }))
        return offered.map(\.url)
    }
}

/// Only Reel takes it: the Finder and other apps are told no.
final class PlexDragSource: NSObject, NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}

/// Over a result or a row of a list: a click selects it at once, a double-click opens it, Control-click has its menu, and a film or an episode can be dragged to a player.
struct PlexDragHandle: NSViewRepresentable {
    let found: PlexFound
    let click: (PlexWindow) -> Void
    let open: (PlexWindow) -> Void
    var menu: (PlexWindow) -> NSMenu? = { _ in nil }

    func makeNSView(context: Context) -> PlexDragHandleView {
        let view = PlexDragHandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PlexDragHandleView, context: Context) {
        (view.click, view.open, view.menuFor) = (click, open, menu)
        switch found {
        case .title(let title):
            view.title = title.kind == .movie || title.kind == .episode ? title : nil
            view.toolTip = title.title
        case .file(let url):
            view.title = nil
            view.toolTip = url.deletingPathExtension().lastPathComponent
        }
    }
}

final class PlexDragHandleView: NSView {
    /// What can be dragged.
    var title: PlexTitle?
    var click: (PlexWindow) -> Void = { _ in }
    var open: (PlexWindow) -> Void = { _ in }
    var menuFor: (PlexWindow) -> NSMenu? = { _ in nil }
    private var start: NSPoint?

    override func mouseDown(with event: NSEvent) {
        start = event.locationInWindow
        if let window = window as? PlexWindow { click(window) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let from = start, let title, hypot(event.locationInWindow.x - from.x, event.locationInWindow.y - from.y) >= PlexDrag.slack,
              let window = window as? PlexWindow, let url = PlexDrag.offer([title], house: window.house).first else { return }
        start = nil
        let item = NSDraggingItem(pasteboardWriter: PlexDrag.pasteboardItem(url))
        let image = NSImage(systemSymbolName: "film", accessibilityDescription: nil) ?? NSImage()   // HDR-exempt: the picture that follows the pointer
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48), contents: image)
        beginDraggingSession(with: [item], event: event, source: PlexDrag.source)
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        if start != nil, event.clickCount == 2, bounds.contains(convert(event.locationInWindow, from: nil)), let window = window as? PlexWindow { open(window) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let window = window as? PlexWindow else { return nil }
        click(window)
        return menuFor(window)
    }
}
