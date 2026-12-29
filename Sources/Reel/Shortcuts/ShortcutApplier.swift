import AppKit
import Foundation

/// One command of the menu bar: its stable identity, where it sits, and the live menu item.
struct ShortcutMenuLeaf {
    /// "Playback ▸ Bookmarks ▸ Add Bookmark": the menu path with the stable names of `MenuTitles`. A second item with the same path gets " #2".
    let id: String
    /// The menu it is in ("Playback").
    let group: String
    /// The submenus between the menu and the item.
    let path: [String]
    /// The title the item has now (it can flip: Show / Hide).
    let title: String
    /// The name that never flips ("Show or Hide Playlist").
    let stableName: String
    let item: NSMenuItem
}

enum ShortcutMenuWalker {
    /// Every command of `menu` (a main menu) in menu order, separators and submenu parents left out.
    static func leaves(of menu: NSMenu?) -> [ShortcutMenuLeaf] {
        guard let menu else { return [] }
        var result: [ShortcutMenuLeaf] = []
        var seen: [String: Int] = [:]
        let services = NSApplication.shared.servicesMenu
        func walk(_ menu: NSMenu, group: String, path: [String]) {
            for item in menu.items where !item.isSeparatorItem {
                if let sub = item.submenu {
                    if sub === services || ShortcutCatalog.systemOwnedTitles.contains(item.title) { continue }
                    walk(sub, group: group, path: path + [MenuTitles.stableName(of: item.title, in: group)])
                    continue
                }
                let stable = MenuTitles.stableName(of: item.title, in: group)
                var id = ([group] + path + [stable]).joined(separator: " ▸ ")
                let count = (seen[id] ?? 0) + 1
                seen[id] = count
                if count > 1 { id += " #\(count)" }
                result.append(ShortcutMenuLeaf(id: id, group: group, path: path, title: item.title, stableName: stable, item: item))
            }
        }
        for top in menu.items {
            guard let sub = top.submenu else { continue }
            walk(sub, group: top.title.isEmpty ? sub.title : top.title, path: [])
        }
        return result
    }
}

/// Applies the owner's changed shortcuts to the live menu bar. SwiftUI rebuilds its menus whenever state changes and puts its own shortcut
/// back on the items, so the changes are applied again after every change of the menu (coalesced to one pass per run-loop turn) and before a
/// menu opens. Without changed shortcuts nothing is walked at all.
@MainActor
final class ShortcutApplier {
    static let shared = ShortcutApplier(store: .shared) { NSApp?.mainMenu }

    let store: ShortcutOverrides
    private let root: () -> NSMenu?
    private var applied: Set<String> = []
    private var scheduled = false
    private var applying = false
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    /// How many times the menu was walked (the tests and `--shortcuts` read it).
    private(set) var passes = 0

    init(store: ShortcutOverrides, root: @escaping () -> NSMenu?) {
        self.store = store
        self.root = root
    }

