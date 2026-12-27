import AppKit
import SwiftUI

/// Return, Down and Escape in the search field of the toolbar (design 11).
extension PlexToolbar {
    @objc func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let window = control.window as? PlexWindow else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): PlexSearchKeys.openFirst(in: window)
        case #selector(NSResponder.moveDown(_:)): return PlexSearchKeys.goToResults(in: window)
        case #selector(NSResponder.cancelOperation(_:)):
            (control as? NSSearchField)?.stringValue = ""
            typed("")
            PlexSearchKeys.leave(window)
        default: return false
        }
        return true
    }
}

@MainActor
enum PlexSearchKeys {
    /// A Return on a wall that waits for its list.
    private static var waiting: Task<Void, Never>?

    /// The first of these words, also when Return comes before the list of the last letter.
    static func openFirst(in window: PlexWindow) {
        let words = window.navigation.searchText
        guard !words.isEmpty, let desk = window.house.desk else { return }
        if window.navigation.isOnWall {
            openFirst(of: words, on: window)
        } else {
            PlexFind.model(of: window.navigation)?.openFirst(of: words) { [weak window] first in
                // (Somebody who has gone elsewhere meanwhile is not taken away.)
                guard let window, case .search = window.navigation.place else { return }
                PlexFind.open(first, in: window, desk: desk)
            }
        }
    }

    /// The catalog does not say which words its list was made for. So it is narrowed to these once more, a few milliseconds away from the main thread: the next list that comes is theirs.
    private static func openFirst(of words: String, on window: PlexWindow) {
        guard let catalog = PlexCommands.catalog(window) else { return }
        let place = window.navigation.place, before = catalog.version, key = PlexArrangement.folded(words)
        catalog.narrow(words)
        waiting?.cancel()
        waiting = Task { [weak window] in
            let end = Date().addingTimeInterval(PlexSearchModel.returnHolds)
            while catalog.version == before, Date() < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(4)) }
            guard let window, !Task.isCancelled, window.navigation.place == place, window.navigation.searchText == words,
                  let first = catalog.title(at: 0), PlexArrangement.folded(first.title).contains(key) else { return }
            PlexCommands.open(first, in: window)
        }
    }

    /// On a wall the first poster is selected and the wall has the keys; elsewhere the first result.
    static func goToResults(in window: PlexWindow) -> Bool {
        if window.navigation.isOnWall {
            guard let catalog = PlexCommands.catalog(window), catalog.count > 0, let wall = PlexCommands.wall(in: window.contentView, of: catalog) else { return false }
            window.makeFirstResponder(wall)
            wall.go(.home, shift: false)
            return true
        }
        guard let model = PlexFind.model(of: window.navigation), !model.flat.isEmpty, find(in: window.contentView, model: model) != nil else { return false }
        model.cursor = 0
        giveKeys(in: window, model: model)
        return true
    }

    /// The results have the keys, not the search field.
    static func giveKeys(in window: PlexWindow, model: PlexSearchModel) {
        if let keys = find(in: window.contentView, model: model), window.firstResponder !== keys { window.makeFirstResponder(keys) }
    }

    /// After Escape the page has the keys again, not the empty field.
    static func leave(_ window: PlexWindow) {
        window.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak window] in
            guard let window, window.navigation.isOnWall, let catalog = PlexCommands.catalog(window), let wall = PlexCommands.wall(in: window.contentView, of: catalog) else { return }
            window.makeFirstResponder(wall)
        }
    }

    private static func find(in view: NSView?, model: PlexSearchModel) -> PlexResultKeysView? {
        guard let view else { return nil }
        if let keys = view as? PlexResultKeysView, keys.model === model { return keys }
        for below in view.subviews { if let found = find(in: below, model: model) { return found } }
        return nil
    }
}

/// Holds the keys of the results: arrows move, Return opens, Command-Return plays, Space is the look, Escape leaves.
final class PlexResultKeysView: NSView {
    var model: PlexSearchModel?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option]), isReturn = event.keyCode == 36 || event.keyCode == 76
        guard let model, let window = window as? PlexWindow, flags.isEmpty || flags == .command && isReturn else { super.keyDown(with: event); return }
        let chosen = model.cursor.map { model.flat[$0] }
        switch event.keyCode {
        case 125: _ = model.moveRow(by: 1)
        case 126: if !model.moveRow(by: -1) { window.focusSearch() }
        case 124: _ = model.move(by: 1)
        case 123: if !model.move(by: -1) { window.focusSearch() }
        case 36, 76:
            guard let chosen else { return }
            if flags == .command { PlexFind.play(chosen, from: .resume, desk: model.desk) } else { PlexFind.open(chosen, in: window, desk: model.desk) }
        case 49: if !event.isARepeat, case .title(let title) = chosen { window.look(title) }
        case 53:
            window.bar.typed("")
            window.makeFirstResponder(nil)
        default: super.keyDown(with: event)
        }
    }
}

struct PlexResultKeys: NSViewRepresentable {
    let model: PlexSearchModel

    func makeNSView(context: Context) -> PlexResultKeysView {
        let view = PlexResultKeysView()
        view.model = model
        return view
    }

    func updateNSView(_ view: PlexResultKeysView, context: Context) { view.model = model }
}