    /// Watches the menu bar and the store. Safe to call twice.
    func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSMenu.didChangeItemNotification, NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.menuChanged(note.object as? NSMenu) }
            })
        }
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyNow() }
        })
        observers.append(center.addObserver(forName: .shortcutOverridesChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyNow() }
        })
        let store = store
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let incoming = event
            var taken = false
            MainActor.assumeIsolated { taken = Self.sendBareKeyToTextField(incoming, store: store) || Self.sendArrowPastTheMenu(incoming) || self?.sendKeyPastTheMenu(incoming) == true }
            // Key monitors run in no fixed order, and those after this one do not see a key that is taken here: the sleep timer counts every key.
            if taken { MainActor.assumeIsolated { SleepTimer.shared.noteInteraction() } }
            return taken ? nil : event
        }
        applyNow()
    }

    func uninstall() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func menuChanged(_ menu: NSMenu?) {
        guard !applying, !scheduled, !(store.isEmpty && applied.isEmpty) else { return }
        // Only the main menu: a context or status menu changing is none of this.
        guard let mainMenu = root() else { return }
        var top = menu
        while let parent = top?.supermenu { top = parent }
        guard top === mainMenu else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduled = false
                self.applyNow()
            }
        }
    }

    /// Walks the menu once: changed commands get their shortcut, commands that are no longer changed get their own back.
    func applyNow() {
        guard !applying else { return }
        let overrides = store.overrides
        guard !overrides.isEmpty || !applied.isEmpty, let menu = root() else { return }
        applying = true
        defer { applying = false }
        passes += 1
        var stillApplied: Set<String> = []
        for leaf in ShortcutMenuWalker.leaves(of: menu) {
            let id = leaf.id
            if let wanted = overrides[id] {
                let current = ShortcutBinding(item: leaf.item)
                // The first time a changed command is seen it is still as the code made it.
                if store.defaultBinding(for: id) == nil { store.recordDefault(current, for: id) }
                if current != wanted { wanted.apply(to: leaf.item) }
                stillApplied.insert(id)
            } else if applied.contains(id), let original = store.defaultBinding(for: id) {
                if ShortcutBinding(item: leaf.item) != original { original.apply(to: leaf.item) }
            }
        }
        applied = stillApplied
    }

    /// An arrow alone or with Shift, Option or Command (with or without Shift). Control and Option-Command arrows stay with the menu.
    private static func isCaretKey(_ event: NSEvent) -> Bool {
        guard (123...126).contains(event.keyCode) else { return false }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        return [[], [.shift], [.option], [.command], [.shift, .option], [.shift, .command]].contains(flags)
    }

    /// The menu bar is offered a bare arrow before the window, and takes it even while its command is switched off. So a window without a
    /// player (the Library, Settings, a sheet) gets its arrows directly, and in a player window Up and Down go to the playlist or transcript
    /// while it has the keyboard. Floating tool panels (Video Adjustments) keep steering the film. A window in which nothing uses the arrow
    /// (the Equalizer) hands it on to the menu bar by itself. True when the window was given the key.
    @MainActor
    static func sendArrowPastTheMenu(_ event: NSEvent) -> Bool {
        guard (123...126).contains(event.keyCode), event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
              let window = event.window, !window.styleMask.contains(.utilityWindow) else { return false }
        if let model = (window.windowController as? PlayerWindowController)?.model {
            guard event.keyCode == 125 || event.keyCode == 126, model.listPanel.listHasFocus || model.transcript.listHasFocus else { return false }
        }
        window.sendEvent(event)
        return true
    }

    /// A window that says so (`WantsKeysBeforeMenu`) has its keys to itself, with its sheets and popovers: a letter jumps to a title there, and must not
    /// mute, record or enlarge the film in another window. A key nobody uses goes on from the window to the menu bar by itself, so the menu bar has no such
    /// keys for as long as the event is on its way. True when the window was given the key.
    @MainActor
    func sendKeyPastTheMenu(_ event: NSEvent) -> Bool {
        guard let window = event.window, let owner = [window, window.sheetParent, window.parent].compactMap({ $0 as? any WantsKeysBeforeMenu }).first, owner.wantsBeforeMenu(event) else { return false }
        let modifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        let bare = event.modifierFlags.isDisjoint(with: modifiers)
        // (Also "[" where the keyboard has another key for it: without Command all of them step aside.)
        let typed = Set([event.characters, event.charactersIgnoringModifiers].compactMap { $0?.lowercased() })
        if !bare, window.performKeyEquivalent(with: event) { return true }
        let before = applying
        applying = true
        var set: [(item: NSMenuItem, key: String)] = []
        for item in ShortcutMenuWalker.leaves(of: root()).map(\.item) where !item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isDisjoint(with: modifiers) == bare
            && (bare || typed.contains(item.keyEquivalent.lowercased())) {
            set.append((item, item.keyEquivalent))
            item.keyEquivalent = ""
        }
        window.sendEvent(event)
        for (item, key) in set where item.keyEquivalent.isEmpty { item.keyEquivalent = key }
        applying = before
        return true
    }

    /// A bare key (no Command, Control or Option) must never fire while a text field is being typed in. The shortcuts the code gives such keys are
    /// switched off while a field has the keyboard; a key the owner assigned is not, so the event goes to the field before the menu sees it.
    /// True when the field took the key.
    @MainActor
    static func sendBareKeyToTextField(_ event: NSEvent, store: ShortcutOverrides) -> Bool {
        guard let text = event.window?.firstResponder as? NSTextView, text.isEditable else { return false }
        // A menu command takes its key even while it is switched off, so the keys that move the caret go to the field before the menu bar sees them.
        if isCaretKey(event) { text.keyDown(with: event); return true }
        guard store.hasPlainKeys else { return false }
        guard let binding = ShortcutBinding.from(event: event), binding.isPlainKey else { return false }
        guard store.overrides.values.contains(binding) else { return false }
        text.keyDown(with: event)
        return true
    }
}
